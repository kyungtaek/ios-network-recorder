// SessionStoreTests.swift — Unit tests for SessionStore.

import XCTest
@testable import NetworkRecorder

final class SessionStoreTests: XCTestCase {

    // MARK: - Helpers

    private func makeDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nrtest-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeTempStore() -> SessionStore {
        SessionStore(directory: makeDirectory())
    }

    private func makeEntry(startOffset: TimeInterval = 0) -> HAREntry {
        let body = "요청 \(startOffset)\n\"test\""
        let reply = "response \(startOffset)"
        return HAREntry(
            startedDateTime: Date(timeIntervalSinceReferenceDate: startOffset),
            time: 100,
            request: HARRequest(
                method: "POST", url: "https://api.example.com/test",
                headers: [HARNameValue(name: "Accept", value: "text/plain")],
                queryString: [], postData: HARPostData(mimeType: "text/plain", text: body),
                bodySize: body.utf8.count
            ),
            response: HARResponse(
                status: 200, statusText: "OK", headers: [],
                content: HARContent(size: reply.utf8.count, mimeType: "text/plain", text: reply),
                bodySize: reply.utf8.count
            ),
            timings: HARTimings(send: 0, wait: 100, receive: 0)
        )
    }

    private func readHAR(_ url: URL) throws -> HARDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let stamp = try container.decode(String.self)
            guard let date = HARDateFormatter.iso8601.date(from: stamp) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: stamp)
            }
            return date
        }
        return try decoder.decode(HARDocument.self, from: Data(contentsOf: url))
    }

    // Historical .nrsession envelope, written independently of SessionStore.
    @discardableResult
    private func writeLegacy(_ meta: SessionMeta, entries: [HAREntry], in directory: URL) throws -> URL {
        struct Legacy: Encodable {
            let meta: SessionMeta
            let entries: [HAREntry]
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(meta.id).nrsession")
        try HARExporter.defaultEncoder().encode(Legacy(meta: meta, entries: entries)).write(to: url)
        return url
    }

    // MARK: - startNewSession

    func test_startNewSession_createsSessionFile() async throws {
        let store = makeTempStore()
        let session = try await store.startNewSession()
        let items = try await store.listSessions()

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].meta.id, session.id)
        XCTAssertEqual(items[0].meta.entryCount, 0)
        XCTAssertTrue(items[0].isCurrentSession)
    }

    func test_startNewSession_marksCurrentSession() async throws {
        let store = makeTempStore()
        _ = try await store.startNewSession()
        _ = try await store.startNewSession()  // second call becomes current
        let items = try await store.listSessions()

        XCTAssertEqual(items.count, 2)
        let currentItems = items.filter(\.isCurrentSession)
        XCTAssertEqual(currentItems.count, 1, "Exactly one session should be current")
        // Newest (most recent startedAt) is current
        XCTAssertEqual(currentItems[0].meta.id, items[0].meta.id, "Current session should be the newest")
    }

    // MARK: - persist

    func test_persist_updatesEntryCountAndLastUpdatedAt() async throws {
        let store = makeTempStore()
        let session = try await store.startNewSession()

        await session.startRecording()
        await session.append(makeEntry())
        await session.append(makeEntry(startOffset: 1))
        await session.stopRecording()

        try await store.persist(session)
        let items = try await store.listSessions()

        XCTAssertEqual(items[0].meta.entryCount, 2)
        XCTAssertGreaterThanOrEqual(items[0].meta.lastUpdatedAt, items[0].meta.startedAt)
    }

    // MARK: - listSessions

    func test_listSessions_sortedNewestFirst() async throws {
        let store = makeTempStore()

        let s1 = try await store.startNewSession()
        let s2 = try await store.startNewSession()

        let items = try await store.listSessions()
        XCTAssertEqual(items.count, 2)
        // s2 was created after s1, so it should appear first
        XCTAssertEqual(items[0].meta.id, s2.id)
        XCTAssertEqual(items[1].meta.id, s1.id)
    }

    func test_listSessions_emptyWhenNoDirectory() async throws {
        let store = makeTempStore()
        let items = try await store.listSessions()
        XCTAssertTrue(items.isEmpty)
    }

    // MARK: - exportSession

    func test_exportSession_producesValidHAR() async throws {
        let store = makeTempStore()
        let session = try await store.startNewSession()

        await session.startRecording()
        await session.append(makeEntry())
        await session.stopRecording()

        try await store.persist(session)
        let harURL = try await store.exportSession(id: session.id)

        XCTAssertTrue(FileManager.default.fileExists(atPath: harURL.path))
        XCTAssertEqual(harURL.pathExtension, "har")

        let decoded = try readHAR(harURL)
        XCTAssertEqual(decoded.log.entries.count, 1)
        XCTAssertEqual(decoded.log.version, "1.2")
    }

    // MARK: - deleteSession

    func test_deleteSession_removesFromList() async throws {
        let store = makeTempStore()
        let session = try await store.startNewSession()
        try await store.deleteSession(id: session.id)

        let items = try await store.listSessions()
        XCTAssertTrue(items.isEmpty)
    }

    func test_deletedLiveArchive_staysDeletedAfterAppendAndReset() async throws {
        let directory = makeDirectory()
        let store = SessionStore(directory: directory)
        let session = try await store.startNewSession(storageMode: .harFile)
        await session.startRecording()
        await session.append(makeEntry())
        try await store.deleteSession(id: session.id)

        await session.append(makeEntry(startOffset: 1))
        await session.reset()
        let remaining = try await store.listSessions()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(session.id).har").path))
    }

    // MARK: - purge

    func test_purge_deletesSessionsOlderThan7Days() async throws {
        let directory = makeDirectory()
        let store = SessionStore(directory: directory)
        let oldDate = Date().addingTimeInterval(-8 * 24 * 3600)
        let expired = SessionMeta(id: "expired", startedAt: oldDate, lastUpdatedAt: oldDate, entryCount: 1)
        let fresh = SessionMeta(id: "fresh", startedAt: oldDate, lastUpdatedAt: Date(), entryCount: 1)
        let expiredURL = try writeLegacy(expired, entries: [makeEntry()], in: directory)
        let freshURL = try writeLegacy(fresh, entries: [makeEntry()], in: directory)

        let new = try await store.startNewSession()
        let items = try await store.listSessions()
        XCTAssertEqual(items.map(\.meta.id), [new.id, fresh.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshURL.path))
    }

    func test_legacySession_preservesMetadataBodiesAndDatesThroughLoadExportAndDelete() async throws {
        let directory = makeDirectory()
        let expected = [makeEntry(startOffset: 50.125), makeEntry(startOffset: 51.875)]
        let meta = SessionMeta(id: "legacy", startedAt: expected[0].startedDateTime,
                               lastUpdatedAt: expected[1].startedDateTime, entryCount: 2)
        let legacyURL = try writeLegacy(meta, entries: expected, in: directory)

        let store = SessionStore(directory: directory)
        let items = try await store.listSessions()
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.meta.id, meta.id)
        XCTAssertEqual(item.meta.startedAt, meta.startedAt)
        XCTAssertEqual(item.meta.lastUpdatedAt, meta.lastUpdatedAt)
        XCTAssertEqual(item.meta.entryCount, expected.count)
        let loaded = try await store.loadEntries(id: meta.id)
        XCTAssertEqual(loaded, expected)
        let exported = try await store.exportSession(id: meta.id)
        defer { try? FileManager.default.removeItem(at: exported) }
        XCTAssertEqual(try readHAR(exported).log.entries, expected)

        try await store.deleteSession(id: meta.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        let remaining = try await store.listSessions()
        XCTAssertTrue(remaining.isEmpty)
    }

    func test_memoryMode_publishesEntriesOnlyWhenPersisted() async throws {
        let directory = makeDirectory()
        let store = SessionStore(directory: directory)
        let defaultSession = try await store.startNewSession()
        let explicitSession = try await store.startNewSession(storageMode: .memory)
        for session in [defaultSession, explicitSession] {
            let url = directory.appendingPathComponent("\(session.id).har")
            let entry = makeEntry(startOffset: 20.125)
            await session.startRecording()
            await session.append(entry)
            XCTAssertEqual(try readHAR(url).log.entries, [])
            try await store.persist(session)
            XCTAssertEqual(try readHAR(url).log.entries, [entry])
        }
    }

    func test_harFileMode_publishesEachAppendForNewStoreInstances() async throws {
        let directory = makeDirectory()
        let session = try await SessionStore(directory: directory).startNewSession(storageMode: .harFile)
        let archive = directory.appendingPathComponent("\(session.id).har")
        XCTAssertEqual(try readHAR(archive).log.entries, [])
        await session.startRecording()

        var expected: [HAREntry] = []
        for offset in [42.875, 10.125] {
            let entry = makeEntry(startOffset: offset)
            // A reader that opened the old generation must see one complete HAR,
            // even if an append commits before the reader finishes.
            let previousBytes = try Data(contentsOf: archive)
            let existingReader = try FileHandle(forReadingFrom: archive)
            defer { try? existingReader.close() }
            await session.append(entry)
            XCTAssertEqual(try existingReader.readToEnd(), previousBytes)
            expected.append(entry)
            expected.sort { $0.startedDateTime < $1.startedDateTime }

            let reader = SessionStore(directory: directory)
            let items = try await reader.listSessions()
            let item = try XCTUnwrap(items.first)
            XCTAssertEqual(item.meta.id, session.id)
            XCTAssertFalse(item.isCurrentSession)
            XCTAssertEqual(item.meta.entryCount, expected.count)
            XCTAssertEqual(item.meta.startedAt.timeIntervalSince(session.startedAt), 0, accuracy: 0.001)
            let lastUpdated = await session.lastUpdatedAt()
            XCTAssertEqual(item.meta.lastUpdatedAt.timeIntervalSince(try XCTUnwrap(lastUpdated)), 0, accuracy: 0.001)
            let loaded = try await reader.loadEntries(id: session.id)
            let snapshot = await session.snapshot()
            XCTAssertEqual(snapshot, expected)
            XCTAssertEqual(loaded, expected)

            let exported = try await reader.exportSession(id: session.id)
            defer { try? FileManager.default.removeItem(at: exported) }
            let retained = try readHAR(archive).log
            XCTAssertEqual(retained.version, "1.2")
            XCTAssertEqual(retained.entries.sorted { $0.startedDateTime < $1.startedDateTime }, expected)
            let shared = try readHAR(exported).log
            XCTAssertEqual(shared.version, "1.2")
            XCTAssertEqual(shared.entries, expected)
        }
    }

    func test_harFileMode_preservesStartOrderForOverlappingRequestsInSameMillisecond() async throws {
        let store = SessionStore(directory: makeDirectory())
        let session = try await store.startNewSession(storageMode: .harFile)
        var earlier = makeEntry(startOffset: 123.0002)
        earlier.request.url = "https://example.com/earlier"
        var later = makeEntry(startOffset: 123.0008)
        later.request.url = "https://example.com/later"
        await session.startRecording()
        await session.append(later)
        await session.append(earlier)
        let loaded = try await store.loadEntries(id: session.id)
        XCTAssertEqual(loaded, [earlier, later])
        let shared = try await store.exportSession(id: session.id)
        defer { try? FileManager.default.removeItem(at: shared) }
        XCTAssertEqual(try readHAR(shared).log.entries.map(\.request.url), [earlier.request.url, later.request.url])
    }

    func test_harFileMode_concurrentAppendsPauseAndReset() async throws {
        let directory = makeDirectory()
        let session = try await SessionStore(directory: directory).startNewSession(storageMode: .harFile)
        let archive = directory.appendingPathComponent("\(session.id).har")
        let entries = (0..<32).map { makeEntry(startOffset: Double($0)) }
        await session.startRecording()
        await withTaskGroup(of: Void.self) { group in
            for entry in entries.reversed() {
                group.addTask { await session.append(entry) }
            }
        }

        await session.pauseRecording()
        await session.append(makeEntry(startOffset: 999))
        let snapshot = await session.snapshot()
        XCTAssertEqual(snapshot, entries)
        XCTAssertEqual(try readHAR(archive).log.entries.sorted { $0.startedDateTime < $1.startedDateTime }, entries)
        await session.reset()
        XCTAssertEqual(try readHAR(archive).log.entries, [])
        let items = try await SessionStore(directory: directory).listSessions()
        XCTAssertEqual(items.first?.meta.entryCount, 0)
    }

    func test_harFileMode_failedAppendCanBeFlushedAfterArchiveIsRestored() async throws {
        let directory = makeDirectory()
        let session = try await SessionStore(directory: directory).startNewSession(storageMode: .harFile)
        let archive = directory.appendingPathComponent("\(session.id).har")
        let backup = directory.appendingPathComponent("last-good")
        let fm = FileManager.default
        let first = makeEntry(startOffset: 1)
        let second = makeEntry(startOffset: 2)
        await session.startRecording()
        await session.append(first)
        try fm.moveItem(at: archive, to: backup)
        try fm.createDirectory(at: archive, withIntermediateDirectories: false)

        await session.append(second)
        let error = await session.archiveError
        XCTAssertNotNil(error)
        do {
            try await session.flushArchive()
            XCTFail("Flush must report an inaccessible archive")
        } catch {
            XCTAssertEqual(try readHAR(backup).log.entries, [first])
        }

        try fm.removeItem(at: archive)
        try fm.moveItem(at: backup, to: archive)
        try await session.flushArchive()
        try await session.flushArchive()
        let recoveredError = await session.archiveError
        XCTAssertNil(recoveredError)
        XCTAssertEqual(try readHAR(archive).log.entries, [first, second])
    }

    // MARK: - lastUpdatedAt tracking

    func test_recordingSession_tracksLastUpdatedAt() async throws {
        let session = RecordingSession()
        let initialUpdated = await session.lastUpdatedAt()
        XCTAssertNil(initialUpdated, "No entries yet — should be nil")

        await session.startRecording()
        let before = Date()
        await session.append(makeEntry())
        let after = Date()

        let updated = await session.lastUpdatedAt()
        XCTAssertNotNil(updated)
        XCTAssertGreaterThanOrEqual(updated!, before)
        XCTAssertLessThanOrEqual(updated!, after)
    }
}
