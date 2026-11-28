import BackgroundTasks
import Foundation

/// On iOS 26 a file sent from the app gets the system's progress panel on the Lock Screen and in the Dynamic Island,
/// and iOS keeps the app running while it reports progress. Stopping it there pauses the upload: the file stays,
/// Continue or Cancel are in the app.
///
/// Only the app on screen may ask for one, so files from the share sheet go without it.
@available(iOS 26, *)
@MainActor
enum ContinuedUploads {

    private static let prefix = "com.kopylovis.tossling.upload"
    /// Result of registering each upload's identifier. A second registration of one identifier kills the app,
    /// so Continue after a pause reuses the first one.
    private static var registered: [String: Bool] = [:]
    private static var tasks: [String: BGContinuedProcessingTask] = [:]
    private static var seen: Set<String> = []

    static func begin(id: String, name: String, subtitle: String) {
        // Submitting without a registered handler is an uncaught exception, not a thrown error.
        let identifier = "\(prefix).\(id)"
        guard register(identifier) else { return print("upload: no continued task handler for \(identifier)") }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: name, subtitle: subtitle)
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("upload: no continued task: \(error.localizedDescription)")
        }
    }

    /// Closes the panel of an upload the person paused or cancelled in the app.
    static func end(_ id: String) {
        finish(id, success: false)
    }

    /// Mirrors the uploads into their panels and closes the panels of the ones that ended.
    static func update(_ uploads: [Upload]) {
        for (id, task) in tasks {
            guard let upload = uploads.first(where: { $0.id == id }) else {
                // The panel may start before the record exists; once seen, a missing record means it was sent.
                if seen.contains(id) { finish(id, success: true) }
                continue
            }
            seen.insert(id)
            switch upload.state {
            case .sealing:
                task.progress.completedUnitCount = 0
            case .uploading:
                task.progress.completedUnitCount = Int64(upload.fraction * Double(units))
                task.updateTitle(upload.name, subtitle: String(localized: "\(upload.percent)% · \(bytes(upload.sent)) of \(bytes(upload.total))"))
            case .paused, .failed:
                finish(id, success: false)
            }
        }
    }

    private static let units: Int64 = 1000

    /// The Info.plist allows `upload.*`, but the handler goes on the full identifier: iOS rejects a handler for the
    /// pattern itself and then throws on submit.
    private static func register(_ identifier: String) -> Bool {
        if let done = registered[identifier] { return done }
        let done = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
            MainActor.assumeIsolated { started(task) }
        }
        registered[identifier] = done
        return done
    }

    private static func started(_ task: BGContinuedProcessingTask) {
        let id = String(task.identifier.dropFirst(prefix.count + 1))
        task.progress.totalUnitCount = units
        task.expirationHandler = {
            // The person stopped it on the Lock Screen, or iOS needs the resources back.
            DispatchQueue.main.async {
                tasks[id] = nil
                Uploader.shared.pause(id)
            }
        }
        tasks[id] = task
        update(Uploader.shared.uploads)
    }

    private static func finish(_ id: String, success: Bool) {
        seen.remove(id)
        guard let task = tasks.removeValue(forKey: id) else { return }
        if success { task.progress.completedUnitCount = units }
        task.setTaskCompleted(success: success)
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
