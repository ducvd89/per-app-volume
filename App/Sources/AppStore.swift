import AppKit
import CoreAudio
import Darwin

struct AudioApp: Identifiable, Equatable {
    let key: String            // bundle id (or app path / "wine:<program>" / "proc:<name>")
    var name: String
    var icon: NSImage
    var pids: Set<pid_t>
    var playing: Bool
    var peak: Float
    var isUserApp: Bool        // a regular app with windows (not a daemon / system service)
    var isGame: Bool
    var id: String { key }
    static func == (l: AudioApp, r: AudioApp) -> Bool {
        l.key == r.key && l.name == r.name && l.pids == r.pids && l.playing == r.playing && l.peak == r.peak
            && l.isUserApp == r.isUserApp && l.isGame == r.isGame
    }
}

/// Tracks which apps are using the virtual device and pushes per-app gains to the driver.
/// Core Audio reads/writes run on `audioQueue`; published state is only touched on main.
final class AppStore: ObservableObject {
    @Published private(set) var apps: [AudioApp] = []
    @Published var selection: Set<String> = []
    @Published var showHidden = false

    @Published private(set) var volumes: [String: Double]
    @Published private(set) var muted: Set<String>
    @Published private(set) var pinned: Set<String>
    @Published private(set) var hidden: Set<String>
    /// App key → UID of the output device the app plays on. Apps without an entry play on the main output;
    /// so does an app whose device isn't connected (the entry stays, for when it comes back).
    @Published private(set) var outputs: [String: String]

    let router: Router
    private var timer: Timer?
    private let ownPID = getpid()
    /// Apps that have ever produced sound (persisted). The list shows these while they're running.
    private var everPlayed: Set<String>
    var fastRefresh = false { didSet { scheduleTimer() } }

    // audioQueue-only
    private var refreshing = false
    private var lastPushed: [String: Float] = [:]
    private var lastPushedDevice: AudioObjectID = 0
    private var resolveCache: [pid_t: Resolved] = [:]

    private struct Resolved { let key: String; let name: String; let icon: NSImage; let isUserApp: Bool; let isGame: Bool }

    init(router: Router) {
        self.router = router
        let d = UserDefaults.standard
        volumes = (d.dictionary(forKey: "appVolumes") as? [String: Double]) ?? [:]
        muted = Set(d.stringArray(forKey: "appMuted") ?? [])
        pinned = Set(d.stringArray(forKey: "appPinned") ?? [])
        hidden = Set(d.stringArray(forKey: "appHidden") ?? [])
        let outs = (d.dictionary(forKey: "appOutputs") as? [String: String]) ?? [:]
        outputs = outs
        // Apps whose volume or output was ever set have obviously played before.
        let vols = (d.dictionary(forKey: "appVolumes") as? [String: Double]) ?? [:]
        everPlayed = Set(d.stringArray(forKey: "appEverPlayed") ?? []).union(vols.keys).union(d.stringArray(forKey: "appMuted") ?? [])
            .union(outs.keys)
        scheduleTimer()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            guard let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            audioQueue.async { self?.resolveCache.removeValue(forKey: pid) }
        }
        // A saved volume applies from the first sample: tell the driver about the new process right away.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] _ in self?.push() }
    }

    private func scheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: fastRefresh ? 0.08 : 1.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: Accessors

    func volume(_ key: String) -> Double { volumes[key] ?? 1.0 }
    func isMuted(_ key: String) -> Bool { muted.contains(key) }
    func isPinned(_ key: String) -> Bool { pinned.contains(key) }
    func isHidden(_ key: String) -> Bool { hidden.contains(key) }
    /// UID of the output device chosen for this app (nil: the main output).
    func output(_ key: String) -> String? { outputs[key] }

    /// What an app's settings are saved under, and its name: the bundle ID, else the app's path, else
    /// (Windows programs run by Wine, which have neither) the program's name.
    static func identity(of app: NSRunningApplication) -> (key: String, name: String)? {
        if let key = app.bundleIdentifier ?? app.bundleURL?.path { return (key, app.localizedName ?? key) }
        return WineApp.identity(pid: app.processIdentifier)
    }

    /// The list: running apps (with windows) that have ever played audio, plus pinned apps.
    /// Background/system processes are never listed (their saved volume still applies).
    private var listed: [AudioApp] {
        var out = apps.filter { pinned.contains($0.key) || ($0.isUserApp && everPlayed.contains($0.key)) }
        // Apps that played before but have closed their audio connection for now (e.g. a paused browser tab).
        var seen = Set(out.map(\.key))
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard app.processIdentifier != ownPID, let (key, name) = Self.identity(of: app), !seen.contains(key),
                  everPlayed.contains(key) || pinned.contains(key) else { continue }
            seen.insert(key)
            out.append(AudioApp(key: key, name: name, icon: app.icon ?? NSImage(), pids: [],
                                playing: false, peak: 0, isUserApp: true, isGame: false))
        }
        return out
    }

    var visibleApps: [AudioApp] {
        listed.filter { showHidden || !hidden.contains($0.key) }
            .sorted { a, b in
                let pa = pinned.contains(a.key), pb = pinned.contains(b.key)
                if pa != pb { return pa }
                if a.playing != b.playing { return a.playing }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }
    var hiddenCount: Int { listed.filter { hidden.contains($0.key) }.count }

    // MARK: Mutations

    func setVolume(_ v: Double, for keys: [String]) {
        for k in keys { volumes[k] = max(0, min(2, v)) }
        persist(); push()
    }
    func toggleMute(_ key: String) { setMuted(!muted.contains(key), for: [key]) }
    func setMuted(_ m: Bool, for keys: [String]) {
        for k in keys { if m { muted.insert(k) } else { muted.remove(k) } }
        persist(); push()
    }
    func setPinned(_ p: Bool, for keys: [String]) {
        for k in keys { if p { pinned.insert(k) } else { pinned.remove(k) } }
        persist()
    }
    /// Play these apps on the device with this UID (nil: on the main output).
    func setOutput(_ uid: String?, for keys: [String]) {
        for k in keys { outputs[k] = uid }
        if uid != nil { everPlayed.formUnion(keys) }   // stays listed, like an app with a volume of its own
        persist(); push()
        if let uid { router.chosenForApp(uid: uid) }
    }
    func setHidden(_ h: Bool, for keys: [String]) {
        for k in keys { if h { hidden.insert(k) } else { hidden.remove(k) } }
        selection.subtract(keys)
        persist()
    }

    // MARK: Volume feedback

    /// The level and the output (device UID, "" = the main one) the feedback sound is played with: this
    /// app's own entry in the tables sent to the driver, while the sound plays.
    private var preview: (gain: Float, output: String)?
    private var previewEnd: DispatchWorkItem?
    private let feedback = FeedbackSound()

    /// Plays the feedback sound the way an app at this volume on this output (nil: the main one) sounds.
    /// The defaults are the master volume alone. Call when a slider is let go: after a click always,
    /// after a drag if the user wants that.
    func playFeedback(volume: Double = 1, output: String? = nil) {
        let click = SliderPress.wasClick
        guard click || FeedbackSound.afterDrag else { return }
        previewEnd?.cancel()   // the end of an earlier sound must not take this one's entry away
        preview = (Float(max(0, min(2, volume))), output ?? "")
        push()   // on the audio queue before the warm-up below: the driver has the entry when the sound starts
        router.warmUp { [weak self] ready in
            guard let self else { return }
            if ready { self.feedback.play() }
            feedbackLog.log("\(click ? "click" : "drag"): \(ready ? "played" : "not played (no output, or a call)") at \(volume)")
            // Our entry goes once the sound is over (and out of the buffers): an output of its own would
            // otherwise keep that device playing whenever anything plays.
            self.previewEnd?.cancel()
            let end = DispatchWorkItem { [weak self] in self?.preview = nil; self?.push() }
            self.previewEnd = end
            DispatchQueue.main.asyncAfter(deadline: .now() + (ready ? self.feedback.duration + 1 : 0), execute: end)
        }
    }

    private func persist() {
        let d = UserDefaults.standard
        d.set(volumes, forKey: "appVolumes")
        d.set(Array(muted), forKey: "appMuted")
        d.set(Array(pinned), forKey: "appPinned")
        d.set(Array(hidden), forKey: "appHidden")
        d.set(outputs, forKey: "appOutputs")
    }

    // MARK: Driver sync

    /// Reads the driver's client list on the audio queue, then updates the UI on main.
    func refresh() {
        audioQueue.async {
            guard !self.refreshing else { return }   // coreaudiod slow: don't pile up requests
            self.refreshing = true
            defer { self.refreshing = false }
            guard let virt = self.router.virtualID else {
                DispatchQueue.main.async { if !self.apps.isEmpty { self.apps = [] } }
                return
            }
            guard let list = CA.plist(virt, kPropClients) as? [[String: Any]] else { return }

            var byKey: [String: AudioApp] = [:]
            var live = Set<pid_t>()
            var stale = false, staleRoutes = false
            for c in list {
                guard let pidN = c["pid"] as? NSNumber else { continue }
                let pid = pid_t(pidN.int32Value)
                if pid == self.ownPID { continue }
                live.insert(pid)
                // The driver says which gain it applies. If that isn't what we sent (coreaudiod restarted and
                // the driver forgot its table), send the table again.
                if let g = (c["gain"] as? NSNumber)?.floatValue, let sent = self.lastPushed[String(pid)], abs(g - sent) > 0.001 {
                    stale = true
                }
                if let b = (c["bus"] as? NSNumber)?.intValue, let sent = self.router.sentBus(String(pid)), b != sent {
                    staleRoutes = true
                }
                let info = self.resolve(pid: pid, bundleID: c["bid"] as? String)
                let running = (c["run"] as? Bool) ?? false
                let peak = (c["peak"] as? NSNumber)?.floatValue ?? 0
                if var e = byKey[info.key] {
                    e.pids.insert(pid); e.playing = e.playing || running; e.peak = max(e.peak, peak)
                    byKey[info.key] = e
                } else {
                    byKey[info.key] = AudioApp(key: info.key, name: info.name, icon: info.icon, pids: [pid], playing: running,
                                               peak: peak, isUserApp: info.isUserApp, isGame: info.isGame)
                }
            }
            if stale { self.lastPushed = [:] }
            if staleRoutes { self.router.resendRoutes() }
            // Forget processes that are gone, so a reused pid isn't taken for the old app.
            if self.resolveCache.count > live.count { self.resolveCache = self.resolveCache.filter { live.contains($0.key) } }
            let fresh = Array(byKey.values)
            DispatchQueue.main.async { self.apply(fresh) }
        }
    }

    private func apply(_ fresh: [AudioApp]) {
        // Smooth meters (fall-off) so they don't flicker between polls.
        let old = Dictionary(apps.map { ($0.key, $0.peak) }, uniquingKeysWith: { a, _ in a })
        var newlyPlayed = false
        let newApps = fresh.map { a -> AudioApp in
            var a = a
            a.peak = max(a.peak, (old[a.key] ?? 0) * 0.7)
            if a.peak < 0.001 { a.peak = 0 }
            // "Playing" means actually making sound. The level is the reliable signal: many apps keep the device
            // open while silent, and some (e.g. NTE) produce sound while the driver's IO-running flag reads false.
            a.playing = a.peak > 0
            if a.playing, a.isUserApp, !everPlayed.contains(a.key) { everPlayed.insert(a.key); newlyPlayed = true }
            return a
        }.sorted { $0.key < $1.key }
        if newlyPlayed { UserDefaults.standard.set(Array(everPlayed), forKey: "appEverPlayed") }
        if newApps != apps { apps = newApps } else { objectWillChange.send() }   // running apps change over time
        selection.formIntersection(Set(visibleApps.map(\.key)))
        push()
    }

    /// Sends the gain table to the driver (only when it changed), and tells the router where each app plays.
    private func push() {
        func gain(_ key: String) -> Float { muted.contains(key) ? 0 : Float(volume(key)) }
        var table: [String: Float] = [:]
        var wants: [String: String] = [:]      // same keys → output device UID ("" = the main output)
        // Every process we know, also the ones at 100% on the main output: an explicit entry overrides the
        // driver's guess below.
        let routing = !outputs.isEmpty         // nothing to tell the driver while every app is on the main output
        for a in apps {
            let g = gain(a.key), out = outputs[a.key] ?? ""
            for p in a.pids { table[String(p)] = g; if routing { wants[String(p)] = out } }
        }
        // The feedback sound, which this process plays: treated like the app whose volume was changed.
        if let p = preview {
            table[String(ownPID)] = p.gain
            if routing { wants[String(ownPID)] = p.output }
        }
        // Apps with a saved volume or output, so they start with it instead of at 100% on the main output
        // until the next poll: by bundle ID (the driver matches new clients and their helpers against it)
        // and, for apps that are running but haven't opened the device yet, by pid.
        let saved = Set(volumes.filter { $0.value != 1 }.keys).union(muted)
        for key in saved where AppRouting.isBundleID(key) && key.utf8.count < 120 {
            table[kPAVBundleGainPrefix + key] = gain(key)
        }
        for (key, uid) in outputs where AppRouting.isBundleID(key) && key.utf8.count < 120 {
            wants[kPAVBundleGainPrefix + key] = uid
        }
        if !saved.isEmpty || !outputs.isEmpty {
            for app in NSWorkspace.shared.runningApplications where app.processIdentifier > 0 {
                guard let key = Self.identity(of: app)?.key else { continue }
                let k = String(app.processIdentifier)
                if saved.contains(key), table[k] == nil { table[k] = gain(key) }
                if let uid = outputs[key], wants[k] == nil { wants[k] = uid }
            }
        }
        audioQueue.async {
            self.router.setRouteWants(wants)
            guard let virt = self.router.virtualID else { return }
            if table == self.lastPushed && self.lastPushedDevice == virt { return }
            let dict = NSMutableDictionary()
            for (k, v) in table { dict[k] = NSNumber(value: v) }
            if CA.setPlist(virt, kPropVolumes, dict) == noErr {
                self.lastPushed = table
                self.lastPushedDevice = virt
            }
        }
    }

    // MARK: Process → app resolution (audioQueue)

    private typealias RespFn = @convention(c) (pid_t) -> pid_t
    private static let responsibleFn: RespFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: RespFn.self)
    }()

    private static func isGame(bundleURL: URL?) -> Bool {
        guard let url = bundleURL, let b = Bundle(url: url) else { return false }
        let cat = (b.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String ?? "").lowercased()
        return cat.contains("games")
    }

    private func resolve(pid: pid_t, bundleID: String?) -> Resolved {
        if let c = resolveCache[pid] { return c }
        var result: Resolved?

        // 1. Responsible process / parents (WebKit & Chrome helpers → the browser, game launchers → game)
        var candidates: [pid_t] = []
        if let f = Self.responsibleFn { let r = f(pid); if r > 0 { candidates.append(r) } }
        candidates.append(pid)
        var p = parentPID(pid)
        for _ in 0..<4 where p > 1 { candidates.append(p); p = parentPID(p) }

        for cand in candidates {
            guard let app = NSRunningApplication(processIdentifier: cand) else { continue }
            let regular = app.activationPolicy == .regular
            if regular || cand == pid, let b = app.bundleIdentifier ?? app.bundleURL?.path {
                result = Resolved(key: b, name: app.localizedName ?? b, icon: app.icon ?? genericIcon(),
                                  isUserApp: regular, isGame: Self.isGame(bundleURL: app.bundleURL))
                if regular { break }
            }
        }
        // 2. A Windows program run by Wine: it has no bundle of its own, and the bundle its executable is in
        //    (if any) is Wine's, shared by every program. Known by the program's name instead.
        if result == nil || result?.isUserApp == false, let wine = WineApp.identity(pid: pid) {
            result = Resolved(key: wine.key, name: wine.name, icon: NSRunningApplication(processIdentifier: pid)?.icon ?? genericIcon(),
                              isUserApp: true, isGame: false)
        }
        // 3. Outermost .app bundle in the executable path (e.g. helpers of apps launched oddly)
        if result == nil || result?.isUserApp == false, let path = processPath(pid), let r = path.range(of: ".app/") {
            let appPath = String(path[..<r.lowerBound]) + ".app"
            let url = URL(fileURLWithPath: appPath)
            let bundle = Bundle(url: url)
            let key = bundle?.bundleIdentifier ?? appPath
            // Counts as a user app only if that bundle is currently running as a regular app.
            let runningRegular = NSRunningApplication.runningApplications(withBundleIdentifier: key)
                .contains { $0.activationPolicy == .regular }
            if runningRegular || result == nil {
                let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                result = Resolved(key: key, name: name, icon: NSWorkspace.shared.icon(forFile: appPath),
                                  isUserApp: runningRegular, isGame: Self.isGame(bundleURL: url))
            }
        }
        // 4. Bundle id reported by Core Audio, or the process name (system services: never listed)
        if result == nil {
            let name = processPath(pid).map { URL(fileURLWithPath: $0).lastPathComponent } ?? bundleID ?? "PID \(pid)"
            result = Resolved(key: bundleID ?? "proc:\(name)", name: name, icon: genericIcon(), isUserApp: false, isGame: false)
        }
        resolveCache[pid] = result!
        return result!
    }

    private func genericIcon() -> NSImage {
        NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
    }

    private func parentPID(_ pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    private func processPath(_ pid: pid_t) -> String? { WineApp.executablePath(pid) }
}
