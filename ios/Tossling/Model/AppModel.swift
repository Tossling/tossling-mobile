import CryptoKit
import Foundation
import Observation
import SwiftUI
import TosslingKit
import UniformTypeIdentifiers
import UserNotifications

struct DeviceItem: Identifiable, Hashable {
    let id: String
    let name: String
    let ownName: String
    let computer: Bool
    let online: Bool
    let seen: Date?
    let since: Date?
    let isSelf: Bool
    let isOwner: Bool
    let hasAlias: Bool
    /// When a re hello brought this device a key other than the one this phone knew; nil when not marked.
    var keyChanged: Date? = nil
}

enum Payload {
    case text(String)
    case image(Data, UTType)
    case file(URL)

    var preview: String {
        switch self {
        case let .text(text): String(text.prefix(200).split(separator: "\n").first ?? "")
        case .image: String(localized: "image")
        case let .file(url): url.lastPathComponent
        }
    }
}

@MainActor
@Observable
final class AppModel {

    enum Connection {
        case offline, connecting, online
    }

    private(set) var isPaired = false
    private(set) var savedRoom: RoomConfig?
    private(set) var connection = Connection.offline
    private(set) var refusal: ServerRefusal?
    private(set) var clips: [Clip] = []
    private(set) var devices: [DeviceItem] = []
    private(set) var projects: [Project] = []
    private(set) var alerts: [ProjectAlert] = []
    private(set) var island: IslandMessage?
    private(set) var uploads: [Upload] = []
    /// Time iOS gives after the app leaves the screen, so an upload's Live Activity keeps moving a little longer.
    @ObservationIgnored private var uploadTime = UIBackgroundTaskIdentifier.invalid
    var pending: Payload?

    private let store = Store.shared
    private let server = Server.shared
    private let history = HistoryStore()
    private var core: RoomCore?
    private var listener: Task<Void, Never>?
    private var lastPing = Date.distantPast
    private var lastProjectSync = Date.distantPast
    private var islandTask: Task<Void, Never>?
    private var withoutDeviceTokens: Set<String> = []
    private var exchanging = false
    private var revoking = false

    init() {
        clips = history.load()
        projects = FeedStore.projects()
        alerts = FeedStore.alerts()
        if let config = store.config {
            if store.hasStarted {
                core = RoomCore(config: config, members: store.members, handled: store.handledMessages)
                isPaired = true
                refreshDevices()
            } else {
                savedRoom = config
            }
        }
        let uploader = Uploader.shared
        uploads = uploader.uploads
        uploader.onChange = { [weak self] uploads in
            MainActor.assumeIsolated {
                self?.uploads = uploads
                if #available(iOS 26, *) { ContinuedUploads.update(uploads) }
                if !uploads.contains(where: { $0.state == .uploading }) { self?.endUploadTime() }
            }
        }
        uploader.onSent = { [weak self] clip in
            MainActor.assumeIsolated {
                guard let self else { return Outbox.add(clip) }
                self.add(clip)
                self.say(String(localized: "Sent: \(clip.name ?? "file")"), .done)
            }
        }
        NotificationCenter.default.addObserver(forName: .serverRefusal, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.updateRefusal() }
        }
    }

    var host: String { (core?.config.server ?? savedRoom?.server).map { URL(string: $0)?.host ?? $0 } ?? "" }
    var unread: Int { alerts.filter { !$0.isRead }.count }
    var others: [DeviceItem] { devices.filter { !$0.isSelf } }

    var deviceName: String {
        get { store.deviceName }
        set {
            let name = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != store.deviceName else { return }
            store.deviceName = name
            guard let core else { return }
            core.rename(name: name)
            store.config = core.config
            refreshDevices()
            Task { try? await server.publish(core.config, core.hello(to: nil, renewed: false, invite: nil)) }
        }
    }

    var paused: Bool {
        get { store.paused }
        set { store.paused = newValue; say(newValue ? String(localized: "Sending is paused") : String(localized: "Sending is on"), .info) }
    }

    var sendsImages: Bool {
        get { store.sendsImages }
        set { store.sendsImages = newValue }
    }

    var quietHours: Bool {
        get { store.quietHours }
        set { store.quietHours = newValue }
    }

    var autoCopy: Bool {
        get { store.autoCopy }
        set { store.autoCopy = newValue }
    }

    func say(_ text: String, _ kind: IslandMessage.Kind) {
        let message = IslandMessage(text: text, kind: kind)
        withAnimation(.spring(response: 0.31, dampingFraction: 0.55)) { island = message }
        islandTask?.cancel()
        islandTask = Task {
            try? await Task.sleep(for: .seconds(kind.duration))
            guard !Task.isCancelled, island == message else { return }
            withAnimation(.easeOut(duration: 0.2)) { island = nil }
        }
    }

    func becameActive() {
        UNUserNotificationCenter.current().setBadgeCount(unread)
        let sent = Outbox.take()
        if !sent.isEmpty {
            clips = (sent + clips).sorted { $0.date > $1.date }
            history.save(clips)
        }
        mergeInbox()
        updateRefusal()
        Uploader.shared.isForeground = true
        endUploadTime()
        Uploader.shared.activate()
        guard isPaired else { return }
        followPush()
        connect()
        Task { await ensureOwnToken() }
        Task {
            await syncProjects(force: false)
            await retireTokens()
        }
    }

    func wentToBackground() {
        listener?.cancel()
        listener = nil
        connection = .offline
        Uploader.shared.isForeground = false
        Uploader.shared.releaseShareSession()
        keepUploading()
    }

    /// Before iOS 26 nothing keeps the app running for an upload, and a suspended app gets no progress from its
    /// background session. The file goes on regardless; this only keeps the Live Activity's numbers fresh.
    private func keepUploading() {
        if #available(iOS 26, *) { return }
        guard uploadTime == .invalid, uploads.contains(where: { $0.state == .uploading }) else { return }
        uploadTime = UIApplication.shared.beginBackgroundTask(withName: "uploads") { [weak self] in
            MainActor.assumeIsolated { self?.endUploadTime() }
        }
    }

    private func endUploadTime() {
        guard uploadTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(uploadTime)
        uploadTime = .invalid
    }

    // MARK: Pairing

    func pairingTarget(raw: String) throws -> PairedRoom {
        guard let paired = PairingCode.shared.read(raw: raw, deviceId: store.deviceId, deviceName: store.deviceName, identity: store.identity, source: "ios", nowMs: Self.nowMs) else {
            throw PairingError.notACode
        }
        return paired
    }

    func pair(_ paired: PairedRoom) async throws {
        let works: Bool
        do {
            works = try await server.accountWorks(server: paired.config.server, token: paired.config.token)
        } catch let refused as ServerRefused {
            throw refused.kind == .busy ? PairingError.busy : PairingError.token
        } catch {
            throw PairingError.network(URL(string: paired.config.server)?.host ?? paired.config.server)
        }
        guard works else { throw PairingError.token }
        let old = core
        if let old { try? await server.publish(old.config, old.bye()) }
        let core = RoomCore(config: paired.config, members: paired.members, handled: "")
        try await server.publish(core.config, core.hello(to: nil, renewed: true, invite: nil))
        if let old { await removeOwnToken(old.config) }
        listener?.cancel()
        store.forgetRoom()
        store.config = core.config
        store.members = core.members
        store.lastEventId = ""
        store.handledMessages = ""
        store.hasStarted = true
        savedRoom = nil
        self.core = core
        refreshDevices()
        Task { await ensureOwnToken() }
    }

    func finishPairing() {
        isPaired = true
        followPush()
        connect()
        Task { await ensureOwnToken() }
        Task { await syncProjects(force: true) }
    }

    func restore() async throws {
        guard let saved = savedRoom else { return }
        let works: Bool
        do {
            works = try await server.accountWorks(server: saved.server, token: saved.authToken)
        } catch let refused as ServerRefused {
            throw refused.kind == .busy ? PairingError.busy : PairingError.roomMoved
        } catch {
            throw PairingError.network(URL(string: saved.server)?.host ?? saved.server)
        }
        guard works else { throw PairingError.roomMoved }
        let core = RoomCore(config: saved, members: store.members, handled: store.handledMessages)
        try? await server.publish(core.config, core.hello(to: nil, renewed: true, invite: nil))
        store.hasStarted = true
        savedRoom = nil
        self.core = core
        refreshDevices()
        finishPairing()
    }

    func leave() async throws {
        if let core {
            try await server.publish(core.config, core.bye())
            await removeOwnToken(core.config)
        }
        forget()
    }

    /// Names, as this phone shows them, of the devices that stay after removing `device` and have no key yet (the
    /// removal is refused) or whose key changed (the user is warned first).
    func removalCheck(_ device: DeviceItem) -> (withoutKey: [String], keyChanged: [String]) {
        guard let core else { return ([], []) }
        let aliases = store.aliases
        return (core.withoutKey(id: device.id).map { aliases[$0.id] ?? $0.name }, core.keyChangedAmong(id: device.id).map { aliases[$0.id] ?? $0.name })
    }

    func acceptKey(_ device: DeviceItem) {
        guard let core else { return }
        core.acceptKey(id: device.id)
        store.members = core.members
        refreshDevices()
        say(String(localized: "Key accepted"), .done)
    }

    func revoke(_ device: DeviceItem) async throws {
        guard let core else { return }
        guard device.id != core.config.owner else { throw RoomError.creator }
        let missing = removalCheck(device).withoutKey
        guard missing.isEmpty else { throw RoomError.noKey(missing) }
        revoking = true
        defer { revoking = false }
        let prefix = core.config.room.hasPrefix("tossy-") ? "tossy-" : "tossling-"
        let room = RoomCore.companion.createRoom(prefix: prefix)
        let key = ClipCipher.companion.randomKey()
        let token = try? await server.createToken(core.config)
        let messages: [Outgoing]
        do {
            messages = try core.revoke(id: device.id, room: room, key: key, token: token)
        } catch {
            if let token {
                let config = core.config
                let server = server
                await Task { await server.discardToken(config, token: token) }.value
            }
            throw error
        }
        do {
            for message in messages { try await server.publish(core.config, message) }
        } catch {
            if let token {
                let config = core.config
                let server = server
                await Task { await server.discardToken(config, token: token) }.value
            }
            throw error
        }
        let oldToken = core.config.token
        core.switchRoom(room: room, key: key, token: token, keep: Set(core.members.keys.filter { $0 != device.id }))
        if token != nil { store.retiredTokens[oldToken] = Date().addingTimeInterval(86400) }
        store.config = core.config
        store.members = core.members
        store.lastEventId = ""
        refreshDevices()
        followPush()
        connect()
        guard !core.config.own.isEmpty else { return }
        let config = core.config
        let server = server
        Task {
            do {
                let removed = try await server.removeDevice(config, id: device.id)
                print("tokens: \(removed) own token(s) of the removed device deleted")
            } catch {
                print("tokens: the removed device's own token stays on the server: \(error.localizedDescription)")
            }
        }
    }

    func setAlias(_ device: DeviceItem, _ alias: String) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == device.ownName {
            store.aliases.removeValue(forKey: device.id)
        } else {
            store.aliases[device.id] = trimmed
        }
        refreshDevices()
    }

    func probe() {
        guard let core, Date().timeIntervalSince(lastPing) > 60 else { return }
        lastPing = Date()
        Task { try? await server.publish(core.config, core.ping()) }
    }

    func refresh() async -> Bool {
        guard let core else { return false }
        do {
            let events = try await server.poll(core.config, since: store.lastEventId.isEmpty ? "15m" : store.lastEventId)
            for event in events { try await handle(event, core: core) }
            await syncProjects(force: false)
            await pollProjects()
            updateRefusal()
            return true
        } catch {
            updateRefusal()
            return false
        }
    }

    // MARK: Sending

    func readClipboard() -> Result<Payload, SendRefusal> {
        guard isPaired else { return .failure(.notPaired) }
        guard !paused else { return .failure(.paused) }
        let board = UIPasteboard.general
        if board.hasImages {
            guard sendsImages else { return .failure(.imagesOff) }
            for type in [UTType.png, .jpeg, .heic, .gif] {
                if let data = board.data(forPasteboardType: type.identifier) {
                    return data.count <= 15_000_000 ? .success(.image(data, type)) : .failure(.tooLarge)
                }
            }
            if let data = board.image?.pngData() { return data.count <= 15_000_000 ? .success(.image(data, .png)) : .failure(.tooLarge) }
        }
        if board.hasURLs, let url = board.url, !url.isFileURL { return .success(.text(url.absoluteString)) }
        if let text = board.string, !text.isEmpty {
            return text.utf8.count <= 1_000_000 ? .success(.text(text)) : .failure(.tooLarge)
        }
        return .failure(.empty)
    }

    func send(_ outgoing: Payload, to target: DeviceItem? = nil) async {
        guard let core else { return }
        let sender = Sender(core: core)
        let destination = target.map { Target(id: $0.id, name: $0.name) }
        let where_ = target?.name ?? (others.count > 1 ? String(localized: "all devices") : (others.first?.name ?? String(localized: "the computer")))
        if case let .file(url) = outgoing { return await sendFile(url, to: destination, where: where_) }
        say(String(localized: "Sending to \(where_)"), .busy)
        switch outgoing {
        case let .text(text): rememberSent(Data(text.utf8))
        case let .image(data, _): rememberSent(data)
        case .file: return
        }
        do {
            let clip: Clip = switch outgoing {
            case let .text(text): try await sender.text(text, to: destination)
            case let .image(data, type): try await sender.image(data, type: type, to: destination)
            case .file: throw CancellationError()
            }
            add(clip)
            say(String(localized: "Sent to \(where_)"), .done)
        } catch {
            say(error.localizedDescription, .error)
        }
    }

    /// Big files go through the background session: progress, Pause and Cancel on the Clipboard page, and on iOS 26
    /// the system's panel on the Lock Screen.
    private func sendFile(_ url: URL, to target: Target?, where place: String) async {
        guard let core else { return }
        if #available(iOS 26, *) {
            // Ask for the panel now, while the app is on screen: sealing a big file takes a while.
            let id = UUID().uuidString
            ContinuedUploads.begin(id: id, name: url.lastPathComponent, subtitle: String(localized: "Sending to \(place)"))
            await startUpload(url, core: core, target: target, id: id)
        } else {
            await startUpload(url, core: core, target: target, id: nil)
        }
    }

    private func startUpload(_ url: URL, core: RoomCore, target: Target?, id: String?) async {
        do {
            try await Uploader.shared.start(file: url, core: core, target: target, id: id)
        } catch {
            say(error.localizedDescription, .error)
        }
    }

    func pauseUpload(_ upload: Upload) {
        Uploader.shared.pause(upload.id)
    }

    func resumeUpload(_ upload: Upload) {
        guard let core else { return }
        if #available(iOS 26, *) {
            let place = upload.toAll ? String(localized: "all devices") : upload.targetName
            ContinuedUploads.begin(id: upload.id, name: upload.name, subtitle: String(localized: "Sending to \(place)"))
        }
        Uploader.shared.resume(upload.id, config: core.config)
    }

    func cancelUpload(_ upload: Upload) {
        if #available(iOS 26, *) { ContinuedUploads.end(upload.id) }
        Uploader.shared.cancel(upload.id)
    }

    func copy(_ clip: Clip) {
        switch clip.kind {
        case .text: UIPasteboard.general.string = clip.text
        case .image: if let url = Paths.url(of: clip), let image = UIImage(contentsOfFile: url.path) { UIPasteboard.general.image = image }
        case .file: if let url = Paths.url(of: clip) { UIPasteboard.general.url = url }
        }
        say(String(localized: "Copied"), .done)
    }

    func togglePin(_ clip: Clip) {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[index].isPinned.toggle()
        history.save(clips)
        say(clips[index].isPinned ? String(localized: "Pinned: it stays until you remove it") : String(localized: "Unpinned"), .done)
    }

    func delete(_ clip: Clip) {
        if clip.kind == .image, let url = Paths.url(of: clip) { try? FileManager.default.removeItem(at: url) }
        clips.removeAll { $0.id == clip.id }
        history.save(clips)
    }

    // MARK: Projects

    func syncProjects(force: Bool) async {
        guard let core, force || Date().timeIntervalSince(lastProjectSync) > 300 else { return }
        lastProjectSync = Date()
        guard let subscriptions = try? await server.subscriptions(core.config) else { return }
        let server = core.config.server
        let remote = subscriptions.filter { sub in
            (sub.baseUrl.isEmpty || sub.baseUrl == server) && sub.topic.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil
                && !sub.topic.hasPrefix("tossling-") && !sub.topic.hasPrefix("tossy-")
        }
        var updated = projects.filter { project in remote.contains { $0.topic == project.topic } }
        for sub in remote {
            let name = sub.displayName?.isEmpty == false ? sub.displayName! : sub.topic
            if let index = updated.firstIndex(where: { $0.topic == sub.topic }) {
                updated[index].name = name
            } else {
                updated.append(Project(topic: sub.topic, name: name, color: updated.count % 6))
            }
        }
        let added = updated.filter { project in !projects.contains { $0.topic == project.topic } }
        setProjects(updated)
        for project in added { await pollBacklog(project.topic, markRead: true) }
        followPush()
        if !added.isEmpty { connect() }
    }

    func addProject(name: String, topic: String, color: Int) async throws -> TosslingProject? {
        guard let core else { throw ProjectError.noServer }
        guard topic.range(of: "^[a-z0-9_-]{1,64}$", options: .regularExpression) != nil else { throw ProjectError.invalidTopic }
        guard !projects.contains(where: { $0.topic == topic }) else { throw ProjectError.duplicate }
        let created: TosslingProject?
        do {
            created = try await server.createProject(core.config, topic: topic, name: name)
        } catch let refused as ServerRefused {
            throw refused
        } catch let error as ServerError where error.isAuth {
            throw ProjectError.token
        } catch {
            throw ProjectError.network
        }
        setProjects(projects + [Project(topic: topic, name: name, color: color)])
        await pollBacklog(topic, markRead: true)
        followPush()
        connect()
        return created
    }

    func updateProject(_ project: Project) {
        setProjects(projects.map { $0.topic == project.topic ? project : $0 })
    }

    func removeProject(_ project: Project) async throws {
        guard let core else { return }
        try await server.deleteProject(core.config, topic: project.topic)
        setProjects(projects.filter { $0.topic != project.topic })
        setAlerts(alerts.filter { $0.topic != project.topic })
        followPush()
        connect()
    }

    func toggleMute(_ project: Project) {
        var changed = project
        changed.isMuted.toggle()
        updateProject(changed)
        say(changed.isMuted ? String(localized: "Muted") : String(localized: "Sound on"), .info)
    }

    func project(_ topic: String) -> Project? { projects.first { $0.topic == topic } }

    func markRead(_ alert: ProjectAlert, _ read: Bool = true) {
        setAlerts(alerts.map { $0.id == alert.id ? { var a = $0; a.isRead = read; return a }($0) : $0 })
        if read { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [alert.id]) }
    }

    func markAllRead() {
        setAlerts(alerts.map { var a = $0; a.isRead = true; return a })
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        say(String(localized: "All read"), .done)
    }

    func delete(_ alert: ProjectAlert) {
        setAlerts(alerts.filter { $0.id != alert.id })
        say(String(localized: "Deleted"), .done)
    }

    func clearFeed() {
        setAlerts([])
        say(String(localized: "Feed cleared"), .done)
    }

    // MARK: Private

    private func forget() {
        listener?.cancel()
        listener = nil
        store.forgetRoom()
        store.hasStarted = false
        Push.shared.follow(topics: [])
        core = nil
        isPaired = false
        connection = .offline
        devices = []
        refusal = nil
    }

    private func followPush() {
        guard let core else { return }
        Push.shared.follow(topics: [core.config.room] + projects.map(\.topic))
    }

    private func connect() {
        listener?.cancel()
        guard let core else { return }
        listener = Task { [weak self] in await self?.listen(core) }
    }

    private func listen(_ core: RoomCore) async {
        connection = .connecting
        try? await server.publish(core.config, core.knowsOthers ? core.hello(to: nil, renewed: false, invite: nil) : core.ping())
        await pollProjects()
        var retry: Double = 1
        while !Task.isCancelled {
            do {
                let since = store.lastEventId.isEmpty ? "15m" : store.lastEventId
                let topics = [core.config.room] + projects.map(\.topic)
                for try await event in server.events(core.config, topics: topics, since: since, onOpen: { Task { @MainActor in self.connection = .online } }) {
                    if event.topic == core.config.room || event.topic.isEmpty {
                        try await handle(event, core: core)
                    } else if event.event == "message" {
                        receiveAlert(event)
                    }
                    retry = 1
                    if Task.isCancelled || self.core !== core { return }
                }
            } catch {}
            if Task.isCancelled { return }
            connection = .connecting
            try? await Task.sleep(for: .seconds(max(retry, server.pause(core.config))))
            retry = min(retry * 2, 60)
        }
    }

    private func handle(_ event: NtfyEvent, core: RoomCore) async throws {
        let incoming = core.open(event: event, nowMs: Self.nowMs)
        if let content = incoming as? IncomingContent {
            guard await receive(content, core: core) else {
                core.retryLater(content: content)
                store.members = core.members
                throw Unreceived()
            }
        }
        store.lastEventId = incoming.eventId
        store.handledMessages = core.encodeHandled()
        switch incoming {
        case is IncomingContent:
            break
        case let pinged as IncomingPinged:
            if let reply = pinged.reply { try? await server.publish(core.config, reply) }
        case let joined as IncomingJoined:
            if joined.isNew { say(String(localized: "New device in the room: \(name(of: joined.memberId, fallback: joined.from))"), .device) }
        case let rekeyed as IncomingRekeyed:
            store.config = rekeyed.config
            store.lastEventId = ""
            store.members = core.members
            refreshDevices()
            followPush()
            connect()
            return
        case let kicked as IncomingKicked:
            if !kicked.ignored {
                say(String(localized: "\(kicked.from) disconnected this phone from the room"), .error)
                forget()
                return
            }
        case let gone as IncomingFileGone:
            say(String(localized: "Did not receive \(gone.name) from \(gone.from): the server has already deleted it"), .error)
        default:
            break
        }
        store.members = core.members
        refreshDevices()
    }

    /// False when the item could not be fetched for now (no network, the app went to the background), so the
    /// event stays unhandled and comes again after the reconnect.
    private func receive(_ content: IncomingContent, core: RoomCore) async -> Bool {
        let meta = content.meta
        let event = content.eventId
        guard !clips.contains(where: { $0.event == event }) else { return true }
        let from = name(of: content.memberId, fallback: content.from)
        do {
            switch meta.kind {
            case "text":
                let text: String
                if let inline = meta.text {
                    text = inline
                } else if let url = content.attachmentUrl {
                    let sealed = try await download(content, url: url, core: core)
                    text = String(decoding: try core.openAttachment(data: sealed), as: UTF8.self)
                } else {
                    return true
                }
                if isEcho(Data(text.utf8)) { return true }
                if meta.sensitive?.boolValue == true {
                    if content.fresh, autoCopy, UIApplication.shared.applicationState == .active {
                        Self.copySecret([UTType.utf8PlainText.identifier: text])
                        say(String(localized: "From \(from): ready to paste"), .done)
                    }
                    return true
                }
                add(Clip(incoming: true, kind: .text, text: text, device: from, event: event))
                if content.fresh, autoCopy, UIApplication.shared.applicationState == .active {
                    UIPasteboard.general.string = text
                    say(String(localized: "From \(from): ready to paste"), .done)
                }
            case "image":
                guard sendsImages, let url = content.attachmentUrl else { return true }
                let sealed = try await download(content, url: url, core: core)
                let data = try core.openAttachment(data: sealed)
                let type = UTType(mimeType: meta.mime) ?? .png
                if isEcho(data) { return true }
                if meta.sensitive?.boolValue == true {
                    if content.fresh, autoCopy, UIApplication.shared.applicationState == .active {
                        Self.copySecret([type.identifier: data])
                        say(String(localized: "From \(from): ready to paste"), .done)
                    }
                    return true
                }
                let file = Paths.unique("\(UUID().uuidString).\(type.preferredFilenameExtension ?? "png")", in: Paths.images)
                try data.write(to: file)
                add(Clip(incoming: true, kind: .image, file: file.lastPathComponent, size: Int64(data.count), device: from, event: event))
                if content.fresh, autoCopy, UIApplication.shared.applicationState == .active, let image = UIImage(data: data) {
                    UIPasteboard.general.image = image
                    say(String(localized: "From \(from): ready to paste"), .done)
                }
            case "file":
                guard let url = content.attachmentUrl else { return true }
                let name = meta.fileName ?? "file"
                say(String(localized: "Receiving \(name)"), .busy)
                let sealed = try await server.downloadFile(core.config, url: url)
                defer { try? FileManager.default.removeItem(at: sealed) }
                let target = Paths.unique(name, in: Paths.documents)
                let stream = meta.format?.intValue == 2
                let size = try await Task.detached { () throws -> Int64 in
                    do {
                        return try FileCrypto.shared.open(cipher: core.fileCipher(), from: sealed.path, to: target.path, stream: stream)
                    } catch {
                        try? FileManager.default.removeItem(at: target)
                        throw error
                    }
                }.value
                add(Clip(incoming: true, kind: .file, file: target.lastPathComponent, name: target.lastPathComponent, size: size, device: from, event: event))
                say(String(localized: "\(target.lastPathComponent) is in Files, Tossling"), .done)
            default:
                break
            }
        } catch let error as ServerError where error.isGone {
            say(String(localized: "The server has already deleted what \(from) sent"), .error)
        } catch where Self.isTransient(error) {
            return false
        } catch {
            say(error.localizedDescription, .error)
        }
        return true
    }

    /// Secret content (`sens`, a password manager's copy on the sender): only on this device and only for two
    /// minutes, never in the history.
    private static func copySecret(_ item: [String: Any]) {
        UIPasteboard.general.setItems([item], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
    }

    /// An attachment into memory, refused before the download when the server says it is over the limit for its kind.
    private func download(_ content: IncomingContent, url: String, core: RoomCore) async throws -> Data {
        let limit = AttachmentLimits.shared.of(kind: content.meta.kind)
        if let size = content.attachmentSize?.int64Value, size > limit { throw AttachmentTooLargeError() }
        return try await server.download(core.config, url: url, maxBytes: limit)
    }

    /// Echo protection (PROTOCOL, Receiving 6): what this phone has just sent, coming back within 60 seconds through
    /// another device, is not put on the clipboard or into the history again.
    @ObservationIgnored private var lastSent: (hash: Data, at: Date)?

    private func rememberSent(_ data: Data) {
        lastSent = (Data(SHA256.hash(data: data)), Date())
    }

    private func isEcho(_ data: Data) -> Bool {
        guard let lastSent, Date().timeIntervalSince(lastSent.at) < 60 else { return false }
        return lastSent.hash == Data(SHA256.hash(data: data))
    }

    static func isTransient(_ error: Error) -> Bool {
        if error is CancellationError || error is URLError { return true }
        if let error = error as? ServerError { return error.code == 429 || error.code >= 500 }
        return false
    }

    private func receiveAlert(_ event: NtfyEvent) {
        guard let alert = Self.alert(from: event), projects.contains(where: { $0.topic == alert.topic }) else { return }
        var ids = FeedStore.lastIds()
        ids[alert.topic] = alert.id
        FeedStore.save(lastIds: ids)
        guard !alerts.contains(where: { $0.id == alert.id }) else { return }
        setAlerts([alert] + alerts)
    }

    private func pollProjects() async {
        for project in projects { await pollBacklog(project.topic, markRead: false) }
    }

    private func pollBacklog(_ topic: String, markRead: Bool) async {
        guard let core else { return }
        let ids = FeedStore.lastIds()
        guard let events = try? await server.poll(core.config, topic: topic, since: ids[topic] ?? "24h") else { return }
        var fresh: [ProjectAlert] = []
        for event in events {
            guard var alert = Self.alert(from: event), !alerts.contains(where: { $0.id == alert.id }) else { continue }
            alert.isRead = markRead
            fresh.append(alert)
        }
        if let last = events.last {
            var updated = FeedStore.lastIds()
            updated[topic] = last.id
            FeedStore.save(lastIds: updated)
        }
        if !fresh.isEmpty { setAlerts(fresh + alerts) }
    }

    func openAlert(_ id: String) -> Bool {
        mergeInbox()
        guard let alert = alerts.first(where: { $0.id == id }) else { return false }
        markRead(alert)
        return true
    }

    private func mergeInbox() {
        let inbox = FeedStore.takeInbox().filter { alert in !alerts.contains { $0.id == alert.id } }
        if !inbox.isEmpty { setAlerts(inbox + alerts) }
    }

    private func ensureOwnToken() async {
        guard !exchanging, let core, core.config.own.isEmpty, !core.config.token.isEmpty else { return }
        let config = core.config
        guard !withoutDeviceTokens.contains(config.server) else { return }
        exchanging = true
        defer { exchanging = false }
        guard let health = await server.health(server: config.server) else { return }
        guard health.givesDeviceTokens else {
            withoutDeviceTokens.insert(config.server)
            return
        }
        let own: String
        do {
            own = try await server.deviceToken(config, id: config.deviceId, name: store.deviceName)
        } catch {
            print("tokens: no token of its own from \(config.server) yet: \(error.localizedDescription)")
            return
        }
        guard !revoking, let current = self.core, current === core, current.config.room == config.room, current.config.own.isEmpty else {
            print("tokens: the room changed while asking for a token of its own, asking again later")
            return
        }
        let updated = current.config.doCopy(
            server: current.config.server,
            token: current.config.token,
            room: current.config.room,
            key: current.config.key,
            deviceId: current.config.deviceId,
            deviceName: current.config.deviceName,
            owner: current.config.owner,
            identity: current.config.identity,
            source: current.config.source,
            own: own
        )
        let replaced = RoomCore(config: updated, members: current.members, handled: current.encodeHandled())
        store.config = replaced.config
        self.core = replaced
        print("tokens: \(config.server) gave this phone a token of its own")
        updateRefusal()
        if listener != nil { connect() }
    }

    private func removeOwnToken(_ config: RoomConfig) async {
        guard !config.own.isEmpty else { return }
        do {
            let removed = try await server.removeDevice(config, id: config.deviceId)
            print("tokens: \(removed) own token(s) of this phone deleted")
        } catch {
            print("tokens: this phone's own token stays on the server: \(error.localizedDescription)")
        }
    }

    private func retireTokens() async {
        guard let core else { return }
        for (token, due) in store.retiredTokens where due <= Date() && token != core.config.token {
            do {
                try await server.deleteToken(core.config, token: token)
                store.retiredTokens.removeValue(forKey: token)
            } catch let error as ServerError where error.isGone {
                store.retiredTokens.removeValue(forKey: token)
            } catch let error as ServerError where error.code == 409 {
                print("tokens: the server provisioned this token itself and does not delete it, it stays")
                store.retiredTokens.removeValue(forKey: token)
            } catch is ServerRefused {
                break
            } catch let error as ServerError where (400..<500).contains(error.code) {
                store.retiredTokens.removeValue(forKey: token)
            } catch {}
        }
    }

    private func setProjects(_ value: [Project]) {
        projects = value
        FeedStore.save(projects: value)
    }

    private func setAlerts(_ value: [ProjectAlert]) {
        alerts = Array(value.sorted { $0.time > $1.time }.prefix(FeedStore.limit))
        FeedStore.save(alerts: alerts)
        UNUserNotificationCenter.current().setBadgeCount(unread)
    }

    private func add(_ clip: Clip) {
        clips.insert(clip, at: 0)
        history.save(clips)
    }

    private func name(of id: String, fallback: String) -> String {
        store.aliases[id] ?? fallback
    }

    private func updateRefusal() {
        refusal = core.flatMap { server.refusal($0.config) }
    }

    private func refreshDevices() {
        updateRefusal()
        guard let core else {
            devices = []
            return
        }
        let now = Self.nowMs
        let aliases = store.aliases
        let me = DeviceItem(id: core.config.deviceId, name: store.deviceName, ownName: store.deviceName, computer: false, online: connection == .online, seen: Date(), since: nil, isSelf: true, isOwner: core.config.isOwner, hasAlias: false)
        let members = core.members.values.filter { $0.id != core.config.deviceId }.map { member in
            DeviceItem(
                id: member.id,
                name: aliases[member.id] ?? member.name,
                ownName: member.name,
                computer: member.isComputer,
                online: core.isOnline(member: member, nowMs: now),
                seen: member.seen > 0 ? Date(timeIntervalSince1970: TimeInterval(member.seen) / 1000) : nil,
                since: member.since > 0 ? Date(timeIntervalSince1970: TimeInterval(member.since) / 1000) : nil,
                isSelf: false,
                isOwner: member.id == core.config.owner,
                hasAlias: aliases[member.id] != nil,
                keyChanged: member.keyChanged > 0 ? Date(timeIntervalSince1970: TimeInterval(member.keyChanged) / 1000) : nil
            )
        }
        devices = (members + [me]).sorted { lhs, rhs in
            if lhs.computer != rhs.computer { return lhs.computer }
            return (lhs.since ?? .distantFuture) < (rhs.since ?? .distantFuture)
        }
    }

    static func alert(from event: NtfyEvent) -> ProjectAlert? {
        guard event.event == "message" else { return nil }
        return ProjectAlert(
            id: event.id,
            topic: event.topic,
            title: event.title ?? "",
            message: event.message ?? "",
            priority: event.priority?.intValue ?? 3,
            click: event.click.flatMap { $0.isEmpty ? nil : $0 },
            isMarkdown: event.contentType == "text/markdown",
            time: Date(timeIntervalSince1970: TimeInterval(event.time))
        )
    }

    private static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}

enum SendRefusal: LocalizedError {
    case notPaired, paused, tooLarge, empty, imagesOff

    var errorDescription: String? {
        switch self {
        case .notPaired: String(localized: "Tossling is not paired with a computer yet")
        case .paused: String(localized: "Sending is paused")
        case .tooLarge: String(localized: "Too large: up to 1 MB of text, 15 MB per image or 500 MB per file")
        case .empty: String(localized: "The clipboard is empty")
        case .imagesOff: String(localized: "Images are turned off in settings")
        }
    }
}

enum PairingError: LocalizedError {
    case notACode, token, network(String), roomMoved, busy

    var title: String {
        switch self {
        case .notACode: String(localized: "This is not a Tossling code")
        case .token, .roomMoved: String(localized: "The server did not accept the token")
        case .network: String(localized: "No connection to the server")
        case .busy: String(localized: "The server asks to wait")
        }
    }

    var errorDescription: String? {
        switch self {
        case .notACode: String(localized: "The QR code does not look like a pairing code. On the computer open Devices, then Connect a Phone, and scan that code.")
        case .token: String(localized: "The code is outdated or already used. Get a new one on the computer and scan it again.")
        case let .network(host): String(localized: "\(host) does not respond. Check the internet on the phone and that the server is running.")
        case .roomMoved: String(localized: "The room has moved on without this phone. Pair again with the QR code.")
        case .busy: ServerRefusal.busy.message
        }
    }
}

enum RoomError: LocalizedError {
    case creator, noKey([String])

    var errorDescription: String? {
        switch self {
        case .creator: String(localized: "The room creator can't be removed")
        case let .noKey(names): String(localized: "No key yet from \(names.joined(separator: ", ")): open Tossling there or update it, then try again. Without that key the new room key can't be sent safely.")
        }
    }
}

enum ProjectError: LocalizedError {
    case invalidTopic, duplicate, noServer, token, network

    var errorDescription: String? {
        switch self {
        case .invalidTopic: String(localized: "Channel: latin letters, digits, - and _")
        case .duplicate: String(localized: "This channel is already added")
        case .noServer: String(localized: "Pair with a computer first: it brings the server")
        case .token: String(localized: "No access to the channel: ntfy access")
        case .network: String(localized: "No connection to the server")
        }
    }
}

/// An item that could not be fetched for now: the listener reconnects from the last handled event and gets it again.
private struct Unreceived: Error {}
