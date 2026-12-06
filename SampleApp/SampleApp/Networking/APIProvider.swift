import Moya
import NetworkRecorder

/// Install a fresh recorder plugin for each recording.
@MainActor
final class APIProvider {
    private let provider: MoyaProvider<APITarget>

    init(session: RecordingSession) {
        provider = MoyaProvider(plugins: [MoyaRecorderPlugin(session: session)])
    }

    func request(_ target: APITarget) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.request(target) { result in
                continuation.resume(with: result.map { _ in () }.mapError { $0 as Error })
            }
        }
    }
}
