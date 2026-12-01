import Foundation

/// Persists the pending buffer across launches.
///
/// The app saves `TracePipeline.pendingSnapshot()` when it moves to the
/// background and passes the loaded traces to `TracePipeline(restoring:)` on
/// the next launch. This is snapshot persistence, not a write-ahead log:
/// traces recorded after the last save and before a crash are lost.
public protocol SnapshotStore: Sendable {
    func save(_ traces: [UploadTrace]) throws
    func load() throws -> [UploadTrace]
}

/// A JSON file written atomically (write to a temporary file, then rename),
/// so a crash mid-save leaves the previous snapshot intact rather than a
/// truncated file.
public struct FileSnapshotStore: SnapshotStore {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func save(_ traces: [UploadTrace]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(traces)
        #if os(iOS)
        // Consented prompt/response text may be in here: keep it encrypted at
        // rest until the device has been unlocked once after boot.
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }

    /// An absent file is an empty snapshot, not an error.
    public func load() throws -> [UploadTrace] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode([UploadTrace].self, from: Data(contentsOf: url))
    }
}
