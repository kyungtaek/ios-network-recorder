/// SDK version recorded in the HAR creator field unless the caller supplies its own.
public enum NetworkRecorderVersion {
    public static let current = "0.2.0"
}

public enum RecordingStorageMode: Sendable {
    /// Keep captured entries in memory until an explicit persist or export.
    case memory
    /// Additionally append each completed entry to a retained HAR as it arrives.
    case harFile
}
