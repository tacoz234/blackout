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
    check((try? Updater.verify(data, sha256: nil)) == nil, "missing hash is refused")

    let twins = [(legacy: "1-2-0", key: "A"), (legacy: "1-2-0", key: "B")]
    check(Settings.migrate(["1-2-0", "keep"], displays: twins) == ["A", "B", "keep"], "old display choices are converted")
    check(Settings.migrate(["A"], displays: twins) == ["A"], "excluding one of two identical displays keeps the other")
    check(Set(Hotkey.choices.map { $0.label }).count == Hotkey.choices.count, "hotkey choices are distinct")

    print(failures == 0 ? "All passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}
