import Cocoa
import AVFoundation
import CryptoKit
import ServiceManagement

// Live Wallpaper: plays looping videos behind the desktop icons and moves to the next one on a timer.
//
// As an app (Live Wallpaper.app) it keeps its clips in ~/Library/Application Support/Live Wallpaper/Clips and downloads
// the catalog's clips there on first launch. Built as a bare binary (tools/setup.sh) it plays ~/Wallpapers/clips-hd,
// the folder the clip pipeline fills. LW_DIR overrides either folder; LW_ROTATE sets the interval in seconds.

let fm = FileManager.default
let isApp = Bundle.main.bundleIdentifier != nil
let env = ProcessInfo.processInfo.environment
let supportDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Live Wallpaper")
let clipDir: URL = {
    if let d = env["LW_DIR"], !d.isEmpty { return URL(fileURLWithPath: NSString(string: d).expandingTildeInPath) }
    if isApp { return supportDir.appendingPathComponent("Clips") }
    return fm.homeDirectoryForCurrentUser.appendingPathComponent("Wallpapers/clips-hd")
}()
let catalogURL = URL(string: "https://raw.githubusercontent.com/jeremiah123-luma/live-wallpaper/main/catalog.json")!
let repoURL = URL(string: "https://github.com/jeremiah123-luma/live-wallpaper")!
let movieTypes: Set<String> = ["mp4", "mov", "m4v"]

func log(_ s: String) { NSLog("LiveWallpaper: %@", s) }

// MARK: - catalog

struct CatalogClip: Codable, Equatable {
    let id: String, title: String, file: String, url: String, bytes: Int, sha256: String
    let post: String?
}
struct Catalog: Codable {
    let version: Int, artist: String, artist_url: String, clips: [CatalogClip]
}
func parseCatalog(_ d: Data) -> Catalog? {
    guard let c = try? JSONDecoder().decode(Catalog.self, from: d), !c.clips.isEmpty else { return nil }
    // a catalog can only name plain files: never a path that leaves the clips folder
    let ok = c.clips.allSatisfy { !$0.file.contains("/") && !$0.file.hasPrefix(".") && movieTypes.contains(($0.file as NSString).pathExtension.lowercased()) && $0.url.hasPrefix("https://") }
    return ok ? c : nil
}
/// The newest catalog we have: the one downloaded last time, else the one inside the app.
func localCatalog() -> Catalog? {
    if let d = try? Data(contentsOf: supportDir.appendingPathComponent("catalog.json")), let c = parseCatalog(d) { return c }
    if let u = Bundle.main.url(forResource: "catalog", withExtension: "json"), let d = try? Data(contentsOf: u), let c = parseCatalog(d) { return c }
    let dev = fm.homeDirectoryForCurrentUser.appendingPathComponent("Wallpapers/catalog.json")
    if let d = try? Data(contentsOf: dev), let c = parseCatalog(d) { return c }
    return nil
}

/// Something to play: a catalog clip, or any other video someone dropped in the folder.
struct Clip: Equatable {
    let id: String, title: String, url: URL, post: URL?
}
func availableClips(_ cat: Catalog?) -> [Clip] {
    let names = ((try? fm.contentsOfDirectory(atPath: clipDir.path)) ?? [])
        .filter { movieTypes.contains(($0 as NSString).pathExtension.lowercased()) && !$0.hasPrefix(".") }
    var out: [Clip] = []
    var used = Set<String>()
    for c in cat?.clips ?? [] where names.contains(c.file) {
        out.append(Clip(id: c.id, title: c.title, url: clipDir.appendingPathComponent(c.file), post: c.post.flatMap(URL.init(string:))))
        used.insert(c.file)
    }
    // the rest in natural order (2 before 10), titled from the file name
    for n in names.filter({ !used.contains($0) }).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
        let base = (n as NSString).deletingPathExtension
        let title = base.replacingOccurrences(of: "^\\d+-", with: "", options: .regularExpression).replacingOccurrences(of: "-", with: " ").capitalized
        out.append(Clip(id: base, title: title.isEmpty ? base : title, url: clipDir.appendingPathComponent(n), post: nil))
    }
    return out
}

// MARK: - downloading the catalog's clips

final class Downloader: NSObject {
    var queue: [CatalogClip] = []
    var total = 0
    var current: CatalogClip?
    var task: URLSessionDownloadTask?
    var progressObs: NSKeyValueObservation?
    var fraction: Double = 0
    var failed: [String] = []
    var onChange: (() -> Void)?
    var onClipReady: (() -> Void)?

    var busy: Bool { current != nil }
    var status: String? {
        guard let c = current else { return failed.isEmpty ? nil : "\(failed.count) couldn't download. Retry from this menu." }
        return "Downloading \(c.title) (\(total - queue.count) of \(total)) \(Int(fraction * 100))%"
    }

    func start(_ cat: Catalog) {
        guard !busy else { return }
        try? fm.createDirectory(at: clipDir, withIntermediateDirectories: true)
        queue = cat.clips.filter { !fm.fileExists(atPath: clipDir.appendingPathComponent($0.file).path) }
        total = queue.count; failed = []
        next()
    }
    private func next() {
        guard !queue.isEmpty else { current = nil; task = nil; progressObs = nil; onChange?(); return }
        let c = queue.removeFirst()
        guard let url = URL(string: c.url) else { failed.append(c.id); next(); return }
        current = c; fraction = 0; onChange?()
        let t = URLSession.shared.downloadTask(with: url) { [weak self] tmp, resp, err in
            // the temporary file disappears when this returns: check and move it now
            var ok = false
            if let tmp, err == nil, (resp as? HTTPURLResponse)?.statusCode == 200 { ok = Downloader.install(tmp, as: c) }
            if !ok { log("download failed for \(c.id): \(err?.localizedDescription ?? "bad file or status")") }
            DispatchQueue.main.async {
                guard let self else { return }
                if ok { self.onClipReady?() } else { self.failed.append(c.id) }
                self.next()
            }
        }
        progressObs = t.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            DispatchQueue.main.async { guard let self else { return }; let f = p.fractionCompleted; if f - self.fraction >= 0.05 || f >= 1 { self.fraction = f; self.onChange?() } }
        }
        task = t; t.resume()
    }
    /// Only a file with the catalog's exact size and checksum goes in the folder.
    static func install(_ tmp: URL, as c: CatalogClip) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: tmp.path), (attrs[.size] as? NSNumber)?.intValue == c.bytes,
              let h = try? sha256(of: tmp), h == c.sha256.lowercased() else { return false }
        let dest = clipDir.appendingPathComponent(c.file)
        let part = clipDir.appendingPathComponent("." + c.file + ".part")
        try? fm.removeItem(at: part)
        do { try fm.moveItem(at: tmp, to: part); try? fm.removeItem(at: dest); try fm.moveItem(at: part, to: dest); return true }
        catch { log("could not save \(c.file): \(error.localizedDescription)"); return false }
    }
    static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    func cancel() { task?.cancel(); queue = []; current = nil }
}

// MARK: - one desktop-level window per screen

final class Wall {
    let window: NSWindow
    let screen: NSScreen
    var layer = AVPlayerLayer()
    let host: CALayer
    init(screen: NSScreen) {
        self.screen = screen
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.wantsLayer = true
        host = v.layer!
        window.contentView = v
        Wall.style(layer, in: v.bounds)
        host.addSublayer(layer)
        window.setFrame(screen.frame, display: false)
        window.orderFrontRegardless()
    }
    /// Exactly the screen, edge to edge (macOS can leave a window inset if it was made while the screen was locked).
    func fit() { if window.frame != screen.frame { window.setFrame(screen.frame, display: true) } }
    static func style(_ l: AVPlayerLayer, in b: CGRect) {
        l.frame = b
        l.videoGravity = .resizeAspectFill
        l.magnificationFilter = .nearest       // pixel art stays crisp
        l.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    }
    /// Shows `player` on a fresh layer and fades it in once its first frame is ready (no black flash).
    func swap(to player: AVPlayer) {
        let old = layer
        let new = AVPlayerLayer(player: player)
        Wall.style(new, in: host.bounds)
        new.opacity = 0
        host.addSublayer(new)
        layer = new
        var obs: NSKeyValueObservation?
        var shown = false
        func reveal() {
            guard !shown else { return }; shown = true
            obs?.invalidate(); obs = nil
            CATransaction.begin(); CATransaction.setAnimationDuration(1.0)
            CATransaction.setCompletionBlock { old.removeFromSuperlayer(); old.player = nil }
            new.opacity = 1
            CATransaction.commit()
        }
        if new.isReadyForDisplay { reveal(); return }
        obs = new.observe(\.isReadyForDisplay, options: [.new]) { l, _ in
            if l.isReadyForDisplay { DispatchQueue.main.async { reveal() } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { reveal() }  // safety net
    }
    func close() { window.orderOut(nil); layer.player = nil }
}

// MARK: - the app

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var walls: [Wall] = []
    var catalog: Catalog?
    var clips: [Clip] = []
    var currentID: String?
    var player: AVQueuePlayer?
    var looper: AVPlayerLooper?
    var timer: Timer?
    var item: NSStatusItem!
    let downloader = Downloader()
    let d = UserDefaults.standard
    var paused = false          // the user's choice
    var asleep = false          // screen off, locked, or another user: don't decode 4K video nobody can see
    var covered = false         // every wall is hidden behind full-screen apps

    var rotateMinutes: Int {
        get { if let s = env["LW_ROTATE"], let v = Double(s) { return max(1, Int(v / 60)) }; return d.object(forKey: "rotateMinutes") as? Int ?? 15 }
        set { d.set(newValue, forKey: "rotateMinutes"); scheduleRotation() }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        try? fm.createDirectory(at: clipDir, withIntermediateDirectories: true)
        catalog = localCatalog()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let img = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: "Live Wallpaper") {
            img.isTemplate = true; item.button?.image = img
        } else { item.button?.title = "🖼" }
        let m = NSMenu(); m.delegate = self; m.autoenablesItems = false; item.menu = m

        NotificationCenter.default.addObserver(self, selector: #selector(buildWalls), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification] {
            ws.addObserver(self, selector: #selector(sleepOn), name: n, object: nil)
        }
        for n in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didWakeNotification] {
            ws.addObserver(self, selector: #selector(sleepOff), name: n, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(sleepOn), name: .init("com.apple.screenIsLocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(sleepOff), name: .init("com.apple.screenIsUnlocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applyRunState), name: .NSProcessInfoPowerStateDidChange, object: nil)

        downloader.onChange = { [weak self] in self?.updateTooltip() }
        downloader.onClipReady = { [weak self] in self?.refreshClips(startIfIdle: true) }

        refreshClips(startIfIdle: true)
        scheduleRotation()
        if isApp {
            if let cat = catalog { downloader.start(cat) }
            refreshCatalog()
            if !d.bool(forKey: "welcomed") { d.set(true, forKey: "welcomed"); DispatchQueue.main.async { self.welcome() } }
        } else if clips.isEmpty {
            log("no clips in \(clipDir.path)"); NSApp.terminate(nil)
        }
    }

    // MARK: clips

    func refreshClips(startIfIdle: Bool) {
        clips = availableClips(catalog)
        if clips.isEmpty { walls.forEach { $0.close() }; walls = []; player?.pause(); player = nil; currentID = nil; return }
        if startIfIdle, player == nil {
            let last = d.string(forKey: "current")
            play(clips.first { $0.id == last } ?? clips[0])
        }
    }
    /// Get the newest catalog (new clips appear without an app update) and fetch anything missing.
    func refreshCatalog() {
        var req = URLRequest(url: catalogURL); req.cachePolicy = .reloadIgnoringLocalCacheData; req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            guard let data, (resp as? HTTPURLResponse)?.statusCode == 200, let cat = parseCatalog(data) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
                try? data.write(to: supportDir.appendingPathComponent("catalog.json"), options: .atomic)
                self.catalog = cat
                self.refreshClips(startIfIdle: true)
                if !self.downloader.busy { self.downloader.start(cat) }
            }
        }.resume()
    }

    func play(_ c: Clip) {
        if walls.isEmpty { buildWalls() }
        let q = AVQueuePlayer()
        q.isMuted = true
        q.preventsDisplaySleepDuringVideoPlayback = false     // a wallpaper must never keep the screen awake
        looper = AVPlayerLooper(player: q, templateItem: AVPlayerItem(url: c.url))
        let old = player
        player = q; currentID = c.id; d.set(c.id, forKey: "current")
        walls.forEach { $0.swap(to: q) }
        applyRunState()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { old?.pause() }
        updateTooltip()
    }
    @objc func next() {
        clips = availableClips(catalog)
        guard !clips.isEmpty else { return }
        let i = clips.firstIndex { $0.id == currentID } ?? -1
        play(clips[(i + 1) % clips.count])
    }
    func scheduleRotation() {
        timer?.invalidate(); timer = nil
        guard rotateMinutes > 0 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(rotateMinutes * 60), repeats: true) { [weak self] _ in
            guard let self, !self.paused, !self.asleep else { return }
            self.next()
        }
    }

    // MARK: screens and power

    @objc func buildWalls() {
        guard !clips.isEmpty || player != nil else { return }
        let screens = NSScreen.screens
        if walls.count == screens.count, !walls.isEmpty {
            for (w, s) in zip(walls, screens) where w.window.frame != s.frame { w.window.setFrame(s.frame, display: true) }
            return
        }
        walls.forEach { $0.close() }
        walls = screens.map { Wall(screen: $0) }
        for w in walls {
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged), name: NSWindow.didChangeOcclusionStateNotification, object: w.window)
            if let p = player { w.layer.player = p }
        }
    }
    @objc func occlusionChanged() {
        covered = !walls.isEmpty && walls.allSatisfy { !$0.window.occlusionState.contains(.visible) }
        applyRunState()
    }
    @objc func applyRunState() {
        let stop = paused || asleep || covered || ProcessInfo.processInfo.isLowPowerModeEnabled
        stop ? player?.pause() : player?.play()
    }
    @objc func sleepOn() { asleep = true; applyRunState() }
    @objc func sleepOff() { asleep = false; walls.forEach { $0.fit() }; applyRunState() }

    // MARK: menu (rebuilt each time it opens, so it is always current)

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        clips = availableClips(catalog)
        let cur = clips.first { $0.id == currentID }
        let head = NSMenuItem(title: cur.map { "Now: \($0.title)" } ?? (downloader.busy ? "Getting your first wallpaper…" : "No wallpapers yet"), action: nil, keyEquivalent: "")
        head.isEnabled = false; m.addItem(head)
        if let s = downloader.status { let i = NSMenuItem(title: s, action: nil, keyEquivalent: ""); i.isEnabled = false; m.addItem(i) }
        m.addItem(.separator())

        add(m, "Next Wallpaper", #selector(next), "n").isEnabled = clips.count > 1
        add(m, paused ? "Resume" : "Pause", #selector(toggle), "p").isEnabled = player != nil

        let pick = NSMenuItem(title: "Wallpapers", action: nil, keyEquivalent: ""); let sub = NSMenu()
        for c in clips {
            let i = NSMenuItem(title: c.title, action: #selector(pickClip(_:)), keyEquivalent: ""); i.target = self
            i.representedObject = c.id; i.state = c.id == currentID ? .on : .off; sub.addItem(i)
        }
        let have = Set(clips.map(\.id))
        for c in catalog?.clips ?? [] where !have.contains(c.id) {
            let i = NSMenuItem(title: "\(c.title) (\(downloader.current?.id == c.id ? "downloading" : downloader.failed.contains(c.id) ? "didn't download" : "waiting"))", action: nil, keyEquivalent: "")
            i.isEnabled = false; sub.addItem(i)
        }
        if sub.items.isEmpty { let i = NSMenuItem(title: "None yet", action: nil, keyEquivalent: ""); i.isEnabled = false; sub.addItem(i) }
        pick.submenu = sub; m.addItem(pick)

        let every = NSMenuItem(title: "Change Every", action: nil, keyEquivalent: ""); let es = NSMenu()
        for (label, mins) in [("5 Minutes", 5), ("15 Minutes", 15), ("30 Minutes", 30), ("Hour", 60), ("Day", 1440), ("Never", 0)] {
            let i = NSMenuItem(title: label, action: #selector(setRotation(_:)), keyEquivalent: ""); i.target = self
            i.tag = mins; i.state = mins == rotateMinutes ? .on : .off; i.isEnabled = env["LW_ROTATE"] == nil; es.addItem(i)
        }
        every.submenu = es; m.addItem(every)

        if !(catalog?.clips ?? []).allSatisfy({ have.contains($0.id) }), !downloader.busy, isApp {
            add(m, "Download Missing Wallpapers", #selector(retryDownloads), "")
        }
        m.addItem(.separator())
        if isApp {
            let login = add(m, "Open at Login", #selector(toggleLogin), "")
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        add(m, "Add Your Own Videos…", #selector(openFolder), "")
        m.addItem(.separator())
        let artist = catalog?.artist ?? "Lukyan Art"
        add(m, "Art by \(artist)", #selector(openArtist), "")
        if cur?.post != nil { add(m, "Open This Wallpaper's Original Post", #selector(openPost), "") }
        add(m, "About Live Wallpaper", #selector(openRepo), "")
        m.addItem(.separator())
        add(m, "Quit Live Wallpaper", #selector(quit), "q")
    }
    @discardableResult func add(_ m: NSMenu, _ t: String, _ a: Selector, _ k: String) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: a, keyEquivalent: k); i.target = self; i.isEnabled = true; m.addItem(i); return i
    }
    func updateTooltip() {
        let cur = clips.first { $0.id == currentID }?.title
        item?.button?.toolTip = [cur.map { "Live Wallpaper: \($0)" } ?? "Live Wallpaper", downloader.status].compactMap { $0 }.joined(separator: "\n")
    }

    @objc func pickClip(_ s: NSMenuItem) { if let id = s.representedObject as? String, let c = clips.first(where: { $0.id == id }) { play(c); scheduleRotation() } }
    @objc func setRotation(_ s: NSMenuItem) { rotateMinutes = s.tag }
    @objc func toggle() { paused.toggle(); applyRunState() }
    @objc func retryDownloads() { if let c = catalog { downloader.start(c) }; refreshCatalog() }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { log("login item: \(error.localizedDescription)"); alert("Couldn't change Open at Login", "Add Live Wallpaper yourself in System Settings → General → Login Items.") }
    }
    @objc func openFolder() {
        try? fm.createDirectory(at: clipDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(clipDir)
        if !d.bool(forKey: "toldAboutFolder") {
            d.set(true, forKey: "toldAboutFolder")
            alert("Drop videos in this folder", "Any .mp4 or .mov you put here joins the rotation the next time it changes. Videos that loop cleanly look best.")
        }
    }
    @objc func openArtist() { NSWorkspace.shared.open(URL(string: catalog?.artist_url ?? "https://www.instagram.com/lukyan_illustrations/")!) }
    @objc func openPost() { if let u = clips.first(where: { $0.id == currentID })?.post { NSWorkspace.shared.open(u) } }
    @objc func openRepo() { NSWorkspace.shared.open(repoURL) }
    @objc func quit() { downloader.cancel(); NSApp.terminate(nil) }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }
    func welcome() {
        let n = catalog?.clips.count ?? 0
        let mb = (catalog?.clips.reduce(0) { $0 + $1.bytes } ?? 0) / 1_000_000
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Live Wallpaper is in your menu bar"
        a.informativeText = "It's downloading \(n) animated wallpapers by \(catalog?.artist ?? "Lukyan Art") (about \(mb) MB). The first one starts as soon as it arrives, and a new one plays every 15 minutes.\n\nUse the picture icon in the menu bar to pick a wallpaper, change how often it switches, or pause it."
        a.addButton(withTitle: "Open at Login")
        a.addButton(withTitle: "Not Now")
        if a.runModal() == .alertFirstButtonReturn { try? SMAppService.mainApp.register() }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
