import Foundation

/// How audio travels to Auphonic. Only the upload changes: what comes back,
/// and what is written to disk, is the same either way.
enum UploadFormat: String, CaseIterable, Identifiable {
    /// Uncompressed audio is packed as FLAC first (see `UploadCompressor`)
    case flac
    /// Every file goes out the way it is
    case original

    var id: String { rawValue }

    var title: String {
        switch self {
        case .flac: return "Compact (FLAC)"
        case .original: return "Original"
        }
    }
}
