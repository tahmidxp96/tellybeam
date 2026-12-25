import AppKit

/// Looks for a newer version on GitHub and offers its page. Nothing is downloaded or installed by the app.
enum Update {
    struct Release { let version: String, page: URL }
    static let feed = URL(string: "https://github.com/tahmidxp96/tellybeam/releases/latest")!
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// The newest release, or nil when this version is up to date. The link leads to .../releases/tag/v2.12, which names the version.
    /// GitHub's API would say the same, but allows only 60 questions an hour from one address, and many homes share one.
    static func find(_ feed: URL = feed) async throws -> Release? {
        var r = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.httpMethod = "HEAD"; r.setValue("TellyBeam", forHTTPHeaderField: "User-Agent")
        let (_, answer) = try await URLSession.shared.data(for: r)
        guard (answer as? HTTPURLResponse)?.statusCode == 200, let page = answer.url, page.deletingLastPathComponent().lastPathComponent == "tag" else {
            throw CastError("GitHub did not answer as expected. Try again later.")
        }
        let tag = page.lastPathComponent, v = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return v.compare(version, options: .numeric) == .orderedDescending ? Release(version: v, page: page) : nil
    }

    /// For the checks: --check-update [--feed URL] prints what was found.
    static func commandLine(_ args: [String]) async -> Int32 {
        let from = args.firstIndex(of: "--feed").flatMap { $0 + 1 < args.count ? URL(string: args[$0 + 1]) : nil } ?? feed
        do {
            if let r = try await find(from) { print("available \(r.version) \(r.page.absoluteString)") } else { print("up to date, \(version)") }
            return 0
        } catch { print("failed: \(error.localizedDescription)"); return 1 }
    }
}

@MainActor final class Updater: ObservableObject {
    /// Kept between launches: a version that was found stays in sight until it is installed.
    @Published private(set) var found: Update.Release? {
        didSet { model.newVersion = found?.version ?? "" }
    }
    @Published private(set) var busy = false
    @Published var automatic = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automatic, forKey: "autoUpdate"); if automatic { checkIfDue() } }
    }
    private let model: Model
    private var timer: Timer?
    init(_ m: Model, pretend: Update.Release? = nil) { model = m; if let pretend { found = pretend } }      // pretend: for pictures of the window

    func start() {
        if let k = UserDefaults.standard.stringArray(forKey: "updateFound"), k.count == 2, let page = URL(string: k[1]) {
            found = k[0].compare(Update.version, options: .numeric) == .orderedDescending ? .init(version: k[0], page: page) : nil
        }
        checkIfDue()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { self.checkIfDue() } }
    }

    private func checkIfDue() {
        let last = UserDefaults.standard.object(forKey: "updateCheck") as? Date ?? .distantPast
        if automatic, abs(last.timeIntervalSinceNow) > 20 * 3600 { check(byHand: false) }
    }

    func check(byHand: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                found = try await Update.find()
                UserDefaults.standard.set(found.map { [$0.version, $0.page.absoluteString] }, forKey: "updateFound")
                UserDefaults.standard.set(Date(), forKey: "updateCheck")
                if let r = found { logLine("Update: \(r.version) is available") }
                if !byHand { return askWhenFree() }
                if found != nil { ask() } else { say("TellyBeam is up to date", "Version \(Update.version) is the newest.") }
            } catch {
                logLine("Update: \(error.localizedDescription)")
                if byHand { say("Couldn't check for updates", error.localizedDescription) }
            }
        }
    }

    /// Asks once for each version, and never while casting. After that the window and the menus keep showing it.
    func askWhenFree() {
        guard let r = found, UserDefaults.standard.string(forKey: "updateAsked") != r.version, model.state == .idle else { return }
        ask()
    }

    private func ask() {
        guard let r = found else { return }
        UserDefaults.standard.set(r.version, forKey: "updateAsked")
        let a = NSAlert()
        a.messageText = "TellyBeam \(r.version) is available"
        a.informativeText = "You have \(Update.version). Open the download page on GitHub?"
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
