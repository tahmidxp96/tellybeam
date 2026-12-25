import ScreenCaptureKit

/// Asks through macOS's own sharing picker. Choosing there is the user's consent, so it works without the
/// Screen Recording switch (which is tied to one exact build of an app that has no developer certificate).
@MainActor final class ScreenPicker: NSObject, SCContentSharingPickerObserver {
    private var waiting: CheckedContinuation<SCContentFilter, Error>?
    private static var current: ScreenPicker?

    private struct Closed: Error {}

    static func choose() async throws -> SCContentFilter {
        ScreenChanges.watch()
        for _ in 0..<4 {
            do { return try await ask() } catch is Closed {
                // Closed by the user, unless the screens changed at that moment: then macOS closed it, so ask again.
                try await Task.sleep(nanoseconds: 300_000_000)
                guard ScreenChanges.quietFor < 1.5 else { break }
                try await ScreenChanges.settle()
            }
        }
        throw CastError("No screen was chosen.")
    }

    private static func ask() async throws -> SCContentFilter {
        let p = ScreenPicker()
        current = p
        defer { current = nil }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                p.waiting = k
                let picker = SCContentSharingPicker.shared
                var c = SCContentSharingPickerConfiguration()
                c.allowedPickerModes = [.singleDisplay, .singleWindow, .singleApplication]
                picker.defaultConfiguration = c
                picker.add(p)
                picker.isActive = true
                picker.present()
            }
        } onCancel: { Task { @MainActor in p.finish(.failure(CancellationError())) } }
    }

    private func finish(_ r: Result<SCContentFilter, Error>) {
        guard let k = waiting else { return }
        waiting = nil
        SCContentSharingPicker.shared.remove(self)
        if case .failure = r { SCContentSharingPicker.shared.isActive = false }
        k.resume(with: r)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in self.finish(.success(filter)) }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.finish(.failure(Closed())) }
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in self.finish(.failure(CastError("The macOS screen picker did not open: \(error.localizedDescription)"))) }
    }
}
