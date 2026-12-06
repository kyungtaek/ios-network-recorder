// A retained file is a HAR 1.2 document with optional recorder metadata in _session.
import Darwin
import Foundation

struct HARArchive {
    let url: URL
    private let entriesStart: UInt64
    private var insertionOffset: UInt64
    private(set) var entryCount: Int

    static let defaultDirectory = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ios-network-recorder/sessions", isDirectory: true)

    static func url(for id: String, in directory: URL) throws -> URL {
        guard !id.isEmpty, !id.contains("/"), !id.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return directory.appendingPathComponent(id).appendingPathExtension("har")
    }

    /// Also used for explicit memory-mode checkpoints. Metadata dates retain full
    /// precision, while HAR entry dates use the exporter's ISO 8601 encoding.
    init(url: URL, creator: HARCreator, entries: [HAREntry], meta: SessionMeta) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var data = Data(#"{"log":{"version":"1.2","creator":"#.utf8)
        data.append(try JSONEncoder().encode(creator))
        data.append(Data(#","entries":"#.utf8))
        entriesStart = UInt64(data.count) + 1
        let encoder = Self.entryEncoder()
        data.append(try encoder.encode(entries).dropLast()) // Leave the entries array open.
        insertionOffset = UInt64(data.count)
        data.append(try Self.footer(meta))
        try data.write(to: url, options: .atomic)
        self.url = url
        entryCount = entries.count
    }

    /// Stage on the same volume (copy-on-write on APFS) and atomically exchange
    /// the files. Readers, including other processes, always see complete JSON.
    mutating func update(with entries: ArraySlice<HAREntry>, replacing: Bool, meta: SessionMeta) throws {
        guard replacing || !entries.isEmpty else { return }
        var tail = Data()
        let encoder = Self.entryEncoder()
        for entry in entries {
            if (!replacing && entryCount > 0) || !tail.isEmpty { tail.append(0x2C) }
            tail.append(try encoder.encode(entry))
        }
        let offset = replacing ? entriesStart : insertionOffset
        let newOffset = offset + UInt64(tail.count)
        tail.append(try Self.footer(meta))
        let scratch = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true
        )
        defer { try? FileManager.default.removeItem(at: scratch) }
        let staged = scratch.appendingPathComponent("archive.tmp")
        try FileManager.default.copyItem(at: url, to: staged)
        let file = try FileHandle(forWritingTo: staged)
        do {
            try file.seek(toOffset: offset)
            try file.write(contentsOf: tail)
            try file.truncate(atOffset: offset + UInt64(tail.count))
            try file.close()
        } catch {
            try? file.close()
            throw error
        }
        // RENAME_SWAP requires the destination to still exist. An in-flight
        // append cannot bring a concurrently deleted session back into the list.
        guard renamex_np(staged.path, url.path, UInt32(RENAME_SWAP)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        insertionOffset = newOffset
        entryCount = meta.entryCount
    }

    private static func entryEncoder() -> JSONEncoder {
        let encoder = HARExporter.defaultEncoder()
        encoder.outputFormatting = []
        return encoder
    }

    private static func footer(_ meta: SessionMeta) throws -> Data {
        var footer = Data(#"]},"_session":"#.utf8)
        footer.append(try JSONEncoder().encode(meta))
        footer.append(0x7D)
        return footer
    }

    private struct Metadata: Decodable {
        let _session: SessionMeta
    }

    static func metadata(in data: Data) throws -> SessionMeta {
        try JSONDecoder().decode(Metadata.self, from: data)._session
    }
}
