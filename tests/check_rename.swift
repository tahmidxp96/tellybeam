// swiftc Sources/Rename.swift tests/check_rename.swift -parse-as-library -o /tmp/check && /tmp/check
import Foundation
enum Update { static func blocked(_ u: URL) -> String? { nil } }      // the real one is in Updater.swift
@main struct Check {
    static func main() {
        let a = "local.test.old", b = "local.test.new", new = UserDefaults(suiteName: b)!
        new.removePersistentDomain(forName: b)
        UserDefaults.standard.setPersistentDomain(["macID": "one", "extend": true], forName: a)
        takeOverSettings(from: a, into: new)
        let first = new.string(forKey: "macID") == "one" && new.bool(forKey: "extend")
        new.set("changed", forKey: "macID"); takeOverSettings(from: a, into: new)
        let second = new.string(forKey: "macID") == "changed", kept = UserDefaults.standard.persistentDomain(forName: a)?.count == 2
        for d in [a, b] { UserDefaults.standard.removePersistentDomain(forName: d) }
        print(first ? "ok  " : "FAIL", "settings carried over"); print(second ? "ok  " : "FAIL", "only once"); print(kept ? "ok  " : "FAIL", "old ones untouched")
        exit(first && second && kept ? 0 : 1)
    }
}
