import Foundation
import os
import PhotosBackupCore
import Python

/// The Replicate engine inside the app: what BridgeProcess is on the Mac, for
/// the same gpmc_bridge.py and replicate.py. iOS apps start no processes, so
/// CPython runs in this one (scripts/fetch-ios-python.sh brings it) and
/// iOS/Python/ios_bridge.py answers in its place: the same request, the same
/// event lines through a pipe, the same exit status.
@MainActor
final class PythonReplicateBridge {
    private nonisolated static let logger = Logger(subsystem: AppEnvironment.bundleID, category: "python")

    struct EngineError: LocalizedError {
        let errorDescription: String? = "The Replicate engine could not start. Reinstall Photos Backup and try again."
    }

    private let workDirectory: URL
    private let log: URL
    /// The running request's stop pipe.
    private var cancel: Pipe?

    init(workDirectory: URL, log: URL) {
        self.workDirectory = workDirectory
        self.log = log
    }

    /// Returns the status a bridge process would have exited with, after every
    /// event has been delivered. One request at a time.
    func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32 {
        precondition(cancel == nil, "PythonReplicateBridge.run while a request is in flight")
        let events = Pipe(), stop = Pipe()
        cancel = stop
        defer { cancel = nil }
        let files = FileManager.default
        try files.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        try files.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = String(decoding: try request.encoded(), as: UTF8.self)
        async let status = PythonEngine.shared.run(body, events: events, stop: stop, log: log.path)
        for await event in Self.events(from: events.fileHandleForReading) { onEvent(event) }
        return try await status
    }

    /// Stands for SIGTERM: the engine treats it as a stop and ends the request
    /// cleanly. Unlike the signal it cannot cut a network call short, so a
    /// request already waiting on Google ends when that call does.
    func terminate() {
        try? cancel?.fileHandleForWriting.write(contentsOf: Data([1]))
    }

    private static func events(from handle: FileHandle) -> AsyncStream<BridgeEvent> {
        AsyncStream { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var splitter = LineSplitter()
                func yield(_ line: Data) {
                    guard let event = try? BridgeEvent.decode(line) else {
                        // Its size only: an event can name files and albums.
                        logger.error("an event of \(line.count) bytes was not understood")
                        return
                    }
                    continuation.yield(event)
                }
                while case let chunk = handle.availableData, !chunk.isEmpty {
                    splitter.append(chunk).forEach(yield)
                }
                if let rest = splitter.finish() { yield(rest) }
                continuation.finish()
            }
        }
    }
}

/// CPython, started once per process on a thread of its own and only ever
/// called from that thread. Everything below `condition` belongs to it.
private final class PythonEngine: @unchecked Sendable {
    static let shared = PythonEngine()

    private let condition = NSCondition()
    private var jobs: [() -> Void] = []

    private var started = false
    private var module: UnsafeMutablePointer<PyObject>?
    private var threadState: UnsafeMutablePointer<PyThreadState>?

    private init() {
        let thread = Thread { [unowned self] in work() }
        thread.name = "python"
        // Far more than the 512 KB a secondary thread gets: running out of
        // stack in a deep import or a nested protobuf message ends the app.
        thread.stackSize = 16 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func run(_ body: String, events: Pipe, stop: Pipe, log: String) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            enqueue { [self] in
                // The reader sees the end of the events once this is closed.
                defer { try? events.fileHandleForWriting.close() }
                withExtendedLifetime(stop) {
                    continuation.resume(with: Result {
                        try answer(body, events: events.fileHandleForWriting.fileDescriptor,
                                   stop: stop.fileHandleForReading.fileDescriptor, log: log)
                    })
                }
            }
        }
    }

    private func enqueue(_ job: @escaping () -> Void) {
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    private func work() {
        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()
            autoreleasepool { job() }
        }
    }

    private func answer(_ body: String, events: Int32, stop: Int32, log: String) throws -> Int32 {
        if !started {
            // Once: an interpreter that failed part-way cannot be started again.
            started = true
            module = start(log: log)
        }
        guard let module else { throw PythonReplicateBridge.EngineError() }
        PyEval_RestoreThread(threadState)
        defer { threadState = PyEval_SaveThread() }
        let arguments = [PyUnicode_FromString(body), PyLong_FromLong(Int(events)), PyLong_FromLong(Int(stop)), PyUnicode_FromString(log)]
        guard let result = call(module, "run", arguments) else {
            // ios_bridge.run catches everything itself; this is the call failing.
            PyErr_Clear()
            return 1
        }
        defer { Py_DecRef(result) }
        return Int32(PyLong_AsLong(result))
    }

    /// The adapter module, or nil. Leaves the interpreter lock released.
    private func start(log: String) -> UnsafeMutablePointer<PyObject>? {
        var preconfig = PyPreConfig()
        PyPreConfig_InitIsolatedConfig(&preconfig)
        preconfig.utf8_mode = 1
        guard PyStatus_Exception(Py_PreInitialize(&preconfig)) == 0 else { return nil }

        // Isolated: no environment variables and no user site-packages. The
        // rest is what CPython asks of an iOS app
        // (https://docs.python.org/3.13/using/ios.html).
        var config = PyConfig()
        PyConfig_InitIsolatedConfig(&config)
        defer { PyConfig_Clear(&config) }
        config.buffered_stdio = 0
        config.write_bytecode = 0
        config.install_signal_handlers = 1
        config.module_search_paths_set = 1
        let bundle = Bundle.main.bundlePath
        config.home = Py_DecodeLocale("\(bundle)/python", nil)
        let library = "python/lib/python\(PY_MAJOR_VERSION).\(PY_MINOR_VERSION)"
        for path in [library, "\(library)/lib-dynload", "app", "app_packages"] {
            guard let wide = Py_DecodeLocale("\(bundle)/\(path)", nil) else { return nil }
            defer { PyMem_RawFree(wide) }
            guard PyStatus_Exception(PyWideStringList_Append(&config.module_search_paths, wide)) == 0 else { return nil }
        }
        guard PyStatus_Exception(Py_InitializeFromConfig(&config)) == 0 else { return nil }
        defer { threadState = PyEval_SaveThread() }

        guard let module = PyImport_ImportModule("ios_bridge") else {
            // Python's own report, to the system log: no request has reached
            // the interpreter yet, so there is nothing private to print.
            PyErr_Print()
            return nil
        }
        // initialize() writes its own failure to the log file.
        guard let result = call(module, "initialize", [PyUnicode_FromString(log)]) else {
            PyErr_Clear()
            return nil
        }
        Py_DecRef(result)
        return module
    }

    /// module.name(arguments). Takes over the references to the arguments.
    private func call(_ module: UnsafeMutablePointer<PyObject>, _ name: String,
                      _ arguments: [UnsafeMutablePointer<PyObject>?]) -> UnsafeMutablePointer<PyObject>? {
        guard let tuple = PyTuple_New(arguments.count) else { return nil }
        defer { Py_DecRef(tuple) }
        for (index, argument) in arguments.enumerated() where PyTuple_SetItem(tuple, index, argument) != 0 {
            return nil
        }
        guard let function = PyObject_GetAttrString(module, name) else { return nil }
        defer { Py_DecRef(function) }
        return PyObject_CallObject(function, tuple)
    }
}
