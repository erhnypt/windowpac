import Cocoa
import IOKit

/// Raw finger positions of all connected trackpads. AppKit only reports touches to the focused app's own views, so
/// this uses Apple's private MultitouchSupport framework, loaded at runtime: if it ever disappears, the feature is
/// simply off.
final class Multitouch {
    static let shared = Multitouch()

    struct Device {
        let id: Int
        let width: Double, height: Double   // mm
    }

    /// Both are called on the main thread.
    var onDevicesChanged: (([Device]) -> Void)?
    var onFrame: ((Int, [TrackpadTouch], Double) -> Void)?

    private typealias Ref = UnsafeMutableRawPointer
    private typealias FrameCallback = @convention(c) (Ref?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias Register = @convention(c) (Ref, FrameCallback) -> Void
    private typealias Start = @convention(c) (Ref, Int32) -> Int32
    private typealias Stop = @convention(c) (Ref) -> Int32
    private typealias Dimensions = @convention(c) (Ref, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32

    private struct API {
        let createList: CreateList
        let register: Register, unregister: Register
        let start: Start
        let stop: Stop
        let dimensions: Dimensions

        init?() {
            guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY),
                  let list = dlsym(h, "MTDeviceCreateList"),
                  let reg = dlsym(h, "MTRegisterContactFrameCallback"),
                  let unreg = dlsym(h, "MTUnregisterContactFrameCallback"),
                  let start = dlsym(h, "MTDeviceStart"),
                  let stop = dlsym(h, "MTDeviceStop"),
                  let dim = dlsym(h, "MTDeviceGetSensorSurfaceDimensions") else { return nil }
            createList = unsafeBitCast(list, to: CreateList.self)
            register = unsafeBitCast(reg, to: Register.self)
            unregister = unsafeBitCast(unreg, to: Register.self)
            self.start = unsafeBitCast(start, to: Start.self)
            self.stop = unsafeBitCast(stop, to: Stop.self)
            dimensions = unsafeBitCast(dim, to: Dimensions.self)
        }
    }

    /// Byte offsets inside the framework's 96-byte touch record.
    private enum Layout { static let size = 96, id = 16, state = 20, x = 32, y = 36 }

    private static let callback: FrameCallback = { dev, data, count, time, _ in
        guard let dev else { return 0 }
        var touches: [TrackpadTouch] = []
        if let data {
            for i in 0..<Int(count) {
                let p = data + i * Layout.size
                // 4 = finger just landed, 5 = touching; the other states are hovering or leaving.
                let state = p.load(fromByteOffset: Layout.state, as: Int32.self)
                guard state == 4 || state == 5 else { continue }
                touches.append(TrackpadTouch(id: Int(p.load(fromByteOffset: Layout.id, as: Int32.self)),
                                             x: Double(p.load(fromByteOffset: Layout.x, as: Float.self)),
                                             y: Double(p.load(fromByteOffset: Layout.y, as: Float.self))))
            }
        }
        let id = Int(bitPattern: dev)
        DispatchQueue.main.async { Multitouch.shared.deliver(id, touches, time) }
        return 0
    }

    private lazy var api = API()
    private var list: CFArray?          // keeps the device references alive
    private var running: [Ref] = []
    private var enabled = false
    private var restart: DispatchWorkItem?
    private var observing = false

    func start() {
        guard !enabled else { return }
        enabled = true
        observe()
        open()
    }

    func stop() {
        guard enabled else { return }
        enabled = false
        restart?.cancel()
        close()
    }

    private func deliver(_ id: Int, _ touches: [TrackpadTouch], _ time: Double) {
        guard running.contains(where: { Int(bitPattern: $0) == id }) else { return }
        onFrame?(id, touches, time)
    }

    private func open() {
        guard let api, let found = api.createList()?.takeRetainedValue() else { return }
        list = found
        var devices: [Device] = []
        for i in 0..<CFArrayGetCount(found) {
            guard let raw = CFArrayGetValueAtIndex(found, i) else { continue }
            let dev = Ref(mutating: raw)
            var w: Int32 = 0, h: Int32 = 0   // 1/100 mm
            _ = api.dimensions(dev, &w, &h)
            // Trackpads are wider than tall. This skips the Magic Mouse (taller than wide) and the Touch Bar.
            guard h > 0, w > h, w < h * 3 else { continue }
            api.register(dev, Self.callback)
            _ = api.start(dev, 0)
            running.append(dev)
            devices.append(Device(id: Int(bitPattern: dev), width: Double(w) / 100, height: Double(h) / 100))
        }
        onDevicesChanged?(devices)
    }

    private func close() {
        if let api {
            for dev in running {
                api.unregister(dev, Self.callback)
                _ = api.stop(dev)
            }
        }
        running = []
        list = nil
        onDevicesChanged?([])
    }

    /// The callbacks go silent after sleep, and a Magic Trackpad can connect at any time: reopen in both cases.
    private func observe() {
        guard !observing else { return }
        observing = true
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in self?.scheduleRestart() }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, .main)
        var iterator: io_iterator_t = 0
        let added: IOServiceMatchingCallback = { _, it in
            Multitouch.drain(it)
            Multitouch.shared.scheduleRestart()
        }
        if IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("AppleMultitouchDevice"),
                                            added, nil, &iterator) == KERN_SUCCESS {
            Self.drain(iterator)   // arms the notification
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }

    private func scheduleRestart() {
        restart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.enabled else { return }
            self.close()
            self.open()
        }
        restart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)   // give the driver time to settle
    }
}
