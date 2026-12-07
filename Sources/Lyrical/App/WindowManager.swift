import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class WindowManager {
    static let shared = WindowManager()

    private(set) var isFloatingVisible = false
    private(set) var isFullScreenVisible = false

    @ObservationIgnored private var panel: FloatingPanel?
    @ObservationIgnored private var fullScreen: FullScreenWindow?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var panelKeyMonitor: Any?
    /// The floating size the panel's frame currently reflects.
    @ObservationIgnored private var appliedFloatingScale: Double?

    /// Why the visualizer can't run (no permission), if it can't.
    private(set) var visualizerMessage: String?
    @ObservationIgnored private var visualizerWanted = false

    private var model: NowPlayingModel { .shared }

    // MARK: - Floating lyrics

    func setFloating(_ visible: Bool) {
        UserDefaults.standard.set(visible, forKey: Prefs.floatingVisible)
        isFloatingVisible = visible
        if visible {
            guard !isFullScreenVisible else { return }
            let panel = self.panel ?? makePanel()
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.25; panel.animator().alphaValue = 1 }
        } else if let panel {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; panel.animator().alphaValue = 0 }) {
                Task { @MainActor in if !self.isFloatingVisible { panel.orderOut(nil) } }
            }
        }
    }

    func applyLock(_ locked: Bool) {
        panel?.ignoresMouseEvents = locked
    }

    /// Recomputes the floating panel's minimum size from the current text size,
    /// line count and artwork settings, growing the panel if it no longer fits.
    func updatePanelSizeLimits() {
        guard let panel else { return }
        let defaults = UserDefaults.standard
        let minimum = FloatingMetrics.minimumSize(
            fontScale: defaults.double(forKey: Prefs.fontScale),
            rows: defaults.bool(forKey: Prefs.showNextLine) ? 3 : 1,
            showArtwork: defaults.bool(forKey: Prefs.showArtwork))
        panel.applyMinimumSize(minimum)
    }

    // MARK: - Size

    /// Sets the floating lyrics size; the panel grows or shrinks with it.
    func setFloatingScale(_ value: Double) {
        let range = Prefs.floatingScaleRange
        UserDefaults.standard.set(min(max(value, range.lowerBound), range.upperBound), forKey: Prefs.fontScale)
        floatingScaleChanged()
    }

    /// Resizes the panel in proportion to a size change, keeping its top-left
    /// corner in place. Safe to call more than once for the same change.
    func floatingScaleChanged() {
        let scale = UserDefaults.standard.double(forKey: Prefs.fontScale)
        if let panel, let applied = appliedFloatingScale, abs(scale / applied - 1) > 0.001 {
            panel.scaleFrame(by: scale / applied)
        }
        appliedFloatingScale = scale
        updatePanelSizeLimits()
    }

    func setFullScreenZoom(_ value: Double) {
        let range = Prefs.fullscreenZoomRange
        UserDefaults.standard.set(min(max(value, range.lowerBound), range.upperBound), forKey: Prefs.fullscreenZoom)
    }

    /// ⌘+ / ⌘− / ⌘0 → a new size from the current one, or nil for other keys.
    private static func zoomed(_ current: Double, by event: NSEvent) -> Double? {
        guard event.modifierFlags.intersection([.command, .option, .control]) == .command else { return nil }
        switch event.charactersIgnoringModifiers {
        case "=", "+": return (current + 0.1).rounded(toPlaces: 2)
        case "-", "_": return (current - 0.1).rounded(toPlaces: 2)
        case "0": return 1
        default: return nil
        }
    }

    // MARK: - Visualizer

    func setVisualizer(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Prefs.visualizer)
        syncVisualizer()
    }

    /// Captures audio only while full screen shows the visualizer or a browser does.
    func syncVisualizer() {
        let wanted = (isFullScreenVisible && UserDefaults.standard.bool(forKey: Prefs.visualizer))
            || LyricStream.shared.spectrumViewers > 0
        guard wanted != visualizerWanted else { return }
        visualizerWanted = wanted
        let analyzer = SpectrumAnalyzer.shared
        guard wanted else {
            analyzer.stop()
            return
        }
        Task {
            let message = await analyzer.start()
            guard self.visualizerWanted else {
                analyzer.stop()
                return
            }
            self.visualizerMessage = message
            if let message {
                self.visualizerWanted = false
                LyricStream.shared.publish(event: "spectrum-unavailable", json: LyricStream.jsonString(message))
            }
        }
    }

    /// Capture ended on its own (the permission was revoked, for example).
    func visualizerStopped() {
        visualizerWanted = false
    }

    private func makePanel() -> FloatingPanel {
        let root = FloatingLyricsView()
            .environment(model)
            .environment(self)
        let panel = FloatingPanel(content: root)
        panel.ignoresMouseEvents = UserDefaults.standard.bool(forKey: Prefs.panelLocked)
        self.panel = panel
        appliedFloatingScale = UserDefaults.standard.double(forKey: Prefs.fontScale)
        updatePanelSizeLimits()
        panelKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel,
                  let size = Self.zoomed(UserDefaults.standard.double(forKey: Prefs.fontScale), by: event)
            else { return event }
            self.setFloatingScale(size)
            return nil
        }
        return panel
    }

    // MARK: - Full screen

    func showFullScreen() {
        if let fullScreen {
            fullScreen.makeKeyAndOrderFront(nil)
            return
        }
        let screen = panel?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let root = FullScreenLyricsView(onClose: { [weak self] in self?.hideFullScreen() })
            .environment(model)
            .environment(self)
        let window = FullScreenWindow(screen: screen, content: root)
        window.alphaValue = 0

        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isFullScreenVisible else { return event }
            switch event.keyCode {
            case 53: self.hideFullScreen(); return nil              // esc
            case 49: self.model.togglePlayPause(); return nil       // space
            case 124 where event.modifierFlags.contains(.command): self.model.next(); return nil
            case 123 where event.modifierFlags.contains(.command): self.model.previous(); return nil
            case 9 where event.modifierFlags.intersection([.command, .option, .control]).isEmpty:  // V
                self.setVisualizer(!UserDefaults.standard.bool(forKey: Prefs.visualizer))
                return nil
            default:
                if let zoom = Self.zoomed(UserDefaults.standard.double(forKey: Prefs.fullscreenZoom), by: event) {
                    self.setFullScreenZoom(zoom)
                    return nil
                }
                return event
            }
        }

        fullScreen = window
        isFullScreenVisible = true
        panel?.orderOut(nil)
        syncVisualizer()
    }

    func hideFullScreen() {
        guard let window = fullScreen else { return }
        fullScreen = nil
        isFullScreenVisible = false
        syncVisualizer()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        NSCursor.unhide()

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.3
            window.animator().alphaValue = 0
        }) {
            Task { @MainActor in
                window.orderOut(nil)
                NSApp.presentationOptions = []
                if self.isFloatingVisible { self.setFloating(true) }
            }
        }
    }

    func toggleFullScreen() {
        isFullScreenVisible ? hideFullScreen() : showFullScreen()
    }
}

/// A borderless, non-activating panel that floats over every Space —
/// including other apps' full-screen Spaces — without stealing focus.
final class FloatingPanel: NSPanel {
    init(content: some View) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 180),
            styleMask: [.borderless, .nonactivatingPanel, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        maxSize = NSSize(width: 1600, height: 600)

        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        contentView = host

        if !setFrameUsingName("LyricalFloatingPanel"), let screen = NSScreen.main {
            let visible = screen.visibleFrame
            setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.minY + 72))
        }
        setFrameAutosaveName("LyricalFloatingPanel")
    }

    func applyMinimumSize(_ minimum: NSSize) {
        minSize = minimum
        contentMinSize = minimum
        guard frame.width < minimum.width || frame.height < minimum.height else { return }
        // Grow downward from the top edge so the panel doesn't jump off its spot.
        var grown = frame
        grown.size.width = max(frame.width, minimum.width)
        grown.size.height = max(frame.height, minimum.height)
        grown.origin.y = frame.maxY - grown.height
        setFrame(grown, display: true, animate: isVisible)
    }

    /// Scales the panel about its top-left corner, within the screen and size limits.
    func scaleFrame(by ratio: Double) {
        var scaled = frame
        scaled.size.width = min(max(frame.width * ratio, minSize.width), maxSize.width)
        scaled.size.height = min(max(frame.height * ratio, minSize.height), maxSize.height)
        scaled.origin.y = frame.maxY - scaled.height
        if let visible = screen?.visibleFrame {
            scaled.origin.x = min(scaled.origin.x, visible.maxX - scaled.width)
            scaled.origin.y = max(scaled.origin.y, visible.minY)
        }
        setFrame(scaled, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class FullScreenWindow: NSWindow {
    init(screen: NSScreen, content: some View) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        setFrame(screen.frame, display: false)
        level = .statusBar
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        backgroundColor = .black
        isOpaque = true
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: content)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10, Double(places))
        return (self * factor).rounded() / factor
    }
}
