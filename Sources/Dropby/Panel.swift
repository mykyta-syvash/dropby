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
        // A click on the glass leaves the keyboard with the app you're in; only a text field takes it.
        becomesKeyOnlyIfNeeded = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// A menu bar app has no Edit menu, which is where ⌘V and friends normally come from.
    /// Route them to the focused field directly.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Only the modifiers that matter: Caps Lock (or Fn) mustn't stop ⌘V.
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.type == .keyDown, flags == .command || flags == [.command, .shift] {
            let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
            // The physical key stands in only when the layout doesn't type Latin letters: with
            // Russian on, ⌘V arrives as ⌘м. Otherwise the letter counts, or AZERTY's ⌘W, QWERTZ's ⌘Y
            // and Dvorak's ⌘K would be taken for ⌘Z and ⌘V.
            let key = typed.allSatisfy(\.isASCII) ? typed : Self.qwerty[event.keyCode] ?? ""
            let action: Selector? = switch key {
            case "v": #selector(NSText.paste(_:))
            case "c": #selector(NSText.copy(_:))
            case "x": #selector(NSText.cut(_:))
            case "a": #selector(NSText.selectAll(_:))
            case "z": flags.contains(.shift) ? Selector(("redo:")) : Selector(("undo:"))
            default: nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Where V, C, X, A and Z sit on a US keyboard.
    private static let qwerty: [UInt16: String] = [9: "v", 8: "c", 7: "x", 0: "a", 6: "z"]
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

        // The area never types. When it takes over from a setup screen, hand the keyboard back to
        // the app you were in: ordering out and back in is what makes AppKit let go of it.
        store.$screen
            .removeDuplicates()
            .sink { [weak self] screen in
                MainActor.assumeIsolated {
                    guard let self, screen == .area, self.panel.isKeyWindow else { return }
                    self.panel.orderOut(nil)
                    self.panel.orderFrontRegardless()
                }
            }
            .store(in: &bag)
    }

    /// Only setup screens opened on purpose take the keyboard. Not a drag, a hover, or launch.
    private var takesKeyboard: Bool {
        store.wantsKeyboard && store.screen != .area && !store.transient
    }

    private func open() {
        // With the item hidden (a full menu bar, or not allowed in it) there's nothing to drop
        // from. Don't show up in the corner of the screen instead.
        guard status?.anchor != nil else {
            Task { store.hide() }
            return
        }
        position()
        panel.orderFrontRegardless()
        if takesKeyboard { panel.makeKey() }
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
        if takesKeyboard, panel.isVisible { panel.makeKey() }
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
        guard store.visible, store.screen == .area, !store.isDropping, !store.holdsOpen,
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
                guard store.visible, !store.isDropping, !store.uploading, store.notice?.kind != .sending else { return }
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
