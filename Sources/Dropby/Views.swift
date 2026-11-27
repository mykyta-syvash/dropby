import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Root

struct PanelRoot: View {
    @EnvironmentObject var store: Store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let size = store.panelSize
        let shape = RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)
        // Reduce Motion: the panel only fades, it doesn't drop or grow.
        let still = store.visible || reduceMotion
        ZStack {
            PanelBackground(shape: shape, dense: store.screen != .area)
            content
                .transition(.opacity)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
        .onDrop(of: [.fileURL, .data], delegate: PanelDrop(store: store, size: size))
        .animation(.easeOut(duration: 0.2), value: store.screen)
        .scaleEffect(still ? 1 : 0.92, anchor: .top)
        .offset(y: still ? 0 : -10)
        .opacity(store.visible ? 1 : 0)
        .animation(reduceMotion ? .easeOut(duration: 0.16)
                   : store.visible ? .spring(response: 0.34, dampingFraction: 0.8) : .easeIn(duration: 0.16),
                   value: store.visible)
        .foregroundStyle(Theme.ink)
        .environment(\.panelVisible, store.visible)
    }

    @ViewBuilder private var content: some View {
        switch store.screen {
        case .onboarding:
            OnboardingView()
        case .picker:
            PickerView()
        case .area:
            AreaView()
        case .settings:
            SettingsView()
        }
    }
}

/// Whether the panel is up. The dot field stops drawing while it isn't.
private struct PanelVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var panelVisible: Bool {
        get { self[PanelVisibleKey.self] }
        set { self[PanelVisibleKey.self] = newValue }
    }
}

/// Files dragged into the panel go to whoever's strip the pointer is in.
struct PanelDrop: DropDelegate {
    let store: Store
    let size: CGSize

    /// Same rule as the faces in the menu bar: see Store.canDrop.
    func validateDrop(info: DropInfo) -> Bool {
        store.canDrop && info.hasItemsConforming(to: [.fileURL, .data])
    }

    func dropEntered(info: DropInfo) {
        if !store.panelTargeted { store.panelTargeted = true }
        track(info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        track(info)
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        if store.panelTargeted { store.panelTargeted = false }
        if store.dropPoint != nil { store.dropPoint = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let i = Area.zone(at: info.location, count: store.people.count, size: size) else { return false }
        let id = store.people[i].id
        let providers = info.itemProviders(for: [.fileURL, .data])
        store.dropped(on: id)
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await provider.droppedFile() { urls.append(url) }
            }
            store.upload(urls, to: id)
        }
        return true
    }

    /// Called on every move: only publish what changed.
    private func track(_ info: DropInfo) {
        if store.dropPoint != info.location { store.dropPoint = info.location }
        if let i = Area.zone(at: info.location, count: store.people.count, size: size) {
            let id = store.people[i].id
            if store.dropTargetID != id { store.dropTargetID = id }
        }
    }
}

extension NSItemProvider {
    func fileURL() async -> URL? {
        await withCheckedContinuation { continuation in
            _ = loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

// MARK: - The drop area

/// One strip per person, in menu bar order, then the Edit tile. Faces and tile sit as one
/// centred group on a fixed step; any space beside the group belongs to the nearest face.
enum Area {
    static let faceSize: CGFloat = 52
    static let faceTop: CGFloat = 16
    /// Avatar, gap and label stacked: 52 + 12 + 26.
    static let faceBlock: CGFloat = 90
    static let zoneWidth: CGFloat = 88
    static let tileWidth: CGFloat = 76

    static func width(for count: Int) -> CGFloat {
        min(640, max(300, CGFloat(count) * zoneWidth + tileWidth + 48))
    }

    private static func groupX(_ count: Int, _ size: CGSize) -> CGFloat {
        ((size.width - CGFloat(count) * zoneWidth - tileWidth) / 2).rounded()
    }

    static func zones(_ count: Int, _ size: CGSize) -> [CGRect] {
        let x0 = groupX(count, size)
        return (0..<count).map { CGRect(x: x0 + CGFloat($0) * zoneWidth, y: 0, width: zoneWidth, height: size.height) }
    }

    static func zone(at point: CGPoint, count: Int, size: CGSize) -> Int? {
        guard count > 0 else { return nil }
        let i = Int(((point.x - groupX(count, size)) / zoneWidth).rounded(.down))
        return min(count - 1, max(0, i))
    }

    static func tileCenter(_ count: Int, _ size: CGSize) -> CGPoint {
        CGPoint(x: groupX(count, size) + CGFloat(count) * zoneWidth + tileWidth / 2, y: faceTop + faceBlock / 2)
    }

    static func faceCenter(_ zone: CGRect) -> CGPoint {
        CGPoint(x: zone.midX, y: faceTop + faceSize / 2)
    }

    /// Where the name sits under a face; the dots step around it so text stays clean.
    static func labelRect(_ zone: CGRect) -> CGRect {
        let w = min(zone.width - 8, 96)
        return CGRect(x: zone.midX - w / 2, y: faceTop + faceSize + 12, width: w, height: 26)
    }
}

struct AreaView: View {
    @EnvironmentObject var store: Store
    @State private var hover: CGPoint?

    /// The person the area points at: the drop target, or whoever just got something.
    private var activeID: String? {
        store.isDropping ? store.dropTargetID : store.notice?.personID
    }

    var body: some View {
        let size = store.panelSize
        let people = store.people
        let zones = Area.zones(people.count, size)
        let activeIndex = people.firstIndex { $0.id == activeID }
        // The dots chase the file while dragging, the pointer while hovering,
        // and settle on whoever just got something.
        let target = store.dropPoint
            ?? (store.isDropping ? activeIndex.map { Area.faceCenter(zones[$0]) } : nil)
            ?? hover
            ?? activeIndex.map { Area.faceCenter(zones[$0]) }
        let tile = Area.tileCenter(people.count, size)

        ZStack(alignment: .topLeading) {
            AreaDots(target: target, hot: store.isDropping,
                     holes: zones.map(Area.labelRect) + [CGRect(x: tile.x - 30, y: tile.y + 14, width: 60, height: 26)])

            ForEach(Array(people.enumerated()), id: \.element.id) { i, person in
                ZoneFace(person: person, zoneWidth: zones[i].width, active: person.id == activeID)
                    .position(x: zones[i].midX, y: Area.faceTop + Area.faceBlock / 2)
            }

            EditTile()
                .position(tile)
                .opacity(store.isDropping || store.notice != nil ? 0.3 : 1)

            // Clear of the gear while it shows; the full width, and two lines, for a notice.
            footer
                .frame(width: size.width - (showsGear ? 96 : 32), height: 44)
                .position(x: size.width / 2, y: size.height - 26)

            if showsGear {
                GearButton()
                    .position(x: size.width - 28, y: size.height - 26)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hover = point
            case .ended: hover = nil
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.78), value: activeID)
        .animation(.easeOut(duration: 0.16), value: store.isDropping)
        .animation(.easeOut(duration: 0.16), value: store.notice == nil)
    }

    private var showsGear: Bool { !store.isDropping && store.notice == nil }

    @ViewBuilder private var footer: some View {
        if let notice = store.notice, notice.kind == .failed {
            // What happened, then why.
            HintPill(text: [notice.text, notice.detail].compactMap { $0 }.joined(separator: "\n"),
                     tint: Theme.alert, lines: 2)
        } else if store.people.isEmpty {
            HintPill(text: "Add people with +")
        } else if !store.isDropping && store.notice == nil {
            HintPill(text: store.people.count == 1 ? "Drop files for \(store.people[0].name)" : "Drop files below a face")
        }
    }

}

struct GearButton: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Button { store.openSettings() } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.ink2)
                .frame(width: 30, height: 30)
                .glassEffect(.regular, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Settings")
        .accessibilityLabel("Settings")
    }
}

/// The area's quiet instruction, in the same glass pill as "Drop to".
struct HintPill: View {
    let text: String
    var tint: Color = Theme.ink2
    /// Hints take one line, cut in the middle. Notices get two, so the reason fits.
    var lines = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(lines)
            .truncationMode(lines == 1 ? .middle : .tail)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: Capsule())
            .transition(reduceMotion ? AnyTransition.opacity : .opacity.combined(with: .scale(scale: 0.95)))
    }
}

/// After the faces: add people or change who's there.
struct EditTile: View {
    @EnvironmentObject var store: Store
    @State private var hover = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Button { store.openPicker() } label: {
            VStack(spacing: 12) {
                RoundedRectangle(cornerRadius: Theme.avatarRadius(Area.faceSize), style: .continuous)
                    .strokeBorder(hover ? Theme.ink2 : Theme.ink3(contrast), style: StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                    .background(RoundedRectangle(cornerRadius: Theme.avatarRadius(Area.faceSize), style: .continuous)
                        .fill(hover ? Theme.card : Theme.wash(contrast)))
                    .overlay(Image(systemName: "plus").font(.system(size: 16, weight: .medium)))
                    .frame(width: Area.faceSize, height: Area.faceSize)
                Text("Edit")
                    .font(.system(size: 12, weight: .medium))
                    .frame(height: 26)
            }
            .foregroundStyle(hover ? Theme.ink : Theme.ink2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Add or change people")
        .accessibilityLabel("Add or change people")
    }
}

/// A face in its strip. Idle it shows the name; as the target it says where the file goes.
/// Clicking the avatar itself opens your chat with them in Slack.
struct ZoneFace: View {
    let person: Person
    let zoneWidth: CGFloat
    let active: Bool
    @EnvironmentObject var store: Store
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var dimmed: Bool { (store.isDropping || store.notice?.personID != nil) && !active }

    var body: some View {
        VStack(spacing: 12) {
            Avatar(url: person.avatarLarge ?? person.avatar, name: person.name, size: Area.faceSize)
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.avatarRadius(Area.faceSize) + 4, style: .continuous)
                        .strokeBorder(Theme.ink, lineWidth: 2)
                        .padding(-4)
                        .opacity(active ? 1 : 0)
                }
                .overlay(alignment: .bottomTrailing) {
                    PresenceDot(active: person.active).offset(x: 4, y: 4)
                }
                .scaleEffect(reduceMotion ? 1 : active ? 1.1 : hover && !store.isDropping ? 1.05 : 1)
                .animation(.spring(response: 0.25, dampingFraction: 0.75), value: hover)
                .contentShape(RoundedRectangle(cornerRadius: Theme.avatarRadius(Area.faceSize), style: .continuous))
                .onHover { hover = $0 }
                .onTapGesture { store.openChat(person.id) }
                .help("Open chat with \(person.fullName)")
            label
                .frame(height: 26)
        }
        .opacity(dimmed ? 0.4 : 1)
        .accessibilityElement(children: .combine)
        // An explicit label replaces what the presence dot says, so it carries the presence too.
        .accessibilityLabel("\(person.fullName), \(person.active ? "active" : "away")")
        .accessibilityHint("Drop files here to send them. Click to open your chat in Slack.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { store.openChat(person.id) }
    }

    @ViewBuilder private var label: some View {
        if active, let notice = store.notice, notice.personID == person.id, !store.isDropping {
            HStack(spacing: 6) {
                switch notice.kind {
                case .sending: LoadingDots(size: 2.5)
                case .sent: Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                default: Image(systemName: "exclamationmark").font(.system(size: 10, weight: .bold))
                }
                Text(notice.kind == .failed ? "Didn't send" : notice.text)
            }
            .modifier(GlassPill(tint: notice.kind == .failed ? Theme.alert : nil))
        } else if active && store.isDropping {
            Text("Drop to \(person.name)")
                .modifier(GlassPill())
        } else {
            Text(person.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.ink2)
                .lineLimit(1)
                .frame(maxWidth: zoneWidth - 10)
        }
    }
}

struct GlassPill: ViewModifier {
    var tint: Color?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(tint ?? Theme.ink)
            .lineLimit(1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: Capsule())
            // A little wider than the strip is fine, the neighbours are dimmed. A long name is cut.
            .frame(maxWidth: Area.zoneWidth + 24)
            .transition(reduceMotion ? AnyTransition.opacity : .scale(scale: 0.85).combined(with: .opacity))
    }
}

/// Follows a target with a little lag and leaves a fading trail behind it.
final class Chaser {
    struct Mark { let point: CGPoint; let weight: Double }

    private var head: CGPoint?
    private var trail: [(point: CGPoint, time: TimeInterval)] = []
    private var last: TimeInterval = 0
    static let life: TimeInterval = 0.5

    func advance(toward target: CGPoint?, now: TimeInterval) -> [Mark] {
        let dt = last == 0 ? 1.0 / 60 : min(0.05, max(0, now - last))
        last = now
        if let target {
            if let h = head {
                let k = CGFloat(1 - exp(-dt * 13))
                let next = CGPoint(x: h.x + (target.x - h.x) * k, y: h.y + (target.y - h.y) * k)
                if hypot(next.x - h.x, next.y - h.y) > 1.5 { trail.append((h, now)) }
                head = next
            } else {
                head = target
            }
        } else if let h = head {
            trail.append((h, now))
            head = nil
        }
        trail.removeAll { now - $0.time > Self.life }
        var marks = trail.map { Mark(point: $0.point, weight: 1 - (now - $0.time) / Self.life) }
        if let head { marks.append(Mark(point: head, weight: 1)) }
        return marks
    }
}

/// The area's dot field: an even, fine grid. Only where the file (or pointer) is do the dots
/// swell and light up in a dither, with a short comet tail behind.
struct AreaDots: View {
    let target: CGPoint?
    let hot: Bool
    var holes: [CGRect] = []
    var spacing: CGFloat = 5

    @State private var chaser = Chaser()
    /// Frames run only while something moves. About a second after the target last changed the
    /// head has caught up and the trail has faded, so the field holds still until the next change.
    @State private var awake = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.panelVisible) private var visible

    private struct Wake: Equatable {
        let target: CGPoint?
        let visible: Bool
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !awake || !visible || reduceMotion)) { timeline in
            // Reduce Motion: the dots light up where the target is, with no chase and no trail.
            let marks = reduceMotion ? target.map { [Chaser.Mark(point: $0, weight: 1)] } ?? []
                : chaser.advance(toward: target, now: timeline.date.timeIntervalSinceReferenceDate)
            Canvas { context, size in
                draw(context, size, marks)
            }
        }
        // A new target restarts this, cancelling the last one, so a quick out-in-out can't leave
        // the field frozen mid-trail.
        .task(id: Wake(target: target, visible: visible)) {
            awake = true
            try? await Task.sleep(for: .seconds(Chaser.life + 0.7))
            if !Task.isCancelled { awake = false }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, _ marks: [Chaser.Mark]) {
        let cols = Int((size.width - 6) / spacing)
        let rows = Int((size.height - 6) / spacing)
        guard cols > 1, rows > 1 else { return }
        let ox = (size.width - CGFloat(cols - 1) * spacing) / 2
        let oy = (size.height - CGFloat(rows - 1) * spacing) / 2
        let reach: CGFloat = hot ? 100 : 72
        let strength = hot ? 1.0 : 0.7
        var base = Path()
        var mid = Path()
        var bright = Path()
        for y in 0..<rows {
            let py = oy + CGFloat(y) * spacing
            for x in 0..<cols {
                let p = CGPoint(x: ox + CGFloat(x) * spacing, y: py)
                if holes.contains(where: { $0.contains(p) }) { continue }
                // An even grid that shrinks away toward the edges, so the panel has no hard border.
                let edge = min(p.x, size.width - p.x, p.y, size.height - p.y)
                let fade = min(1, max(0, (edge - 3) / 22))
                guard fade > 0 else { continue }
                var spot = 0.0
                for mark in marks {
                    let r = reach * CGFloat(0.45 + 0.55 * mark.weight)
                    let d = hypot(p.x - mark.point.x, p.y - mark.point.y)
                    if d < r { spot = max(spot, Double(1 - d / r) * mark.weight) }
                }
                let glow = min(1, spot * strength)
                let r = (0.3 + 0.38 * fade) + 0.85 * CGFloat(glow)
                let dot = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
                if glow < 0.03 {
                    base.addEllipse(in: dot)
                } else if Bayer.lit(x, y, glow) {
                    bright.addEllipse(in: dot)
                } else {
                    mid.addEllipse(in: dot)
                }
            }
        }
        let dark = scheme == .dark
        // Increase Contrast: a firmer grid.
        let boost = contrast == .increased ? 1.6 : 1
        context.fill(base, with: .color(.primary.opacity((dark ? 0.16 : 0.14) * boost)))
        context.fill(mid, with: .color(.primary.opacity((dark ? 0.28 : 0.24) * boost)))
        context.fill(bright, with: .color(.primary.opacity(min(1, (dark ? 0.8 : 0.65) * boost))))
    }
}

/// Slack's presence: a filled green dot when active, a hollow ring when away.
struct PresenceDot: View {
    let active: Bool

    var body: some View {
        ZStack {
            Circle().fill(Theme.cutout).frame(width: 13, height: 13)
            if active {
                Circle().fill(Theme.presence).frame(width: 9, height: 9)
            } else {
                Circle().strokeBorder(Theme.ink2, lineWidth: 1.5).frame(width: 9, height: 9)
            }
        }
        .accessibilityLabel(active ? "Active" : "Away")
    }
}

// MARK: - Small parts

/// Three square dots stepping through, in the dither's grain.
struct LoadingDots: View {
    var size: CGFloat = 3

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: size) {
                ForEach(0..<3) { i in
                    Rectangle()
                        .frame(width: size, height: size)
                        .opacity(Int(t * 5) % 3 == i ? 1 : 0.3)
                }
            }
        }
        .accessibilityLabel("Loading")
    }
}

struct PillButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Theme.onInk)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Capsule().fill(Theme.ink))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.35)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
    }
}

struct GhostButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(Capsule().fill(configuration.isPressed ? Theme.block : Theme.card))
    }
}

// MARK: - People picker

/// Same language as the area: faces on the dot grid, the chosen ones ringed and numbered
/// in menu bar order.
struct PickerView: View {
    @EnvironmentObject var store: Store
    @State private var hover: CGPoint?
    @FocusState private var searching: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    /// Kept in the store, so Esc can clear it before it closes the picker.
    private var query: String { store.pickerQuery }

    private var results: [SlackUser] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return store.directory }
        return store.directory.filter {
            $0.realName.localizedStandardContains(q) || $0.displayName.localizedStandardContains(q)
                || ($0.name ?? "").localizedStandardContains(q)
        }
    }

    /// Never a dead end: say what's going on and offer a way forward.
    @ViewBuilder private var empty: some View {
        if store.loadingDirectory || (store.slack == nil && !store.offline && store.connectError == nil) {
            VStack(spacing: 10) {
                LoadingDots()
                Text("Loading your workspace").font(.system(size: 12)).foregroundStyle(Theme.ink2)
            }
        } else if !query.isEmpty && !store.directory.isEmpty {
            Text("No one called “\(query)”")
                .font(.system(size: 12))
                .foregroundStyle(Theme.ink3(contrast))
        } else {
            let problem = store.directoryError ?? (store.offline ? "Can't reach Slack right now. Check the connection." : nil)
            VStack(spacing: 8) {
                Text(problem == nil ? "Looks like there's no one here yet" : "Couldn't load your people")
                    .font(.system(size: 13, weight: .semibold))
                Text(problem ?? "Slack didn't send back anyone you can share files with.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Try again") { store.retry() }
                        .buttonStyle(PillButton())
                    Button("Settings") { store.openSettings() }
                        .buttonStyle(GhostButton())
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 36)
        }
    }

    var body: some View {
        let size = store.panelSize
        ZStack(alignment: .top) {
            AreaDots(target: hover, hot: false,
                     holes: [CGRect(x: 0, y: 0, width: size.width, height: 104)])

            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Your people").font(.system(size: 15, weight: .semibold))
                    Text("Up to \(Store.maxPeople), in menu bar order")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.ink3(contrast))
                    Spacer()
                    GearButton()
                    Button("Done") { store.finishPicker() }
                        .buttonStyle(PillButton())
                        .disabled(store.pinnedCount == 0)
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.ink3(contrast))
                    TextField("Search", text: $store.pickerQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .focused($searching)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.wash(contrast), in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.line(contrast)))
                .padding(.horizontal, 16)
                .padding(.top, 14)

                if store.directoryPartial {
                    Text("Only part of your workspace loaded.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.ink2)
                        .padding(.top, 8)
                }

                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 78, maximum: 92), spacing: 4)], spacing: 16) {
                        ForEach(results.prefix(300)) { user in
                            PickerFace(user: user)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                }
                .scrollIndicators(.never)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.05),
                                             .init(color: .black, location: 0.92), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay {
                    if results.isEmpty { empty }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hover = point
            case .ended: hover = nil
            }
        }
        .onAppear {
            Task {
                try? await Task.sleep(nanoseconds: 80_000_000)
                searching = true
            }
        }
    }
}

struct PickerFace: View {
    let user: SlackUser
    @EnvironmentObject var store: Store
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let order = store.pinOrder(user.id)
        let full = store.pinnedCount >= Store.maxPeople && order == nil
        Button { store.togglePin(user) } label: {
            VStack(spacing: 9) {
                Avatar(url: URL(string: user.profile.image_192 ?? user.profile.image_72 ?? ""),
                       name: user.displayName, size: Area.faceSize)
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.avatarRadius(Area.faceSize) + 4, style: .continuous)
                            .strokeBorder(Theme.ink, lineWidth: 2)
                            .padding(-4)
                            .opacity(order != nil ? 1 : 0)
                    }
                    .overlay(alignment: .topTrailing) {
                        if let order {
                            Text("\(order)")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundStyle(Theme.onInk)
                                .frame(width: 18, height: 18)
                                .background(Circle().fill(Theme.ink))
                                .background(Circle().fill(Theme.cutout).padding(-2))
                                .offset(x: 7, y: -7)
                                .transition(reduceMotion ? AnyTransition.opacity : .scale.combined(with: .opacity))
                        }
                    }
                    .scaleEffect(hover && !full && !reduceMotion ? 1.05 : 1)
                Text(user.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(order != nil ? Theme.ink : Theme.ink2)
                    .lineLimit(1)
                    .frame(maxWidth: 80)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .opacity(full ? 0.35 : 1)
        }
        .buttonStyle(.plain)
        .disabled(full)
        .onHover { hover = $0 }
        .animation(.spring(response: 0.28, dampingFraction: 0.75), value: order)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: hover)
        .help([user.realName, user.profile.title ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"))
        .accessibilityLabel(user.realName)
        .accessibilityAddTraits(order != nil ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: - Settings

/// Who you're signed in as, open at login, and the way out: sign out deletes the token.
struct SettingsView: View {
    @EnvironmentObject var store: Store
    @State private var confirming = false
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var hover: CGPoint?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let size = store.panelSize
        ZStack(alignment: .topLeading) {
            AreaDots(target: hover, hot: false)

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Settings").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button("Done") { store.closeSettings() }
                        .buttonStyle(PillButton())
                        .keyboardShortcut(.defaultAction)
                }

                if let me = store.me {
                    HStack(spacing: 12) {
                        Avatar(url: me.avatar, name: me.name, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(me.name.isEmpty ? "Signed in" : me.name)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                            Text([me.teamName, me.domain].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.ink2)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                VStack(spacing: 0) {
                    HStack {
                        Text("Open at login").font(.system(size: 13))
                            .accessibilityHidden(true)   // the switch says it
                        Spacer()
                        Toggle("Open at login", isOn: $atLogin)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                            .onChange(of: atLogin) { _, on in setLogin(on) }
                    }
                    .padding(.vertical, 10)
                    Rectangle().fill(Theme.line(contrast)).frame(height: 1)
                    HStack {
                        Text("Token").font(.system(size: 13))
                        Spacer()
                        Text(store.slack == nil ? "Not connected" : "In your Keychain, on this Mac")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.ink2)
                    }
                    .padding(.vertical, 10)
                }
                .padding(.horizontal, 12)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Spacer(minLength: 0)

                if let notice = store.notice, notice.kind == .failed {
                    Text(notice.text)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.alert)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }

                HStack {
                    Button {
                        if confirming {
                            store.signOut()
                            confirming = false
                        } else {
                            confirming = true
                            Task {
                                try? await Task.sleep(nanoseconds: 4_000_000_000)
                                confirming = false
                            }
                        }
                    } label: {
                        Text(confirming ? "Delete token and sign out" : "Sign out")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(confirming ? Color.white : Theme.alert)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(confirming ? Theme.alert : Theme.alert.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .help("Deletes the token from the Keychain and forgets your people on this Mac")
                    .animation(.spring(response: 0.25, dampingFraction: 0.8), value: confirming)
                    Spacer()
                    Button("Quit Dropby") { NSApp.terminate(nil) }
                        .buttonStyle(GhostButton())
                }
            }
            .padding(18)
            .animation(.easeOut(duration: 0.16), value: store.notice)
        }
        .frame(width: size.width, height: size.height)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hover = point
            case .ended: hover = nil
            }
        }
    }

    private func setLogin(_ on: Bool) {
        let service = SMAppService.mainApp
        do {
            if on, service.status != .enabled { try service.register() }
            if !on, service.status == .enabled { try service.unregister() }
        } catch {
            atLogin = service.status == .enabled
            store.flash(.failed, "macOS didn't allow it. Move Dropby to Applications first.")
        }
    }
}

// MARK: - Onboarding

struct OnboardingView: View {
    @EnvironmentObject var store: Store
    @State private var token = ""
    @State private var opened = false
    @State private var hover: CGPoint?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack {
            AreaDots(target: hover, hot: false)
            form
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hover = point
            case .ended: hover = nil
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            DropbyMark().padding(.bottom, 20)
            Text("Connect Slack")
                .font(.system(size: 20, weight: .semibold))
            Text("Dropby talks to Slack through a small app only you install. The token stays in your Keychain.")
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.ink2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 14) {
                Step(number: 1, title: "Create the app") {
                    Button(opened ? "Opened" : "Open Slack") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(SlackSetup.manifestJSON, forType: .string)
                        NSWorkspace.shared.open(SlackSetup.createURL)
                        opened = true
                    }
                    .buttonStyle(GhostButton())
                    .help("Opens Slack with everything filled in. The manifest is on your clipboard too, in case Slack asks for it.")
                }
                Step(number: 2, title: "Install it to your workspace, then copy the User OAuth Token") { EmptyView() }
                Step(number: 3, title: "Paste it here") { EmptyView() }
            }
            .padding(.top, 22)

            HStack(spacing: 8) {
                SecureField("xoxp-…", text: $token)
                    .accessibilityLabel("Slack user token")
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.wash(contrast), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line(contrast)))
                    .onSubmit(connect)
                if token.isEmpty {
                    Button("Paste") {
                        let clip = NSPasteboard.general.string(forType: .string)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if clip.hasPrefix("xox") {
                            token = clip
                        } else {
                            store.connectError = "Copy the User OAuth Token first. It starts with xoxp-."
                        }
                    }
                    .buttonStyle(GhostButton())
                    .help("Paste the token from the clipboard")
                } else {
                    Button(store.connecting ? "…" : "Connect", action: connect)
                        .buttonStyle(PillButton())
                        .disabled(store.connecting)
                }
            }
            .padding(.top, 14)

            if let error = store.connectError {
                Text(error)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.alert)
                    .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func connect() {
        guard !token.isEmpty else { return }
        Task { await store.connect(token: token) }
    }
}

struct Step<Accessory: View>: View {
    let number: Int
    let title: String
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.ink2)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.card))
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            accessory()
        }
    }
}

/// Two stacked faces, the app's mark.
struct DropbyMark: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Theme.ink2, lineWidth: 2)
                .frame(width: 30, height: 30)
                .offset(x: 16, y: 0)
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.cutout)
                .frame(width: 35, height: 35)
                .offset(x: -2.5, y: 9.5)
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.ink)
                .frame(width: 30, height: 30)
                .offset(x: 0, y: 12)
        }
        .frame(width: 46, height: 42, alignment: .topLeading)
        .accessibilityHidden(true)
    }
}
