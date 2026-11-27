import AppKit
import Combine
import SwiftUI

final class DropbyPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 360, height: 212),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        // No window shadow: the glass and the fading dot grid make a softer edge.
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// A menu bar app has no Edit menu, which is where ⌘V and friends normally come from.
    /// Route them to the focused field directly. Match the physical key too, so they work
    /// in any layout: with Russian on, ⌘V arrives as ⌘м.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .keyDown, flags == .command || flags == [.command, .shift] {
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let action: Selector? = switch (key, event.keyCode) {
            case ("v", _), (_, 9): #selector(NSText.paste(_:))
            case ("c", _), (_, 8): #selector(NSText.copy(_:))
            case ("x", _), (_, 7): #selector(NSText.cut(_:))
            case ("a", _), (_, 0): #selector(NSText.selectAll(_:))
            case ("z", _), (_, 6): flags.contains(.shift) ? Selector(("redo:")) : Selector(("undo:"))
            default: nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Shows the panel right under the status item, follows `Store.visible`,
/// and closes on a click elsewhere or Esc.
@MainActor
final class PanelController {
    let panel = DropbyPanel()
    private let store: Store
    private weak var status: StatusController?
    private var bag = Set<AnyCancellable>()
    private var monitors: [Any] = []
    private var watcher: Timer?
    private var outside = 0

    init(store: Store, status: StatusController) {
        self.store = store
        self.status = status
        let host = NSHostingView(rootView: PanelRoot().environmentObject(store))
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        store.$visible
            .removeDuplicates()
            .sink { [weak self] visible in
                MainActor.assumeIsolated { visible ? self?.open() : self?.close() }
            }
            .store(in: &bag)

        // The area grows with the number of people; setup screens are taller.
        store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.store.visible, self.panel.frame.size != self.store.panelSize else { return }
                    self.position()
                }
            }
            .store(in: &bag)
    }

    private func open() {
        position()
        panel.orderFrontRegardless()
        // Only the setup screens need typing. A drag shouldn't steal the keyboard.
        if store.screen != .area && !store.transient { panel.makeKey() }
        installMonitors()
        startWatcher()
    }

    private func close() {
        removeMonitors()
        watcher?.invalidate()
        watcher = nil
        Task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !store.visible else { return }
            panel.orderOut(nil)
        }
    }

    private func position() {
        guard let anchor = status?.anchor else { return }
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens[0]
        let size = store.panelSize
        var x = (anchor.midX - size.width / 2).rounded()
        x = min(max(x, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
        let y = anchor.minY - 6 - size.height
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        if store.screen != .area, !store.transient, panel.isVisible { panel.makeKey() }
    }

    /// The area stays while the pointer is on the faces, the panel, or the gap between them,
    /// and folds away a moment after it leaves. Setup screens stay until a click elsewhere.
    private func startWatcher() {
        watcher?.invalidate()
        outside = 0
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHover() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watcher = timer
    }

    private func checkHover() {
        guard store.visible, store.screen == .area, !store.isDropping, store.notice?.kind != .sending,
              let anchor = status?.anchor else {
            outside = 0
            return
        }
        let mouse = NSEvent.mouseLocation
        let frame = panel.frame
        let left = min(anchor.minX, frame.minX), right = max(anchor.maxX, frame.maxX)
        let bridge = NSRect(x: left, y: frame.maxY - 2, width: right - left, height: anchor.minY - frame.maxY + 4)
        let inside = anchor.insetBy(dx: -4, dy: -4).contains(mouse)
            || frame.insetBy(dx: -8, dy: -8).contains(mouse)
            || bridge.contains(mouse)
        outside = inside ? 0 : outside + 1
        if outside >= 3 { store.hide() }
    }

    private func installMonitors() {
        guard monitors.isEmpty else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { _ in
            MainActor.assumeIsolated {
                let store = Store.shared
                guard store.visible, !store.isDropping, store.notice?.kind != .sending else { return }
                store.hide()
            }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            // Escape in the panel closes it; every other key goes on as usual.
            let escape = MainActor.assumeIsolated { event.keyCode == 53 && event.window === self?.panel }
            guard escape else { return event }
            MainActor.assumeIsolated { Store.shared.escape() }
            return nil
        }) {
            monitors.append(local)
        }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }
}
