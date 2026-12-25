import AppKit
// Stands in for the rest of the app, so that tests/update.sh can press the Update button without a window or a cast.
struct CastError: LocalizedError { let text: String; init(_ t: String) { text = t }; var errorDescription: String? { text } }
/// Answers every message as the test says, first button for y. The last answer counts for all that follow.
@MainActor var answers = Array(CommandLine.arguments.dropFirst(2).first ?? "n")
@MainActor func silent(_ a: NSAlert) -> NSApplication.ModalResponse { let c = answers.count > 1 ? answers.removeFirst() : answers.first ?? "n"; out("ASK:\(a.messageText)=\(c)"); return c == "y" ? .alertFirstButtonReturn : .alertSecondButtonReturn }
func out(_ s: String) { print(s); fflush(stdout) }
func logLine(_ s: String) { if s.hasSuffix("installed") { out("installed") } else if s.hasSuffix("installed at quit") { out("installed at quit") } else if s.contains("could not") { out(s) } }
@MainActor final class Model { enum State: Equatable { case idle, casting }; var state = State.idle, newVersion = ""; func stop() async { try? await Task.sleep(nanoseconds: 100_000_000); state = .idle; out("stopped") } }

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    let model = Model(); lazy var up = Updater(model)
    func applicationDidFinishLaunching(_ n: Notification) {
        guard CommandLine.arguments.count > 1 else { exit(0) }      // the copy that was opened again
        let how = CommandLine.arguments[1]
        // An old copy that stays open, also when asked to close, and the new one that takes its place.
        if how == "stay" || how == "stuck" { return }
        if how == "new" { OldSelf.close([]); try? "others \(OldSelf.others().filter { $0.bundleURL == Bundle.main.bundleURL }.count)".write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8); exit(0) }
        model.state = how == "idle" || how == "agreed" ? .idle : .casting
        up.update(agreed: how == "agreed")
        Task {
            for _ in 0..<100 where up.step == .loading { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard how == "stop" || how == "quit" else { return }
            up.whenFree(); try? await Task.sleep(nanoseconds: 300_000_000)      // still casting: nothing may happen
            out("still " + ((NSDictionary(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String) ?? "?"))
            if how == "quit" { up.quitting = true; model.state = .idle; up.whenFree(); NSApp.terminate(nil) } else { model.state = .idle; up.whenFree() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (how == "idle" && answers.first == "n" ? 4 : 12)) { out("too slow"); exit(1) }
    }
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply { CommandLine.arguments.dropFirst().first == "stuck" ? .terminateCancel : .terminateNow }
    func applicationWillTerminate(_ n: Notification) { up.atQuit() }
}
let app = NSApplication.shared, d = MainActor.assumeIsolated { Delegate() }
app.delegate = d; app.setActivationPolicy(.accessory); app.run()
