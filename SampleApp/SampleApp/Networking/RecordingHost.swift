import Foundation
import NetworkRecorder

@MainActor
final class RecordingHost: ObservableObject {
    @Published private(set) var sessionID: String?
    @Published private(set) var entries: [HAREntry] = []
    @Published private(set) var busy = false
    @Published private(set) var errorMessage: String?

    private var memorySession: RecordingSession?
    private let store = SessionStore.shared

    func restore() async {
        guard sessionID == nil, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if let latest = try await store.listSessions().first {
                entries = try await store.loadEntries(id: latest.meta.id)
                sessionID = latest.meta.id
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func record(toFile: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        sessionID = nil
        entries = []
        memorySession = nil
        do {
            let session: RecordingSession
            if toFile {
                session = try await store.startNewSession(storageMode: .harFile)
            } else {
                session = RecordingSession()
                memorySession = session
            }

            let targets: [APITarget] = [
                .usersMe, .usersMeUnauthorized, .items(q: "widget", limit: 10),
                .createItem(name: "TestWidget", price: 9.99), .orders, .ordersError
            ]
            let api = APIProvider(session: session)
            await session.startRecording()
            do {
                for target in targets {
                    try await api.request(target)
                }
            } catch {
                await session.stopRecording()
                throw error
            }
            await session.stopRecording()
            if toFile {
                if let error = await session.archiveError { throw error }
                entries = try await store.loadEntries(id: session.id)
            } else {
                entries = await session.snapshot()
            }
            sessionID = session.id
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func export() async -> URL? {
        do {
            if let memorySession {
                return try await HARExporter().exportToFile(session: memorySession)
            }
            guard let sessionID else { return nil }
            return try await store.exportSession(id: sessionID)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}
