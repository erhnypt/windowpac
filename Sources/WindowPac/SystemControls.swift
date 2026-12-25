import Cocoa
import CoreAudio

/// Volume (0…1) of the current output device.
enum SystemVolume {
    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// 'vmvc', kAudioHardwareServiceDeviceProperty_VirtualMainVolume: the same master volume the system slider uses.
    private static let mainVolume = AudioObjectPropertySelector(0x766D_7663)

    private static var device: AudioObjectID? {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr,
              id != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return id
    }

    /// nil when the device has no adjustable volume (e.g. many HDMI displays).
    static func get() -> Double? {
        guard let device else { return nil }
        var a = address(mainVolume)
        var settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(device, &a),
              AudioObjectIsPropertySettable(device, &a, &settable) == noErr, settable.boolValue else { return nil }
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &value) == noErr else { return nil }
        return Double(value)
    }

    static func set(_ level: Double) {
        guard let device else { return }
        var a = address(mainVolume)
        var value = Float32(level)
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    static func unmute() {
        guard let device else { return }
        var a = address(kAudioDevicePropertyMute)
        guard AudioObjectHasProperty(device, &a) else { return }
        var off = UInt32(0)
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
    }
}

/// Display brightness (0…1) through Apple's private DisplayServices framework; there is no public API. Works for the
/// built-in display and Apple displays, not for other monitors.
enum SystemBrightness {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getter: Get? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
        .map { unsafeBitCast($0, to: Get.self) }
    private static let setter: Set? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
        .map { unsafeBitCast($0, to: Set.self) }

    static func get(_ display: CGDirectDisplayID) -> Double? {
        var value: Float = 0
        guard let getter, getter(display, &value) == 0 else { return nil }
        return Double(value)
    }

    static func set(_ display: CGDirectDisplayID, _ level: Double) {
        _ = setter?(display, Float(level))
    }

    /// The display under the pointer if its brightness can be changed, otherwise the first one that can (built-in first).
    static func target(at point: CGPoint) -> CGDirectDisplayID? {
        var under = CGDirectDisplayID(0), n: UInt32 = 0
        if CGGetDisplaysWithPoint(point, 1, &under, &n) == .success, n > 0, get(under) != nil { return under }
        var all = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &all, &n) == .success else { return nil }
        let active = all.prefix(Int(n))
        return (active.filter { CGDisplayIsBuiltin($0) != 0 } + active.filter { CGDisplayIsBuiltin($0) == 0 })
            .first { get($0) != nil }
    }
}

/// Jumps back / forward in the video of the frontmost app by pressing its arrow keys, which is what practically every
/// player and video site understands.
enum VideoSeek {
    /// False while the cursor is in a text field, where arrow keys would move the caret instead.
    static func isPossible() -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return true }
        let element = ref as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.2)
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        return !["AXTextField", "AXTextArea", "AXComboBox"].contains(role as? String ?? "")
    }

    static func step(forward: Bool) {
        var flags: CGEventFlags = [.maskNumericPad, .maskSecondaryFn]   // what a real arrow key carries
        // VLC's own shortcut for a 10 second jump.
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "org.videolan.vlc" {
            flags.formUnion([.maskCommand, .maskAlternate])
        }
        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: forward ? 124 : 123, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }
}
