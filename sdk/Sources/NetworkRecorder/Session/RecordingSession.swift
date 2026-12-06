// RecordingSession.swift — Actor that owns the recorded HAR entries.

import Foundation

/// An actor that manages a network recording session.
///
/// The session owns the `entries` array (actor-isolated) and a `PendingStore`
/// (`nonisolated let`) that the plugin accesses synchronously from Moya callbacks.
public actor RecordingSession {
    private var entries: [HAREntry] = []
    private var _state: RecordingState = .idle
    private var _lastUpdatedAt: Date?
    private let creator: HARCreator
    private var archive: HARArchive?
    private var needsArchiveReset = false

    /// Last automatic write failure. Entries remain available for a retry via flushArchive().
    public private(set) var archiveError: (any Error)?

    /// Unique identifier for this session. Stable across persist/reload.
    public nonisolated let id: String
    /// Timestamp when this session was created (typically app launch time).
    public nonisolated let startedAt: Date

    /// Synchronous, NSLock-protected store for in-flight request correlations.
    /// `nonisolated` so plugin callbacks can access it without crossing the actor boundary.
    nonisolated let pending = PendingStore()

    public init(
        id: String = UUID().uuidString,
        creatorName: String = "ios-network-recorder",
        creatorVersion: String = NetworkRecorderVersion.current
    ) {
        self.id = id
        self.startedAt = Date()
        self.creator = HARCreator(name: creatorName, version: creatorVersion)
    }

    /// Select storage at construction. File mode creates a valid empty HAR immediately.
    public init(
        storageMode: RecordingStorageMode,
        directory: URL? = nil,
        creatorName: String = "ios-network-recorder",
        creatorVersion: String = NetworkRecorderVersion.current
    ) throws {
        self.id = UUID().uuidString
        self.startedAt = Date()
        self.creator = HARCreator(name: creatorName, version: creatorVersion)
        if storageMode == .harFile {
            let url = try HARArchive.url(for: id, in: directory ?? HARArchive.defaultDirectory)
            let meta = SessionMeta(id: id, startedAt: startedAt, lastUpdatedAt: startedAt, entryCount: 0)
            archive = try HARArchive(url: url, creator: creator, entries: [], meta: meta)
        }
    }

    /// Time of the last appended entry, or nil if no entries have been recorded yet.
    public func lastUpdatedAt() -> Date? {
        drainCompleted()
        return _lastUpdatedAt
    }

    // MARK: - State transitions

    /// Returns the current recording state.
    public func state() -> RecordingState { _state }

    /// Transitions: idle/stopped/paused → recording.
    public func startRecording() {
        guard _state == .idle || _state == .stopped || _state == .paused else { return }
        drainCompleted(recording: true)
        _state = .recording
    }

    /// Transitions: recording → paused.
    public func pauseRecording() {
        guard _state == .recording else { return }
        drainCompleted(recording: false)
        _state = .paused
    }

    /// Alias for `startRecording()`. Transitions paused → recording.
    public func resumeRecording() {
        startRecording()
    }

    /// Transitions: recording/paused → stopped.
    public func stopRecording() {
        guard _state == .recording || _state == .paused else { return }
        drainCompleted(recording: false)
        _state = .stopped
    }

    /// Clears all entries and pending store, resets state to idle.
    public func reset() {
        entries.removeAll()
        _lastUpdatedAt = nil
        needsArchiveReset = archive != nil
        updateArchive()
        pending.reset()
        _state = .idle
    }

    // MARK: - Entry management

    /// Appends an entry. Only succeeds when state == .recording.
    /// Defense-in-depth against entries arriving after a pause/stop.
    public func append(_ entry: HAREntry) {
        guard _state == .recording else { return }
        _lastUpdatedAt = Date()
        entries.append(entry)
        updateArchive()
    }

    func drainCompleted(recording: Bool? = nil) {
        let batch = pending.takeCompleted(recording: recording)
        guard !batch.isEmpty else { return }
        entries.append(contentsOf: batch)
        _lastUpdatedAt = Date()
        updateArchive()
    }

    private var metadata: SessionMeta {
        SessionMeta(id: id, startedAt: startedAt, lastUpdatedAt: _lastUpdatedAt ?? startedAt,
                    entryCount: entries.count)
    }

    private func updateArchive() {
        try? commitArchive()
    }

    /// Retry any entries that could not be committed. A successful retry clears archiveError.
    public func flushArchive() throws {
        drainCompleted()
        try commitArchive()
    }

    private func commitArchive() throws {
        guard var current = archive else { return }
        do {
            let start = needsArchiveReset ? 0 : current.entryCount
            try current.update(with: entries[start...], replacing: needsArchiveReset, meta: metadata)
            needsArchiveReset = false
            archive = current
            archiveError = nil
        } catch {
            archiveError = error
            throw error
        }
    }

    /// Execute the checkpoint on the session actor so an older snapshot cannot
    /// overwrite a newer append while the store is suspended.
    func persist(to url: URL) throws {
        if archive?.url.standardizedFileURL == url.standardizedFileURL {
            try flushArchive()
        } else {
            _ = try HARArchive(url: url, creator: creator, entries: snapshot(), meta: metadata)
        }
    }

    /// Returns a sorted copy of the entries, sorted by `startedDateTime` ascending.
    /// Sorting compensates for Task-hop reordering on concurrent responses.
    public func snapshot() -> [HAREntry] {
        drainCompleted()
        return entries.sorted { $0.startedDateTime < $1.startedDateTime }
    }

    /// Builds a `HARDocument` from the current snapshot. Used by `HARExporter`.
    public func makeDocument() -> HARDocument {
        HARDocument(
            log: HARLog(version: "1.2", creator: creator, entries: snapshot())
        )
    }
}
