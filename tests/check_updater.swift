import AppKit
// Stands in for the rest of the app, so that tests/update.sh can press the Update button without a window or a cast.
struct CastError: LocalizedError { let text: String; init(_ t: String) { text = t }; var errorDescription: String? { text } }
@MainActor func silent(_ a: NSAlert) -> NSApplication.ModalResponse { out("ALERT " + a.messageText); return .alertSecondButtonReturn }
func out(_ s: String) { print(s); fflush(stdout) }
func logLine(_ s: String) { if s.hasSuffix("installed") { out("installed") } else if s.hasSuffix("installed at quit") { out("installed at quit") } else if s.contains("could not") { out(s) } }
@MainActor final class Model { enum State: Equatable { case idle, casting }; var state = State.idle, newVersion = "" }

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    let model = Model(); lazy var up = Updater(model)
    func applicationDidFinishLaunching(_ n: Notification) {
        guard CommandLine.arguments.count > 1 else { exit(0) }      // the copy that was opened again
        let how = CommandLine.arguments[1]
        model.state = how == "idle" ? .idle : .casting
        up.update()
        Task {
            for _ in 0..<100 where up.step == .loading { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard how != "idle" else { return }
            out(up.step == .waiting ? "waiting" : "BAD \(up.step)")
            up.whenFree(); try? await Task.sleep(nanoseconds: 300_000_000)      // still casting: nothing may happen
            out("still " + ((NSDictionary(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String) ?? "?"))
            if how == "quit" { up.quitting = true; model.state = .idle; up.whenFree(); NSApp.terminate(nil) } else { model.state = .idle; up.whenFree() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { out("too slow"); exit(1) }
    }
    func applicationWillTerminate(_ n: Notification) { up.atQuit() }
}
let app = NSApplication.shared, d = MainActor.assumeIsolated { Delegate() }
app.delegate = d; app.setActivationPolicy(.accessory); app.run()
