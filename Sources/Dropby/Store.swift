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
    enum Kind: Equatable { case sending, sent, failed }
    var kind: Kind
    var text: String
    var personID: String?
}

/// Dropby does one thing: send files to the people in your menu bar.
@MainActor
final class Store: ObservableObject {
    static let shared = Store()
    static let maxPeople = 6

    enum Screen { case onboarding, picker, area, settings }

    // Panel
    @Published var screen: Screen = .onboarding
    @Published var visible = false
    /// Opened by a drag rather than a click; closes itself when that's done.
    var transient = false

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

    @Published var notice: Notice?

    // Onboarding and people picker
    @Published var connecting = false
    @Published var connectError: String?
    @Published var directory: [SlackUser] = []
    @Published var loadingDirectory = false
    /// Why the people list is empty, in words, when Slack said no.
    @Published var directoryError: String?

    private(set) var slack: Slack?

    private var poller: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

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

    // MARK: Connect

    func start() {
        if let token = Keychain.load() {
            screen = people.isEmpty ? .picker : .area
            Task { await connect(token: token, quiet: true) }
        } else {
            screen = .onboarding
        }
    }

    func connect(token raw: String, quiet: Bool = false) async {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.hasPrefix("xoxp-") || token.hasPrefix("xoxe") else {
            connectError = "That's not a user token. It starts with xoxp-."
            return
        }
        connecting = true
        connectError = nil
        defer { connecting = false }

        let client = Slack(token: token)
        do {
            let auth: AuthTest = try await client.call("auth.test")
            slack = client
            var you = Me(id: auth.user_id, team: auth.team_id, name: auth.user ?? "", teamName: auth.team ?? "",
                         domain: URL(string: auth.url ?? "")?.host ?? "")
            if let info: UsersInfo = try? await client.call("users.info", ["user": auth.user_id]) {
                you.name = info.user.realName
                you.avatar = URL(string: info.user.profile.image_192 ?? info.user.profile.image_72 ?? "")
            }
            me = you
            offline = false
            Keychain.save(token)
            if pinned.isEmpty {
                screen = .picker
                await loadDirectory()
            } else {
                if screen == .onboarding { screen = .area }
                await loadPeople()
            }
            startPolling()
        } catch let error as SlackError {
            if error.isAuth { Keychain.delete() }
            screen = .onboarding
            connectError = error.localizedDescription
        } catch {
            if quiet {
                // Probably offline at login. Keep the cached faces and try again soon.
                offline = true
                Task {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    await connect(token: token, quiet: true)
                }
            } else {
                connectError = "Couldn't reach Slack. Check the connection."
            }
        }
    }

    func signOut() {
        poller?.cancel()
        Keychain.delete()
        slack = nil
        me = nil
        people = []
        directory = []
        pinned = []
        UserDefaults.standard.removeObject(forKey: "people")
        MediaCache.shared.clear()
        screen = .onboarding
    }

    // MARK: People

    func loadPeople() async {
        guard let slack else { return }
        var result: [Person] = []
        for id in pinned {
            var p = person(id) ?? Person(id: id)
            if let info: UsersInfo = try? await slack.call("users.info", ["user": id]) { p.apply(info.user) }
            if p.channel == nil, let open: ChannelReply = try? await slack.call("conversations.open", ["users": id]) {
                p.channel = open.channel.id
            }
            result.append(p)
        }
        people = result
        saveCache()
        await pollPresence()
    }

    func loadDirectory() async {
        guard let slack, !loadingDirectory else { return }
        loadingDirectory = true
        directoryError = nil
        defer { loadingDirectory = false }

        var members: [SlackUser] = []
        var cursor = ""
        repeat {
            var params = ["limit": "200"]
            // Enterprise Grid orgs want the workspace spelled out.
            if let team = me?.team { params["team_id"] = team }
            if !cursor.isEmpty { params["cursor"] = cursor }
            do {
                let page: UsersList = try await slack.call("users.list", params)
                members += page.members.filter { $0.isPerson && $0.id != me?.id }
                cursor = page.response_metadata?.next_cursor ?? ""
            } catch {
                if members.isEmpty {
                    directoryError = (error as? SlackError)?.errorDescription ?? error.localizedDescription
                }
                break
            }
        } while !cursor.isEmpty && members.count < 5000

        // People you already have DMs with come first.
        var partners = Set<String>()
        cursor = ""
        repeat {
            var params = ["types": "im", "limit": "200", "exclude_archived": "true"]
            if let team = me?.team { params["team_id"] = team }
            if !cursor.isEmpty { params["cursor"] = cursor }
            guard let page: ChannelList = try? await slack.call("conversations.list", params) else { break }
            partners.formUnion(page.channels.compactMap(\.user))
            cursor = page.response_metadata?.next_cursor ?? ""
        } while !cursor.isEmpty

        directory = members.sorted {
            let a = partners.contains($0.id), b = partners.contains($1.id)
            if a != b { return a }
            return $0.realName.localizedCaseInsensitiveCompare($1.realName) == .orderedAscending
        }
    }

    func isPinned(_ id: String) -> Bool { pinned.contains(id) }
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

    func show() {
        visible = true
    }

    func hide() {
        visible = false
        transient = false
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
        if screen == .picker, !people.isEmpty {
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
                await connect(token: token)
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

    func closeSettings() {
        if slack == nil {
            screen = .onboarding
        } else {
            screen = people.isEmpty ? .picker : .area
        }
    }

    // MARK: Presence

    func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollPresence()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    func pollPresence() async {
        guard let slack else { return }
        for id in people.map(\.id) {
            if let p: Presence = try? await slack.call("users.getPresence", ["user": id]) {
                update(id) { $0.active = p.presence == "active" }
            }
        }
    }

    // MARK: Files

    func dragOverFaces(_ id: String) {
        if !visible {
            transient = true
            show()
        }
        draggingOverFaces = true
        dropTargetID = id
        dropPoint = nil
    }

    func dragLeftFaces() {
        draggingOverFaces = false
        scheduleDragCleanup()
    }

    /// A file being dragged has come within reach of the faces: open now, so the area is already
    /// there when it arrives.
    func dragApproaching() {
        guard !visible, screen == .area, slack != nil, !people.isEmpty else { return }
        transient = true
        show()
    }

    /// It went away again, or was let go somewhere else, without reaching the faces or the area.
    func dragWentAway() {
        if !isDropping { scheduleDragCleanup() }
    }

    private func scheduleDragCleanup() {
        Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !isDropping else { return }
            dropTargetID = nil
            dropPoint = nil
            if transient, notice?.kind != .sending { hide() }
        }
    }

    func drop(_ urls: [URL], on id: String) {
        draggingOverFaces = false
        panelTargeted = false
        dropTargetID = nil
        dropPoint = nil
        upload(urls, to: id)
    }

    func upload(_ urls: [URL], to id: String) {
        let files = urls.filter(Inbox.isFile)
        guard !files.isEmpty else {
            flash(.failed, urls.contains(where: Inbox.isFolder) ? "Folders can't be sent. Drop files instead." : "Couldn't read that file. Try again.", for: id)
            return
        }
        guard let target = person(id) else { return }
        if !visible { show() }
        notice = Notice(kind: .sending, text: "Sending", personID: id)
        noticeTask?.cancel()

        Task {
            defer { Inbox.discard(files) }
            do {
                guard let slack, let channel = target.channel else { throw SlackError(code: "channel_not_found") }
                let payload = try await Task.detached {
                    try files.map { (name: $0.lastPathComponent, data: try Data(contentsOf: $0)) }
                }.value
                try await slack.upload(payload, to: channel)
                flash(.sent, "Sent", for: id)
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if !isDropping { hide() }
            } catch {
                flash(.failed, error.localizedDescription, for: id)
            }
        }
    }

    func flash(_ kind: Notice.Kind, _ text: String, for id: String? = nil) {
        notice = Notice(kind: kind, text: text, personID: id)
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: kind == .failed ? 5_000_000_000 : 2_200_000_000)
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    // MARK: Chat

    /// Clicking an avatar opens your DM with that person in the Slack app.
    func openChat(_ id: String) {
        guard person(id) != nil else { return }
        guard let team = me?.team, let url = URL(string: "slack://user?team=\(team)&id=\(id)") else { return }
        NSWorkspace.shared.open(url)
        hide()
    }

}
