import AppKit
import Combine
import ServiceManagement

/// The status item. New items land closest to the notch, so Dropby sits right of it.
@MainActor
final class StatusController: NSObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let faces: FacesView
    private var bag = Set<AnyCancellable>()
    private var dragMonitors: [Any] = []
    /// The drag pasteboard's count when the mouse went down: a new drag changes it.
    private var dragStart = 0
    private var dragNear = false

    init(store: Store) {
        faces = FacesView(store: store)
        super.init()
        item.autosaveName = "Dropby"
        item.behavior = []
        if let button = item.button {
            button.title = ""
            button.image = nil
            button.setAccessibilityLabel("Dropby")
            // The faces view takes every click. This runs when the item is pressed some other way,
            // with VoiceOver say.
            button.target = self
            button.action = #selector(buttonClicked)
            faces.frame = button.bounds
            faces.autoresizingMask = [.width, .height]
            button.addSubview(faces)
        }
        faces.menuProvider = { [weak self] in self?.makeMenu() }

        store.objectWillChange
            .merge(with: MediaCache.shared.objectWillChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
            .store(in: &bag)
        // The menu bar only draws photos already in the cache; load them, from disk or Slack,
        // at launch and whenever the faces change.
        store.$people
            .map { $0.compactMap(\.avatar) }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { urls in
                MainActor.assumeIsolated {
                    for url in urls { Task { await MediaCache.shared.load(url) } }
                }
            }
            .store(in: &bag)
        // Names and presence for VoiceOver.
        store.$people
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let button = self.item.button else { return }
                    button.setAccessibilityChildren(self.faces.accessibilityFaces(in: button))
                }
            }
            .store(in: &bag)
        refresh()
        watchDrags()
    }

    // MARK: A file on its way

    /// About half a dragged file's icon: the area opens when the icon would touch the faces,
    /// not only once the pointer itself gets there.
    private static let reach: CGFloat = 44

    /// macOS tells a drop target about a drag only once the pointer is inside it, so drags are
    /// watched system-wide, the way shelf apps do. Only the pointer's position and whether the
    /// drag carries files are looked at, never the files themselves.
    private func watchDrags() {
        let down = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dragStart = NSPasteboard(name: .drag).changeCount
                self?.dragNear = false
            }
        }
        let moved = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            MainActor.assumeIsolated { self?.dragMoved() }
        }
        let up = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            MainActor.assumeIsolated { self?.dragEnded() }
        }
        dragMonitors = [down, moved, up].compactMap { $0 }
    }

    private func dragMoved() {
        let drag = NSPasteboard(name: .drag)
        guard drag.changeCount != dragStart, Inbox.carriesFiles(drag), let faces = anchor else { return }
        let near = faces.insetBy(dx: -Self.reach, dy: -Self.reach).contains(NSEvent.mouseLocation)
        guard near != dragNear else { return }
        dragNear = near
        if near { Store.shared.dragApproaching() } else { Store.shared.dragWentAway() }
    }

    private func dragEnded() {
        guard dragNear else { return }
        dragNear = false
        Store.shared.dragWentAway()
    }

    func refresh() {
        let width = faces.preferredWidth
        if item.length != width { item.length = width }
        faces.needsDisplay = true
    }

    /// The item's frame in screen coordinates; the panel drops from here.
    var anchor: NSRect? {
        guard let button = item.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let store = Store.shared
        if store.slack != nil {
            menu.addItem(withTitle: "Edit People…", action: #selector(editPeople), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Open Slack", action: #selector(openSlack), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
            menu.addItem(.separator())
        }
        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if store.slack != nil {
            menu.addItem(withTitle: "Sign Out", action: #selector(signOut), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Dropby", action: #selector(quit), keyEquivalent: "q").target = self
        return menu
    }

    @objc private func buttonClicked() { Store.shared.toggle() }
    @objc private func editPeople() { Store.shared.openPicker() }
    @objc private func openSettings() { Store.shared.openSettings() }
    @objc private func openSlack() { NSWorkspace.shared.open(URL(string: "slack://open")!) }
    @objc private func signOut() { Store.shared.signOut() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            // From the menu the panel is closed, or showing a screen with no room for it: an alert is sure to be seen.
            let alert = NSAlert()
            alert.messageText = "Open at Login didn't change"
            alert.informativeText = "macOS didn't allow it. Move Dropby to Applications first."
            NSApp.activate()
            alert.runModal()
        }
    }
}

/// Draws the faces side by side with Slack presence. Hovering opens the drop area, clicking a
/// face opens your chat with them in Slack, dropping files on a face sends them straight away.
@MainActor
final class FacesView: NSView {
    private let store: Store
    var menuProvider: (() -> NSMenu?)?
    /// One VoiceOver element per face, kept by person so they stay the same objects.
    private var elements: [String: FaceElement] = [:]

    private let pad: CGFloat = 5
    private let spacing: CGFloat = 5
    private var size: CGFloat { min(20, max(16, NSStatusBar.system.thickness - 4)) }
    private var step: CGFloat { size + spacing }
    private var hoverTask: Task<Void, Never>?

    init(store: Store) {
        self.store = store
        super.init(frame: .zero)
        registerForDraggedTypes(Inbox.draggedTypes)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var preferredWidth: CGFloat {
        let n = store.people.count
        guard n > 0 else { return 26 }
        return pad * 2 + size + step * CGFloat(n - 1) + 1
    }

    // MARK: Geometry

    private func rect(_ i: Int) -> NSRect {
        let x = pad + CGFloat(i) * step
        return NSRect(x: x, y: ((bounds.height - size) / 2).rounded(), width: size, height: size)
    }

    private func index(at point: NSPoint) -> Int? {
        store.people.indices.first { rect($0).insetBy(dx: -spacing / 2, dy: -3).contains(point) }
    }

    private func nearest(_ point: NSPoint) -> Int? {
        guard !store.people.isEmpty else { return nil }
        return store.people.indices.min { abs(rect($0).midX - point.x) < abs(rect($1).midX - point.x) }
    }

    private func rounded(_ r: NSRect, _ radius: CGFloat) -> CGPath {
        CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let people = store.people
        if people.isEmpty {
            drawGlyph(ctx)
            return
        }
        let radius = Theme.avatarRadius(size)
        let ink = NSColor.labelColor

        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        for i in people.indices {
            let p = people[i]
            let r = rect(i)

            ctx.saveGState()
            ctx.addPath(rounded(r, radius))
            ctx.clip()
            if let image = MediaCache.shared.image(p.avatar) {
                image.draw(in: aspectFill(image.size, in: r))
            } else {
                ink.withAlphaComponent(0.25).setFill()
                r.fill()
                let initial = String(p.name.prefix(1)).uppercased() as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: size * 0.5, weight: .semibold),
                    .foregroundColor: ink,
                ]
                let s = initial.size(withAttributes: attrs)
                initial.draw(at: NSPoint(x: r.midX - s.width / 2, y: r.midY - s.height / 2), withAttributes: attrs)
            }
            ctx.restoreGState()

            // A ring on the face the file is headed for.
            if store.isDropping, store.dropTargetID == p.id {
                ctx.saveGState()
                ctx.setStrokeColor(ink.cgColor)
                ctx.setLineWidth(1.5)
                ctx.addPath(rounded(r.insetBy(dx: -0.9, dy: -0.9), radius + 0.9))
                ctx.strokePath()
                ctx.restoreGState()
            }

            // Slack presence, punched out of the corner: green when active, a ring when away.
            let c = NSPoint(x: r.maxX - 1, y: r.minY + 1)
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: NSRect(x: c.x - 4.5, y: c.y - 4.5, width: 9, height: 9))
            ctx.restoreGState()
            let dot = NSRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)
            if p.active {
                ctx.setFillColor(Theme.presenceNS.cgColor)
                ctx.fillEllipse(in: dot)
            } else {
                ctx.setStrokeColor(ink.withAlphaComponent(0.75).cgColor)
                ctx.setLineWidth(1.2)
                ctx.strokeEllipse(in: dot.insetBy(dx: 0.6, dy: 0.6))
            }
        }
        ctx.endTransparencyLayer()
    }

    /// Before anyone is pinned: two stacked rounded squares, the shape of what's coming.
    private func drawGlyph(_ ctx: CGContext) {
        let s: CGFloat = 11
        let y = ((bounds.height - s) / 2).rounded()
        let back = NSRect(x: bounds.midX - 1, y: y + 2, width: s, height: s)
        let front = NSRect(x: bounds.midX - s + 1, y: y - 1, width: s, height: s)
        let color = NSColor.labelColor
        ctx.setLineWidth(1.4)
        ctx.setStrokeColor(color.withAlphaComponent(0.9).cgColor)
        ctx.addPath(rounded(back.insetBy(dx: 0.7, dy: 0.7), 2.6))
        ctx.strokePath()
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.addPath(rounded(front.insetBy(dx: -1.5, dy: -1.5), 4))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setFillColor(color.cgColor)
        ctx.addPath(rounded(front, 2.6))
        ctx.fillPath()
    }

    private func aspectFill(_ image: NSSize, in r: NSRect) -> NSRect {
        guard image.width > 0, image.height > 0 else { return r }
        let scale = max(r.width / image.width, r.height / image.height)
        let w = image.width * scale, h = image.height * scale
        return NSRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }

    // MARK: Accessibility

    /// One VoiceOver button per face, "Mara Lenz, active", hung on the status item's button (its
    /// subviews aren't reachable otherwise). Pressing one opens the chat, like a click, and
    /// VO-Shift-M opens the right-click menu.
    func accessibilityFaces(in parent: NSView) -> [Any] {
        let people = store.people
        elements = elements.filter { id, _ in people.contains { $0.id == id } }
        return people.indices.map { i in
            let p = people[i]
            let element = elements[p.id] ?? FaceElement()
            elements[p.id] = element
            element.setAccessibilityRole(.button)
            element.setAccessibilityParent(parent)
            element.setAccessibilityFrameInParentSpace(convert(rect(i), to: parent))
            element.setAccessibilityLabel("\(p.fullName.isEmpty ? p.name : p.fullName), \(p.active ? "active" : "away")")
            element.press = { [weak self] in self?.store.openChat(p.id) }
            element.menu = { [weak self] in self?.showMenu() }
            return element
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { showMenu() }
    }

    override func mouseUp(with event: NSEvent) {
        guard !event.modifierFlags.contains(.control) else { return }
        hoverTask?.cancel()
        if let i = index(at: convert(event.locationInWindow, from: nil)) {
            store.openChat(store.people[i].id)
        } else {
            store.clickFaces()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hoverTask?.cancel()
        hoverTask = Task { [weak self] in
            // Long enough that sweeping past on the way to Control Center doesn't drop the area.
            try? await Task.sleep(for: .milliseconds(180))
            guard let self, !Task.isCancelled else { return }
            self.store.hoverOpen()
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoverTask?.cancel()
    }

    override func rightMouseDown(with event: NSEvent) {
        showMenu()
    }

    private func showMenu() {
        guard let menu = menuProvider?() else { return }
        hoverTask?.cancel()
        store.hide()
        // this view isn't flipped: y counts up from the bottom, so the menu goes just below the bar.
        // (bounds.height + 6 put it above the screen, invisible, and its event loop swallowed hover.)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self)
    }

    // MARK: Drop files on a face

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dragUpdate(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dragUpdate(sender) }

    private func dragUpdate(_ sender: NSDraggingInfo) -> NSDragOperation {
        // Same rule as the area: see Store.canDrop.
        guard store.canDrop, let i = nearest(convert(sender.draggingLocation, from: nil)) else { return [] }
        store.dragOverFaces(store.people[i].id)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        store.dragLeftFaces()
    }

    /// After a drop AppKit sends no draggingExited, so the drag state is reset here too.
    override func draggingEnded(_ sender: NSDraggingInfo) {
        store.dragLeftFaces()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let i = nearest(convert(sender.draggingLocation, from: nil)) else { return false }
        let id = store.people[i].id
        let (urls, promises) = Inbox.read(sender)
        guard !urls.isEmpty || !promises.isEmpty else { return false }
        store.dropped(on: id)
        if promises.isEmpty {
            store.upload(urls, to: id)
        } else {
            // a fresh screenshot and the like: the source app writes the file first
            let store = store
            Task { @MainActor in
                let files = urls + (await Inbox.receive(promises))
                store.upload(files, to: id)
            }
        }
        return true
    }
}

/// A face in the menu bar, as VoiceOver sees it. Accessibility calls arrive on the main thread.
private final class FaceElement: NSAccessibilityElement {
    var press: @MainActor () -> Void = {}
    var menu: @MainActor () -> Void = {}

    override func accessibilityPerformPress() -> Bool {
        let action = press
        MainActor.assumeIsolated { action() }
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        let action = menu
        MainActor.assumeIsolated { action() }
        return true
    }
}
