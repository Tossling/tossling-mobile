import ActivityKit
import Foundation

/// Mirrors the uploads into Live Activities: a file on its way shows its progress on the Lock Screen and in the
/// Dynamic Island, and Sent when it reaches the server.
///
/// Runs in the app and in the share sheet, wherever the Uploader reports. Only a process on screen may start an
/// activity, and iOS 26 already gives a file sent from the app its own system panel, so there it starts none.
/// A suspended app gets no progress from its background session: the activity then goes stale and says so, and the
/// app ends it when iOS wakes it for the session's last events.
@MainActor
enum UploadActivities {

    private static var cancelled: Set<String> = []
    /// Starts that failed: the request is not asked again for the same upload.
    private static var refused: Set<String> = []
    private static var lastUpdate: [String: Date] = [:]
    /// Ended here but still listed until the end goes through.
    private static var ending: Set<String> = []

    private static let updateEvery: TimeInterval = 1
    /// After this long without news the activity shows Still sending instead of fresh numbers.
    private static let staleAfter: TimeInterval = 90
    private static let sentShownFor: TimeInterval = 5

    /// [session] is this process's background session; the share sheet sees progress only for its own uploads and
    /// leaves the app's activities alone. [canStart]: the app is on screen, or this is the share sheet.
    static func update(_ uploads: [Upload], session: String, isShareSheet: Bool, canStart: Bool) {
        let activities = Activity<UploadAttributes>.activities.filter { $0.activityState == .active || $0.activityState == .stale }
        for activity in activities {
            let attributes = activity.attributes
            if ending.contains(attributes.id) || (isShareSheet && attributes.session != session) { continue }
            guard let upload = uploads.first(where: { $0.id == attributes.id }) else {
                // The record goes when the file reaches the server, or when the person cancels it.
                if cancelled.remove(attributes.id) != nil {
                    end(activity, content: activity.content.state, immediately: true)
                } else {
                    var state = activity.content.state
                    state.done = true
                    state.sent = state.total
                    end(activity, content: state, immediately: false)
                }
                continue
            }
            switch upload.state {
            case .paused, .failed:
                end(activity, content: activity.content.state, immediately: true)
            case .sealing:
                break
            case .uploading:
                refresh(activity, with: upload)
            }
        }
        guard canStart, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let shown = Set(activities.map(\.attributes.id))
        for upload in uploads where upload.state == .uploading && !shown.contains(upload.id) && !refused.contains(upload.id) {
            guard upload.session == session, isShareSheet || !hasSystemPanel else { continue }
            start(upload, session: session)
        }
    }

    /// Called before the Uploader drops a cancelled record, so its activity goes without saying Sent.
    static func cancel(_ id: String) {
        cancelled.insert(id)
    }

    /// ContinuedUploads shows a file sent from the app on iOS 26.
    private static var hasSystemPanel: Bool {
        if #available(iOS 26, *) { return true }
        return false
    }

    private static func start(_ upload: Upload, session: String) {
        let place = upload.toAll ? String(localized: "all devices") : upload.targetName
        let attributes = UploadAttributes(id: upload.id, name: upload.name, place: place, session: session)
        let state = UploadAttributes.ContentState(sent: upload.sent, total: upload.total)
        do {
            _ = try Activity.request(attributes: attributes, content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(staleAfter)))
            lastUpdate[upload.id] = Date()
        } catch {
            refused.insert(upload.id)
            print("upload: no live activity: \(error.localizedDescription)")
        }
    }

    private static func refresh(_ activity: Activity<UploadAttributes>, with upload: Upload) {
        let current = activity.content.state
        // A process that does not hold the session reads the record without progress: that is no news.
        guard upload.sent > 0, upload.percent > current.percent || upload.total != current.total else { return }
        let now = Date()
        if let last = lastUpdate[upload.id], now.timeIntervalSince(last) < updateEvery, upload.percent < 100 { return }
        lastUpdate[upload.id] = now
        let state = UploadAttributes.ContentState(sent: upload.sent, total: upload.total)
        Task { await activity.update(ActivityContent(state: state, staleDate: now.addingTimeInterval(staleAfter))) }
    }

    private static func end(_ activity: Activity<UploadAttributes>, content: UploadAttributes.ContentState, immediately: Bool) {
        let id = activity.attributes.id
        lastUpdate[id] = nil
        ending.insert(id)
        let policy: ActivityUIDismissalPolicy = immediately ? .immediate : .after(Date().addingTimeInterval(sentShownFor))
        Task {
            await activity.end(ActivityContent(state: content, staleDate: nil), dismissalPolicy: policy)
            ending.remove(id)
        }
    }
}
