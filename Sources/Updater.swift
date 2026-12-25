import AppKit
import Security

/// Finds, downloads and installs new versions from GitHub. Only an app signed with TellyBeam's own certificate is ever installed.
enum Update {
    struct Release { let version: String, zip: URL }
    struct Ready { let version: String, app: URL }
    static let feed = URL(string: "https://github.com/tahmidxp96/tellybeam/releases/latest")!
    static let signer = "identifier \"local.tellybeam\" and certificate leaf = H\"a946cd71b7a993482a95825aa83f6287b4a274f7\""
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    static func newer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

    static func signed(_ app: URL) -> Bool {
        var code: SecStaticCode?, rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(signer as CFString, [], &rule) == errSecSuccess, let rule else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), rule) == errSecSuccess
    }

    /// The newest release, or nil when this version is up to date. The link leads to .../releases/tag/v2.11, which names the version.
    /// GitHub's API would say the same, but allows only 60 questions an hour from one address, and many homes share one.
    static func find(_ feed: URL = feed) async throws -> Release? {
        var r = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.httpMethod = "HEAD"; r.setValue("TellyBeam", forHTTPHeaderField: "User-Agent")
        let (_, answer) = try await URLSession.shared.data(for: r)
        guard (answer as? HTTPURLResponse)?.statusCode == 200, let page = answer.url, page.deletingLastPathComponent().lastPathComponent == "tag" else {
            throw CastError("GitHub did not answer as expected. Try again later.")
        }
        let tag = page.lastPathComponent, v = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard newer(v, than: version) else { return nil }
        return Release(version: v, zip: page.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("download/\(tag)/TellyBeam.zip"))
    }

    /// Downloads and unpacks a release, and checks that it is what it says.
    static func fetch(_ r: Release) async throws -> Ready {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TellyBeam-update-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let (file, answer) = try await URLSession.shared.download(from: r.zip)
            defer { try? FileManager.default.removeItem(at: file) }
            guard (answer as? HTTPURLResponse)?.statusCode == 200 else { throw CastError("The update could not be downloaded.") }
            try await run("/usr/bin/ditto", ["-x", "-k", file.path, dir.path])
            let app = dir.appendingPathComponent("TellyBeam.app")
            guard signed(app) else { throw CastError("The update was not signed by TellyBeam's maker, so it was not installed.") }
            let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")), v = info?["CFBundleShortVersionString"] as? String ?? ""
            guard v == r.version, newer(v, than: version) else { throw CastError("The update holds version \(v), not \(r.version).") }
            return Ready(version: v, app: app)
        } catch { try? FileManager.default.removeItem(at: dir); throw error }
    }

    /// Puts the new app where this one is, in one step: there is always a complete app in place. Throws when macOS does not allow it.
    static func install(_ r: Ready, over old: URL = Bundle.main.bundleURL) throws {
        guard !old.path.contains("/AppTranslocation/") else { throw CastError("macOS runs this copy from a temporary place.") }
        let side = old.deletingLastPathComponent().appendingPathComponent(".TellyBeam-update-\(getpid()).app")
        defer { try? FileManager.default.removeItem(at: side) }       // after the swap this is the old version
        try FileManager.default.copyItem(at: r.app, to: side)
        guard signed(side) else { throw CastError("The copy is damaged.") }
        guard renamex_np(side.path, old.path, UInt32(RENAME_SWAP)) == 0 else { throw CastError(String(cString: strerror(errno))) }
        guard signed(old) else { _ = renamex_np(side.path, old.path, UInt32(RENAME_SWAP)); throw CastError("The new app did not pass its check in place.") }
    }

    /// A disk image with the app beside the Applications folder, for moving it by hand.
    static func image(_ r: Ready) async throws -> URL {
        let dir = r.app.deletingLastPathComponent(), link = dir.appendingPathComponent("Applications")
        if !FileManager.default.fileExists(atPath: link.path) { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/Applications")) }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("TellyBeam \(r.version).dmg")
        try await run("/usr/bin/hdiutil", ["create", "-quiet", "-ov", "-format", "UDZO", "-volname", "TellyBeam \(r.version)", "-srcfolder", dir.path, out.path])
        return out
    }

    /// Opens the app again as soon as this process has ended.
    static func reopenAfterQuit() {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "n=0; while kill -0 \"$1\" 2>/dev/null && [ $n -lt 150 ]; do sleep 0.2; n=$((n+1)); done; exec /usr/bin/open \"$2\"", "sh", "\(getpid())", Bundle.main.bundlePath]
        try? p.run()
    }

    private static func run(_ tool: String, _ args: [String]) async throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        let code: Int32 = try await withCheckedThrowingContinuation { c in
            p.terminationHandler = { c.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { p.terminationHandler = nil; c.resume(throwing: error) }
        }
        guard code == 0 else { throw CastError("\(URL(fileURLWithPath: tool).lastPathComponent) failed with \(code).") }
    }

    /// For the checks: --self-update [--feed URL] does the whole update without a window. --image makes the disk image instead.
    static func commandLine(_ args: [String]) async -> Int32 {
        let from = args.firstIndex(of: "--feed").flatMap { $0 + 1 < args.count ? URL(string: args[$0 + 1]) : nil } ?? feed
        do {
            guard let r = try await find(from) else { print("up to date, \(version)"); return 0 }
            let ready = try await fetch(r)
            defer { try? FileManager.default.removeItem(at: ready.app.deletingLastPathComponent()) }
            print("ready \(ready.version)")
            if args.contains("--image") { print("image \(try await image(ready).path)"); return 0 }
            try install(ready); print("installed \(ready.version)"); return 0
        } catch { print("failed: \(error.localizedDescription)"); return 1 }
    }
}

@MainActor final class Updater: ObservableObject {
    @Published private(set) var ready: Update.Ready?
    @Published private(set) var busy = false
    @Published var automatic = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automatic, forKey: "autoUpdate"); if automatic { checkIfDue() } }
    }
    private let model: Model
    private var asked = "", timer: Timer?
    /// A copy someone built themselves is not replaced by the released one.
    private let official = Update.signed(Bundle.main.bundleURL)
    init(_ m: Model) { model = m }

    func start() {
        checkIfDue()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { self.checkIfDue() } }
    }

    private func checkIfDue() {
        guard automatic, official, ready == nil else { return }
        let last = UserDefaults.standard.object(forKey: "updateCheck") as? Date ?? .distantPast
        if abs(last.timeIntervalSinceNow) > 20 * 3600 { check(byHand: false) }
    }

    func check(byHand: Bool) {
        if ready != nil { return ask() }
        guard official else { if byHand, let u = URL(string: "https://github.com/tahmidxp96/tellybeam/releases/latest") { NSWorkspace.shared.open(u) }; return }
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let r = try await Update.find() else {
                    UserDefaults.standard.set(Date(), forKey: "updateCheck")
                    if byHand { say("TellyBeam is up to date", "Version \(Update.version) is the newest.") }
                    return
                }
                logLine("Update: downloading \(r.version)")
                ready = try await Update.fetch(r)
                logLine("Update: \(r.version) is ready")
                byHand ? ask() : askWhenFree()
            } catch {
                logLine("Update: \(error.localizedDescription)")
                if byHand { say("Couldn't get the update", error.localizedDescription) }
            }
        }
    }

    /// Asks once for each version, and never while casting. After that the window and the menus keep offering it.
    func askWhenFree() {
        guard let r = ready, asked != r.version, model.state == .idle else { return }
        ask()
    }

    func ask() {
        guard let r = ready else { return }
        asked = r.version
        let a = NSAlert()
        a.messageText = "TellyBeam \(r.version) is ready"
        a.informativeText = "TellyBeam closes, installs the update and opens again." + (model.state == .idle ? "" : " This stops casting.")
        a.addButton(withTitle: "Install and Reopen"); a.addButton(withTitle: "Later")
        NSApp.activate()
        if a.runModal() == .alertFirstButtonReturn { Task { await install() } }
    }

    private func install() async {
        guard let r = ready, !busy else { return }
        busy = true; defer { busy = false }
        await model.stop()
        do {
            try Update.install(r)
            logLine("Update: \(r.version) installed")
            Update.reopenAfterQuit()
            NSApp.terminate(nil)
        } catch {
            logLine("Update: could not replace the app, \(error.localizedDescription)")
            await byHand(r)
        }
    }

    /// macOS did not allow the swap, so the person moves the app, as with any download.
    private func byHand(_ r: Update.Ready) async {
        let a = NSAlert()
        a.messageText = "Move TellyBeam to Applications"
        a.informativeText = "macOS didn't let TellyBeam replace itself. A window opens next: drag TellyBeam onto Applications, choose Replace, then open TellyBeam again."
        a.addButton(withTitle: "Open and Quit"); a.addButton(withTitle: "Later")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        do {
            let image = try await Update.image(r)
            guard NSWorkspace.shared.open(image) else { throw CastError("The disk image did not open.") }
            NSApp.terminate(nil)
        } catch { say("Couldn't open the update", error.localizedDescription) }
    }

    private func say(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        NSApp.activate(); a.runModal()
    }
}
