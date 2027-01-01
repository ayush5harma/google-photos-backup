import AppKit
import PhotosBackupCore
import SwiftUI
import UniformTypeIdentifiers

struct AdvancedSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var usage: StorageUsage?
    @State private var cleaning = false
    @State private var freed: Int64?
    @State private var copied = false

    private static let gpmc = URL(string: "https://github.com/xob0t/gpmc")!
    private static let gotohp = URL(string: "https://github.com/xob0t/gotohp")!

    var body: some View {
        @Bindable var updates = model.updates
        Form {
            Section {
                if let usage {
                    LabeledContent("Upload copies", value: usage.staging.byteString)
                    LabeledContent("Logs", value: usage.logs.byteString)
                    LabeledContent("Backup history", value: usage.state.byteString)
                    LabeledContent("Run history and timeline", value: usage.history.byteString)
                    LabeledContent("Total") {
                        HStack(spacing: 10) {
                            Text(usage.total.byteString).fontWeight(.medium)
                            Button("Clean Up") { cleanUp() }
                                .disabled(cleaning || model.engine.isActive || model.archive.isRunning)
                        }
                    }
                    if let freed {
                        Text(freed > 0 ? "Freed \(freed.byteString)." : "Nothing needed cleaning up.").foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                }
            } header: {
                Text("Storage")
            } footer: {
                FormNote("Upload copies are made from Photos for each batch and removed after it; Clean Up removes any a crash left behind, and old logs.")
            }

            Section {
                HStack {
                    Button("Export Report…", action: exportReport)
                    Button(copied ? "Copied" : "Copy Report", action: copyReport)
                    Spacer()
                    Button("Show Logs in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.paths.bridgeLog]) }
                    Button("View Timeline") { AppRouter.shared.openMain(section: .activity) }
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                FormNote("The report lists versions, settings, recent runs and problems, with account addresses, file names and tokens removed, so it is safe to attach to a bug report.")
            }

            Section {
                LabeledContent("Version", value: Self.version)
                UpdateRow()
                // 2026-12-27: off means GitHub hears nothing until the button is pressed.
                Toggle("Check for updates automatically", isOn: $updates.checksAutomatically)
                LabeledContent("Uploader", value: model.runtimeDescription)
                LabeledContent("Upload engine") {
                    Link("gpmc by xob0t", destination: Self.gpmc)
                }
                LabeledContent("Sign-in flow") {
                    Link("gotohp by xob0t", destination: Self.gotohp)
                }
                FormNote("Photos Backup is not made by Google. It talks to Google Photos' unofficial mobile interface, as an Android phone would. Google can change or end that at any time; uploads would then count against your storage or stop, and nothing in Photos is touched either way.")
            } header: {
                Text("About")
            }
        }
        .settingsForm(height: 700)
        .task { usage = await model.diagnostics.usage() }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "Development build"
        let build = info?["CFBundleVersion"] as? String
        return build.map { $0 == short ? short : "\(short) (\($0))" } ?? short
    }

    private func cleanUp() {
        cleaning = true
        Task {
            freed = await model.diagnostics.cleanUp()
            usage = await model.diagnostics.usage()
            cleaning = false
        }
    }

    private func exportReport() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Photos Backup Report \(Date().formatted(.iso8601.year().month().day())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let report = model.diagnostics.report(model: model)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? report.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.diagnostics.report(model: model), forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}

/// Check for Updates and what came of it, under the version it compares with.
private struct UpdateRow: View {
    @Environment(AppModel.self) private var model
    @State private var reading: AppUpdateOffer?

    var body: some View {
        let updates = model.updates
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                status(updates.phase)
                Spacer()
                buttons(updates)
            }
            if case .available(_, _, true) = updates.phase {
                FormNote("Photos Backup downloads the release from GitHub, checks it against the checksum GitHub lists, moves this version to the Trash and reopens. Releases carry the project's own signature, not an Apple developer certificate: macOS should keep Full Disk Access and Photos access, and may ask again about the keychain item (choose Always Allow).")
            }
        }
        .accessibilityIdentifier("settings.updates")
        .sheet(item: $reading) { WhatsNewSheet(offer: $0, skip: updates.skip) }
        // An update can be started from the main window while these notes are
        // open; a sheet left up can also make AppKit refuse the relaunch.
        .onChange(of: updates.isWorking) { _, working in
            if working { reading = nil }
        }
    }

    @ViewBuilder
    private func status(_ phase: AppUpdateModel.Phase) -> some View {
        switch phase {
        case .idle:
            Text("Updates").foregroundStyle(.secondary)
        case .upToDate(let version):
            Label("Photos Backup \(version) is the newest version", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        case .available(let version, _, _):
            Label("Photos Backup \(version) is available", systemImage: "arrow.down.circle")
        case .checking, .downloading, .verifying, .installing, .installed:
            UpdateProgress(phase: phase)
        case .failed(let message), .relaunchFailed(let message):
            Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func buttons(_ updates: AppUpdateModel) -> some View {
        switch updates.phase {
        case .available(_, let page, let canInstall):
            Button("What's New") { reading = updates.offer }
            if canInstall {
                Button("Update and Relaunch") { model.updateAndRelaunch() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.updates.install")
            } else {
                Link("Open the Release", destination: page)
            }
        case .checking, .downloading, .verifying, .installing, .installed, .relaunchFailed:
            EmptyView()
        case .idle, .upToDate, .failed:
            Button("Check for Updates") { Task { await updates.check() } }
                .accessibilityIdentifier("settings.updates.check")
        }
    }
}
