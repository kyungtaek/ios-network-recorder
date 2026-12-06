import SwiftUI
import UIKit

@main
struct SampleAppApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ShareFile: Identifiable {
    let url: URL
    var id: URL { url }
}

struct ContentView: View {
    @StateObject private var host = RecordingHost()
    @State private var toFile = false
    @State private var shareFile: ShareFile?

    var body: some View {
        NavigationStack {
            List {
                Section("New recording") {
                    Picker("Storage", selection: $toFile) {
                        Text("Memory").tag(false)
                        Text("HAR file").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Button("Record 6 requests") {
                        Task { await host.record(toFile: toFile) }
                    }
                }
                .disabled(host.busy)

                if let error = host.errorMessage {
                    Text(error).foregroundStyle(.red)
                }
                if let id = host.sessionID {
                    Section("Recorded requests (\(host.entries.count))") {
                        Text(id).font(.caption).accessibilityIdentifier("sessionID")
                        ForEach(Array(host.entries.enumerated()), id: \.offset) { index, entry in
                            let path = URL(string: entry.request.url)?.path ?? entry.request.url
                            Text("\(entry.request.method) \(path) · \(entry.response.status)")
                                .accessibilityIdentifier("entry-\(index)")
                        }
                        Button("Share HAR") {
                            Task {
                                if let url = await host.export() { shareFile = ShareFile(url: url) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Network Recorder")
            .task { await host.restore() }
            .sheet(item: $shareFile) { ShareSheet(url: $0.url) }
        }
    }
}
