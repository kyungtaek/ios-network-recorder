// SessionStore.swift — Persistent session manager across app launches.

import Foundation

/// Manages recording sessions that survive app restarts.
///
/// ## Typical usage
/// ```swift
/// // App launch
/// let session = try await SessionStore.shared.startNewSession()
/// let plugin  = MoyaRecorderPlugin(session: session)
///
/// // On stop / entering background
/// try await SessionStore.shared.persist(session)
///
/// // Browse & export
/// let items = try await SessionStore.shared.listSessions()
/// let url   = try await SessionStore.shared.exportSession(id: items[0].meta.id)
/// ```
///
/// Sessions whose `lastUpdatedAt` is older than 7 days are automatically deleted
/// whenever `startNewSession()` is called.
public actor SessionStore {
    public static let shared = SessionStore()

    private let baseDirectory: URL
    private var currentSessionID: String?

    private static let purgeCutoff: TimeInterval = 7 * 24 * 3600

    public init(directory: URL? = nil) {
        baseDirectory = directory ?? HARArchive.defaultDirectory
    }

    // MARK: - Session lifecycle

    /// Creates a new `RecordingSession`, persists its initial metadata, and returns it.
    /// Automatically purges sessions not updated in the last 7 days.
    @discardableResult
    public func startNewSession(storageMode: RecordingStorageMode = .memory) throws -> RecordingSession {
        purgeExpiredSessions()
        let session = try RecordingSession(storageMode: storageMode, directory: baseDirectory)
        if storageMode == .memory {
            let meta = SessionMeta(id: session.id, startedAt: session.startedAt,
                                   lastUpdatedAt: session.startedAt, entryCount: 0)
            _ = try HARArchive(url: HARArchive.url(for: session.id, in: baseDirectory),
                               creator: HARCreator(name: "ios-network-recorder", version: NetworkRecorderVersion.current),
                               entries: [], meta: meta)
        }
        currentSessionID = session.id
        return session
    }

    /// Saves a memory snapshot or retries outstanding writes for a live HAR.
    public func persist(_ session: RecordingSession) async throws {
        let url = try HARArchive.url(for: session.id, in: baseDirectory)
        currentSessionID = session.id
        try await session.persist(to: url)
    }

    /// All sessions sorted by creation time, including archives from SDK 0.1.x.
    public func listSessions() throws -> [SessionListItem] {
        try sessionURLs().map { url in
            let meta = try metadata(at: url)
            return SessionListItem(meta: meta, isCurrentSession: meta.id == currentSessionID)
        }.sorted { $0.meta.startedAt > $1.meta.startedAt }
    }

    /// Exports an independent snapshot, safe to share while recording continues.
    public func exportSession(id: String) throws -> URL {
        let url = try existingURL(id: id)
        let data = try Data(contentsOf: url)
        let startedAt: Date
        var document: HARDocument
        if url.pathExtension == "har" {
            startedAt = try HARArchive.metadata(in: data).startedAt
            document = try Self.decoder.decode(HARDocument.self, from: data)
        } else {
            let legacy = try Self.decoder.decode(PersistedSession.self, from: data)
            startedAt = legacy.meta.startedAt
            document = HARDocument(log: HARLog(
                creator: HARCreator(name: "ios-network-recorder", version: "0.1.0"),
                entries: legacy.entries
            ))
        }
        document.log.entries.sort { $0.startedDateTime < $1.startedDateTime }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("session-\(HARDateFormatter.filenameSafe(startedAt)).har")
        try HARExporter.defaultEncoder().encode(document).write(to: destination, options: .atomic)
        return destination
    }

    public func deleteSession(id: String) throws {
        let url = try existingURL(id: id)
        if url.pathExtension == "har" {
            let legacy = url.deletingPathExtension().appendingPathExtension("nrsession")
            if FileManager.default.fileExists(atPath: legacy.path) {
                try FileManager.default.removeItem(at: legacy)
            }
        }
        try FileManager.default.removeItem(at: url)
        if currentSessionID == id { currentSessionID = nil }
    }

    public func deleteAllSessions() throws {
        for url in try sessionURLs() {
            try deleteSession(id: url.deletingPathExtension().lastPathComponent)
        }
        currentSessionID = nil
    }

    public func loadEntries(id: String) throws -> [HAREntry] {
        let url = try existingURL(id: id)
        let data = try Data(contentsOf: url)
        if url.pathExtension == "har" {
            return try Self.decoder.decode(HARDocument.self, from: data)
                .log.entries.sorted { $0.startedDateTime < $1.startedDateTime }
        }
        return try Self.decoder.decode(PersistedSession.self, from: data).entries
    }

    private func metadata(at url: URL) throws -> SessionMeta {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if url.pathExtension == "har" { return try HARArchive.metadata(in: data) }
        return try Self.decoder.decode(PersistedSession.self, from: data).meta
    }

    private func purgeExpiredSessions() {
        let cutoff = Date().addingTimeInterval(-Self.purgeCutoff)
        for url in (try? sessionURLs()) ?? [] {
            if let meta = try? metadata(at: url), meta.lastUpdatedAt < cutoff {
                try? deleteSession(id: url.deletingPathExtension().lastPathComponent)
            }
        }
    }

    private func existingURL(id: String) throws -> URL {
        let url = try HARArchive.url(for: id, in: baseDirectory)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        return url.deletingPathExtension().appendingPathExtension("nrsession")
    }

    private func sessionURLs() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: baseDirectory.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil)
        let har = urls.filter { $0.pathExtension == "har" }
        let ids = Set(har.map { $0.deletingPathExtension().lastPathComponent })
        return har + urls.filter {
            $0.pathExtension == "nrsession" && !ids.contains($0.deletingPathExtension().lastPathComponent)
        }
    }

    // MARK: - Coders (shared ISO 8601 date strategy)

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let c = try dec.singleValueContainer()
            let s = try c.decode(String.self)
            return try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(s)
        }
        return d
    }()
}

// MARK: - Storage model (internal)

private struct PersistedSession: Codable {
    var meta: SessionMeta
    var entries: [HAREntry]
}
