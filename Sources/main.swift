import AppKit
import Combine
import Network
import SwiftUI

enum Target: Hashable, Identifiable {
    case dlna(Renderer)
    case miracast(name: String, endpoint: NWEndpoint)
    case browser
    var id: Self { self }
    var name: String {
        switch self { case .dlna(let r): r.name; case .miracast(let n, _): n; case .browser: "a web browser" }
    }
    var detail: String {
        switch self {
        case .dlna(let r): "DLNA" + (r.model.isEmpty ? "" : " · \(r.model)")
        case .miracast: "Miracast over network · experimental"
        case .browser: "Any device on this network"
        }
    }
    /// Sets whose own network player is known to crash when told to play.
    var unsafe: Bool { if case .dlna(let r) = self { r.name.contains("X7000G") } else { false } }
    func session(_ s: StreamSettings) -> CastSession {
        switch self {
        case .dlna(let r): DLNASession(r, s)
        case .miracast(_, let e): MiracastSession(e, s)
        case .browser: BrowserSession(s, trust: s.ownTrust ? Trust(nil) : .shared)
        }
    }
}

func miracastEndpoint(_ host: String) -> NWEndpoint { .hostPort(host: NWEndpoint.Host(host), port: 7250) }

@MainActor final class Model: ObservableObject {
    enum State: Equatable { case idle, connecting(String), casting(String) }
    @Published var state = State.idle
    @Published var targets: [Target] = []
    @Published var scanning = false
    @Published var message = ""
    @Published var address = ""
    @Published var pageURL = ""
    @Published var code = ""
    @Published var viewer = ""
    /// The window shows one short page at a time, so that it always fits above the Dock.
    enum Pane { case main, angle, devices, another, others }
    @Published var pane = Pane.main { didSet { if pane == .others, oldValue != .others { scan() } } }
    @Published var sound = true
    @Published var quietMac = UserDefaults.standard.object(forKey: "quietMac") as? Bool ?? true {
        didSet { UserDefaults.standard.set(quietMac, forKey: "quietMac"); updateMute() }
    }
    @Published var extend = UserDefaults.standard.bool(forKey: "extend") {
        didSet { UserDefaults.standard.set(extend, forKey: "extend") }
    }
    @Published var pageCode = UserDefaults.standard.object(forKey: "pageCode") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pageCode, forKey: "pageCode") }
    }
    // Who may watch
    @Published var asks: [Ask] = []
    @Published var guests: [BrowserSession.Guest] = []
    @Published var devices = Trust.shared.devices
    func answer(_ a: Ask, allow: Bool, forGood: Bool = true) { asks.removeAll { $0.id == a.id }; (session as? BrowserSession)?.answer(a.id, allow: allow, forGood: forGood) }
    func cut(_ id: String) { (session as? BrowserSession)?.cut(id) }
    func uncut(_ id: String) { (session as? BrowserSession)?.uncut(id) }
    func forget(_ id: String) {
        if let b = session as? BrowserSession { b.forget(id) } else { Trust.shared.remove(id) }
        devices.removeAll { $0.id == id }
    }
    @Published var angle = ViewingAngle.saved {
        didSet { guard angle != oldValue else { return }; ViewingAngle.saved = angle; (session as? BrowserSession)?.setAngle(angle) }
    }
    /// A newer version of Beltoile, or empty. The TV shows it once.
    @Published var newVersion = "" { didSet { (session as? BrowserSession)?.setNew(newVersion) } }
    @Published var angleWork = ""
    @Published var angleNote = ""
    /// The comparison on the TV, while it runs.
    @Published var match: AngleMatch? {
        didSet {
            guard match != oldValue else { return }
            (session as? BrowserSession)?.compare(match, angle); matchTimer?.cancel(); matchTimer = nil
            // Nobody wants two test pictures on the TV all evening.
            if match != nil { matchTimer = Task { try? await Task.sleep(nanoseconds: 300_000_000_000); if !Task.isCancelled { self.match = nil } } }
        }
    }
    private var matchTimer: Task<Void, Never>?
    func startMatch() { angleNote = ""; match = AngleMatch() }
    func pick(_ n: Int) {
        guard var m = match else { return }
        guard let level = m.pick(n) else { match = m; return }
        match = nil
        var a = angle
        (a.level, a.on, a.tuned) = (level, level != 0, level != 0)
        angle = a
        angleNote = level == 0 ? "The original picture suits your seat, so nothing is changed." : ""
    }
    /// What the TV shows now: auto, quick or smooth. A choice made here counts until the TV reports back.
    private var askedMode: (mode: String, at: Date)?
    var pictureMode: String {
        if let a = askedMode, Date().timeIntervalSince(a.at) < 12 { return a.mode }
        return viewer.contains("Auto. ") ? "auto" : viewer.contains("Quick mode") ? "quick" : viewer.contains("Smooth video") ? "smooth" : ""
    }
    func setPictureMode(_ m: String) { askedMode = (m, Date()); (session as? BrowserSession)?.askMode(m) }
    var onTV: Bool { session is BrowserSession && !viewer.isEmpty }
    @Published var display = CGMainDisplayID()
    @Published var displays: [(id: CGDirectDisplayID, name: String)] = []

    private var session: CastSession?
    private var extra: VirtualDisplay?
    private var job: Task<Void, Never>?
    private var browser: NWBrowser?
    private var wireless: [Target] = []
    private var activity: NSObjectProtocol?

    /// Silences the Mac only while something is really watching with sound.
    private func updateMute() {
        if quietMac, sound, !viewer.isEmpty, session is BrowserSession { MacSound.mute() } else { MacSound.restore() }
    }

    func launch() {
        MacSound.restore()      // in case the app was closed abruptly last time
        refreshDisplays()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.refreshDisplays() }
        }
        let b = NWBrowser(for: .bonjour(type: "_display._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { results, _ in
            MainActor.assumeIsolated {
                self.wireless = results.compactMap {
                    if case .service(let n, _, _, _) = $0.endpoint { return .miracast(name: n, endpoint: $0.endpoint) }
                    return nil
                }
                self.targets = self.targets.filter { if case .dlna = $0 { true } else { false } } + self.wireless
            }
        }
        b.start(queue: .main)
        browser = b
    }

    private func refreshDisplays() {
        displays = NSScreen.screens.compactMap { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { ($0, s.localizedName) }
        }
        if !displays.contains(where: { $0.id == display }) { display = CGMainDisplayID() }
    }

    func scan() {
        guard !scanning else { return }
        scanning = true; message = ""
        Task {
            do { targets = try await DLNA.discover().map(Target.dlna) + wireless }
            catch { message = error.localizedDescription }
            scanning = false
        }
    }

    func connectToAddress(miracast: Bool) {
        let ip = address.trimmingCharacters(in: .whitespaces)
        guard !ip.isEmpty else { return }
        run(ip) { miracast ? .miracast(name: ip, endpoint: miracastEndpoint(ip)) : .dlna(try await DLNA.find(host: ip)) }
    }

    func cast(_ t: Target) { run(t.name) { t } }

    private func run(_ name: String, _ resolve: @escaping () async throws -> Target) {
        guard state == .idle else { return }
        state = .connecting(name); message = ""; pane = .main
        var s = StreamSettings()
        s.audio = sound; s.displayID = display; s.pageCode = pageCode; s.angle = angle
        job = Task {
            do {
                let t = try await resolve()
                try Task.checkCancellation()
                if extend {
                    guard CGPreflightScreenCaptureAccess() else {
                        CGRequestScreenCaptureAccess()
                        throw CastError("A second screen needs Screen Recording permission. Turn on Beltoile in System Settings > Privacy & Security > Screen & System Audio Recording, then reopen the app.")
                    }
                    let v = try await ExtraScreen.add()
                    extra = v
                    s.displayID = v.displayID; s.extended = true
                }
                try Task.checkCancellation()
                let ses = t.session(s)
                session = ses
                viewer = ""; askedMode = nil
                angleWork = ""; match = nil; angleNote = ""
                (ses as? BrowserSession)?.setNew(newVersion)
                (ses as? BrowserSession)?.onCompareEnd = { Task { @MainActor in self.match = nil } }
                (ses as? BrowserSession)?.onAngleWork = { t in Task { @MainActor in self.angleWork = t } }
                (ses as? BrowserSession)?.onStatus = { t in Task { @MainActor in self.viewer = t; self.updateMute() } }
                (ses as? BrowserSession)?.onAsks = { a in Task { @MainActor in self.asks = a } }
                (ses as? BrowserSession)?.onGuests = { g in Task { @MainActor in self.guests = g; self.devices = Trust.shared.devices } }
                ses.onEnded = { why in Task { @MainActor in
                    guard self.session === ses, case .casting = self.state else { return }
                    await self.teardown(); self.message = why
                } }
                activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical], reason: "Casting")
                try await ses.start()
                try Task.checkCancellation()
                pageURL = (ses as? BrowserSession)?.url ?? ""; code = (ses as? BrowserSession)?.shownCode ?? ""
                state = .casting(t.name)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                await teardown()
                if !cancelled { message = error.localizedDescription }
            }
        }
    }

    func copyAddress() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pageURL, forType: .string)
    }

    func stop() async {
        if case .connecting = state { job?.cancel(); await job?.value } else { await teardown() }
    }

    private func teardown() async {
        let s = session
        match = nil
        session = nil
        viewer = ""; pageURL = ""; code = ""; asks = []; guests = []
        MacSound.restore()
        await s?.stop()
        asks = []; guests = []; devices = Trust.shared.devices
        extra = nil      // macOS moves its windows back to the Mac
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        state = .idle
    }
}

@MainActor enum About {
    static func show() {
        let text = """
        Shows this Mac on a TV through the TV's own web browser.

        Second Screen: quick mouse and typing
        Copy of This Mac: smooth 1080p video

        For the best picture, connect the TV to the router with a network cable.
        """
        let style = NSMutableParagraphStyle(); style.alignment = .center
        let credits = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}

/// The menu bar icon, with a dot when there is a new version. It stays one color, so that macOS can fit it to any menu bar.
@MainActor func menuBarIcon(_ name: String, dot: Bool, _ text: String) -> NSImage? {
    guard let tv = NSImage(systemSymbolName: name, accessibilityDescription: text), dot else { return NSImage(systemSymbolName: name, accessibilityDescription: text) }
    let size = NSSize(width: tv.size.width + 3, height: tv.size.height + 3)
    let i = NSImage(size: size, flipped: false) { _ in
        tv.draw(in: NSRect(origin: .zero, size: tv.size))
        let r = NSRect(x: size.width - 7, y: size.height - 7, width: 7, height: 7)
        NSGraphicsContext.current?.compositingOperation = .clear; NSBezierPath(ovalIn: r.insetBy(dx: -1.5, dy: -1.5)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver; NSColor.black.setFill(); NSBezierPath(ovalIn: r).fill()
        return true
    }
    i.isTemplate = true; i.accessibilityDescription = text
    return i
}

private extension String { var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() } }

struct ContentView: View {
    @ObservedObject var m: Model
    @ObservedObject var up: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !m.message.isEmpty { problem }
            ForEach(m.asks) { asking($0) }      // on every page
            switch m.pane {
            case .main: front
            case .angle: sub("Viewing Angle") { angle }
            case .devices: sub(m.state == .idle ? "Trusted Devices" : "Devices") { devices }
            case .another: sub("Connect Another TV") { Text("Open this address in the other TV's web browser.").foregroundStyle(.secondary); address(false) }
            case .others: sub("Other Ways to Cast") { direct }
            }
        }
        .padding(20)
        .frame(width: 420, alignment: .leading)
        .frame(minHeight: 300, alignment: .top)
    }

    @ViewBuilder private var front: some View {
        if let u = up.found {
            card {
                HStack {
                    Label("Beltoile \(u.version) is available", systemImage: "arrow.down.circle.fill")
                    Spacer()
                    switch up.step {
                    case .none: Button("Update") { up.update() }.help("Downloads it from GitHub, then closes and opens Beltoile")
                    case .loading: ProgressView().controlSize(.small); Text("Downloading…").foregroundStyle(.secondary)
                    case .waiting: Button("Quit and Update") { up.update() }.help("Quits Beltoile, installs the update and opens it again")
                    case .installing: ProgressView().controlSize(.small); Text("Installing…").foregroundStyle(.secondary)
                    }
                }
                if up.step == .waiting { Text("Downloaded. It also installs when you quit Beltoile.").font(.callout).foregroundStyle(.secondary) }
            }
        }
        switch m.state {
        case .idle: picker
        case .connecting(let n): status("Starting \(n)…", m.extend ? "Adding the second screen. This Mac may flicker briefly." : "If macOS asks what to share, choose your entire screen.", busy: true)
        case .casting(let n):
            if m.pageURL.isEmpty { status("Casting to \(n)", "This Mac stays awake while casting.", busy: false) } else { page }
        }
        footer
    }

    /// A page behind the main one, with the way back on top.
    private func sub<V: View>(_ title: String, @ViewBuilder _ content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ZStack {
                Text(title).font(.headline).frame(maxWidth: .infinity)
                Button { m.match = nil; m.pane = .main } label: { Label("Back", systemImage: "chevron.left") }
                    .keyboardShortcut(m.match == nil ? .cancelAction : nil).frame(maxWidth: .infinity, alignment: .leading)
            }
            content()
        }
    }

    /// A row that leads to such a page.
    private func leads(_ title: String, _ value: String, _ to: Model.Pane) -> some View {
        Button { m.pane = to } label: {
            HStack {
                Text(title); Spacer()
                Text(value).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.callout.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The switch stays in sight once there is something to switch off.
    private var angleRow: some View {
        HStack(spacing: 10) {
            Button { m.pane = .angle } label: {
                HStack(spacing: 8) { Text("Viewing Angle"); experimental; Spacer(); if !m.angle.tuned { Text("Set Up").foregroundStyle(.secondary) } }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if m.angle.tuned { Toggle("Viewing Angle", isOn: $m.angle.on).toggleStyle(.switch).controlSize(.small).labelsHidden() }
            Button { m.pane = .angle } label: { Image(systemName: "chevron.right").font(.callout.weight(.semibold)).foregroundStyle(.tertiary).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityLabel("Viewing Angle settings")
        }
    }

    /// Long lists scroll instead of making the window longer.
    @ViewBuilder private var devices: some View {
        let idle = m.state == .idle, n = idle ? m.devices.count : m.guests.count
        if n == 0 { Text("No devices yet. A TV appears here after you allow it.").foregroundStyle(.secondary) }
        else if n > 7 { ScrollView { if idle { trusted } else { guests } }.frame(height: 400) }
        else if idle { trusted } else { guests }
    }

    /// Quiet, and always in the same place.
    private var footer: some View {
        Text((m.pageURL.isEmpty ? "" : "Stays in the menu bar if you close this window. ") + "Version \(appVersion)")
            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity)
    }

    private var problem: some View {
        card {
            Label(m.message, systemImage: "exclamationmark.triangle.fill").labelStyle(Warning())
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if m.message.contains("Screen Recording") {
                Button("Open System Settings…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
            }
        }
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ModeCard(title: "Copy", detail: "Same as this Mac", second: false, on: !m.extend) { m.extend = false }
                ModeCard(title: "Second Screen", detail: "Extra space for windows", second: true, on: m.extend) { m.extend = true }
            }
            card {
                if m.displays.count > 1 && !m.extend {
                    Picker("Screen to copy", selection: $m.display) { ForEach(m.displays, id: \.id) { Text($0.name).tag($0.id) } }
                    Divider()
                }
                row("Play sound on the TV", $m.sound)
                Divider()
                row("Mute this Mac while casting", $m.quietMac).disabled(!m.sound)
                Divider()
                row("Also accept a typed code", $m.pageCode)
                if !m.pageCode {
                    Label("A new TV connects only when you click Allow on this Mac.", systemImage: "eye")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Button { m.cast(.browser) } label: { Text("Start Casting").fontWeight(.semibold).frame(maxWidth: .infinity) }
                .controlSize(.extraLarge).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            card {
                if m.angle.tuned { angleRow; Divider() }
                if !m.devices.isEmpty { leads("Trusted Devices", "\(m.devices.count)", .devices); Divider() }
                leads("Other Ways to Cast", "", .others)
            }
        }
    }

    private func card<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 9) { content() }
            .padding(.horizontal, 14).padding(.vertical, 11).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func row(_ title: String, _ on: Binding<Bool>) -> some View {
        Toggle(isOn: on) { Text(title).frame(maxWidth: .infinity, alignment: .leading) }.toggleStyle(.switch).controlSize(.small)
    }

    private var trusted: some View {
        card {
            ForEach(m.devices) { d in
                if d.id != m.devices.first?.id { Divider() }
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(d.name)
                        Text("Last connected \(d.seen.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove") { m.forget(d.id) }.controlSize(.small).help("It has to ask again before it can watch").accessibilityLabel("Remove \(d.name)")
                }
            }
        }
    }

    private func asking(_ a: Ask) -> some View {
        card {
            Label("\(a.name) wants to watch this Mac", systemImage: "hand.raised.fill").font(.headline).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                Text(String(a.number)).font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit().accessibilityLabel("Number \(a.number)")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Does the TV show this number?").fontWeight(.medium)
                    Text("If not, someone else is asking.").font(.callout).foregroundStyle(.secondary).help("Address \(a.ip)")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Don't Allow") { m.answer(a, allow: false) }
                Spacer()
                Button("Allow Once") { m.answer(a, allow: true, forGood: false) }.help("Until you stop casting")
                Button("Allow") { m.answer(a, allow: true) }.buttonStyle(.borderedProminent)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.tint, lineWidth: 2))
    }

    private var guests: some View {
        card {
            ForEach(m.guests) { g in
                if g.id != m.guests.first?.id { Divider() }
                HStack(spacing: 10) {
                    Image(systemName: g.connected ? "checkmark.circle.fill" : g.cut ? "nosign" : "circle").foregroundStyle(g.connected ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary)).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(g.name)
                        Text((g.connected ? "Connected, \(g.ip)" : g.cut ? "Disconnected by you" : "Not connected") + (g.once ? ", this time only" : "")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if g.connected { Button("Disconnect") { m.cut(g.id) }.controlSize(.small).accessibilityLabel("Disconnect \(g.name)") }
                    else if g.cut { Button("Allow Again") { m.uncut(g.id) }.controlSize(.small).accessibilityLabel("Allow \(g.name) again") }
                    Button("Remove") { m.forget(g.id) }.controlSize(.small).help("It has to ask again before it can watch").accessibilityLabel("Remove \(g.name)")
                }
            }
        }
    }

    private var direct: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("TVs and adapters on this network")
                Spacer()
                if m.scanning { ProgressView().controlSize(.small) }
                Button("Search Again", systemImage: "arrow.clockwise") { m.scan() }
                    .labelStyle(.iconOnly).disabled(m.scanning).help("Search again")
            }
            ScrollView {
                VStack(spacing: 6) {
                    if m.targets.isEmpty {
                        Text(m.scanning ? "Searching…" : "No screens found. Check the TV is on and on the same network, or enter its address below.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 20)
                    }
                    ForEach(m.targets) { t in
                        Button { m.cast(t) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "tv").font(.title3)
                                VStack(alignment: .leading) {
                                    Text(t.name)
                                    Text(t.unsafe ? "Makes this TV restart. Use Start Casting instead." : t.detail).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(8).contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                        .disabled(t.unsafe)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .frame(height: 130)
            HStack {
                TextField("TV or adapter IP address", text: $m.address)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { m.connectToAddress(miracast: false) }
                Menu("Connect") {
                    Button("As Sony / DLNA TV") { m.connectToAddress(miracast: false) }
                    Button("As Microsoft 4K adapter (experimental)") { m.connectToAddress(miracast: true) }
                }
                .fixedSize().disabled(m.address.isEmpty)
            }
        }
    }

    private var page: some View {
        let on = !m.viewer.isEmpty
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: on ? "tv.fill" : "tv").font(.title2).foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    .frame(width: 52, height: 52)
                    .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(on ? "On the TV" : "Waiting for the TV").font(.system(.title2, design: .rounded).weight(.bold))
                    Text(on ? live : m.extend ? "Second screen is ready" : "Copy of this Mac is ready").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !on { ProgressView().controlSize(.small) }
            }
            .accessibilityElement(children: .combine)
            if on {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Picture mode", selection: Binding(get: { m.pictureMode }, set: { m.setPictureMode($0) })) {
                        Text("Auto").tag("auto"); Text("Quick").tag("quick"); Text("Smooth").tag("smooth")
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    Text(["quick": "Always fast. Best for working.", "smooth": "Always smooth. Best for films."][m.pictureMode] ?? "Quick while you use the mouse, smooth video when you stop.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text("Open this address in the TV's web browser. The first time, the TV shows a number. Click Allow here if it matches.").fixedSize(horizontal: false, vertical: true)
            }
            if !on { address(on) }
            if m.asks.isEmpty, !on || m.extend || !m.sound {
                VStack(alignment: .leading, spacing: 8) {
                    if !on { tip("av.remote", "Then press OK on the remote for sound and full screen.") }
                    if m.extend { tip("macwindow.on.rectangle", "Drag windows past the right edge of this Mac's screen.") }
                    if !m.sound { tip("speaker.slash", "Sound stays on this Mac. To play it on the TV, stop casting and turn it on.") }
                }
            }
            let here = m.guests.filter(\.connected).count
            if m.sound || on || !m.guests.isEmpty || m.angle.tuned {
                card {
                    if m.sound { row("Mute this Mac while casting", $m.quietMac) }
                    if !m.guests.isEmpty { if m.sound { Divider() }; leads("Devices", here == 0 ? "\(m.guests.count)" : "\(here) connected", .devices) }
                    if on { if m.sound || !m.guests.isEmpty { Divider() }; leads("Connect Another TV", "", .another) }
                    if on || m.angle.tuned { if m.sound || on || !m.guests.isEmpty { Divider() }; angleRow }
                }
            }
            Button { Task { await m.stop() } } label: { Text("Stop Casting").frame(maxWidth: .infinity) }.controlSize(.extraLarge)
        }
    }

    private func address(_ on: Bool) -> some View {
        card {
            HStack {
                Text(m.pageURL.replacingOccurrences(of: "http://", with: "")).font(.system(size: on ? 15 : 24, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.6)
                Spacer()
                Button("Copy Address", systemImage: "doc.on.doc") { m.copyAddress() }.labelStyle(.iconOnly).help("Copy the address")
            }
            if !m.code.isEmpty {
                Divider()
                HStack {
                    Text("Or type this code on the TV").foregroundStyle(.secondary)
                    Spacer()
                    Text(m.code).font(.system(size: 15, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// The newest report, without the parts the window already shows.
    private var live: String {
        let t = ["TV connected. ", "Auto. ", "Quick mode: ", "Smooth video: ", "Quick mode.", "Smooth video."].reduce(m.viewer) { $0.replacingOccurrences(of: $1, with: "") }
            .replacingOccurrences(of: #", (\d+ updates a second|plus the TV's own delay)\.?$"#, with: "", options: .regularExpression)
        let now = m.viewer.contains("Quick mode") ? "Quick now" : m.viewer.contains("Smooth video") ? "Smooth now" : ""
        return t.isEmpty ? (now.isEmpty ? "Connected" : now) : now.isEmpty ? t.capitalizedFirst : "\(now), \(t)"
    }

    private var experimental: some View {
        Text("Experimental").font(.caption.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 2).background(.quaternary, in: Capsule())
    }

    private var angle: some View {
        card {
            HStack(spacing: 8) {
                Text(!m.angle.tuned ? "Not in use" : m.angle.on ? "On, for your seat" : "Off, original picture"); experimental; Spacer()
                if m.angle.tuned { Toggle("Viewing Angle", isOn: $m.angle.on).toggleStyle(.switch).controlSize(.small).labelsHidden() }
            }
            Divider()
            if let match = m.match { compare(match) } else { seat }
        }
    }

    /// Where the person sits, and the result once there is one.
    @ViewBuilder private var seat: some View {
        Text("For a TV that looks washed out from your seat. You compare two pictures on the TV and choose the better one here.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        choice("Seat", $m.angle.side, ["Left", "Center", "Right"])
        choice("Eye height", $m.angle.height, ["Low", "Level", "High"])
        if m.angle.tuned {
            Slider(value: $m.angle.level, in: ViewingAngle.range, step: 0.05) { Text("Strength") } minimumValueLabel: { Text("Lighter").font(.callout) } maximumValueLabel: { Text("Darker").font(.callout) }
                .labelsHidden().disabled(!m.angle.on)
        }
        if !m.angleNote.isEmpty { Text(m.angleNote).fixedSize(horizontal: false, vertical: true) }
        HStack {
            Button(m.angle.tuned ? "Compare Again" : "Compare on the TV") { m.startMatch() }.disabled(m.viewer.isEmpty)
            if m.viewer.isEmpty { Text("Needs a connected TV").font(.callout).foregroundStyle(.secondary) }
        }
    }

    private func choice(_ title: String, _ value: Binding<Int>, _ names: [String]) -> some View {
        HStack {
            Text(title); Spacer()
            Picker(title, selection: value) { ForEach(0..<3) { Text(names[$0]).tag($0 - 1) } }.pickerStyle(.segmented).labelsHidden().frame(width: 210)
        }
    }

    @ViewBuilder private func compare(_ c: AngleMatch) -> some View {
        Text("Which looks more natural on the TV?").font(.headline)
        Text(c.last ? "Last one: 1 is the original, 2 is adjusted." : "Look from your usual seat. Comparison \(c.turn) of up to 6.").font(.callout).foregroundStyle(.secondary)
        HStack(spacing: 10) {
            ForEach(1..<3) { n in
                Button { m.pick(n) } label: {
                    VStack(spacing: 2) {
                        Text("\(n)").font(.system(size: 30, weight: .semibold, design: .rounded))
                        if c.last { Text(n == 1 ? "Original" : "Adjusted").font(.callout) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .background(.tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous)).contentShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain).keyboardShortcut(KeyEquivalent(n == 1 ? "1" : "2"), modifiers: []).accessibilityLabel("Picture \(n)")
            }
        }
        HStack { Button("They Look the Same") { m.pick(0) }; Spacer(); Button("Cancel") { m.match = nil }.keyboardShortcut(.cancelAction) }
    }

    private func tip(_ icon: String, _ text: String) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22) }
    }

    private func status(_ title: String, _ detail: String, busy: Bool) -> some View {
        VStack(spacing: 12) {
            if busy { ProgressView() } else { Image(systemName: "tv.fill").font(.system(size: 44)).foregroundStyle(.tint) }
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if busy { Button("Cancel") { Task { await m.stop() } }.controlSize(.large).keyboardShortcut(.cancelAction) }
            else { Button("Stop Casting") { Task { await m.stop() } }.controlSize(.large) }
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }
}

private let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

/// The color stays on the symbol, so the words keep their contrast.
private struct Warning: LabelStyle {
    func makeBody(configuration c: Configuration) -> some View { HStack(alignment: .firstTextBaseline, spacing: 8) { c.icon.foregroundStyle(.orange); c.title } }
}

/// One of the two main choices, with a small drawing of what the TV will show.
private struct ModeCard: View {
    let title: String, detail: String, second: Bool, on: Bool, pick: () -> Void
    var body: some View {
        Button(action: pick) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .bottom, spacing: 8) {
                    screen(48, 31, [CGRect(x: 6, y: 6, width: 20, height: 13)])
                    screen(76, 45, second ? [CGRect(x: 10, y: 9, width: 34, height: 24)] : [CGRect(x: 9, y: 9, width: 32, height: 19)], tv: true)
                }
                .frame(maxWidth: .infinity).padding(.top, 2)
                HStack { Text(title).font(.headline); Spacer(); Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary)) }
                Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(on ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain).accessibilityLabel("\(title). \(detail)").accessibilityAddTraits(on ? .isSelected : [])
    }
    /// A copy shows the same window on both; a second screen has a window of its own.
    private func screen(_ w: CGFloat, _ h: CGFloat, _ windows: [CGRect], tv: Bool = false) -> some View {
        let own = tv && second
        return VStack(spacing: 2) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 5).fill(on ? AnyShapeStyle(.tint.opacity(tv ? 0.95 : 0.45)) : AnyShapeStyle(.secondary.opacity(tv ? 0.6 : 0.35)))
                ForEach(windows.indices, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2.5).fill(own ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.white)).frame(width: windows[i].width, height: windows[i].height).offset(x: windows[i].minX, y: windows[i].minY)
                }
            }
            .frame(width: w, height: h)
            Capsule().fill(.secondary.opacity(0.5)).frame(width: w * (tv ? 0.4 : 1.1), height: 3)
        }
        .accessibilityHidden(true)
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    let model = Model()
    private(set) lazy var updater = Updater(model)
    var window: NSWindow!
    private var item: NSStatusItem!
    private var watching: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = menuBar()
        // The Dock can keep showing an older saved icon, so hand it the current one.
        if let u = Bundle.main.url(forResource: "BeltoileIcon", withExtension: "icns"), let i = NSImage(contentsOf: u) { NSApp.applicationIconImage = i }
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Beltoile"
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: ContentView(m: model, up: updater))
        host.sizingOptions = [.preferredContentSize]     // grow and shrink with the content
        window.contentViewController = host
        window.center()
        window.setFrameAutosaveName("main")
        // A page that is longer than the last one must not slide under the Dock.
        NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: window).receive(on: RunLoop.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.keepInSight() } }.store(in: &watching)

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu(); menu.delegate = self
        item.menu = menu
        model.$viewer.combineLatest(model.$state, model.$newVersion).receive(on: RunLoop.main).sink { [weak self] viewer, state, new in
            MainActor.assumeIsolated {
                let text = (state == .idle ? "Beltoile, not casting" : viewer.isEmpty ? "Beltoile, waiting for the TV" : "Beltoile, on the TV") + (new.isEmpty ? "" : ". Version \(new) is available")
                self?.item.button?.image = menuBarIcon(viewer.isEmpty ? "tv" : "tv.fill", dot: !new.isEmpty, text)
                NSApp.dockTile.badgeLabel = new.isEmpty ? nil : "1"
                self?.item.button?.toolTip = text
            }
        }.store(in: &watching)
        // A problem must not go unseen when the window is closed.
        model.$message.filter { !$0.isEmpty }.receive(on: RunLoop.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.showWindow(nil) } }.store(in: &watching)
        // A device asks: show it at once, but without taking the keyboard, so that nobody allows it by accident while typing.
        model.$asks.map { $0.map(\.id) }.removeDuplicates().filter { !$0.isEmpty }.receive(on: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.window.orderFrontRegardless(); NSApp.requestUserAttention(.criticalRequest) }
        }.store(in: &watching)
        showWindow(nil)
        model.launch()
        updater.start()
        model.$state.filter { $0 == .idle }.receive(on: RunLoop.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.updater.whenFree() } }.store(in: &watching)
    }

    // MARK: menus

    /// Every menu as text, for the checks.
    func menuText() -> String {
        func lines(_ m: NSMenu, _ depth: Int) -> [String] {
            m.items.filter { !$0.isSeparatorItem }.flatMap { i -> [String] in
                let k = i.keyEquivalent.isEmpty ? "" : "   [" + (i.keyEquivalentModifierMask.contains(.option) ? "opt " : "") + (i.keyEquivalentModifierMask.contains(.shift) ? "shift " : "") + "cmd " + i.keyEquivalent + "]"
                let usable = i.target === self && !validateMenuItem(i) ? "  (off now)" : ""
                return [String(repeating: "    ", count: depth) + (i.submenu?.title ?? i.title) + k + usable] + (i.submenu.map { lines($0, depth + 1) } ?? [])
            }
        }
        return lines(menuBar(), 0).joined(separator: "\n")
    }

    private func menuBar() -> NSMenu {
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let top = NSMenuItem(), m = NSMenu(title: title)
            items.forEach { m.addItem($0) }
            top.submenu = m
            return top
        }
        func entry(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key); i.keyEquivalentModifierMask = mods
            return i
        }
        let windows = menu("Window", [entry("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), entry("Zoom", #selector(NSWindow.performZoom(_:))),
                                      entry("Close", #selector(NSWindow.performClose(_:)), "w"), .separator(), entry("Beltoile", #selector(showWindow(_:)), "0"),
                                      .separator(), entry("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))])
        let services = menu("Services", []); services.title = "Services"
        let help = menu("Help", [entry("Beltoile Help", #selector(openHelp(_:)), "?"), .separator(), entry("What's New", #selector(openReleases(_:))),
                                 entry("Report a Problem…", #selector(openIssues(_:))), .separator(),
                                 entry("Open Screen Recording Settings…", #selector(openPermission(_:))), entry("Show Log in Finder", #selector(showLog(_:)))])
        let bar = NSMenu()
        for m in [menu("Beltoile", [entry("About Beltoile", #selector(showAbout(_:))), .separator(), own("Check for Updates…", #selector(checkUpdates(_:))), own("Check for Updates Automatically", #selector(toggleUpdates(_:))), .separator(),
                                      services, .separator(),
                                      entry("Hide Beltoile", #selector(NSApplication.hide(_:)), "h"),
                                      entry("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
                                      entry("Show All", #selector(NSApplication.unhideAllApplications(_:))), .separator(),
                                      entry("Quit Beltoile", #selector(NSApplication.terminate(_:)), "q")]),
                  menu("Edit", [entry("Undo", Selector(("undo:")), "z"), entry("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
                                entry("Cut", #selector(NSText.cut(_:)), "x"), entry("Copy", #selector(NSText.copy(_:)), "c"),
                                entry("Paste", #selector(NSText.paste(_:)), "v"), entry("Select All", #selector(NSText.selectAll(_:)), "a")]),
                  menu("Casting", castItems(keys: true) + [.separator()] + optionItems()),
                  menu("TV", tvItems(keys: true)), windows, help] { bar.addItem(m) }
        NSApp.windowsMenu = windows.submenu; NSApp.servicesMenu = services.submenu; NSApp.helpMenu = help.submenu
        return bar
    }

    private func own(_ t: String, _ a: Selector, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command, tag: String? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: a, keyEquivalent: k); i.keyEquivalentModifierMask = mods; i.target = self; i.representedObject = tag
        return i
    }

    private func castItems(keys: Bool) -> [NSMenuItem] {
        func k(_ s: String) -> String { keys ? s : "" }
        return [own("Start as Copy of This Mac", #selector(startCopy(_:)), k("1")), own("Start as Second Screen", #selector(startSecond(_:)), k("2")),
                own("Stop Casting", #selector(stopCast(_:)), k(".")), .separator(), own("Copy Address for the TV", #selector(copyAddress(_:)), k("c"), [.command, .shift])]
    }

    /// The same choices as in the window. Sound and the code are settled when a cast starts.
    private func optionItems() -> [NSMenuItem] {
        let screens = NSMenuItem(title: "Screen to Copy", action: nil, keyEquivalent: ""), list = NSMenu(title: "Screen to Copy")
        list.delegate = self; screens.submenu = list
        return [screens, .separator(), own("Play Sound on the TV", #selector(toggleSound(_:))),
                own("Mute This Mac While the TV Is Playing", #selector(toggleQuiet(_:))),
                own("Connect New TVs With a Code", #selector(toggleCode(_:)))]
    }

    private func tvItems(keys: Bool) -> [NSMenuItem] {
        let mods: NSEvent.ModifierFlags = [.command, .option]
        func k(_ s: String) -> String { keys ? s : "" }
        return [.sectionHeader(title: "Picture Mode"), own("Auto", #selector(pickMode(_:)), k("1"), mods, tag: "auto"), own("Quick, for Working", #selector(pickMode(_:)), k("2"), mods, tag: "quick"),
                own("Smooth, for Films", #selector(pickMode(_:)), k("3"), mods, tag: "smooth"), .separator(),
                .sectionHeader(title: "Viewing Angle (Experimental)"), own("Viewing Angle Correction", #selector(toggleAngle(_:))),
                own("Compare on the TV…", #selector(matchSeat(_:)))]
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu.title == "Screen to Copy" {
            for d in model.displays { let i = own(d.name, #selector(pickScreen(_:)), tag: String(d.id)); menu.addItem(i) }
            return
        }
        // the menu bar icon's menu
        let line = switch model.state { case .idle: "Not casting"; case .connecting: "Starting…"; case .casting: model.viewer.isEmpty ? "Waiting for the TV" : model.viewer }
        menu.addItem(withTitle: line, action: nil, keyEquivalent: "")
        if !model.asks.isEmpty { menu.addItem(own("A New Device Wants to Watch…", #selector(showWindow(_:)))) }
        for g in model.guests where g.connected { menu.addItem(own("Disconnect \(g.name)", #selector(cutDevice(_:)), tag: g.id)) }
        menu.addItem(.separator())
        castItems(keys: false).forEach { menu.addItem($0) }
        menu.addItem(.separator())
        for (title, items) in [("Casting Options", optionItems()), ("TV Picture", tvItems(keys: false))] {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: ""), sub = NSMenu(title: title)
            items.forEach { sub.addItem($0) }; top.submenu = sub; menu.addItem(top)
        }
        menu.addItem(.separator())
        if updater.found != nil { menu.addItem(own("", #selector(checkUpdates(_:)))) }
        menu.addItem(own("About Beltoile \(appVersion)", #selector(showAbout(_:))))
        let open = menu.addItem(withTitle: "Open Beltoile", action: #selector(showWindow(_:)), keyEquivalent: ""); open.target = self
        menu.addItem(withTitle: "Quit Beltoile", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        // A checkmark shows which kind is running.
        if i.action == #selector(startCopy(_:)) { i.state = model.state != .idle && !model.extend ? .on : .off }
        if i.action == #selector(startSecond(_:)) { i.state = model.state != .idle && model.extend ? .on : .off }
        let tag = i.representedObject as? String
        switch i.action {
        case #selector(checkUpdates(_:)): i.title = updater.found.map { updater.step == .waiting ? "Quit and Update to Beltoile \($0.version)…" : "Update to Beltoile \($0.version)…" } ?? "Check for Updates…"
        case #selector(toggleUpdates(_:)): i.state = updater.automatic ? .on : .off
        case #selector(toggleSound(_:)): i.state = model.sound ? .on : .off
        case #selector(toggleQuiet(_:)): i.state = model.quietMac ? .on : .off
        case #selector(toggleCode(_:)): i.state = model.pageCode ? .on : .off
        case #selector(pickScreen(_:)): i.state = tag == String(model.display) ? .on : .off
        case #selector(pickMode(_:)): i.state = model.onTV && tag == model.pictureMode ? .on : .off
        case #selector(toggleAngle(_:)): i.state = model.angle.active ? .on : .off
        default: break
        }
        return switch i.action {
        case #selector(toggleSound(_:)), #selector(toggleCode(_:)), #selector(pickScreen(_:)): model.state == .idle
        case #selector(toggleQuiet(_:)): model.sound
        case #selector(checkUpdates(_:)): !updater.busy && (updater.step == .none || updater.step == .waiting)
        case #selector(pickMode(_:)), #selector(matchSeat(_:)): model.onTV
        case #selector(toggleAngle(_:)): model.angle.tuned
        case #selector(startCopy(_:)), #selector(startSecond(_:)): model.state == .idle
        case #selector(stopCast(_:)): model.state != .idle
        case #selector(copyAddress(_:)): model.state != .idle && !model.pageURL.isEmpty
        default: true
        }
    }

    @objc func checkUpdates(_ s: Any?) { if updater.found != nil { updater.update() } else { updater.check(byHand: true) } }
    @objc func toggleUpdates(_ s: Any?) { updater.automatic.toggle() }
    @objc func toggleSound(_ s: Any?) { model.sound.toggle() }
    @objc func toggleQuiet(_ s: Any?) { model.quietMac.toggle() }
    @objc func toggleCode(_ s: Any?) { model.pageCode.toggle() }
    @objc func toggleAngle(_ s: Any?) { model.angle.on.toggle() }
    @objc func matchSeat(_ s: Any?) { model.pane = .angle; model.startMatch(); showWindow(nil) }
    private func tag(_ s: Any?) -> String { (s as? NSMenuItem)?.representedObject as? String ?? "" }
    @objc func pickMode(_ s: Any?) { model.setPictureMode(tag(s)) }
    @objc func pickScreen(_ s: Any?) { if let d = CGDirectDisplayID(tag(s)) { model.display = d } }
    private func open(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }
    @objc func openHelp(_ s: Any?) { open("https://tahmidxp96.github.io/beltoile/#questions") }
    @objc func openReleases(_ s: Any?) { open("https://github.com/tahmidxp96/beltoile/releases/latest") }
    @objc func openIssues(_ s: Any?) { open("https://github.com/tahmidxp96/beltoile/issues") }
    @objc func openPermission(_ s: Any?) { open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") }
    @objc func showLog(_ s: Any?) { NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Beltoile.log")]) }
    @objc func showAbout(_ s: Any?) { About.show() }
    @objc func startCopy(_ s: Any?) { model.extend = false; model.cast(.browser) }
    @objc func startSecond(_ s: Any?) { model.extend = true; model.cast(.browser) }
    @objc func cutDevice(_ s: Any?) { model.cut(tag(s)) }
    @objc func stopCast(_ s: Any?) { Task { await model.stop() } }
    @objc func copyAddress(_ s: Any?) { model.copyAddress() }
    private func keepInSight() {
        guard let room = window.screen?.visibleFrame, window.frame.minY < room.minY else { return }
        window.setFrameOrigin(NSPoint(x: window.frame.minX, y: min(room.minY, room.maxY - window.frame.height)))
    }
    @objc func showWindow(_ s: Any?) { keepInSight(); window.makeKeyAndOrderFront(nil); NSApp.activate() }

    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { if !hasVisibleWindows { showWindow(nil) }; return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { model.state == .idle }
    func applicationWillTerminate(_ n: Notification) { updater.atQuit() }
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        updater.quitting = true
        if model.state == .idle { return .terminateNow }
        Task { await model.stop(); a.reply(toApplicationShouldTerminate: true) }   // tell the TV to stop first
        return .terminateLater
    }
}

// MARK: command line: --discover | --dlna <ip or description URL> | --miracast <ip> | --browser [--extend] [--no-code] [--test-pattern] [--no-audio] [--seconds N]

func commandLine(_ args: [String]) async -> Int32 {
    var once: Set<String> = []
    func value(_ k: String) -> String? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    do {
        if args.contains("--discover") {
            for r in try await DLNA.discover() { print("\(r.host)\t\(r.name)\t\(r.model)\t\(r.avTransport)\t\(r.connectionManager?.absoluteString ?? "-")") }
            return 0
        }
        var s = StreamSettings()
        s.testPattern = args.contains("--test-pattern")
        s.audio = !args.contains("--no-audio")
        s.pageCode = !args.contains("--no-code")
        s.busy = args.contains("--busy")
        s.still = args.contains("--still")
        s.breakEncoder = args.contains("--break-encoder")
        s.pointer = args.contains("--pointer")
        s.mouseDemo = args.contains("--mouse-demo")
        s.words = args.contains("--words"); s.scroll = args.contains("--scroll")
        s.cursorBoth = args.contains("--cursor-both")
        s.port = UInt16(value("--port") ?? "") ?? 0     // for tests, away from a TV page that is still open
        if let a = value("--angle").flatMap(Double.init) { s.angle = ViewingAngle(on: true, tuned: true, level: a) }     // for tests: 0.6
        let target: Target
        if let h = value("--miracast") { target = .miracast(name: h, endpoint: miracastEndpoint(h)) }
        else if let h = value("--dlna") {
            target = .dlna(h.hasPrefix("http") ? try await DLNA.describe(URL(string: h)!) : try await DLNA.find(host: h))
        } else if args.contains("--browser") { target = .browser } else { return 2 }
        let extra = args.contains("--extend") ? try await ExtraScreen.add() : nil
        if let extra { s.displayID = extra.displayID; s.extended = true }
        defer { withExtendedLifetime(extra) {} }
        s.ownTrust = true           // the command line never touches the devices allowed in the app
        let ses = target.session(s), web = ses as? BrowserSession
        // For the checks, there is nobody to click: --answer yes|once|no
        web?.onAsks = { [weak web] l in for a in l { logLine("ASK \(a.name)"); logLine("NUMBER \(a.number) \(a.ip)"); if let w = value("--answer") { Task { try await Task.sleep(nanoseconds: w == "late" ? 5_000_000_000 : 0); web?.answer(a.id, allow: w != "no", forGood: w != "once") } } } }
        web?.onGuests = { g in logLine("GUESTS " + g.map { "\($0.name)=\($0.connected ? "on" : $0.cut ? "cut" : "off")\($0.once ? " once" : "")" }.joined(separator: ", "));
            for (flag, act) in [("--cut", web?.cut), ("--forget", web?.forget)] { if let t = value(flag).flatMap(Double.init), let d = g.first(where: \.connected), once.insert(flag).inserted { Task { try await Task.sleep(nanoseconds: UInt64(t * 1e9)); act?(d.id) } } } }
        web?.setNew(value("--new") ?? "")      // test: a newer version is out
        ses.onEnded = { logLine("Ended: \($0)"); exit(3) }
        do { try await ses.start() } catch { await ses.stop(); throw error }
        logLine("CASTING to \(target.name) \((ses as? BrowserSession)?.url ?? "") code \((ses as? BrowserSession)?.shownCode ?? "")")
        if args.contains("--mode-later"), let b = ses as? BrowserSession {     // test: change the picture mode from the Mac while casting
            Task { for m in ["quick", "smooth", "auto"] { try await Task.sleep(nanoseconds: 7_000_000_000); logLine("Asking for \(m)"); b.askMode(m) } }
        }
        if args.contains("--compare"), let b = ses as? BrowserSession {     // test: the two pictures, the last pair, then away
            b.onCompareEnd = { logLine("COMPARE ended on the TV") }
            Task {
                var m = AngleMatch(); let a = ViewingAngle(side: -1, height: -1)
                try await Task.sleep(nanoseconds: 9_000_000_000); b.compare(m, a)
                while !m.last { _ = m.pick(m.pictures[0] > m.pictures[1] ? 1 : 2) }
                try await Task.sleep(nanoseconds: 5_000_000_000); b.compare(m, a)
                try await Task.sleep(nanoseconds: 5_000_000_000); b.compare(nil, a); b.setAngle(ViewingAngle(on: true, tuned: true, level: 0.6, side: -1))
                try await Task.sleep(nanoseconds: 5_000_000_000); b.compare(m, a)
            }
        }
        if args.contains("--angle-later") {     // test: change the viewing angle while casting
            Task { while true { for (on, k) in [(true, 0.5), (true, 1.0), (false, 1.0)] { try await Task.sleep(nanoseconds: 3_000_000_000); (ses as? BrowserSession)?.setAngle(ViewingAngle(on: on, tuned: true, level: 0.6 * k, side: -1)) } } }
        }
        try await Task.sleep(nanoseconds: UInt64((Double(value("--seconds") ?? "") ?? 3600) * 1e9))
        await ses.stop()
        logLine("STOPPED")
        return 0
    } catch {
        logLine("Error: \(error.localizedDescription)")
        return 1
    }
}

/// Draws the window's main states to pictures without showing anything: --snapshot FOLDER
@MainActor func snapshots(_ folder: String) {
    if let u = Bundle.main.url(forResource: "BeltoileIcon", withExtension: "icns"), let i = NSImage(contentsOf: u) { NSApp.applicationIconImage = i }
    let kept = UserDefaults.standard.object(forKey: "extend"), angle = UserDefaults.standard.object(forKey: "seat")
    defer { UserDefaults.standard.set(kept, forKey: "extend"); UserDefaults.standard.set(angle, forKey: "seat") }     // pictures must not change the person's choice
    func shot(_ name: String, dark: Bool, new: String? = nil, step: Updater.Step = .none, _ set: (Model) -> Void) {
    let m = Model(); m.devices = []; set(m)
        let host = NSHostingView(rootView: ContentView(m: m, up: Updater(m, pretend: new.map { .init(version: $0, page: Update.feed) }, step: step)).background(Color(nsColor: .windowBackgroundColor)).environment(\.controlActiveState, .key))
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/\(name).png"))
    }
    shot("1-start", dark: false) { _ in }
    shot("16-update-idle", dark: false, new: "9.9") { _ in }
    shot("23-update-loading", dark: false, new: "9.9", step: .loading) { _ in }
    shot("24-update-waiting", dark: true, new: "9.9", step: .waiting) { $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind" }
    shot("17-update-casting", dark: true, new: "9.9") { $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind" }
    for (n, name) in ["tv", "tv.fill"].enumerated() {
        guard let i = menuBarIcon(name, dot: true, "") else { continue }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(i.size.width * 8), pixelsHigh: Int(i.size.height * 8), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = i.size; NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep); i.draw(in: NSRect(origin: .zero, size: i.size)); NSGraphicsContext.current = nil
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/18-menubar-\(n).png"))
    }
    shot("2-waiting", dark: true) { $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821" }
    shot("3-on-tv", dark: false) { $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.extend = true; $0.viewer = "TV connected. Quick mode: about 0.05 s behind, 30 updates a second." }
    shot("5-smooth", dark: true) { $0.extend = false; $0.sound = false; $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Smooth video: 1.2 s behind, plus the TV's own delay." }
    shot("6-auto", dark: false) { $0.extend = true; $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind, 30 updates a second." }
    shot("7-angle", dark: false) { $0.extend = true; $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind"; $0.pane = .angle; $0.angle = ViewingAngle(on: true, tuned: true, level: 0.6, side: -1); $0.angleWork = "This Mac does this work." }
    shot("14-angle-idle", dark: false) {  $0.angle = ViewingAngle(on: true, tuned: true, level: 0.2, side: -1) }
    shot("15-angle-closed", dark: true) { $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind";  $0.angle = ViewingAngle(on: false, tuned: true, level: 0.2, side: -1) }
    shot("8-angle-new", dark: true) { $0.extend = true; $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind"; $0.pane = .angle; $0.angle = ViewingAngle() }
    shot("12-compare", dark: false) { $0.extend = true; $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind"; $0.pane = .angle; $0.angle = ViewingAngle(); $0.startMatch() }
    shot("13-compare-last", dark: true) { $0.extend = true; $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind"; $0.pane = .angle; $0.angle = ViewingAngle(); $0.startMatch(); while $0.match?.last == false { $0.pick($0.match!.pictures[0] > $0.match!.pictures[1] ? 1 : 2) } }
    let tv = BrowserSession.Guest(id: "1", name: "Sony BRAVIA 4K GB", ip: "192.168.0.20", connected: true, cut: false, once: false)
    shot("9-asks", dark: false) { $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.asks = [Ask(id: "a", name: "Sony BRAVIA 4K GB", ip: "192.168.0.20", at: 0, number: 47)] }
    shot("10-devices", dark: true) { $0.pane = .devices; $0.extend = true; $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode: about 0.05 s behind"
        $0.guests = [tv, .init(id: "2", name: "Android, tx90pro", ip: "192.168.0.21", connected: false, cut: true, once: false), .init(id: "3", name: "iPad", ip: "192.168.0.22", connected: false, cut: false, once: true)] }
    let two = [Device(id: "1", name: "Sony BRAVIA 4K GB", print: "", added: Date(), seen: Date(timeIntervalSinceNow: -7200), ip: ""), Device(id: "2", name: "Android, tx90pro", print: "", added: Date(), seen: Date(timeIntervalSinceNow: -400000), ip: "")]
    shot("25-asks-two", dark: true) { $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.asks = [Ask(id: "a", name: "Sony BRAVIA 4K GB", ip: "192.168.0.20", at: 0, number: 47), Ask(id: "b", name: "Android, tx90pro", ip: "192.168.0.21", at: 1, number: 82)] }
    // The longest pages, to see that they fit.
    shot("26-asks-three", dark: false, new: "9.9") { $0.extend = true; $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.asks = [47, 82, 15].map { Ask(id: "\($0)", name: "Sony BRAVIA 4K GB", ip: "192.168.0.\($0)", at: 0, number: $0) } }
    shot("19-longest-idle", dark: true, new: "9.9") { $0.extend = true; $0.pageCode = false; $0.devices = two; $0.angle = ViewingAngle(on: true, tuned: true, level: 0.2, side: -1) }
    shot("20-others", dark: true) { $0.pane = .others }
    shot("21-another", dark: false) { $0.state = .casting("a web browser"); $0.pageURL = "http://192.168.0.118:8080"; $0.code = "4821"; $0.viewer = "TV connected. Auto. Quick mode."; $0.pane = .another }
    shot("22-many", dark: false) { m in m.devices = (0..<14).map { Device(id: "\($0)", name: "TV \($0)", print: "", added: Date(), seen: Date(timeIntervalSinceNow: -7200), ip: "") }; m.pane = .devices }
    shot("11-trusted", dark: false) { $0.pane = .devices; $0.devices = [Device(id: "1", name: "Sony BRAVIA 4K GB", print: "", added: Date(), seen: Date(timeIntervalSinceNow: -7200), ip: ""), Device(id: "2", name: "Android, tx90pro", print: "", added: Date(), seen: Date(timeIntervalSinceNow: -400000), ip: "")] }
    shot("4-problem", dark: true) { $0.message = "A second screen needs Screen Recording permission. Turn on Beltoile in System Settings > Privacy & Security > Screen & System Audio Recording, then reopen the app." }
}

/// Two copies at once take two ports, and a TV stays with the first. So offer to close the one that is open already.
@MainActor func onlyCopy() {
    OldSelf.close(args)
    let others = OldSelf.others().filter { $0.activationPolicy == .regular }
    guard let other = others.first else { return }
    let theirs = other.bundleURL.flatMap { NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String }
    let a = NSAlert()
    a.messageText = "Beltoile Is Already Open"
    a.informativeText = "\(other.bundleURL?.path ?? "Another copy")\(theirs.map { ", version \($0)" } ?? "").\n\nWith two copies open, your TV can stay connected to the other one. Closing it stops its casting."
    a.addButton(withTitle: "Close the Other Copy")
    a.addButton(withTitle: "Keep the Other Copy")
    NSApp.activate()
    guard a.runModal() == .alertFirstButtonReturn else { other.activate(); exit(0) }
    others.forEach { $0.terminate() }
    let end = Date(timeIntervalSinceNow: 8)
    while others.contains(where: OldSelf.alive), Date() < end { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) }
}

signal(SIGPIPE, SIG_IGN)
let args = Array(CommandLine.arguments.dropFirst())
if args.contains(where: { ["--discover", "--dlna", "--miracast", "--browser"].contains($0) }) {
    Task.detached { exit(await commandLine(args)) }
    dispatchMain()
} else if args.contains("--check-update") || args.contains("--self-update") {
    Task.detached { exit(await Update.commandLine(args)) }
    dispatchMain()
} else if args.contains("--take-new-name") {
    print(takeNewName()?.lastPathComponent ?? "unchanged")
} else if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    MainActor.assumeIsolated { _ = NSApplication.shared; snapshots(args[i + 1]); print(AppDelegate().menuText()) }
} else {
    let known = UserDefaults.standard.object(forKey: "tookOver") != nil && !UserDefaults.standard.bool(forKey: "toldNewName")
    takeOverSettings()
    if !UserDefaults.standard.bool(forKey: "codeOnSince2.12") { UserDefaults.standard.set(true, forKey: "codeOnSince2.12"); UserDefaults.standard.set(true, forKey: "pageCode") }     // on for everybody once; it can be turned off again
    MainActor.assumeIsolated {
        let app = NSApplication.shared, delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        onlyCopy()
        if let new = takeNewName() { logLine("Now at \(new.path)"); Update.reopenAfterQuit(at: new.path); exit(0) }
        UserDefaults.standard.set(true, forKey: "toldNewName")
        if known {
            let a = NSAlert()
            a.messageText = "TellyBeam is now called Beltoile"
            a.informativeText = "Only the name is new. Your settings and the TVs you allowed are still here."
            NSApp.activate(); a.runModal()
        }
        withExtendedLifetime(delegate) { app.run() }
    }
}
