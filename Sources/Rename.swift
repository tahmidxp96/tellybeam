import Foundation

/// The app was called CastMirror up to 2.8 and TellyBeam up to 2.20. After the first change it had a new identifier and takes over the saved choices,
/// among them the id by which TVs recognize this Mac. The old ones stay where they are.
func takeOverSettings(from old: String = "local.castmirror", into new: UserDefaults = .standard) {
    guard new.object(forKey: "tookOver") == nil else { return }
    for (k, v) in UserDefaults.standard.persistentDomain(forName: old) ?? [:] { new.set(v, forKey: k) }
    new.set(true, forKey: "tookOver")
}

/// Versions up to 2.20 put an update where they were themselves, so it starts as TellyBeam.app. It then takes its new name.
/// The identifier and the signer stay the same, so macOS keeps the choices and the Screen Recording permission.
/// Returns the new place, or nil when nothing had to change or could be changed.
func takeNewName(_ here: URL = Bundle.main.bundleURL) -> URL? {
    let new = here.deletingLastPathComponent().appendingPathComponent("Beltoile.app")
    guard here.lastPathComponent == "TellyBeam.app", Update.blocked(here) == nil,
          renamex_np(here.path, new.path, UInt32(RENAME_EXCL)) == 0 else { return nil }      // never over another app
    return new
}
