import Foundation

// Logic tests, compiled in place of the app by `build.sh --test`. They never open a window.
func runTests() -> Never {
    var failures = 0
    func check(_ ok: Bool, _ what: String) {
        print((ok ? "ok    " : "FAIL  ") + what)
        if !ok { failures += 1 }
    }

    check(Updater.isNewer("1.10.0", than: "1.9.9"), "versions compare numerically")
    check(!Updater.isNewer("1.2.0", than: "1.2.0"), "same version isn't newer")
    check(!Updater.isNewer("1.2.0-test", than: "1.2.0"), "suffixes are ignored")
    check(!Updater.isNewer("junk", than: "0.0.1"), "junk is never newer")

    let data = Data("abc".utf8)
    let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    check((try? Updater.verify(data, sha256: hash.uppercased())) != nil, "matching hash is accepted")
    check((try? Updater.verify(data, sha256: String(repeating: "0", count: 64))) == nil, "wrong hash is refused")

    let fixture = URL(fileURLWithPath: "../release/fixture")
    let manifest = (try? Data(contentsOf: fixture.appendingPathComponent("checksums.txt"))) ?? Data()
    let signature = (try? Data(contentsOf: fixture.appendingPathComponent("checksums.txt.sig"))) ?? Data()
    func signed(_ manifest: Data, _ signature: Data, _ version: String, _ asset: String) -> String? {
        try? Updater.signedHash(manifest: manifest, signature: signature, version: version, asset: asset)
    }
    let version = "0.0.0-fixture", asset = "Blackout-0.0.0-fixture-macos.dmg"
    check(signed(manifest, signature, version, asset) == String(repeating: "cd", count: 32), "signed checksums are accepted")
    check(signed(manifest + Data("x".utf8), signature, version, asset) == nil, "tampered checksums are refused")
    check(signed(manifest, Data("junk!".utf8), version, asset) == nil, "malformed signature is refused")
    check(signed(manifest, signature, "9.0.0", asset) == nil, "another version's signature is refused")
    check(signed(manifest, signature, version, "other.dmg") == nil, "unlisted file is refused")

    func quiet(background: Bool = false, last: String? = "1.4.0", login: TimeInterval? = 9000) -> Bool {
        Launch.isQuiet(background: background, version: "1.4.0", lastVersion: last, sinceLogin: login)
    }
    check(!quiet(), "opening the app blacks out")
    check(!quiet(login: nil), "opening the app blacks out when the login time is unknown")
    check(quiet(background: true), "a background launch doesn't black out")
    check(quiet(login: 20), "a launch at login doesn't black out")
    check(quiet(last: "1.3.0"), "the first launch after an update doesn't black out")
    check(quiet(last: nil), "the first launch ever doesn't black out")
    check(Launch.ignoresReopen(quiet: true, sinceLaunch: 1, sinceLogin: 9000), "a second automatic launch doesn't black out")
    check(Launch.ignoresReopen(quiet: true, sinceLaunch: 60, sinceLogin: 70), "reopening during login doesn't black out")
    check(!Launch.ignoresReopen(quiet: true, sinceLaunch: 60, sinceLogin: 9000), "opening the running app blacks out")

    let twins = [(legacy: "1-2-0", key: "A"), (legacy: "1-2-0", key: "B")]
    check(Settings.migrate(["1-2-0", "keep"], displays: twins) == ["A", "B", "keep"], "old display choices are converted")
    check(Settings.migrate(["A"], displays: twins) == ["A"], "excluding one of two identical displays keeps the other")
    check(Set(Hotkey.choices.map { $0.label }).count == Hotkey.choices.count, "hotkey choices are distinct")

    print(failures == 0 ? "All passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}
