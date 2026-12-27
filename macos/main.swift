import AppKit
import Carbon.HIToolbox
import ColorSync
import CryptoKit
import IOKit.pwr_mgt
import Security

// Pure-black, truly full-screen blackout for OLED displays.
// Lives in the menu bar; ⌃⌥⌘B toggles the blackout, Escape ends it.

enum Settings {
    private static let d = UserDefaults.standard

    static func register() {
        d.register(defaults: ["keepAwake": true, "exitOnInput": false, "clockOnMove": false, "clock24Hour": false,
                              "endOnLock": true, "timerMinutes": 0, "hotkey": Hotkey.choices[0].label, "excludedDisplays": [String](),
                              "autoUpdate": true])
    }

    static var keepAwake: Bool { get { d.bool(forKey: "keepAwake") } set { d.set(newValue, forKey: "keepAwake") } }
    static var exitOnInput: Bool { get { d.bool(forKey: "exitOnInput") } set { d.set(newValue, forKey: "exitOnInput") } }
    static var clockOnMove: Bool { get { d.bool(forKey: "clockOnMove") } set { d.set(newValue, forKey: "clockOnMove") } }
    static var clock24Hour: Bool { get { d.bool(forKey: "clock24Hour") } set { d.set(newValue, forKey: "clock24Hour") } }
    static var endOnLock: Bool { get { d.bool(forKey: "endOnLock") } set { d.set(newValue, forKey: "endOnLock") } }
    static var autoUpdate: Bool { get { d.bool(forKey: "autoUpdate") } set { d.set(newValue, forKey: "autoUpdate") } }
    static var timerMinutes: Int { get { d.integer(forKey: "timerMinutes") } set { d.set(newValue, forKey: "timerMinutes") } }
    static var hotkey: String { get { d.string(forKey: "hotkey") ?? "" } set { d.set(newValue, forKey: "hotkey") } }
    // The version that last ran, to recognize the first launch after an update.
    static var lastVersion: String? { get { d.string(forKey: "lastVersion") } set { d.set(newValue, forKey: "lastVersion") } }
    static var excludedDisplays: Set<String> {
        get { Set(d.stringArray(forKey: "excludedDisplays") ?? []) }
        set { d.set(Array(newValue), forKey: "excludedDisplays") }
    }

    // Converts display choices saved by 1.3.0 and earlier, for the displays attached now.
    static func migrate(_ excluded: Set<String>, displays: [(legacy: String, key: String)]) -> Set<String> {
        var result = excluded
        for display in displays where display.legacy != display.key && excluded.contains(display.legacy) {
            result.remove(display.legacy)
            result.insert(display.key)
        }
        return result
    }
}

// Opening Blackout blacks out, but only when a person opens it. macOS also opens it by itself at login
// (as a login item, or reopening the last session's apps) and after an update, not always passing on
// --background. Those launches must only get it ready in the menu bar.
enum Launch {
    static let loginPeriod: TimeInterval = 120
    static let settlePeriod: TimeInterval = 5

    static func isQuiet(background: Bool, version: String, lastVersion: String?, sinceLogin: TimeInterval?) -> Bool {
        background || version != lastVersion || isLogin(sinceLogin)
    }

    // A request to open the running copy can be a second automatic launch, arriving just after the first.
    static func ignoresReopen(quiet: Bool, sinceLaunch: TimeInterval, sinceLogin: TimeInterval?) -> Bool {
        (quiet && sinceLaunch < settlePeriod) || isLogin(sinceLogin)
    }

    private static func isLogin(_ sinceLogin: TimeInterval?) -> Bool {
        guard let sinceLogin = sinceLogin else { return false }
        return sinceLogin >= 0 && sinceLogin < loginPeriod
    }

    // Seconds since this user logged in at the screen, or nil if unknown.
    static var sinceLogin: TimeInterval? {
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        var latest: TimeInterval?
        setutxent()
        defer { endutxent() }
        while let entry = getutxent()?.pointee {
            guard entry.ut_type == USER_PROCESS, text(entry.ut_line) == "console", text(entry.ut_user) == NSUserName() else { continue }
            latest = max(latest ?? 0, TimeInterval(entry.ut_tv.tv_sec))
        }
        return latest.map { Date().timeIntervalSince1970 - $0 }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
    }
    // Survives reboots and reconnects, unlike the display ID, and tells identical monitors apart.
    var stableKey: String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
              let text = CFUUIDCreateString(nil, uuid) else { return legacyKey }
        return text as String
    }
    // Used by 1.3.0 and earlier. Identical monitors without serial numbers share one.
    var legacyKey: String {
        let id = displayID
        return "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
    }
}

final class BlackWindow: NSWindow {
    let targetScreen: NSScreen
    var onEnd: (() -> Void)?
    var onMouseMove: (() -> Void)?
    // While set, the cursor is swapped for a blank one over this window. Unlike NSCursor.hide(),
    // this doesn't depend on the app being frontmost or on hide/unhide counts, which other apps
    // (e.g. mouse utilities) and the activation race can disturb.
    var cursorHidden = false {
        didSet {
            guard cursorHidden != oldValue else { return }
            invalidateCursorRects(for: contentView!)
            if frame.contains(NSEvent.mouseLocation) { (cursorHidden ? Self.blankCursor : NSCursor.arrow).set() }
        }
    }
    static let blankCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    private let overlay = NSTextField(labelWithString: "")
    private var flashGeneration = 0

    init(screen: NSScreen) {
        targetScreen = screen
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        isReleasedWhenClosed = false
        level = .screenSaver          // above menu bar, Dock, everything
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(screen.frame, display: true)   // full frame, incl. menu bar/notch strip

        let content = BlackView()
        contentView = content
        content.wantsLayer = true
        overlay.textColor = NSColor(white: 0.6, alpha: 1)
        overlay.alphaValue = 0
        overlay.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            overlay.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        // Mouse movement is event-driven (no polling), and only over this window, even when unfocused.
        content.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        let isEscape = event.keyCode == UInt16(kVK_Escape)
        let isCmdQ = event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "q"
        if isEscape || isCmdQ || Settings.exitOnInput { onEnd?() }
    }

    override func mouseDown(with event: NSEvent) {
        if Settings.exitOnInput { onEnd?(); return }
        // If focus went elsewhere, a click on the black screen takes it back so Escape works again.
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if cursorHidden { Self.blankCursor.set() }
    }

    override func mouseMoved(with event: NSEvent) {
        if cursorHidden { Self.blankCursor.set() }
        onMouseMove?()
    }

    override func mouseExited(with event: NSEvent) {
        if cursorHidden { NSCursor.arrow.set() }
    }

    // Shows centered text, holds it, then fades it out over 1s. Calling again restarts the hold.
    func flash(_ text: String, font: NSFont, hold: TimeInterval) {
        flashGeneration += 1
        let generation = flashGeneration
        overlay.stringValue = text
        overlay.font = font
        overlay.alphaValue = 1
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [weak self] in
            guard let self, generation == self.flashGeneration else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 1.0
                self.overlay.animator().alphaValue = 0
            }
        }
    }
}

// Keeps the blank cursor applied via cursor rects whenever the window is key.
final class BlackView: NSView {
    override func resetCursorRects() {
        if (window as? BlackWindow)?.cursorHidden == true { addCursorRect(bounds, cursor: BlackWindow.blankCursor) }
    }
}

final class BlackoutController {
    private(set) var isActive = false
    private var windows: [BlackWindow] = []
    private var layout: [CGDirectDisplayID: NSRect] = [:]   // the displays when `windows` was built
    private var autoExitTimer: Timer?
    private var tookFocus = false
    private var coverExcluded = false
    private var startedAt = Date()
    private var anchor = NSPoint.zero
    private var assertion: IOPMAssertionID = 0
    private var cursorHidden = false
    private var systemCursorHidden = false   // balances NSCursor.hide()/unhide()
    private var cursorTimer: Timer?

    init() {
        // Activation is asynchronous, so NSCursor.hide() only sticks once the app is frontmost.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.setCursorHidden(self.cursorHidden)
        }
    }

    func toggle() { isActive ? stop() : start() }

    func start() {
        // While a dialog is open, no other window gets keys or clicks, so a blackout over it couldn't be ended.
        guard !isActive, NSApp.modalWindow == nil else { return }
        isActive = true
        // Choosing no connected display means all of them, but only when starting. If the chosen display
        // disconnects later, the blackout must not jump to the one with the game on it.
        coverExcluded = NSScreen.screens.allSatisfy { Settings.excludedDisplays.contains($0.stableKey) }
        // Only take focus when every screen is covered, so blacking out a second display never
        // pulls focus from a fullscreen game on the main one.
        tookFocus = coveredScreens().count == NSScreen.screens.count
        if tookFocus { NSApp.activate(ignoringOtherApps: true) }
        buildWindows()
        setCursorHidden(true)
        let hint = tookFocus ? "Press escape to exit"
            : Hotkey.isRegistered ? "Press \(Hotkey.current.label) to exit" : "Click here, then press escape to exit"
        primaryWindow?.flash(hint, font: .systemFont(ofSize: 28, weight: .medium), hold: 2.5)
        applyKeepAwake()
        resetTimer()
        startedAt = Date()
        anchor = NSEvent.mouseLocation
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        autoExitTimer?.invalidate()
        autoExitTimer = nil
        cursorTimer?.invalidate()
        cursorTimer = nil
        setCursorHidden(false)
        closeWindows()
        Hotkey.setEscape(false)
        NSApp.presentationOptions = []
        if tookFocus { NSApp.hide(nil) }   // hand focus back to the previous app
        applyKeepAwake()
    }

    private func coveredScreens() -> [NSScreen] {
        NSScreen.screens.filter { coverExcluded || !Settings.excludedDisplays.contains($0.stableKey) }
    }

    // Closes every black window the app has, not just the ones in `windows`. One left behind would be hidden
    // with the app, then cover the screen again, with nothing to end it, once a dialog brought the app back.
    private func closeWindows() {
        windows = []
        NSApp.windows.filter { $0 is BlackWindow }.forEach { $0.close() }
    }

    func buildWindows() {
        closeWindows()
        layout = Self.currentLayout
        let screens = coveredScreens()
        // Only lock down the Dock/menu bar/app switching when every screen is covered;
        // otherwise the uncovered screens should stay usable.
        let coversAll = tookFocus && screens.count == NSScreen.screens.count
        // macOS may refuse to give us focus, and then the windows never see Escape. The system-wide one still works.
        Hotkey.setEscape(coversAll)
        NSApp.presentationOptions = coversAll
            ? [.hideDock, .hideMenuBar, .disableProcessSwitching] : []
        windows = screens.map { screen in
            let w = BlackWindow(screen: screen)
            w.onEnd = { [weak self] in DispatchQueue.main.async { self?.stop() } }
            w.onMouseMove = { [weak self, weak w] in if let w { self?.mouseMoved(in: w) } }
            w.cursorHidden = cursorHidden
            if tookFocus { w.makeKeyAndOrderFront(nil) } else { w.orderFrontRegardless() }
            return w
        }
        if tookFocus { primaryWindow?.makeKey() }
    }

    // Called when the chosen displays change in the menu.
    func displaysChosen() {
        guard isActive else { return }
        coverExcluded = false
        if coveredScreens().isEmpty { stop() } else { buildWindows() }   // stop if there's nothing left to black out
    }

    // Hiding the menu bar counts as a screen change too, so only rebuild when the displays really changed.
    func screensChanged() {
        if isActive && layout != Self.currentLayout { buildWindows() }
    }

    private static var currentLayout: [CGDirectDisplayID: NSRect] {
        Dictionary(NSScreen.screens.map { ($0.displayID, $0.frame) }, uniquingKeysWith: { first, _ in first })
    }

    func resetTimer() {
        autoExitTimer?.invalidate()
        autoExitTimer = nil
        guard Settings.timerMinutes > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(Settings.timerMinutes * 60), repeats: false) {
            [weak self] _ in self?.stop()
        }
        timer.tolerance = 5
        autoExitTimer = timer
    }

    func applyKeepAwake() {
        let want = isActive && Settings.keepAwake
        if want && assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "Blackout is covering the screen" as CFString, &assertion)
        } else if !want && assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
    }

    // Hidden: blank cursor over every black window, plus a real NSCursor.hide() while the app is
    // frontmost (so it stays hidden even between windows or over the menu bar strip).
    private func setCursorHidden(_ hidden: Bool) {
        cursorHidden = hidden
        windows.forEach { $0.cursorHidden = hidden }
        let wantSystemHidden = hidden && NSApp.isActive
        if wantSystemHidden && !systemCursorHidden { NSCursor.hide() }
        if !wantSystemHidden && systemCursorHidden { NSCursor.unhide() }
        systemCursorHidden = wantSystemHidden
    }

    private var primaryWindow: BlackWindow? {
        let main = NSScreen.screens.first?.displayID
        return windows.first { $0.targetScreen.displayID == main } ?? windows.first
    }

    // Called when the mouse moves over one of the black windows (movement elsewhere is ignored).
    private func mouseMoved(in window: BlackWindow) {
        guard isActive else { return }
        let p = NSEvent.mouseLocation
        // Ignore the mouse briefly after starting, so the click/hotkey that started it doesn't end it.
        if Date().timeIntervalSince(startedAt) < 1 { anchor = p; return }
        guard abs(p.x - anchor.x) + abs(p.y - anchor.y) >= 6 else { return }
        anchor = p
        if Settings.exitOnInput { DispatchQueue.main.async { self.stop() }; return }
        showCursorBriefly()
        if Settings.clockOnMove {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = Settings.clock24Hour ? "HH:mm" : "h:mm a"
            let time = formatter.string(from: Date())
            window.flash(time, font: .systemFont(ofSize: 160, weight: .ultraLight), hold: 2)
        }
    }
}

extension BlackoutController {
    // Shows the cursor while the mouse is moving, and hides it again after 2s without movement.
    fileprivate func showCursorBriefly() {
        setCursorHidden(false)
        cursorTimer?.invalidate()
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.setCursorHidden(true)
        }
    }
}

// System-wide hotkey via Carbon, which needs no Accessibility permission.
enum Hotkey {
    struct Choice { let label: String; let key: Int; let carbon: Int; let menuKey: String; let menuModifiers: NSEvent.ModifierFlags }
    static let off = "Off"
    static let choices = [
        Choice(label: "⌃⌥⌘B", key: kVK_ANSI_B, carbon: controlKey | optionKey | cmdKey,
               menuKey: "b", menuModifiers: [.control, .option, .command]),
        Choice(label: "⌃⌥⇧⌘B", key: kVK_ANSI_B, carbon: controlKey | optionKey | shiftKey | cmdKey,
               menuKey: "b", menuModifiers: [.control, .option, .shift, .command]),
        Choice(label: "⌃⇧F12", key: kVK_F12, carbon: controlKey | shiftKey,
               menuKey: "\u{F70F}", menuModifiers: [.control, .shift]),   // NSF12FunctionKey
        Choice(label: off, key: 0, carbon: 0, menuKey: "", menuModifiers: []),
    ]
    static var current: Choice { choices.first { $0.label == Settings.hotkey } ?? choices[0] }

    static var handler: (() -> Void)?
    static var escapeHandler: (() -> Void)?
    private(set) static var isRegistered = false
    private static var ref: EventHotKeyRef?
    private static var escapeRef: EventHotKeyRef?
    private static let signature = OSType(0x424C_4B54)   // 'BLKT'
    private static let toggleID: UInt32 = 1, escapeID: UInt32 = 2

    static func install(_ handler: @escaping () -> Void, escape: @escaping () -> Void) {
        self.handler = handler
        escapeHandler = escape
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let isEscape = id.id == Hotkey.escapeID
            DispatchQueue.main.async { isEscape ? Hotkey.escapeHandler?() : Hotkey.handler?() }
            return noErr
        }, 1, &spec, nil, nil)
        apply()
    }

    // Registers the chosen hotkey in place of the previous one.
    static func apply() {
        if let old = ref { UnregisterEventHotKey(old) }
        ref = nil
        isRegistered = false
        guard current.label != off else { return }
        let id = EventHotKeyID(signature: signature, id: toggleID)
        let status = RegisterEventHotKey(UInt32(current.key), UInt32(current.carbon),
                                         id, GetApplicationEventTarget(), 0, &ref)
        isRegistered = status == noErr
    }

    // Takes over Escape everywhere, so only while a blackout covers every screen.
    static func setEscape(_ on: Bool) {
        if on, escapeRef == nil {
            RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: signature, id: escapeID),
                                GetApplicationEventTarget(), 0, &escapeRef)
        } else if !on, let old = escapeRef {
            UnregisterEventHotKey(old)
            escapeRef = nil
        }
    }
}

// A per-user LaunchAgent that opens Blackout into the menu bar (without blacking out) at login.
// Used instead of SMAppService because it works on macOS 12 and can pass --background.
enum LoginItem {
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/local.blackout.login.plist")

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: url.path) }

    // Running from the disk image or from App Translocation: this path is gone after a restart.
    static var isTemporaryCopy: Bool {
        let app = Bundle.main.bundleURL
        if app.path.contains("/AppTranslocation/") { return true }
        return (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    static func set(_ enabled: Bool) {
        guard enabled else { try? FileManager.default.removeItem(at: url); return }
        guard let exe = Bundle.main.executablePath else { return }
        let plist: [String: Any] = [
            "Label": "local.blackout.login",
            "ProgramArguments": [exe, "--background"],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua",
        ]
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? data.write(to: url)
        }
    }

    // Keeps the agent pointing at this copy of the app if it was moved or reinstalled.
    // Test builds leave it alone, so running one never takes over the installed app's login item.
    static func refresh() { if isEnabled && !Updater.isDevBuild && !isTemporaryCopy { set(true) } }
}

// Finds newer releases on GitHub and installs them over this copy of the app.
enum Updater {
    struct Release { let version, asset: String; let url: URL; let manifest, signature: URL? }

    // Public half of the release signing key (DER). The private half is kept off GitHub; see release/sign.ps1.
    private static let publicKey = "MIIBigKCAYEAwv3KSwgymwW/4W33SvpxeWWb4hwbfLPFryk9nS+MngJz019OKn4VRtSeLbQUBENymLjAHShSQ7RTH7ckggdd28ZIMV8BDJ+2p05m+wU/yAZ1pUwKLtXvLpknPfD1bg0EYp7UaWjpmbeB0dE7BHZ2NAn2ukdoMFzAJm0hYOY2cGa6mUr5/h4vj3SlnCZvlj9CaOg3e8fPv8NeMceCHI/oJqncDwgTKLwM5iyQ8e3p3EoSfTpIrPgQnyK17LLCb2f3HmMAxP77VjNvhLNkVqj+BMXn2skAYN36V6PiboQ6rt5Kurn1AxT+n2yDUPKbcsGV01aK3Lrti6UaQ7X/wW0ELVN7roWFolCyzYz7ljpf28R57dsou/uHT6aaB5QWWInxK5jppf/qO93w0CeFMgusZSuixXGJ6vHDfWVWCb1Zx/RQRzbsc6aEboDyUePhmGPHjxB2au694b8ZPfGIKHGiX4dhcL3bofowf/2GVDLjm3V8lSqGtdL0W6mxv+8cobWlAgMBAAE="

    struct UpdateError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Latest: Decodable {
        let tag_name: String
        let assets: [Asset]
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
    }

    static let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0-dev"

    // Local and CI test builds (e.g. 0.0.0-dev) only check when asked.
    static var isDevBuild: Bool { current.contains("-") }

    // Calls back on the main queue with the latest release if it's newer than this build, otherwise nil.
    static func findNewer(_ done: @escaping (Result<Release?, Error>) -> Void) {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/tacoz234/blackout/releases/latest")!)
        request.setValue("Blackout/\(current)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, error in
            let result = Result<Release?, Error> {
                if let error = error { throw error }
                guard let data = data, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw UpdateError("GitHub didn't return the latest release.")
                }
                let latest = try JSONDecoder().decode(Latest.self, from: data)
                let version = latest.tag_name.hasPrefix("v") ? String(latest.tag_name.dropFirst()) : latest.tag_name
                func url(_ name: String) -> URL? { latest.assets.first { $0.name == name }?.browser_download_url }
                let asset = "Blackout-\(version)-macos.dmg", manifest = "Blackout-\(version)-checksums.txt"
                guard isNewer(version, than: current), let download = url(asset) else { return nil }
                return Release(version: version, asset: asset, url: download, manifest: url(manifest), signature: url(manifest + ".sig"))
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    // Downloads the disk image, checks it against the signed hash, swaps the new app in for this one,
    // and relaunches. On success the app quits; `failed` is called on the main queue otherwise.
    static func install(_ release: Release, failed: @escaping (Error) -> Void) {
        let app = Bundle.main.bundleURL
        // A copy running from the disk image or from App Translocation (a read-only quarantine copy) can't be replaced.
        if app.path.hasPrefix("/Volumes/") || app.path.contains("/AppTranslocation/") {
            failed(UpdateError("Move Blackout to your Applications folder, open it from there, and try again."))
            return
        }
        let fail = { (error: Error) in DispatchQueue.main.async { failed(error) } }
        guard let manifestURL = release.manifest, let signatureURL = release.signature else {
            fail(UpdateError("This release isn't signed, so it wasn't installed."))
            return
        }
        get(manifestURL, failed: fail) { manifest in
            get(signatureURL, failed: fail) { signature in
                do {
                    let hash = try signedHash(manifest: manifest, signature: signature, version: release.version, asset: release.asset)
                    download(release, sha256: hash, over: app, failed: fail)
                } catch { fail(error) }
            }
        }
    }

    private static func get(_ url: URL, failed: @escaping (Error) -> Void, done: @escaping (Data) -> Void) {
        URLSession.shared.dataTask(with: url) { data, response, error in
            if let data = data, (response as? HTTPURLResponse)?.statusCode == 200 { done(data) }
            else { failed(error ?? UpdateError("The download failed.")) }
        }.resume()
    }

    private static func download(_ release: Release, sha256: String, over app: URL, failed: @escaping (Error) -> Void) {
        URLSession.shared.downloadTask(with: release.url) { downloaded, _, error in
            do {
                if let error = error { throw error }
                guard let downloaded = downloaded else { throw UpdateError("The download failed.") }
                try replace(app, with: downloaded, sha256: sha256)   // unmounts and cleans up before we quit

                // Wait for this copy to quit, then open the new one into the menu bar.
                let relaunch = Process()
                relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
                relaunch.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; open \"$0\" --args --background", app.path]
                try relaunch.run()
                DispatchQueue.main.async { NSApp.terminate(nil) }
            } catch {
                failed(error)
            }
        }.resume()
    }

    private static func replace(_ app: URL, with downloaded: URL, sha256: String) throws {
        let fm = FileManager.default
        // On the same volume as the app, so the final swap is a simple rename.
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: work) }
        let dmg = work.appendingPathComponent("Blackout.dmg")
        try fm.moveItem(at: downloaded, to: dmg)
        try verify(try Data(contentsOf: dmg), sha256: sha256)
        let mount = work.appendingPathComponent("mount")
        try run("/usr/bin/hdiutil", "attach", dmg.path, "-nobrowse", "-readonly", "-mountpoint", mount.path)
        defer { try? run("/usr/bin/hdiutil", "detach", mount.path, "-force") }
        let staged = work.appendingPathComponent("Blackout.app")
        try run("/usr/bin/ditto", mount.appendingPathComponent("Blackout.app").path, staged.path)
        _ = try fm.replaceItemAt(app, withItemAt: staged)
    }

    // Returns the hash that the signed checksum list gives for a file, or throws if the list isn't genuine.
    // GitHub's own hashes only catch corruption: whoever can replace a release can replace those too.
    static func signedHash(manifest: Data, signature: Data, version: String, asset: String) throws -> String {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        let text = String(decoding: signature, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = String(decoding: manifest, as: UTF8.self).components(separatedBy: "\n")
        guard let der = Data(base64Encoded: publicKey), let raw = Data(base64Encoded: text),
              let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, manifest as CFData, raw as CFData, nil),
              lines.first == "Blackout \(version)" else {
            throw UpdateError("The update's signature isn't valid, so it wasn't installed.")
        }
        guard let line = lines.first(where: { $0.dropFirst(64) == "  \(asset)" }) else {
            throw UpdateError("The signed release doesn't include \(asset).")
        }
        return String(line.prefix(64))
    }

    static func verify(_ data: Data, sha256: String) throws {
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == sha256.lowercased() else { throw UpdateError("The download was corrupted. Try again later.") }
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            let numeric = v.split(whereSeparator: { $0 == "-" || $0 == "+" }).first ?? ""
            return numeric.split(separator: ".").map { Int($0) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    private static func run(_ tool: String, _ args: String...) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw UpdateError("\(URL(fileURLWithPath: tool).lastPathComponent) failed while installing the update.")
        }
    }
}

// NSMenuItem that runs a closure. `isOn` shows a checkmark; `stayOpen` keeps the menu open
// after a click (NSMenu always closes after a normal item's action) so several options can be changed.
final class ActionItem: NSMenuItem {
    private let handler: () -> Void
    private let isOn: (() -> Bool)?

    init(_ title: String, isOn: (() -> Bool)? = nil, stayOpen: Bool = false, handler: @escaping () -> Void) {
        self.handler = handler
        self.isOn = isOn
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        refreshState()
        if stayOpen { view = StayOpenView(title: title) }
    }

    required init(coder: NSCoder) { fatalError("unused") }

    @objc private func fire() { handler() }

    func refreshState() { if let isOn = isOn { state = isOn() ? .on : .off } }

    func clickInPlace() {
        handler()
        // Refresh siblings too, so picking an auto-exit time moves the checkmark.
        for case let item as ActionItem in menu?.items ?? [] {
            item.refreshState()
            item.view?.needsDisplay = true
        }
    }
}

// Draws an ActionItem like a standard checkmark item. Clicks on a menu item's view don't close the menu.
final class StayOpenView: NSView {
    private static let font = NSFont.menuFont(ofSize: 0)
    private static let checkX: CGFloat = 9, titleX: CGFloat = 22

    init(title: String) {
        let width = (title as NSString).size(withAttributes: [.font: Self.font]).width + Self.titleX + 20
        super.init(frame: NSRect(x: 0, y: 0, width: ceil(width), height: 22))
        autoresizingMask = .width   // the menu stretches it to its full width
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override func draw(_ dirtyRect: NSRect) {
        guard let item = enclosingMenuItem else { return }
        let highlighted = item.isHighlighted
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.font,
            .foregroundColor: highlighted ? NSColor.selectedMenuItemTextColor : NSColor.labelColor,
        ]
        func text(_ string: String, at x: CGFloat) {
            let height = (string as NSString).size(withAttributes: attrs).height
            (string as NSString).draw(at: NSPoint(x: x, y: (bounds.height - height) / 2), withAttributes: attrs)
        }
        if item.state == .on { text("✓", at: Self.checkX) }
        text(item.title, at: Self.titleX)
    }

    override func mouseUp(with event: NSEvent) { (enclosingMenuItem as? ActionItem)?.clickInPlace() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let blackout = BlackoutController()
    var statusItem: NSStatusItem!
    var availableUpdate: Updater.Release?
    var checkingForUpdate = false, updating = false
    private var launchedQuietly = true
    private let launchedAt = ProcessInfo.processInfo.systemUptime

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.disableRelaunchOnLogin()   // Open at Login is the way to start at login
        launchedQuietly = Launch.isQuiet(background: CommandLine.arguments.contains("--background"), version: Updater.current,
                                         lastVersion: Settings.lastVersion, sinceLogin: Launch.sinceLogin)

        // Only one copy may run: two would each cover the screen, but only one can own the
        // hotkey, so the other's blackout couldn't be ended. Hand off to the running copy instead.
        let me = NSRunningApplication.current
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.blackout")
            .first(where: { $0.processIdentifier != me.processIdentifier && !$0.isTerminated }) {
            if !launchedQuietly, let url = other.bundleURL {
                NSWorkspace.shared.open(url)   // reopens the running copy, which blacks out
            }
            NSApp.terminate(nil)
            return
        }
        Settings.lastVersion = Updater.current
        Settings.register()
        let excluded = Settings.excludedDisplays
        let migrated = Settings.migrate(excluded, displays: NSScreen.screens.map { ($0.legacyKey, $0.stableKey) })
        if migrated != excluded { Settings.excludedDisplays = migrated }
        LoginItem.refresh()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Self.menuBarIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        Hotkey.install({ [weak self] in self?.blackout.toggle() }, escape: { [weak self] in self?.blackout.stop() })

        // First check shortly after launch, then daily.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkForUpdates(manual: false) }
        Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            self?.checkForUpdates(manual: false)
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Hiding the menu bar posts this from inside buildWindows(), so wait for that to finish.
            DispatchQueue.main.async { self?.blackout.screensChanged() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            if Settings.endOnLock { self?.blackout.stop() }
        }

        if !launchedQuietly { blackout.start() }
    }

    // White-outlined black rounded square (matches the Windows tray icon), visible on light and dark menu bars.
    static func menuBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let path = NSBezierPath(roundedRect: NSRect(x: 2, y: 2, width: 14, height: 14), xRadius: 3.5, yRadius: 3.5)
            path.lineWidth = 1.5
            NSColor.black.setFill()
            path.fill()
            NSColor.white.setStroke()
            path.stroke()
            // The app icon's glowing line: blue, with a white-hot center.
            func dash(from x0: CGFloat, to x1: CGFloat, _ color: NSColor) {
                let line = NSBezierPath()
                line.move(to: NSPoint(x: x0, y: 9))
                line.line(to: NSPoint(x: x1, y: 9))
                line.lineWidth = 1.75
                line.lineCapStyle = .round
                color.setStroke()
                line.stroke()
            }
            dash(from: 5.5, to: 12.5, NSColor(srgbRed: 0.25, green: 0.55, blue: 1, alpha: 1))
            dash(from: 8.25, to: 9.75, .white)
            return true
        }
        image.accessibilityDescription = "Blackout"
        return image
    }

    // Opening the app again while it's running blacks out again.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let sinceLaunch = ProcessInfo.processInfo.systemUptime - launchedAt
        if !Launch.ignoresReopen(quiet: launchedQuietly, sinceLaunch: sinceLaunch, sinceLogin: Launch.sinceLogin) { blackout.start() }
        return false
    }

    func applicationWillTerminate(_ note: Notification) { blackout.stop() }

    func checkForUpdates(manual: Bool) {
        guard !checkingForUpdate, !updating, manual || (Settings.autoUpdate && !Updater.isDevBuild) else { return }
        checkingForUpdate = true
        Updater.findNewer { [weak self] result in
            guard let self = self else { return }
            self.checkingForUpdate = false
            switch result {
            case .failure:
                if manual { self.alert("Couldn't Check for Updates", "Check your internet connection and try again.") }
            case .success(let release):
                self.availableUpdate = release
                guard manual else { return }
                if let release = release {
                    let choice = self.alert("Blackout \(release.version) Is Available",
                                            "You have \(Updater.current). Install it now? Blackout will restart.",
                                            buttons: ["Install", "Later"])
                    if choice == .alertFirstButtonReturn { self.installUpdate() }
                } else {
                    self.alert("Blackout Is Up to Date", "You have the latest version (\(Updater.current)).")
                }
            }
        }
    }

    func installUpdate() {
        guard let release = availableUpdate, !updating else { return }
        updating = true
        Updater.install(release) { [weak self] error in
            self?.updating = false
            self?.alert("Couldn't Install the Update", error.localizedDescription)
        }
    }

    @discardableResult
    private func alert(_ title: String, _ message: String, buttons: [String] = ["OK"]) -> NSApplication.ModalResponse {
        // A dialog must never sit behind or under a blackout, where it would block the app unseen.
        blackout.stop()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let header = NSMenuItem(title: "Blackout \(version)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if let update = availableUpdate {
            let item: NSMenuItem = updating
                ? NSMenuItem(title: "Downloading Update…", action: nil, keyEquivalent: "")
                : ActionItem("Update to Blackout \(update.version)…") { [weak self] in self?.installUpdate() }
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let toggle = ActionItem(blackout.isActive ? "End Blackout" : "Black Out Now") { [weak self] in
            self?.blackout.toggle()
        }
        if Hotkey.isRegistered {
            toggle.keyEquivalent = Hotkey.current.menuKey
            toggle.keyEquivalentModifierMask = Hotkey.current.menuModifiers
        }
        menu.addItem(toggle)
        if !Hotkey.isRegistered && Hotkey.current.label != Hotkey.off {
            let warning = NSMenuItem(title: "\(Hotkey.current.label) is in use by another app", action: nil, keyEquivalent: "")
            warning.isEnabled = false
            menu.addItem(warning)
        }
        menu.addItem(.separator())

        let displays = NSMenu()
        for (i, screen) in NSScreen.screens.enumerated() {
            let key = screen.stableKey
            let name = screen.localizedName + (i == 0 ? " (main)" : "")
            displays.addItem(ActionItem(name, isOn: { !Settings.excludedDisplays.contains(key) }, stayOpen: true) { [weak self] in
                var excluded = Settings.excludedDisplays
                if excluded.remove(key) == nil { excluded.insert(key) }
                Settings.excludedDisplays = excluded
                self?.blackout.displaysChosen()
            })
        }
        menu.addItem(submenu("Displays", displays))

        let timer = NSMenu()
        for minutes in [0, 15, 30, 60, 120, 240] {
            let label = minutes == 0 ? "Never"
                : minutes < 60 ? "\(minutes) minutes"
                : "\(minutes / 60) hour\(minutes == 60 ? "" : "s")"
            timer.addItem(ActionItem(label, isOn: { Settings.timerMinutes == minutes }, stayOpen: true) { [weak self] in
                Settings.timerMinutes = minutes
                if self?.blackout.isActive == true { self?.blackout.resetTimer() }
            })
        }
        menu.addItem(submenu("Auto-exit", timer))

        let hotkeys = NSMenu()
        for choice in Hotkey.choices {
            hotkeys.addItem(ActionItem(choice.label, isOn: { Hotkey.current.label == choice.label }, stayOpen: true) {
                Settings.hotkey = choice.label
                Hotkey.apply()
            })
        }
        menu.addItem(submenu("Hotkey", hotkeys))
        menu.addItem(.separator())

        menu.addItem(ActionItem("Keep Display Awake", isOn: { Settings.keepAwake }, stayOpen: true) { [weak self] in
            Settings.keepAwake.toggle()
            self?.blackout.applyKeepAwake()
        })
        menu.addItem(ActionItem("Exit on Mouse Move or Any Key", isOn: { Settings.exitOnInput }, stayOpen: true) {
            Settings.exitOnInput.toggle()
        })
        menu.addItem(ActionItem("Show Clock on Mouse Move", isOn: { Settings.clockOnMove }, stayOpen: true) {
            Settings.clockOnMove.toggle()
        })
        menu.addItem(ActionItem("Use 24-Hour Clock", isOn: { Settings.clock24Hour }, stayOpen: true) {
            Settings.clock24Hour.toggle()
        })
        menu.addItem(ActionItem("End Blackout When Mac Locks", isOn: { Settings.endOnLock }, stayOpen: true) {
            Settings.endOnLock.toggle()
        })
        menu.addItem(ActionItem("Open at Login", isOn: { LoginItem.isEnabled }, stayOpen: true) { [weak self, weak menu] in
            if !LoginItem.isEnabled && LoginItem.isTemporaryCopy {
                menu?.cancelTracking()
                DispatchQueue.main.async {
                    self?.alert("Move Blackout First", "Move Blackout to your Applications folder and open it from there, then turn on Open at Login.")
                }
                return
            }
            LoginItem.set(!LoginItem.isEnabled)
        })
        menu.addItem(.separator())
        menu.addItem(ActionItem("Check for Updates Automatically", isOn: { Settings.autoUpdate }, stayOpen: true) {
            Settings.autoUpdate.toggle()
        })
        menu.addItem(ActionItem(checkingForUpdate ? "Checking for Updates…" : "Check for Updates…") { [weak self] in
            self?.checkForUpdates(manual: true)
        })
        menu.addItem(.separator())
        menu.addItem(ActionItem("Quit Blackout") { NSApp.terminate(nil) })
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}

#if TESTING
runTests()
#else
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#endif
