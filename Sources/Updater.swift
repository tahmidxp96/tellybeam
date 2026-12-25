import AppKit
import CryptoKit
import Security

/// The copy of TellyBeam that this one replaces. After an update it can still be closing, or macOS still lists it for a moment: that is no reason to ask anybody.
enum OldSelf {
    static func alive(_ a: NSRunningApplication) -> Bool { !a.isTerminated && (kill(a.processIdentifier, 0) == 0 || errno == EPERM) }
    /// Other copies that are really open.
    @MainActor static func others() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0 != .current && alive($0) }
    }
    /// Closes, without a question, the copy that ran from this same place or that said it would open this one. macOS never opens the same app twice by itself.
    @MainActor static func close(_ args: [String]) {
        let pid = args.firstIndex(of: "--replaces").flatMap { $0 + 1 < args.count ? pid_t(args[$0 + 1]) : nil }, here = Bundle.main.bundleURL.standardizedFileURL.path
        let old = others().filter { $0.processIdentifier == pid || $0.bundleURL?.standardizedFileURL.path == here }
        guard !old.isEmpty else { return }
        func wait(_ s: Double) { let end = Date(timeIntervalSinceNow: s); while old.contains(where: alive), Date() < end { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) } }
        old.forEach { $0.terminate() }; wait(10)
        for a in old where alive(a) { logLine("Update: the old version did not close, so it was ended"); a.forceTerminate() }
        wait(3)
    }
}

/// Finds new versions on GitHub and installs them after a click. What is trusted is the GitHub release: the download has to match
/// the checksum published beside it. No key is needed, so nothing is lost with this Mac's certificate.
enum Update {
    struct Release { let version: String, page: URL }
    struct Ready { let version: String, app: URL }
    static let feed = URL(string: "https://github.com/tahmidxp96/tellybeam/releases/latest")!
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    static func newer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

    /// The newest release, or nil when this version is up to date. The link leads to .../releases/tag/v2.12, which names the version.
    /// GitHub's API would say the same, but allows only 60 questions an hour from one address, and many homes share one.
    static func find(_ feed: URL = feed) async throws -> Release? {
        var r = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.httpMethod = "HEAD"; r.setValue("TellyBeam", forHTTPHeaderField: "User-Agent")
        let (_, answer) = try await URLSession.shared.data(for: r)
        guard (answer as? HTTPURLResponse)?.statusCode == 200, let page = answer.url, page.deletingLastPathComponent().lastPathComponent == "tag",
              page.scheme == feed.scheme, page.host == feed.host else {
            throw CastError("GitHub did not answer as expected. Try again later.")
        }
        let tag = page.lastPathComponent, v = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return newer(v, than: version) ? Release(version: v, page: page) : nil
    }

    /// Downloads and unpacks a release, and checks that it is complete and what it says.
    static func fetch(_ r: Release) async throws -> Ready {
        let from = r.page.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("download/\(r.page.lastPathComponent)")
        async let zip = get(from.appendingPathComponent("TellyBeam.zip"), most: 200_000_000)
        async let list = get(from.appendingPathComponent("TellyBeam.zip.sha256"), most: 10_000)
        let (data, sums) = try await (zip, list)
        let wanted = String(decoding: sums, as: UTF8.self).split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() } ?? ""
        guard wanted.count == 64, wanted == SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() else {
            throw CastError("The download doesn't match its checksum on GitHub, so it was not installed. Try again later.")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TellyBeam-update-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = dir.appendingPathComponent("update.zip"), app = dir.appendingPathComponent("new/TellyBeam.app")
            try data.write(to: file)
            try await run("/usr/bin/ditto", ["-x", "-k", file.path, dir.appendingPathComponent("new").path])
            guard intact(app) else { throw CastError("The update is damaged, so it was not installed.") }
            let v = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String ?? "?"
            guard v == r.version, newer(v, than: version) else { throw CastError("The update holds version \(v), not \(r.version), so it was not installed.") }
            return Ready(version: v, app: app)
        } catch { try? FileManager.default.removeItem(at: dir); throw error }
    }

    private static func get(_ u: URL, most: Int64) async throws -> Data {
        let (file, answer) = try await URLSession.shared.download(for: URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60))
        defer { try? FileManager.default.removeItem(at: file) }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
        guard (answer as? HTTPURLResponse)?.statusCode == 200, size > 0, size <= most else { throw CastError("The update could not be downloaded.") }
        return try Data(contentsOf: file)
    }

    /// Every file of the app is as it was signed, whoever signed it, and it is TellyBeam.
    private static func intact(_ app: URL) -> Bool { passes(app, "identifier \"local.tellybeam\"") }
    private static func passes(_ app: URL, _ rule: String) -> Bool {
        var r: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &r) == errSecSuccess, let r else { return false }
        return passes(app, r)
    }
    private static func passes(_ app: URL, _ rule: SecRequirement) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), rule) == errSecSuccess
    }
    /// macOS keeps the Screen Recording permission only while the signer stays the same.
    static func keepsPermission(_ r: Ready) -> Bool {
        var me: SecStaticCode?, rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &me) == errSecSuccess, let me,
              SecCodeCopyDesignatedRequirement(me, [], &rule) == errSecSuccess, let rule else { return false }
        return passes(r.app, rule)
    }

    /// Why this copy cannot replace itself, or nil. A copy opened straight from the disk image or Downloads runs from a read-only place.
    static func blocked(_ app: URL = Bundle.main.bundleURL) -> String? {
        if app.path.contains("/AppTranslocation/") || app.path.hasPrefix("/Volumes/") { return "Move TellyBeam to Applications first, then open it from there." }
        return FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) ? nil : "This account may not change the folder TellyBeam is in."
    }

    /// Puts the new app where this one is, in one step: there is always a complete app in place. Throws when macOS does not allow it.
    static func install(_ r: Ready, over old: URL = Bundle.main.bundleURL) throws {
        if let why = blocked(old) { throw CastError(why) }
        let side = old.deletingLastPathComponent().appendingPathComponent(".TellyBeam-update-\(getpid()).app")
        defer { try? FileManager.default.removeItem(at: side) }       // after the swap this is the old version
        try? FileManager.default.removeItem(at: side)
        try FileManager.default.copyItem(at: r.app, to: side)
        guard intact(side) else { throw CastError("The copy is damaged.") }
        guard renamex_np(side.path, old.path, UInt32(RENAME_SWAP)) == 0 else { throw CastError(String(cString: strerror(errno))) }
        guard intact(old) else { _ = renamex_np(side.path, old.path, UInt32(RENAME_SWAP)); throw CastError("The new app did not pass its check in place.") }
        discard(r)
    }
    static func discard(_ r: Ready) { try? FileManager.default.removeItem(at: r.app.deletingLastPathComponent().deletingLastPathComponent()) }

    /// Opens the app again as soon as this process has ended. -n: else macOS may show another copy that is open instead.
    static func reopenAfterQuit(_ extra: [String] = []) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "n=0; while kill -0 \"$1\" 2>/dev/null && [ $n -lt 150 ]; do sleep 0.2; n=$((n+1)); done; shift; exec /usr/bin/open -n \"$@\"", "sh", "\(getpid())", Bundle.main.bundlePath] + (extra.isEmpty ? ["--args", "--replaces", "\(getpid())"] : extra)
        try? p.run()
    }

    private static func run(_ tool: String, _ args: [String]) async throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        let code: Int32 = try await withCheckedThrowingContinuation { c in
            p.terminationHandler = { c.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { p.terminationHandler = nil; c.resume(throwing: error) }
        }
        guard code == 0 else { throw CastError("The update could not be unpacked.") }
    }

    /// For the checks: --check-update [--feed URL] prints what was found. --self-update does the whole update without a window;
    /// --out FILE writes the answer there, and --reopen opens the new version to write its number.
    static func commandLine(_ args: [String]) async -> Int32 {
        func value(_ k: String) -> String? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        func say(_ s: String) {
            print(s)
            guard let f = value("--out") else { return }
            let was = (try? String(contentsOfFile: f, encoding: .utf8)) ?? ""
            try? (was + s + "\n").write(toFile: f, atomically: true, encoding: .utf8)
        }
        do {
            guard let r = try await find(value("--feed").flatMap(URL.init(string:)) ?? feed) else { say("up to date, \(version)"); return 0 }
            guard args.contains("--self-update") else { say("available \(r.version) \(r.page.absoluteString)"); return 0 }
            let ready = try await fetch(r)
            defer { discard(ready) }
            say("ready \(ready.version), permission \(keepsPermission(ready) ? "kept" : "asked again")")
            try install(ready); say("installed \(ready.version)")
            if args.contains("--reopen") { reopenAfterQuit(["--args", "--check-update", "--feed", value("--feed") ?? "", "--out", value("--out") ?? ""]) }
            return 0
        } catch { say("failed: \(error.localizedDescription)"); return 1 }
    }
}

@MainActor final class Updater: ObservableObject {
    enum Step: Equatable { case none, loading, waiting, installing }
    /// Kept between launches: a version that was found stays in sight until it is installed.
    @Published private(set) var found: Update.Release? {
        didSet { model.newVersion = found?.version ?? "" }
    }
    @Published private(set) var step = Step.none
    @Published private(set) var busy = false
    @Published var automatic = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automatic, forKey: "autoUpdate"); if automatic { checkIfDue() } }
    }
    private let model: Model
    private var timer: Timer?, ready: Update.Ready?, putOff = false      // putOff: Later was chosen because of a cast
    /// Set when the person quits: a waiting update is then installed without opening the app again.
    var quitting = false
    init(_ m: Model, pretend: Update.Release? = nil, step s: Step = .none) { model = m; if let pretend { found = pretend; step = s } }      // pretend: for pictures of the window

    func start() {
        if let k = UserDefaults.standard.stringArray(forKey: "updateFound"), k.count == 2, let page = URL(string: k[1]) {
            found = Update.newer(k[0], than: Update.version) ? .init(version: k[0], page: page) : nil
        }
        checkIfDue(300)
        timer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { _ in MainActor.assumeIsolated { self.checkIfDue() } }
    }

    /// When TellyBeam opens and every half hour after that. It is one small question to GitHub, without anything about this Mac.
    private func checkIfDue(_ least: Double = 1500) {
        let last = UserDefaults.standard.object(forKey: "updateCheck") as? Date ?? .distantPast
        if automatic, step == .none, abs(last.timeIntervalSinceNow) > least { check(byHand: false) }
    }

    private func look() async throws {
        found = try await Update.find()
        UserDefaults.standard.set(found.map { [$0.version, $0.page.absoluteString] }, forKey: "updateFound")
        UserDefaults.standard.set(Date(), forKey: "updateCheck")
    }

    func check(byHand: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            do {
                try await look(); busy = false
                if let r = found { logLine("Update: \(r.version) is available") }
                if !byHand { return whenFree() }
                if found != nil { ask() } else { say("TellyBeam is up to date", "Version \(Update.version) is the newest.") }
            } catch {
                busy = false
                logLine("Update: \(error.localizedDescription)")
                if byHand { say("Couldn't check for updates", error.localizedDescription) }
            }
        }
    }

    /// Runs when no cast is going on. Asks again about an update that was put off because of the cast; else asks once for each version. After that the window and the menus keep showing it.
    func whenFree() {
        guard model.state == .idle, !quitting else { return }
        if step == .waiting { if putOff { putOff = false; confirm() }; return }
        guard step == .none, let r = found, UserDefaults.standard.string(forKey: "updateAsked") != r.version else { return }
        ask()
    }

    private func ask() {
        guard let r = found else { return }
        UserDefaults.standard.set(r.version, forKey: "updateAsked")
        let a = NSAlert()
        a.messageText = "TellyBeam \(r.version) is available"
        a.informativeText = "You have \(Update.version). TellyBeam downloads the update, quits, installs it and opens again by itself."
        a.addButton(withTitle: "Update and Reopen"); a.addButton(withTitle: "Later"); a.addButton(withTitle: "What's New")
        NSApp.activate()
        switch a.runModal() {
        case .alertFirstButtonReturn: update(agreed: true)
        case .alertThirdButtonReturn: openPage()
        default: break
        }
    }

    /// The one click. Looks again first, as an even newer version may be out by now.
    func update(agreed: Bool = false) {
        if step == .waiting { return confirm() }
        guard step == .none, !busy else { return }
        if let why = Update.blocked() { return byHand(why) }
        step = .loading; busy = true
        Task {
            defer { busy = false }
            do {
                try await look()
                guard let r = found else { step = .none; return say("TellyBeam is up to date", "Version \(Update.version) is the newest.") }
                logLine("Update: downloading \(r.version)")
                let new = try await Update.fetch(r)
                logLine("Update: \(r.version) matches its checksum")
                guard Update.keepsPermission(new) || goAhead() else { Update.discard(new); step = .none; return }
                ready = new
                step = .waiting
                if agreed, model.state == .idle { install() } else { confirm() }
            } catch {
                step = .none
                logLine("Update: \(error.localizedDescription)")
                say("Couldn't update TellyBeam", error.localizedDescription + "\n\nYou still have version \(Update.version).")
            }
        }
    }

    /// Always asks before TellyBeam closes, unless the person has just agreed to exactly that.
    private func confirm() {
        guard let r = ready, step == .waiting else { return }
        let casting = model.state != .idle, a = NSAlert()
        a.messageText = "Quit TellyBeam and update?"
        a.informativeText = "TellyBeam \(r.version) is downloaded. TellyBeam quits, installs it and opens again by itself." + (casting ? " This stops casting, so start it again afterwards." : "")
        a.addButton(withTitle: "Quit and Update"); a.addButton(withTitle: "Later")
        NSApp.activate()
        guard a.runModal() == .alertFirstButtonReturn else { putOff = casting; return }
        Task { quitting = true; if model.state != .idle { await model.stop() }; install() }
    }

    private func goAhead() -> Bool {
        let a = NSAlert()
        a.messageText = "macOS will ask for Screen Recording again"
        a.informativeText = "This version is signed differently. After the update, turn on TellyBeam in System Settings > Privacy & Security > Screen & System Audio Recording once more."
        a.addButton(withTitle: "Update"); a.addButton(withTitle: "Cancel")
        NSApp.activate()
        return a.runModal() == .alertFirstButtonReturn
    }

    private func install() {
        guard let r = ready else { return }
        step = .installing
        do {
            try Update.install(r)
            ready = nil
            logLine("Update: \(r.version) installed")
            Update.reopenAfterQuit()
            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }      // not from inside a task: quitting may have to wait for one
        } catch {
            Update.discard(r); ready = nil; step = .none; quitting = false
            logLine("Update: could not replace the app, \(error.localizedDescription)")
            byHand("macOS didn't let TellyBeam replace itself.")
        }
    }

    /// The last thing before the app ends.
    func atQuit() {
        guard step == .waiting, let r = ready else { return }
        do { try Update.install(r); logLine("Update: \(r.version) installed at quit") } catch { Update.discard(r); logLine("Update: could not replace the app, \(error.localizedDescription)") }
        ready = nil
    }

    private func byHand(_ why: String) {
        let a = NSAlert()
        a.messageText = "Update TellyBeam by hand"
        a.informativeText = why + "\n\nThe download page has TellyBeam.dmg. Quit TellyBeam, open the disk image and drag the new version to Applications."
        a.addButton(withTitle: "Open Download Page"); a.addButton(withTitle: "Later")
        NSApp.activate()
        if a.runModal() == .alertFirstButtonReturn { openPage() }
    }

    func openPage() { if let r = found { NSWorkspace.shared.open(r.page) } }

    private func say(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        NSApp.activate(); a.runModal()
    }
}
