import ActivityKit

/// What the upload card shows. Built into Runner (which sends it) and into the
/// UploadActivity extension (which draws it). Never holds a share code or key.
struct UploadActivityAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    enum Phase: String, Codable {
      case preparing, sending, waiting, finishing, done, paused, failed
    }

    var phase: Phase
    /// "Goa beach.mov", "3 files" or "2 uploads".
    var name: String
    /// A `ParcelKind` of the app: photo, film, doc or many.
    var kind: String
    var done: Int64
    var total: Int64
    /// "about 2 min left".
    var left: String?
    /// "192 MB of 418 MB".
    var detail: String?

    var fraction: Double {
      total > 0 ? min(1, max(0, Double(done) / Double(total))) : 0
    }
    var percent: Int { Int(fraction * 100) }
  }
}
