import Foundation

/// The app was called CastMirror up to 2.8. On its first start under the new name it takes over the saved choices,
/// among them the id by which TVs recognize this Mac. The old ones stay where they are.
func takeOverSettings(from old: String = "local.castmirror", into new: UserDefaults = .standard) {
    guard new.object(forKey: "tookOver") == nil else { return }
    for (k, v) in UserDefaults.standard.persistentDomain(forName: old) ?? [:] { new.set(v, forKey: k) }
    new.set(true, forKey: "tookOver")
}
