import CoreGraphics
import Foundation

/// Remembers when the Mac's screens last changed.
enum ScreenChanges {
    private static let lock = NSLock()
    private static var last = 0.0
    private static let watching: Void = {
        CGDisplayRegisterReconfigurationCallback({ _, _, _ in ScreenChanges.mark() }, nil)
    }()

    static func watch() { _ = watching }
    private static func mark() { lock.withLock { last = ProcessInfo.processInfo.systemUptime } }
    static var quietFor: Double { lock.withLock { ProcessInfo.processInfo.systemUptime - last } }

    /// Waits until nothing has changed for a while; macOS closes its sharing prompt whenever the screens change.
    static func settle(_ seconds: Double = 2) async throws {
        for _ in 0..<100 where quietFor < seconds { try await Task.sleep(nanoseconds: 100_000_000) }
    }
}

enum ExtraScreen {
    static let name = "TellyBeam TV"

    /// Adds the extra screen and waits until macOS has put it on the desktop and finished rearranging.
    static func add() async throws -> VirtualDisplay {
        ScreenChanges.watch()
        guard let v = VirtualDisplay(name: name) else { throw CastError("This version of macOS did not allow an extra screen.") }
        for _ in 0..<40 {
            if CGDisplayIsActive(v.displayID) != 0 {
                try await Task.sleep(nanoseconds: 500_000_000)
                try await ScreenChanges.settle(3)
                // macOS sometimes decides to mirror a screen it has seen before; make it a separate one.
                for _ in 0..<3 where CGDisplayIsInMirrorSet(v.displayID) != 0 {
                    separate(v.displayID)
                    try await Task.sleep(nanoseconds: 500_000_000)
                    try await ScreenChanges.settle()
                }
                guard CGDisplayIsInMirrorSet(v.displayID) == 0 else {
                    throw CastError("macOS keeps mirroring the second screen. In System Settings > Displays, set \"\(name)\" to Extended display.")
                }
                return v
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw CastError("macOS did not connect the extra screen.")
    }

    private static func separate(_ id: CGDirectDisplayID) {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success else { return }
        // Undo only the pairing with our own screen; leave any other mirroring alone.
        for d in ids.prefix(Int(n)) where CGDisplayMirrorsDisplay(d) == id || d == id && CGDisplayMirrorsDisplay(d) != kCGNullDirectDisplay {
            CGConfigureDisplayMirrorOfDisplay(c, d, kCGNullDirectDisplay)
        }
        CGCompleteDisplayConfiguration(c, .forSession)
    }
}
