import Cocoa
import AVFoundation
import CryptoKit
import ServiceManagement
import os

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

let logger = Logger(subsystem: "com.jeremiahsleman.livewallpaper", category: "app")
/// Readable in Console and with: log show --last 1h --predicate 'subsystem == "com.jeremiahsleman.livewallpaper"'
func log(_ s: String) { logger.notice("\(s, privacy: .public)") }

// MARK: - catalog

struct CatalogClip: Codable, Equatable {
    let id: String, title: String, file: String, url: String, bytes: Int, sha256: String
    let post: String?
}
struct Catalog: Codable {
    let version: Int, artist: String, artist_url: String, clips: [CatalogClip]
    let app: String?            // the newest app version, so an old copy can say there is an update
}
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
func newer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

/// The clip to show after `current`: the next good one in order, wrapping round. nil when there is no other good one.
func clipAfter(_ current: String?, in all: [String], good: Set<String>) -> String? {
    guard !all.isEmpty else { return nil }
    let i = current.flatMap { all.firstIndex(of: $0) } ?? -1
    for k in 1...all.count { let id = all[(i + k) % all.count]; if good.contains(id), id != current { return id } }
    return nil
}
/// "12-three-wise-men.mp4" reads as "Three Wise Men".
func title(forFile n: String) -> String {
    let base = (n as NSString).deletingPathExtension
    let t = base.replacingOccurrences(of: "^\\d+[-_ ]", with: "", options: .regularExpression)
        .replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces).capitalized
    return t.isEmpty ? base : t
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
        out.append(Clip(id: (n as NSString).deletingPathExtension, title: title(forFile: n), url: clipDir.appendingPathComponent(n), post: nil))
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
    var failed: [String] = []              // ids that did not arrive in the last run
    var tries: [String: Int] = [:]         // attempts in this run
    var badFile: [String: Int] = [:]       // times a clip arrived whole but wrong (size or checksum): not worth fetching forever
    var resume: [String: Data] = [:]       // where an interrupted download left off
    var noSpace = false
    var onChange: (() -> Void)?
    var onClipReady: (() -> Void)?

    var busy: Bool { current != nil }
    var status: String? {
        if noSpace { return "Not enough free disk space for the wallpapers." }
        guard let c = current else { return failed.isEmpty ? nil : "\(failed.count) couldn't download. It will try again by itself." }
        return "Downloading \(c.title) (\(total - queue.count) of \(total)) \(Int(fraction * 100))%"
    }

    /// Clips the catalog names that are not in the folder yet (skipping ones that keep arriving broken, unless asked).
    func missing(_ cat: Catalog, force: Bool = false) -> [CatalogClip] {
        cat.clips.filter { !fm.fileExists(atPath: clipDir.appendingPathComponent($0.file).path) && (force || (badFile[$0.id] ?? 0) < 2) }
    }
    /// `force` is the menu's own "Download Missing Wallpapers": it forgives clips that arrived broken before.
    func start(_ cat: Catalog, force: Bool = false) {
        guard !busy else { return }
        try? fm.createDirectory(at: clipDir, withIntermediateDirectories: true)
        if force { badFile = [:] }
        let want = missing(cat, force: force)
        // room for everything still to come, and some to spare, or nothing is started
        let need = Int64(want.reduce(0) { $0 + $1.bytes }) + 300_000_000
        if let free = Downloader.freeSpace(), !want.isEmpty, free < need {
            log("not enough free space: \(free / 1_000_000) MB free, \(need / 1_000_000) MB needed")
            noSpace = true; failed = want.map(\.id); onChange?(); return
        }
        noSpace = false
        queue = want; total = queue.count; failed = []; tries = [:]
        next()
    }
    static func freeSpace() -> Int64? {
        let v = try? supportDir.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
    }
    private func next() {
        guard !queue.isEmpty else { current = nil; task = nil; progressObs = nil; onChange?(); return }
        let c = queue.removeFirst()
        guard let url = URL(string: c.url) else { failed.append(c.id); next(); return }
        current = c; fraction = 0; onChange?()
        tries[c.id, default: 0] += 1
        let done: (URL?, URLResponse?, Error?) -> Void = { [weak self] tmp, resp, err in
            // the temporary file disappears when this returns: check and move it now
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            var ok = false, wrong = false
            if let tmp, err == nil, code == 200 || code == 206 { ok = Downloader.install(tmp, as: c); wrong = !ok }
            let left = (err as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            if !ok { log("download failed for \(c.id): \(err?.localizedDescription ?? (wrong ? "wrong size or checksum" : "status \(code)"))") }
            DispatchQueue.main.async {
                guard let self else { return }
                self.resume[c.id] = ok || wrong ? nil : left
                if ok { self.onClipReady?() }
                else {
                    if wrong { self.badFile[c.id, default: 0] += 1 }
                    // once more at the end of the line; after that it waits for the next round (the app starts one every few minutes)
                    if (self.tries[c.id] ?? 0) < 2, !wrong, self.current != nil { self.queue.append(c) } else { self.failed.append(c.id) }
                }
                if self.current != nil { self.next() }      // nil: cancelled while this one was finishing
            }
        }
        let t = resume[c.id].map { URLSession.shared.downloadTask(withResumeData: $0, completionHandler: done) } ?? URLSession.shared.downloadTask(with: url, completionHandler: done)
        progressObs = t.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            DispatchQueue.main.async { guard let self else { return }; let f = p.fractionCompleted; if f - self.fraction >= 0.05 || f >= 1 { self.fraction = f; self.onChange?() } }
        }
        task = t; t.resume()
    }
    /// Only a file with the catalog's exact size and checksum goes in the folder.
    static func install(_ tmp: URL, as c: CatalogClip, into dir: URL = clipDir) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: tmp.path), (attrs[.size] as? NSNumber)?.intValue == c.bytes,
              let h = try? sha256(of: tmp), h == c.sha256.lowercased() else { return false }
        let dest = dir.appendingPathComponent(c.file)
        let part = dir.appendingPathComponent("." + c.file + ".part")
        try? fm.removeItem(at: part)
        do { try fm.moveItem(at: tmp, to: part); try? fm.removeItem(at: dest); try fm.moveItem(at: part, to: dest); return true }
        catch { log("could not save \(c.file): \(error.localizedDescription)"); try? fm.removeItem(at: part); return false }
    }
    static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    func cancel() { current = nil; queue = []; task?.cancel(); task = nil; progressObs = nil }
}

// MARK: - one desktop-level window per screen

final class Wall {
    let window: NSWindow
    let frame: NSRect                   // the screen's frame when this wall was made
    var layer = AVPlayerLayer()
    let host: CALayer
    init(screen: NSScreen) {
        frame = screen.frame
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
    func fit() { if window.frame != frame { window.setFrame(frame, display: true) } }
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
    var bad: [String: Int] = [:]        // clips that would not play, by id, with the file size they had then (a finished copy gets another chance)
    var playToken = 0
    var looperObs: NSKeyValueObservation?
    var housekeeping: Timer?
    var lastCatalogCheck = Date.distantPast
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
            // Every few minutes: anything still missing (the Wi-Fi dropped, the Mac slept mid-download) is fetched again,
            // and twice a day the list of wallpapers itself is checked for new ones.
            housekeeping = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.keepUp() }
            // From a timer, not a main-queue block: a dialog opened inside one holds back every other main-queue block
            // (finished downloads, the first clip starting) until it is closed.
            if !d.bool(forKey: "welcomed") {
                d.set(true, forKey: "welcomed")
                Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in self?.welcome() }
            }
        } else if clips.isEmpty {
            log("no clips in \(clipDir.path)"); NSApp.terminate(nil)
        }
    }

    // MARK: clips

    func refreshClips(startIfIdle: Bool) {
        clips = availableClips(catalog)
        if clips.isEmpty { walls.forEach { $0.close() }; walls = []; player?.pause(); player = nil; currentID = nil; return }
        if startIfIdle, player == nil {
            let last = d.string(forKey: "current"), good = playable
            if let c = good.first(where: { $0.id == last }) ?? good.first { play(c) }
        }
    }
    /// Get the newest catalog (new clips appear without an app update) and fetch anything missing.
    func refreshCatalog() {
        lastCatalogCheck = Date()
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

    func size(_ c: Clip) -> Int { ((try? fm.attributesOfItem(atPath: c.url.path))?[.size] as? NSNumber)?.intValue ?? -1 }
    /// Clips worth trying: everything, minus those that failed to play and have not changed since.
    var playable: [Clip] { clips.filter { bad[$0.id] == nil || bad[$0.id] != size($0) } }

    func keepUp() {
        guard isApp, !asleep else { return }
        if Date().timeIntervalSince(lastCatalogCheck) > 12 * 3600 { refreshCatalog(); return }
        if let cat = catalog, !downloader.busy, !downloader.missing(cat).isEmpty { downloader.start(cat) }
    }

    /// Looks at the file first. A video that is damaged, still being copied in, or in a format the Mac can't play
    /// is skipped: the desktop keeps what it shows and the next good clip is tried.
    func play(_ c: Clip) {
        if walls.isEmpty { buildWalls() }
        playToken += 1; let token = playToken
        let asset = AVURLAsset(url: c.url)
        Task {
            let playable = (try? await asset.load(.isPlayable)) ?? false
            let video = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            let fine = playable && !video.isEmpty
            await MainActor.run {
                guard token == self.playToken else { return }      // another clip was chosen meanwhile
                if fine { self.start(c, asset) } else { self.skip(c, "it can't be played") }
            }
        }
    }
    func start(_ c: Clip, _ asset: AVURLAsset) {
        let q = AVQueuePlayer()
        q.isMuted = true
        q.preventsDisplaySleepDuringVideoPlayback = false     // a wallpaper must never keep the screen awake
        let l = AVPlayerLooper(player: q, templateItem: AVPlayerItem(asset: asset))
        looper = l
        let token = playToken
        looperObs = l.observe(\.status) { [weak self] l, _ in
            guard l.status == .failed else { return }
            DispatchQueue.main.async { guard let self, token == self.playToken else { return }; self.skip(c, l.error?.localizedDescription ?? "it stopped playing") }
        }
        let old = player
        player = q; currentID = c.id; d.set(c.id, forKey: "current")
        walls.forEach { $0.swap(to: q) }
        applyRunState()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { old?.pause() }
        updateTooltip()
    }
    func skip(_ c: Clip, _ why: String) {
        log("skipping \(c.url.lastPathComponent): \(why)")
        bad[c.id] = size(c)
        if let id = clipAfter(c.id, in: clips.map(\.id), good: Set(playable.map(\.id))), id != currentID || player == nil,
           let n = clips.first(where: { $0.id == id }) { play(n) }
    }
    @objc func next() {
        clips = availableClips(catalog)
        if let id = clipAfter(currentID, in: clips.map(\.id), good: Set(playable.map(\.id))), let n = clips.first(where: { $0.id == id }) { play(n) }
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
        if !walls.isEmpty, walls.map(\.frame) == screens.map(\.frame) { walls.forEach { $0.fit() }; return }
        for w in walls { NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: w.window) }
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
    @objc func sleepOff() {
        asleep = false; buildWalls(); applyRunState()
        // back from sleep: pick up a download the sleep cut off, without waiting for the next round
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.keepUp() }
    }

    // MARK: menu (rebuilt each time it opens, so it is always current)

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        clips = availableClips(catalog)
        let cur = clips.first { $0.id == currentID }
        let head = NSMenuItem(title: cur.map { "Now: \($0.title)" } ?? (downloader.busy ? "Getting your first wallpaper…" : "No wallpapers yet"), action: nil, keyEquivalent: "")
        head.isEnabled = false; m.addItem(head)
        if cur != nil, !paused, ProcessInfo.processInfo.isLowPowerModeEnabled {
            let i = NSMenuItem(title: "Holding still while Low Power Mode is on", action: nil, keyEquivalent: ""); i.isEnabled = false; m.addItem(i)
        }
        if let s = downloader.status { let i = NSMenuItem(title: s, action: nil, keyEquivalent: ""); i.isEnabled = false; m.addItem(i) }
        m.addItem(.separator())

        add(m, "Next Wallpaper", #selector(next), "n").isEnabled = clips.count > 1
        add(m, paused ? "Resume" : "Pause", #selector(toggle), "p").isEnabled = player != nil

        let pick = NSMenuItem(title: "Wallpapers", action: nil, keyEquivalent: ""); let sub = NSMenu()
        for c in clips {
            let broken = bad[c.id] != nil && bad[c.id] == size(c)
            let i = NSMenuItem(title: broken ? "\(c.title) (can't be played)" : c.title, action: #selector(pickClip(_:)), keyEquivalent: ""); i.target = self
            i.representedObject = c.id; i.state = c.id == currentID ? .on : .off; i.isEnabled = !broken; sub.addItem(i)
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
        if let v = catalog?.app, isApp, newer(v, than: appVersion) { add(m, "Update Available (\(v))…", #selector(openUpdate), "") }
        add(m, "About Live Wallpaper (\(appVersion))", #selector(openRepo), "")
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

    @objc func pickClip(_ s: NSMenuItem) { if let id = s.representedObject as? String, let c = clips.first(where: { $0.id == id }) { bad[c.id] = nil; play(c); scheduleRotation() } }
    @objc func setRotation(_ s: NSMenuItem) { rotateMinutes = s.tag }
    @objc func toggle() { paused.toggle(); applyRunState() }
    @objc func retryDownloads() { if let c = catalog { downloader.start(c, force: true) }; refreshCatalog() }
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
    @objc func openUpdate() { NSWorkspace.shared.open(repoURL.appendingPathComponent("releases/latest")) }
    /// Opening the app again while it runs (people do, when they can't find it) shows where it lives.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        item.button?.performClick(nil); return false
    }
    @objc func quit() { downloader.cancel(); NSApp.terminate(nil) }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }
    func welcome() {
        let todo = catalog.map { downloader.missing($0) } ?? []
        let mb = todo.reduce(0) { $0 + $1.bytes } / 1_000_000
        let artist = catalog?.artist ?? "Lukyan Art"
        let first = todo.isEmpty ? "Your wallpapers by \(artist) are playing, and a new one comes up every 15 minutes."
            : "It's downloading \(todo.count) animated wallpaper\(todo.count == 1 ? "" : "s") by \(artist) (about \(mb) MB). \(clips.isEmpty ? "The first one starts as soon as it arrives" : "They join in as they arrive"), and a new one plays every 15 minutes."
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Live Wallpaper is in your menu bar"
        a.informativeText = first + "\n\nUse the picture icon in the menu bar to pick a wallpaper, change how often it switches, or pause it."
        a.addButton(withTitle: "Open at Login")
        a.addButton(withTitle: "Not Now")
        if a.runModal() == .alertFirstButtonReturn {
            do { try SMAppService.mainApp.register() }
            catch { log("login item: \(error.localizedDescription)"); alert("Couldn't turn on Open at Login", "Add Live Wallpaper yourself in System Settings → General → Login Items.") }
        }
    }
}

// MARK: - self-test (tools/build-app.sh runs it; nothing is shown and nothing outside a temporary folder is touched)

func selfTest() -> Never {
    var fails = 0
    func check(_ name: String, _ ok: Bool) { print(ok ? "PASS" : "FAIL", name); if !ok { fails += 1 } }
    func cat(_ file: String, _ url: String, extra: String = "") -> Data {
        Data(#"{"version":1,"artist":"A","artist_url":"https://a.example","clips":[{"id":"1-a","title":"A","file":"\#(file)","url":"\#(url)","bytes":3,"sha256":"x"}]\#(extra)}"#.utf8)
    }
    check("catalog: a plain one is read", parseCatalog(cat("1-a.mp4", "https://x.example/a.mp4"))?.clips.count == 1)
    check("catalog: a file that climbs out of the folder is refused", parseCatalog(cat("../a.mp4", "https://x.example/a.mp4")) == nil)
    check("catalog: a hidden file is refused", parseCatalog(cat(".a.mp4", "https://x.example/a.mp4")) == nil)
    check("catalog: a file that is not a video is refused", parseCatalog(cat("a.sh", "https://x.example/a.sh")) == nil)
    check("catalog: a link that is not https is refused", parseCatalog(cat("1-a.mp4", "http://x.example/a.mp4")) == nil)
    check("catalog: no clips is refused", parseCatalog(Data(#"{"version":1,"artist":"A","artist_url":"u","clips":[]}"#.utf8)) == nil)
    check("catalog: the newest app version is read", parseCatalog(cat("1-a.mp4", "https://x.example/a.mp4", extra: #","app":"2.1.0""#))?.app == "2.1.0")
    check("catalog: fields this version doesn't know are ignored", parseCatalog(cat("1-a.mp4", "https://x.example/a.mp4", extra: #","later":{"x":1}"#)) != nil)
    check("catalog: rubbish is refused", parseCatalog(Data("<html>".utf8)) == nil)

    check("version: 2.0.10 is newer than 2.0.9", newer("2.0.10", than: "2.0.9"))
    check("version: the same is not newer", !newer("2.0.1", than: "2.0.1"))
    check("version: older is not newer", !newer("2.0.0", than: "2.0.1"))

    let all = ["a", "b", "c", "d"]
    check("next: the one after", clipAfter("a", in: all, good: Set(all)) == "b")
    check("next: wraps round", clipAfter("d", in: all, good: Set(all)) == "a")
    check("next: a broken one is passed over", clipAfter("a", in: all, good: ["a", "c", "d"]) == "c")
    check("next: several broken in a row", clipAfter("c", in: all, good: ["b", "c"]) == "b")
    check("next: nothing else is good", clipAfter("a", in: all, good: ["a"]) == nil)
    check("next: nothing playing yet starts at the first good", clipAfter(nil, in: all, good: ["b", "c"]) == "b")
    check("next: the current one was deleted", clipAfter("gone", in: all, good: Set(all)) == "a")
    check("next: an empty folder", clipAfter("a", in: [], good: []) == nil)
    check("next: one clip only", clipAfter("a", in: ["a"], good: ["a"]) == nil)

    check("title: number and dashes", title(forFile: "12-three-wise-men.mp4") == "Three Wise Men")
    check("title: underscores", title(forFile: "my_beach_loop.mov") == "My Beach Loop")
    check("title: only a number", title(forFile: "7.mp4") == "7")

    // only a download with the catalog's exact size and checksum is kept
    let dir = fm.temporaryDirectory.appendingPathComponent("lw-selftest-\(UUID().uuidString)")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? fm.removeItem(at: dir) }
    func tmp(_ text: String) -> URL { let u = dir.appendingPathComponent(UUID().uuidString); try? Data(text.utf8).write(to: u); return u }
    let hello = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    func clip(_ bytes: Int, _ sha: String) -> CatalogClip { CatalogClip(id: "1-a", title: "A", file: "1-a.mp4", url: "https://x.example/a.mp4", bytes: bytes, sha256: sha, post: nil) }
    let dest = dir.appendingPathComponent("1-a.mp4")
    check("download: the wrong checksum is thrown away", !Downloader.install(tmp("hello"), as: clip(5, String(repeating: "0", count: 64)), into: dir) && !fm.fileExists(atPath: dest.path))
    check("download: the wrong size is thrown away", !Downloader.install(tmp("hello!"), as: clip(5, hello), into: dir) && !fm.fileExists(atPath: dest.path))
    check("download: the right file is kept", Downloader.install(tmp("hello"), as: clip(5, hello), into: dir) && fm.fileExists(atPath: dest.path))
    check("download: a checksum in capitals still matches", Downloader.install(tmp("hello"), as: clip(5, hello.uppercased()), into: dir))
    check("download: nothing half-done is left behind", ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".part") }.isEmpty)

    // the catalog shipped beside this build is one this build accepts
    if let u = Bundle.main.url(forResource: "catalog", withExtension: "json"), let d = try? Data(contentsOf: u) {
        let c = parseCatalog(d)
        check("the catalog inside the app is valid", c != nil)
        check("its clips have unique ids and files", Set(c?.clips.map(\.id) ?? []).count == c?.clips.count && Set(c?.clips.map(\.file) ?? []).count == c?.clips.count)
        check("its checksums are 64 hex characters", c?.clips.allSatisfy { $0.sha256.count == 64 && $0.bytes > 0 } == true)
    }
    print(fails == 0 ? "ALL PASSED" : "\(fails) FAILED")
    exit(fails == 0 ? 0 : 1)
}
if CommandLine.arguments.contains("--selftest") { selfTest() }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
