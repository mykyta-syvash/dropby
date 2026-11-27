import AppKit
import Combine
import SwiftUI

struct Person: Identifiable, Equatable, Codable {
    let id: String
    var name: String
    var fullName: String
    var avatar: URL?
    var avatarLarge: URL?
    var channel: String?
    var active = false

    init(id: String, name: String = "", fullName: String = "") {
        self.id = id
        self.name = name
        self.fullName = fullName
    }

    mutating func apply(_ user: SlackUser) {
        name = user.displayName
        fullName = user.realName
        avatar = URL(string: user.profile.image_192 ?? user.profile.image_72 ?? "")
        avatarLarge = URL(string: user.profile.image_512 ?? user.profile.image_192 ?? "")
    }
}

struct Me: Equatable {
    let id: String
    let team: String
    var name = ""
    var teamName = ""
    var domain = ""
    var avatar: URL?
}

struct Notice: Equatable {
    enum Kind: Equatable {
        case sending, sent, failed
    }
    /// Every notice is its own, so a timer can tell whether the one it set is still up.
    let id = UUID()
    var kind: Kind
    var text: String
    /// Why, when the text says what happened instead.
    var detail: String?
    var personID: String?
}

/// Dropby does one thing: send files to the people in your menu bar.
@MainActor
final class Store: ObservableObject {
    static let shared = Store()
    static let maxPeople = 6
    /// Slack's limit for one file, counted the way Finder shows sizes.
    static let maxFileSize = 1_000_000_000

    enum Screen { case onboarding, picker, area, settings }

    // Panel
    @Published var screen: Screen = .onboarding
    @Published var visible = false
    /// Opened from the faces (a hover, a click or a drag) rather than to set something up:
    /// it doesn't take the keyboard, and folds away by itself once it's done.
    var transient = false
    /// Whether showing the panel also hands it the keyboard.
    private(set) var wantsKeyboard = true
    /// Counts the times the panel opened, so a timer can tell it's still the same showing.
    private var openings = 0

    // Slack
    @Published var me: Me?
    @Published var people: [Person] = []
    @Published var offline = false

    // Drag and drop
    @Published var draggingOverFaces = false
    @Published var panelTargeted = false {
        didSet { if !panelTargeted { scheduleDragCleanup() } }
    }
    @Published var dropTargetID: String?
    /// Where the pointer is inside the panel while dragging. The dots light up around it.
    @Published var dropPoint: CGPoint?
    var isDropping: Bool { draggingOverFaces || panelTargeted }
    /// Whether files can be dropped, on the faces or in the area. Offline too: the drop then
    /// says Slack can't be reached, which beats a drag that's silently refused.
    var canDrop: Bool { screen == .area && !people.isEmpty }

    @Published var notice: Notice?
    /// Who each send in flight is going to, oldest first.
    private var sendingTo: [String] = []
    var uploading: Bool { !sendingTo.isEmpty }
    /// Something is on its way or just went wrong: the area stays up until that's over.
    var holdsOpen: Bool { uploading || notice?.kind == .sending || notice?.kind == .failed }

    // Onboarding and people picker
    @Published var connecting = false
    @Published var connectError: String?
    @Published var directory: [SlackUser] = []
    @Published var loadingDirectory = false
    /// Why the people list is empty, in words, when Slack said no.
    @Published var directoryError: String?
    /// The people list stopped short: Slack kept asking to wait, or the workspace is huge.
    @Published var directoryPartial = false
    @Published var pickerQuery = ""

    private(set) var slack: Slack?

    private var poller: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    /// The offline retry, kept so sign out can stop it.
    private var reconnect: Task<Void, Never>?
    /// 20 s, then 40, 80 and so on, up to 5 minutes. Back to 20 once connected.
    private var reconnectDelay: Double = 20
    /// Bumped by sign out and by every connect. Anything that waited on Slack checks it before
    /// touching state or the Keychain, so nothing from an old session lands in a new one.
    private var session = 0

    private init() {
        if let data = UserDefaults.standard.data(forKey: "people"),
           let cached = try? JSONDecoder().decode([Person].self, from: data) {
            people = cached.map { var p = $0; p.active = false; return p }
        }
    }

    var panelSize: CGSize {
        switch screen {
        case .onboarding:
            return CGSize(width: 344, height: 456)
        case .picker:
            return CGSize(width: 440, height: 420)
        case .area:
            return CGSize(width: Area.width(for: people.count), height: 212)
        case .settings:
            return CGSize(width: 340, height: 330)
        }
    }

    // MARK: Lookups

    func person(_ id: String?) -> Person? {
        guard let id else { return nil }
        return people.first { $0.id == id }
    }

    private func update(_ id: String, _ change: (inout Person) -> Void) {
        guard let i = people.firstIndex(where: { $0.id == id }) else { return }
        var p = people[i]
        change(&p)
        if p != people[i] { people[i] = p }
    }

    private var pinned: [String] {
        get { UserDefaults.standard.stringArray(forKey: "pinned") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "pinned") }
    }

    private func saveCache() {
        if let data = try? JSONEncoder().encode(people) { UserDefaults.standard.set(data, forKey: "people") }
    }

    /// The people, pins and DM ids on disk belong to one Slack account. Signing in as anyone else
    /// starts clean, so nobody from the old workspace turns up in the new one. A cache saved
    /// before accounts were recorded is kept: it came with the token that's still stored.
    private func adopt(team: String, user: String) {
        let account = "\(team)/\(user)"
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: "account"), saved != account {
            people = []
            directory = []
            pinned = []
            defaults.removeObject(forKey: "people")
            MediaCache.shared.clear()
        }
        defaults.set(account, forKey: "account")
    }

    // MARK: Connect

    func start() {
        if let token = Keychain.load() {
            screen = people.isEmpty ? .picker : .area
            Task { await connect(token: token, quiet: true) }
        } else {
            // Signed out: cached faces would only lead to an area that can't send.
            people = []
            screen = .onboarding
        }
    }

    /// `quiet` is a reconnect with the stored token (at launch, retrying): only a refused token
    /// signs out then, anything else is treated as offline and tried again later.
    func connect(token raw: String, quiet: Bool = false) async {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.hasPrefix("xoxp-") || token.hasPrefix("xoxe") else {
            connectError = "That's not a user token. It starts with xoxp-."
            return
        }
        // This attempt replaces any older one, and the retry waiting to run.
        reconnect?.cancel()
        reconnect = nil
        session += 1
        let generation = session
        connecting = true
        connectError = nil
        defer { if generation == session { connecting = false } }

        let client = Slack(token: token)
        do {
            let auth: AuthTest = try await client.call("auth.test")
            guard generation == session else { return client.invalidate() }
            var you = Me(id: auth.user_id, team: auth.team_id, name: auth.user ?? "", teamName: auth.team ?? "",
                         domain: URL(string: auth.url ?? "")?.host ?? "")
            if let info: UsersInfo = try? await client.call("users.info", ["user": auth.user_id]) {
                you.name = info.user.realName
                you.avatar = URL(string: info.user.profile.image_192 ?? info.user.profile.image_72 ?? "")
            }
            guard generation == session else { return client.invalidate() }
            // A quiet reconnect's token came from the Keychain: nothing to write.
            guard quiet || Keychain.save(token) else {
                client.invalidate()
                connectError = "Couldn't save the token in your Keychain."
                return
            }
            adopt(team: auth.team_id, user: auth.user_id)
            if slack !== client { slack?.invalidate() }
            slack = client
            me = you
            offline = false
            reconnectDelay = 20
            if pinned.isEmpty {
                screen = .picker
                await loadDirectory()
            } else {
                if screen == .onboarding { screen = .area }
                await loadPeople()
            }
            guard generation == session else { return }
            startPolling()
        } catch let error as SlackError where error.isAuth {
            client.invalidate()
            guard generation == session else { return }
            if quiet { lostAuth() } else { connectError = error.errorDescription }
        } catch {
            client.invalidate()
            guard generation == session else { return }
            if quiet {
                // Offline at login, or Slack having a moment. Keep the cached faces and try again later.
                offline = true
                retryLater(token)
            } else {
                connectError = (error as? SlackError)?.errorDescription ?? "Couldn't reach Slack. Check the connection."
            }
        }
    }

    /// Tries again after a while, waiting longer each time, as long as this session and its
    /// token are still the ones in use.
    private func retryLater(_ token: String) {
        let generation = session
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 300)
        reconnect?.cancel()
        reconnect = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, generation == session, Keychain.load() == token else { return }
            reconnect = nil   // so connect() doesn't cancel the task it's running in
            await connect(token: token, quiet: true)
        }
    }

    /// Stops all of the current session's work, so nothing it started lands after this.
    private func endSession() {
        session += 1
        poller?.cancel()
        poller = nil
        reconnect?.cancel()
        reconnect = nil
        reconnectDelay = 20
        slack?.invalidate()
        slack = nil
    }

    func signOut() {
        guard Keychain.delete() else {
            // A token left behind would sign straight back in at the next launch.
            if screen != .settings { openSettings() }
            flash(.failed, "Couldn't remove the token. Try again.")
            return
        }
        UserDefaults.standard.removeObject(forKey: "people")
        UserDefaults.standard.removeObject(forKey: "account")
        MediaCache.shared.clear()
        endSession()
        pinned = []
        me = nil
        people = []
        directory = []
        directoryError = nil
        directoryPartial = false
        loadingDirectory = false
        connecting = false
        connectError = nil
        offline = false
        pickerQuery = ""
        screen = .onboarding
    }

    /// Slack stopped taking the token: revoked, expired, the app removed. Forget it and ask for a
    /// new one instead of failing quietly from here on. Pins and cached faces stay on disk for
    /// when the same account comes back.
    private func lostAuth(savedFiles: Bool = false) {
        endSession()
        _ = Keychain.delete()
        me = nil
        people = []
        directory = []
        loadingDirectory = false
        connecting = false
        offline = false
        connectError = savedFiles ? "Slack signed you out. The file is in Downloads." : "Slack signed you out. Paste a new token."
        screen = .onboarding
        transient = false
        // In view, but the keyboard stays with the app you're in.
        show(focus: false)
    }

    private static func isAuth(_ error: Error) -> Bool {
        (error as? SlackError)?.isAuth == true
    }

    // MARK: People

    func loadPeople() async {
        guard let slack else { return }
        let generation = session
        var result: [Person] = []
        for id in pinned {
            var p = person(id) ?? Person(id: id)
            do {
                let info: UsersInfo = try await slack.call("users.info", ["user": id])
                p.apply(info.user)
            } catch {
                guard generation == session else { return }
                if Self.isAuth(error) { return lostAuth() }
            }
            guard generation == session else { return }
            if p.channel == nil, let open: ChannelReply = try? await slack.call("conversations.open", ["users": id]) {
                p.channel = open.channel.id
            }
            guard generation == session else { return }
            result.append(p)
        }
        people = result
        saveCache()
        await pollPresence()
    }

    func loadDirectory() async {
        guard let slack, !loadingDirectory else { return }
        let generation = session
        loadingDirectory = true
        directoryError = nil
        directoryPartial = false
        defer { if generation == session { loadingDirectory = false } }

        var members: [SlackUser] = []
        var cursor = ""
        var waits = 0
        while true {
            var params = ["limit": "200"]
            // Enterprise Grid orgs want the workspace spelled out.
            if let team = me?.team { params["team_id"] = team }
            if !cursor.isEmpty { params["cursor"] = cursor }
            do {
                let page: UsersList = try await slack.call("users.list", params)
                guard generation == session else { return }
                members += page.members.filter { $0.isPerson && $0.id != me?.id }
                cursor = page.response_metadata?.next_cursor ?? ""
                if cursor.isEmpty { break }
                // Plenty to search; past that the picker says the list is partial.
                if members.count >= 5000 {
                    directoryPartial = true
                    break
                }
            } catch let error as SlackError where error.code == "ratelimited" && waits < 3 {
                // Big workspaces page past Slack's rate limit: wait it out, then carry on from here.
                waits += 1
                try? await Task.sleep(for: .seconds(15 * waits))
                guard generation == session else { return }
            } catch {
                guard generation == session else { return }
                if Self.isAuth(error) { return lostAuth() }
                if members.isEmpty {
                    directoryError = Self.describe(error)
                } else {
                    directoryPartial = true
                }
                break
            }
        }

        // People you already have DMs with come first.
        var partners = Set<String>()
        cursor = ""
        repeat {
            var params = ["types": "im", "limit": "200", "exclude_archived": "true"]
            if let team = me?.team { params["team_id"] = team }
            if !cursor.isEmpty { params["cursor"] = cursor }
            guard let page: ChannelList = try? await slack.call("conversations.list", params),
                  generation == session else { break }
            partners.formUnion(page.channels.compactMap(\.user))
            cursor = page.response_metadata?.next_cursor ?? ""
        } while !cursor.isEmpty
        guard generation == session else { return }

        directory = members.sorted {
            let a = partners.contains($0.id), b = partners.contains($1.id)
            if a != b { return a }
            return $0.realName.localizedCaseInsensitiveCompare($1.realName) == .orderedAscending
        }
    }

    /// 1-based position in the menu bar, or nil when not picked.
    func pinOrder(_ id: String) -> Int? { pinned.firstIndex(of: id).map { $0 + 1 } }
    var pinnedCount: Int { pinned.count }

    func togglePin(_ user: SlackUser) {
        var list = pinned
        if let i = list.firstIndex(of: user.id) {
            list.remove(at: i)
            people.removeAll { $0.id == user.id }
        } else {
            guard list.count < Self.maxPeople else { return }
            list.append(user.id)
            var p = Person(id: user.id)
            p.apply(user)
            people.append(p)
        }
        pinned = list
        saveCache()
    }

    func openPicker() {
        pickerQuery = ""
        screen = .picker
        transient = false
        show()
        if directory.isEmpty { Task { await loadDirectory() } }
    }

    func finishPicker() {
        guard !pinned.isEmpty else { return }
        screen = .area
        Task { await loadPeople() }
    }

    // MARK: Panel

    /// `focus: false` shows the panel without taking the keyboard from the app in front.
    func show(focus: Bool = true) {
        wantsKeyboard = focus
        if !visible { openings += 1 }
        visible = true
    }

    func hide() {
        visible = false
        transient = false
        // Settings and the picker are otherwise only left with Done or Esc. Leave them the same
        // way once the panel has faded, or hovering the faces (which opens only the area) stops working.
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !visible else { return }
            if screen == .settings { closeSettings() }
            if screen == .picker, !people.isEmpty { finishPicker() }
        }
    }

    /// Hovering the faces drops the area; it doesn't take the keyboard.
    func hoverOpen() {
        guard !visible, screen == .area, !people.isEmpty else { return }
        transient = true
        show()
    }

    /// The area follows the pointer, so a click only opens it (setup screens toggle).
    func clickFaces() {
        if screen == .area {
            if !visible {
                transient = true
                show()
            }
        } else {
            toggle()
        }
    }

    func toggle() {
        if visible {
            hide()
        } else {
            transient = false
            show()
        }
    }

    func escape() {
        if screen == .picker, !pickerQuery.isEmpty {
            // Like any search field: Esc clears it first.
            pickerQuery = ""
        } else if screen == .picker, !people.isEmpty {
            finishPicker()
        } else if screen == .settings {
            closeSettings()
        } else {
            hide()
        }
    }

    /// Try again from an empty or failed people list: reconnect if we never got in, else reload.
    func retry() {
        Task {
            if slack == nil, let token = Keychain.load() {
                reconnectDelay = 20
                offline = false
                await connect(token: token, quiet: true)
            } else {
                await loadDirectory()
            }
        }
    }

    func openSettings() {
        screen = .settings
        transient = false
        show()
    }

    /// Settings is only reachable with a token, so it always leads back to the people.
    func closeSettings() {
        screen = people.isEmpty ? .picker : .area
    }

    // MARK: Presence

    func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollPresence()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func pollPresence() async {
        guard let slack else { return }
        let generation = session
        for id in people.map(\.id) {
            do {
                let p: Presence = try await slack.call("users.getPresence", ["user": id])
                guard generation == session else { return }
                update(id) { $0.active = p.presence == "active" }
            } catch {
                guard generation == session else { return }
                if Self.isAuth(error) { return lostAuth() }
            }
        }
    }

    // MARK: Files

    /// Called on every move of a drag over the faces: only publish what changed.
    func dragOverFaces(_ id: String) {
        if !visible {
            transient = true
            show()
        }
        if !draggingOverFaces { draggingOverFaces = true }
        if dropTargetID != id { dropTargetID = id }
        if dropPoint != nil { dropPoint = nil }
    }

    func dragLeftFaces() {
        if draggingOverFaces { draggingOverFaces = false }
        scheduleDragCleanup()
    }

    /// A file being dragged has come within reach of the faces: open now, so the area is already
    /// there when it arrives.
    func dragApproaching() {
        guard !visible, canDrop else { return }
        transient = true
        show()
    }

    /// It went away again, or was let go somewhere else, without reaching the faces or the area.
    func dragWentAway() {
        if !isDropping { scheduleDragCleanup() }
    }

    private func scheduleDragCleanup() {
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !isDropping else { return }
            if dropTargetID != nil { dropTargetID = nil }
            if dropPoint != nil { dropPoint = nil }
            // Sending, Sent or a failure keeps it up; each of those folds away on its own.
            if transient, notice == nil, !uploading { hide() }
        }
    }

    /// A drop landed. The drag is over now, even while a promised file is still being written,
    /// so say Sending straight away.
    func dropped(on id: String) {
        if draggingOverFaces { draggingOverFaces = false }
        if panelTargeted { panelTargeted = false }
        dropTargetID = nil
        dropPoint = nil
        notice = Notice(kind: .sending, text: "Sending", personID: id)
        noticeTask?.cancel()
    }

    func upload(_ urls: [URL], to id: String) {
        let files = urls.filter(Inbox.isFile)
        guard !files.isEmpty else {
            let folders = urls.contains(where: Inbox.isFolder)   // before the inbox's own copies go
            Inbox.discard(urls)
            flash(.failed, folders ? "Folders can't be sent. Drop files instead." : "Couldn't read that file. Try again.", for: id)
            return
        }
        let sizes = files.map { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1 }
        if let problem = Self.sizeProblem(sizes) {
            refuse(files, problem, for: id)
            return
        }
        guard slack != nil else {
            refuse(files, "Can't reach Slack right now.", for: id)
            return
        }
        let client = slack
        let generation = session
        sendingTo.append(id)
        notice = Notice(kind: .sending, text: "Sending", personID: id)
        noticeTask?.cancel()
        if !visible { show(focus: false) }

        Task {
            var failure: Error?
            do {
                if let client {
                    try await send(zip(files, sizes).map { (file: $0, length: $1) }, to: id, with: client)
                }
            } catch {
                failure = error
            }
            if let i = sendingTo.firstIndex(of: id) { sendingTo.remove(at: i) }

            if let failure {
                // Signed out meanwhile: keep the files safe, say nothing.
                guard generation == session else { _ = Inbox.rescue(files); return }
                if Self.isAuth(failure) { return lostAuth(savedFiles: Inbox.rescue(files)) }
                return refuse(files, Self.describe(failure), for: id)
            }
            Inbox.discard(files)
            guard generation == session else { return }
            let sent = flash(.sent, "Sent", for: id)
            let opening = openings
            try? await Task.sleep(for: .seconds(1.2))
            // Fold away, unless something else came up meanwhile: another send, Settings, a new
            // drag, or the area closed and was hovered open again.
            guard notice?.id == sent, opening == openings, !uploading, screen == .area, transient, visible,
                  !isDropping else { return }
            hide()
        }
    }

    /// Opens the DM first, so a big file isn't sent for nothing, then sends the bytes and shares
    /// them there. A DM id that Slack no longer knows gets one fresh try.
    private func send(_ files: [(file: URL, length: Int)], to id: String, with slack: Slack) async throws {
        let channel = try await dm(with: id, using: slack)
        let sent = try await slack.send(files)
        do {
            try await slack.complete(sent, in: channel)
        } catch let error as SlackError where error.code == "channel_not_found" {
            try await slack.complete(sent, in: try await dm(with: id, using: slack, fresh: true))
        }
    }

    /// The DM with someone. conversations.open hands back the same one every time, so it's asked
    /// whenever there's no cached id, or the cached one stopped working.
    private func dm(with id: String, using slack: Slack, fresh: Bool = false) async throws -> String {
        if !fresh, let channel = person(id)?.channel { return channel }
        let generation = session
        let open: ChannelReply = try await slack.call("conversations.open", ["users": id])
        if generation == session {
            update(id) { $0.channel = open.channel.id }
            saveCache()
        }
        return open.channel.id
    }

    /// Slack takes neither empty files nor ones over 1 GB. Say so before sending anything.
    private static func sizeProblem(_ sizes: [Int]) -> String? {
        let one = sizes.count == 1
        if sizes.contains(where: { $0 < 0 }) { return "Couldn't read that file. Try again." }
        if sizes.contains(0) { return one ? "That file is empty." : "One of the files is empty." }
        if sizes.contains(where: { $0 > maxFileSize }) {
            return one ? "Slack takes files up to 1 GB." : "Slack takes files up to 1 GB each."
        }
        return nil
    }

    /// A send that didn't happen. Our own copies of promised files go to Downloads rather than
    /// being lost; files from disk stay where they are.
    private func refuse(_ files: [URL], _ reason: String, for id: String) {
        if Inbox.rescue(files) {
            flash(.failed, "Didn't send. Saved to Downloads.", detail: reason, for: id)
        } else {
            flash(.failed, reason, for: id)
        }
    }

    /// What went wrong, in words.
    private static func describe(_ error: Error) -> String {
        if let error = error as? SlackError { return error.errorDescription ?? error.code }
        if let error = error as? URLError {
            switch error.code {
            case .fileDoesNotExist, .noPermissionsToReadFile, .fileIsDirectory:
                return "Couldn't read that file. Try again."
            default:
                return "Can't reach Slack right now."
            }
        }
        return error.localizedDescription
    }

    @discardableResult
    func flash(_ kind: Notice.Kind, _ text: String, detail: String? = nil, for id: String? = nil) -> UUID {
        let shown = Notice(kind: kind, text: text, detail: detail, personID: id)
        notice = shown
        // A failure stays in view long enough to be read, even if the panel had closed.
        if kind == .failed, !visible {
            transient = true
            show(focus: false)
        }
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(kind == .failed ? 5 : 2.2))
            guard !Task.isCancelled else { return }
            // Another send may still be on its way: back to showing that one.
            notice = sendingTo.last.map { Notice(kind: .sending, text: "Sending", personID: $0) }
        }
        return shown.id
    }

    // MARK: Chat

    /// Clicking an avatar opens your DM with that person in the Slack app.
    func openChat(_ id: String) {
        guard let p = person(id) else { return }
        guard let team = me?.team, let url = URL(string: "slack://user?team=\(team)&id=\(p.id)") else { return }
        NSWorkspace.shared.open(url)
        hide()
    }

}
