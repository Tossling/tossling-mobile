import ActivityKit
import Foundation

/// A file on its way to the room, as a Live Activity on the Lock Screen and in the Dynamic Island.
/// The app and the share sheet start and update it, the UploadActivity extension draws it.
struct UploadAttributes: ActivityAttributes {

    struct ContentState: Codable, Hashable {
        var sent: Int64
        var total: Int64
        /// The file reached the server; the activity shows Sent until iOS takes it away.
        var done = false

        var fraction: Double { done ? 1 : total > 0 ? min(1, Double(sent) / Double(total)) : 0 }
        var percent: Int { Int(fraction * 100) }
    }

    /// The upload's id.
    let id: String
    let name: String
    /// Where it goes, already in the person's language: a device's name or "all devices".
    let place: String
    /// The background session that sends it, so the share sheet touches only its own.
    let session: String
}
