import Foundation

/// The native client, saying so before each call that writes to the account
/// (AccountWrites), so a Replicate preview made before it is dropped: the
/// Mac's one write door, for the app that has no helper process to say it at.
public struct AnnouncedUploader: GooglePhotosUploading {
    private let client: any GooglePhotosUploading

    public init(_ client: any GooglePhotosUploading) {
        self.client = client
    }

    public func findRemoteMedia(sha1: Data) async throws(GooglePhotosError) -> String? {
        try await client.findRemoteMedia(sha1: sha1)
    }

    public func upload(file: URL, fileName: String, sha1: Data, timestamp: Date,
                       progress: (@Sendable (Int64) -> Void)?) async throws(GooglePhotosError) -> UploadedFile {
        await AccountWrites.announce()
        return try await client.upload(file: file, fileName: fileName, sha1: sha1, timestamp: timestamp, progress: progress)
    }

    public func commit(_ files: [UploadedFile], quality: UploadQuality) async throws(GooglePhotosError) -> [String?] {
        await AccountWrites.announce()
        return try await client.commit(files, quality: quality)
    }

    public func commitOne(_ file: UploadedFile, quality: UploadQuality) async throws(GooglePhotosError) -> String {
        await AccountWrites.announce()
        return try await client.commitOne(file, quality: quality)
    }

    public func createAlbum(name: String, mediaKeys: [String]) async throws(GooglePhotosError) -> String {
        await AccountWrites.announce()
        return try await client.createAlbum(name: name, mediaKeys: mediaKeys)
    }

    public func addToAlbum(_ albumKey: String, mediaKeys: [String]) async throws(GooglePhotosError) {
        await AccountWrites.announce()
        try await client.addToAlbum(albumKey, mediaKeys: mediaKeys)
    }

    public func archive(dedupKeys: [String]) async throws(GooglePhotosError) {
        await AccountWrites.announce()
        try await client.archive(dedupKeys: dedupKeys)
    }

    public func hasOriginalDownload(mediaKey: String) async throws(GooglePhotosError) -> Bool {
        try await client.hasOriginalDownload(mediaKey: mediaKey)
    }
}
