import Cocoa
import SwiftUI

/// Trackpad edge gestures: left / right edge = volume, top = brightness (hold = screen light off), bottom = video seek.
final class TrackpadEdges {
    private let hud = EdgeHUD()
    private var recognizers: [Int: EdgeRecognizer] = [:]
    private var activeDevice: Int?
    private var watchdog: Timer?
    private var lastFrame = Date.distantPast

    // Current slide
    private var pointer: CGPoint?                 // where the pointer was when the finger landed
    private var pointerLocked = false
    private var level: Double?                    // volume or brightness; nil = not adjustable
    private var display: CGDirectDisplayID?
    private var canSeek = false
    private var seekTravel = 0.0
    private var seekSteps = 0
    private var lastSeek = Date.distantPast

    /// Screen light switched off by holding the top edge.
    private var dark: (display: CGDirectDisplayID, level: Double, fingerLifted: Bool)?

    private let gain = 1.2            // a bit more than 80 % of the trackpad covers the whole range
    private let seekStep = 0.06       // fraction of the trackpad width per arrow key press
    private let minBrightness = 0.03  // sliding never turns the screen black, only holding does

    init() {
        Multitouch.shared.onDevicesChanged = { [weak self] devices in
            guard let self else { return }
            self.finish()
            self.recognizers = Dictionary(uniqueKeysWithValues: devices.map {
                ($0.id, EdgeRecognizer(width: $0.width, height: $0.height))
            })
            self.configure()
        }
        Multitouch.shared.onFrame = { [weak self] id, touches, time in self?.frame(id, touches, time) }
    }

    func apply() {
        configure()
        if Settings.trackpadEdgesEnabled { Multitouch.shared.start() } else { stop() }
    }

    func stop() {
        Multitouch.shared.stop()
        finish()
        lightOn()
    }

    private func configure() {
        var edges: Set<TrackpadEdge> = []
        if Settings.trackpadVolume { edges.formUnion([.left, .right]) }
        if Settings.trackpadBrightness { edges.insert(.top) }
        if Settings.trackpadSeek { edges.insert(.bottom) }
        for r in recognizers.values {
            r.edges = edges
            r.stripWidth = Double(Settings.trackpadStripWidth)
        }
    }

    // MARK: Input

    private func frame(_ id: Int, _ touches: [TrackpadTouch], _ time: Double) {
        guard let r = recognizers[id], activeDevice == nil || activeDevice == id else { return }
        lastFrame = Date()

        if let d = dark {
            if touches.isEmpty {
                dark?.fingerLifted = true
            } else if d.fingerLifted {
                // Like a phone: any touch brings the light back.
                lightOn()
                _ = r.cancel()
                return
            }
        }

        // Clicking and dragging near an edge is not a gesture.
        let events = !touches.isEmpty && CGEventSource.buttonState(.combinedSessionState, button: .left)
            ? r.cancel() : r.feed(touches, time: time)
        for e in events { handle(e, id, r) }
        if pointerLocked { holdPointer() }
    }

    private func handle(_ event: EdgeEvent, _ id: Int, _ r: EdgeRecognizer) {
        switch event {
        case .touched:
            // A palm brushing the trackpad while typing. (Arrow keys we sent ourselves don't count.)
            if CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 0.4,
               Date().timeIntervalSince(lastSeek) > 0.6 {
                _ = r.cancel()
                return
            }
            pointer = CGEvent(source: nil)?.location
        case .began(let edge):
            activeDevice = id
            begin(edge)
        case .slid(let edge, let delta):
            slide(edge, delta)
        case .heldTop:
            lightOff()
        case .ended:
            finish()
        }
    }

    // MARK: Slides

    private func begin(_ edge: TrackpadEdge) {
        lockPointer()
        switch edge {
        case .left, .right:
            level = SystemVolume.get()
            if let level { hud.show(.volume(level)) } else { hud.show(.message(L.t("This output has no volume control"))) }
        case .top:
            display = pointer.flatMap(SystemBrightness.target(at:))
            level = display.flatMap(SystemBrightness.get)
            if let level { hud.show(.brightness(level)) } else { hud.show(.message(L.t("This display's brightness can't be changed"))) }
        case .bottom:
            seekTravel = 0; seekSteps = 0
            canSeek = VideoSeek.isPossible()
            hud.show(canSeek ? .seek(0) : .message(L.t("Click the video first")))
        }
    }

    private func slide(_ edge: TrackpadEdge, _ delta: Double) {
        switch edge {
        case .left, .right:
            guard let old = level else { return }
            let new = min(max(old + delta * gain, 0), 1)
            level = new
            SystemVolume.set(new)
            if new > old { SystemVolume.unmute() }
            hud.show(.volume(new))
        case .top:
            guard let old = level, let display else { return }
            let new = min(max(old + delta * gain, minBrightness), 1)
            level = new
            SystemBrightness.set(display, new)
            hud.show(.brightness(new))
        case .bottom:
            guard canSeek else { return }
            seekTravel += delta
            while abs(seekTravel) >= seekStep {
                let forward = seekTravel > 0
                seekTravel -= forward ? seekStep : -seekStep
                seekSteps += forward ? 1 : -1
                lastSeek = Date()
                VideoSeek.step(forward: forward)
                hud.show(.seek(seekSteps))
            }
        }
    }

    private func finish() {
        activeDevice = nil
        level = nil
        display = nil
        unlockPointer()
    }

    // MARK: Pointer

    /// The finger also moves the pointer; keep it where it was during a slide.
    private func lockPointer() {
        guard !pointerLocked, pointer != nil else { return }
        pointerLocked = true
        CGAssociateMouseAndMouseCursorPosition(0)
        holdPointer()
        // Never leave the pointer frozen if the trackpad disconnects in the middle of a slide.
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, Date().timeIntervalSince(self.lastFrame) > 1 else { return }
            self.recognizers.values.forEach { _ = $0.cancel() }
            self.finish()
        }
    }

    private func holdPointer() {
        guard let p = pointer, let now = CGEvent(source: nil)?.location, hypot(now.x - p.x, now.y - p.y) > 0.5 else { return }
        CGWarpMouseCursorPosition(p)
    }

    private func unlockPointer() {
        watchdog?.invalidate(); watchdog = nil
        guard pointerLocked else { return }
        pointerLocked = false
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    // MARK: Screen light

    private func lightOff() {
        guard dark == nil, let p = pointer, let d = SystemBrightness.target(at: p), let now = SystemBrightness.get(d) else { return }
        dark = (d, max(now, minBrightness), false)
        SystemBrightness.set(d, 0)
    }

    private func lightOn() {
        guard let d = dark else { return }
        dark = nil
        // Leave it alone if the brightness keys were used in the meantime.
        if let now = SystemBrightness.get(d.display), now < 0.01 { SystemBrightness.set(d.display, d.level) }
    }
}

// MARK: - On-screen display

private enum EdgeHUDContent {
    case volume(Double), brightness(Double), seek(Int), message(String)
}

private final class EdgeHUDModel: ObservableObject {
    @Published var content = EdgeHUDContent.volume(0)
}

private final class EdgeHUD {
    private let model = EdgeHUDModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private let size = CGSize(width: 260, height: 52)

    func show(_ content: EdgeHUDContent) {
        model.content = content
        let p = panel ?? makePanel()
        panel = p
        if !p.isVisible {
            let mouse = NSEvent.mouseLocation
            let f = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.frame ?? .zero
            p.setFrameOrigin(CGPoint(x: f.midX - size.width / 2, y: f.minY + f.height * 0.12))
            p.orderFrontRegardless()
        }
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: EdgeHUDView(model: model).frame(width: size.width, height: size.height))
        return p
    }
}

private struct EdgeHUDView: View {
    @ObservedObject var model: EdgeHUDModel

    var body: some View {
        HStack(spacing: 12) {
            switch model.content {
            case .volume(let v):
                bar(v <= 0 ? "speaker.slash.fill" : v < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.3.fill", v)
            case .brightness(let v):
                bar(v < 0.5 ? "sun.min.fill" : "sun.max.fill", v)
            case .seek(let n):
                Image(systemName: "backward.fill").opacity(n < 0 ? 1 : 0.3)
                Text(n == 0 ? "–" : "×\(abs(n))").font(.title3.monospacedDigit()).frame(width: 60)
                Image(systemName: "forward.fill").opacity(n > 0 ? 1 : 0.3)
            case .message(let text):
                Text(text).font(.callout).multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private func bar(_ symbol: String, _ value: Double) -> some View {
        Image(systemName: symbol).frame(width: 24)
        ProgressView(value: min(max(value, 0), 1))
        Text("\(Int((value * 100).rounded()))").font(.callout.monospacedDigit()).frame(width: 30, alignment: .trailing)
    }
}
