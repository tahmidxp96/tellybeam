import CoreAudio
import Foundation

/// Mutes the Mac's own speaker while the TV plays the sound. The captured copy is taken before the mute.
@MainActor enum MacSound {
    private static let key = "mutedOutput"      // kept on disk, so a crash cannot leave the Mac muted
    private static var mine: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// False when this output has no mute, as with some HDMI displays.
    @discardableResult static func mute() -> Bool {
        guard mine == nil else { return true }
        guard let d = defaultOutput(), let id = uid(d), let on = muted(d) else { return false }
        if on { return true }       // already muted by the person: leave it, now and later
        mine = id
        if !set(d, true) { mine = nil; return false }
        return true
    }

    static func restore() {
        guard let id = mine else { return }
        mine = nil
        if let d = devices().first(where: { uid($0) == id }) { _ = set(d, false) }
    }

    private static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func devices() -> [AudioObjectID] {
        var a = address(kAudioHardwarePropertyDevices), n: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &n) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(n) / MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(sys, &a, 0, nil, &n, &ids) == noErr ? ids : []
    }

    private static func defaultOutput() -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice), id = AudioObjectID(0), n = UInt32(MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &n, &id) == noErr && id != 0 ? id : nil
    }

    private static func uid(_ d: AudioObjectID) -> String? {
        var a = address(kAudioDevicePropertyDeviceUID), s: Unmanaged<CFString>?, n = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        return AudioObjectGetPropertyData(d, &a, 0, nil, &n, &s) == noErr ? s?.takeRetainedValue() as String? : nil
    }

    private static func muted(_ d: AudioObjectID) -> Bool? {
        var a = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput), v: UInt32 = 0, n: UInt32 = 4
        return AudioObjectGetPropertyData(d, &a, 0, nil, &n, &v) == noErr ? v != 0 : nil
    }

    private static func set(_ d: AudioObjectID, _ on: Bool) -> Bool {
        var a = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput), v: UInt32 = on ? 1 : 0
        return AudioObjectSetPropertyData(d, &a, 0, nil, 4, &v) == noErr
    }
}
