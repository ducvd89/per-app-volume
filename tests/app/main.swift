//
//  Tests for the app's pure logic: the output switching rules, per-app outputs, Wine programs, call-app
//  matching and the shared constants.
//  Built together with the app's sources (minus its main.swift) by scripts/test.sh.
//
import CoreAudio
import CryptoKit
import Foundation

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !ok() { failures += 1; print("  FAIL line \(line): \(what)") }
}

print("output switching rules")
do {
    // History is newest first.
    let history = ["speakers", "dac", "airpods"]
    check(DeviceSwitching.deviceToSwitchTo(appeared: ["headphones"], history: history) == "headphones",
          "a device never seen before becomes the output")
    check(DeviceSwitching.order(afterConnecting: ["airpods"], history: history) == ["airpods", "speakers", "dac"],
          "a reconnecting device moves to the front, the rest keep their order")
    check(DeviceSwitching.deviceToSwitchTo(appeared: ["airpods", "dac"], history: history) == "dac",
          "several at once: the one used most recently before")
    check(DeviceSwitching.deviceToSwitchTo(appeared: [], history: history) == nil, "nothing appeared: no switch")
    check(DeviceSwitching.fallback(history: history, connected: ["airpods", "dac"]) == "dac",
          "output gone: the most recent device that is still connected")
    check(DeviceSwitching.fallback(history: history, connected: ["new"]) == "new", "nothing known is connected: any device")
    check(DeviceSwitching.fallback(history: history, connected: []) == nil, "no devices at all")
    // Headphones shared with other devices (AirPods playing from an iPhone).
    let grace = DeviceSwitching.ownershipGrace
    check(DeviceSwitching.ownership(owned: nil, unownedFor: 60) == .ours, "a device that can't be shared is always ours")
    check(DeviceSwitching.ownership(owned: true, unownedFor: 0) == .ours, "headphones the Mac has")
    check(DeviceSwitching.ownership(owned: false, unownedFor: 0) == .asking(grace), "just started playing: wait for the answer")
    check(DeviceSwitching.ownership(owned: false, unownedFor: 1) == .asking(grace - 1), "still waiting")
    check(DeviceSwitching.ownership(owned: false, unownedFor: grace) == .elsewhere, "not ours after the grace time: give up")
    check(DeviceSwitching.usable(connected: ["airpods", "speakers"], elsewhere: ["airpods"]) == ["speakers"],
          "headphones another device has aren't used")
    check(DeviceSwitching.fallback(history: history, connected: DeviceSwitching.usable(connected: ["airpods", "speakers"], elsewhere: ["airpods"])) == "speakers",
          "fallback skips headphones another device has")
    check(DeviceSwitching.usable(connected: ["airpods", "speakers"], elsewhere: []) == ["airpods", "speakers"], "nothing elsewhere")
    check(DeviceSwitching.usable(connected: ["airpods"], elsewhere: ["airpods"]) == ["airpods"], "the only device stays usable")
    check(DeviceSwitching.usable(connected: ["speakers"], elsewhere: ["gone"]) == ["speakers"], "unknown UIDs don't matter")
    // The level headphones arrive with (AirPods coming over from an iPhone at 69%).
    check(DeviceSwitching.arrivalLevel(before: 1, now: 0.69) == 0.69, "a level reported after we set full volume is taken over")
    check(DeviceSwitching.arrivalLevel(before: 1, now: 1) == nil, "still at full volume: nothing reported")
    check(DeviceSwitching.arrivalLevel(before: 0.8, now: 0.8) == nil, "a level it already had before playing stays")
    check(DeviceSwitching.arrivalLevel(before: 0.8, now: 0.5) == 0.5, "a new level replaces one left from before")
    check(DeviceSwitching.arrivalLevel(before: 0.8, now: 1) == nil, "back at full volume: nothing to take over")
    // Headphones that set their own level (AirPods with Personalized Volume asking for 58%).
    check(DeviceSwitching.levelSync(master: 0.56, device: 0.69, last: nil) == .toMaster(0.69), "first look: the headphones' level is the master volume")
    check(DeviceSwitching.levelSync(master: 0.69, device: 0.69, last: nil) == DeviceSwitching.LevelSync.none, "first look, already the same")
    check(DeviceSwitching.levelSync(master: 0.69, device: 0.58, last: (0.69, 0.69)) == .toMaster(0.58), "the headphones ask for a level: the master volume shows it")
    check(DeviceSwitching.levelSync(master: 0.75, device: 0.69, last: (0.69, 0.69)) == .toDevice(0.75), "the volume keys change the headphones' level")
    check(DeviceSwitching.levelSync(master: 0.75, device: 0.58, last: (0.69, 0.69)) == .toDevice(0.75), "both at once: the volume keys win")
    check(DeviceSwitching.levelSync(master: 0.69, device: 0.692, last: (0.69, 0.69)) == DeviceSwitching.LevelSync.none, "the headphones rounding a level isn't a change")
    check(DeviceSwitching.levelSync(master: 0.69, device: 0.69, last: (0.69, 0.69)) == DeviceSwitching.LevelSync.none, "nothing changed")
    check(DeviceSwitching.ownLevel(device: 1, master: 0.56, seenBefore: false) == 0.56, "full volume left by an older version: start at the master volume")
    check(DeviceSwitching.ownLevel(device: 1, master: 0.56, seenBefore: true) == 1, "full volume they were turned up to stays")
    check(DeviceSwitching.ownLevel(device: 0.58, master: 0.9, seenBefore: false) == 0.58, "a level of their own counts from the first time")
    check(DeviceSwitching.canTakeOverOnConnect(transport: kAudioDeviceTransportTypeBluetooth), "Bluetooth takes over")
    check(DeviceSwitching.canTakeOverOnConnect(transport: kAudioDeviceTransportTypeUSB), "USB takes over")
    for t in [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAirPlay] {
        check(!DeviceSwitching.canTakeOverOnConnect(transport: t), "virtual, aggregate and AirPlay devices never take over")
    }
}

print("call-app matching")
do {
    let list = ["us.zoom.xos", " com.example.Meet "]
    check(MicMonitor.matches("us.zoom.xos", list), "exact bundle ID")
    check(MicMonitor.matches("US.ZOOM.XOS", list), "case doesn't matter")
    check(MicMonitor.matches("us.zoom.xos.helper", list), "helpers of a listed app")
    check(MicMonitor.matches("com.example.meet", list), "entries are trimmed")
    check(!MicMonitor.matches("us.zoom.xosx", list), "an ID that merely starts the same")
    check(!MicMonitor.matches("", list), "no bundle ID")
}

print("per-app outputs")
do {
    let connected: Set<String> = ["speakers", "dac", "airpods"]
    // Keys are pids, or "b:<bundle id>" for apps that aren't running.
    var p = AppRouting.plan(wants: ["10": "dac", "11": "", "12": "speakers", "b:com.example.player": "dac"],
                            connected: connected, main: "speakers", current: [:], maxBuses: 4)
    check(p.buses == [1: "dac"], "one bus, for the only other device a running app plays on")
    check(p.table == ["10": 1, "11": 0, "12": 0, "b:com.example.player": 1],
          "an app whose output is the main one stays in the main mix; every entry is in the table")

    p = AppRouting.plan(wants: ["10": "gone", "b:com.example.player": "dac"], connected: connected, main: "speakers",
                        current: [:], maxBuses: 4)
    check(p.buses.isEmpty && p.table == ["10": 0, "b:com.example.player": 0],
          "a device that isn't connected, or one only apps that aren't running want: main output")

    p = AppRouting.plan(wants: ["10": "dac"], connected: connected, main: "dac", current: [1: "dac"], maxBuses: 4)
    check(p.buses.isEmpty && p.table == ["10": 0], "the device became the main output: no bus any more")

    // Buses in use keep their number when others come and go.
    p = AppRouting.plan(wants: ["10": "dac", "11": "airpods"], connected: connected, main: "speakers",
                        current: [2: "dac"], maxBuses: 4)
    check(p.buses == [2: "dac", 1: "airpods"] && p.table == ["10": 2, "11": 1], "a playing bus is not renumbered")
    p = AppRouting.plan(wants: ["11": "airpods"], connected: connected, main: "speakers",
                        current: [2: "dac", 1: "airpods"], maxBuses: 4)
    check(p.buses == [1: "airpods"], "a bus nobody plays on is given up")

    p = AppRouting.plan(wants: ["10": "dac", "11": "airpods"], connected: connected, main: "speakers", current: [:], maxBuses: 1)
    check(p.buses.count == 1 && Set(p.table.values) == [0, 1], "more devices than buses: the rest play on the main output")
    p = AppRouting.plan(wants: ["10": "dac"], connected: connected, main: nil, current: [:], maxBuses: 0)
    check(p.buses.isEmpty && p.table == ["10": 0], "no buses at all")

    let many = Dictionary(uniqueKeysWithValues: (1...12).map { ("\($0)", "dev\($0)") })
    p = AppRouting.plan(wants: many, connected: Set(many.values), main: "speakers", current: [:], maxBuses: 10)
    check(p.buses.count == 10 && Set(p.buses.keys) == Set(1...10) && p.table.values.filter { $0 == 0 }.count == 2,
          "ten buses: ten devices play, the rest are on the main output")

    check(AppRouting.isBundleID("com.example.app") && !AppRouting.isBundleID("/Applications/Foo.app")
          && !AppRouting.isBundleID("wine:foo.exe") && !AppRouting.isBundleID("proc:afplay") && !AppRouting.isBundleID(""),
          "only bundle IDs are sent to the driver as such")
}

print("Windows programs run by Wine")
do {
    check(WineApp.isLoader(executablePath: "/opt/wine/bin/wine64-preloader") && WineApp.isLoader(executablePath: "/x/Wine.app/Contents/MacOS/wine")
          && WineApp.isLoader(executablePath: "/x/wine-preloader"), "Wine's loaders")
    check(!WineApp.isLoader(executablePath: "/opt/wine/bin/wineserver") && !WineApp.isLoader(executablePath: "/usr/bin/afplay"),
          "the Wine server and other programs are not")
    check(WineApp.program(inArguments: ["C:\\Program Files\\Some Game\\Game.exe", "-windowed"]) == "Game.exe", "Windows path")
    check(WineApp.program(inArguments: ["/opt/wine/bin/wine64-preloader", "/opt/wine/bin/wine64", "/games/My Game/Play.EXE"]) == "Play.EXE",
          "arguments that weren't moved down, a Unix path, upper-case extension")
    check(WineApp.program(inArguments: ["player.exe"]) == "player.exe", "a bare file name")
    check(WineApp.program(inArguments: ["/bin/sh", "-c", "echo"]) == nil && WineApp.program(inArguments: [".exe"]) == nil, "no program")
    let id = WineApp.identity(program: "Game.exe")
    check(id.key == "wine:game.exe" && id.name == "Game", "saved by program name, without case; shown without the extension")

    // KERN_PROCARGS2: argc, the executable's path, padding, then the arguments.
    var raw: [UInt8] = [3, 0, 0, 0]
    raw += Array("/opt/wine/bin/wine64-preloader".utf8) + [0, 0, 0, 0]
    for a in ["C:\\Games\\Foo\\Foo.exe", "-fullscreen", ""] { raw += Array(a.utf8) + [0] }
    raw += Array("HOME=/somewhere".utf8) + [0]
    check(WineApp.parseArguments(raw) ?? [] == ["C:\\Games\\Foo\\Foo.exe", "-fullscreen", ""], "arguments are read, the environment is not")
    check(WineApp.parseArguments([1, 0]) == nil && WineApp.parseArguments([0, 0, 0, 0, 65, 0]) == nil, "nonsense is refused")
    check(WineApp.identity(pid: getpid()) == nil, "this test is not a Wine program")
    check(WineApp.arguments(getpid())?.first?.hasSuffix("app_test") == true, "a real process's arguments can be read")
}

print("updates")
do {
    check(UpdateLogic.isNewer("1.5.1", than: "1.5.0") && UpdateLogic.isNewer("1.10.0", than: "1.9.3") && UpdateLogic.isNewer("2.0", than: "1.99.99"),
          "newer versions, compared number by number")
    check(UpdateLogic.isNewer("v1.6.0", than: "1.5.0") && UpdateLogic.isNewer("1.5.0.1", than: "1.5.0"), "a leading v, a fourth number")
    check(!UpdateLogic.isNewer("1.5.0", than: "1.5.0") && !UpdateLogic.isNewer("1.5", than: "1.5.0") && !UpdateLogic.isNewer("1.4.9", than: "1.5.0"),
          "the same or an older version is not an update")
    check(!UpdateLogic.isNewer("9.9.9-beta", than: "1.0.0") && !UpdateLogic.isNewer("latest", than: "1.0.0") && !UpdateLogic.isNewer("", than: "1.0.0")
          && !UpdateLogic.isNewer("2.-1", than: "1.0.0") && !UpdateLogic.isNewer("1.2.3.4.5", than: "1.0.0"),
          "anything that isn't a plain version is never newer")

    check(UpdateLogic.repo("someone/per-app-volume") == "someone/per-app-volume", "a GitHub repo")
    check(UpdateLogic.repo("someone") == nil && UpdateLogic.repo("a/b/c") == nil && UpdateLogic.repo("a/b?x=1") == nil
          && UpdateLogic.repo("") == nil && UpdateLogic.repo(nil) == nil, "anything else is no repo: no updater")

    // What GitHub's "releases/latest" returns, cut down to what is read.
    func latest(tag: String, assets: [(String, String)]) -> Data {
        let list = assets.map { ["name": $0.0, "browser_download_url": $0.1] }
        return try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "html_url": "https://example.com/elsewhere", "assets": list])
    }
    let dl = "https://github.com/someone/per-app-volume/releases/download/v1.6.0/"
    let full = [("Per-App-Volume.dmg", dl + "Per-App-Volume.dmg"), ("Per-App-Volume.zip", dl + "Per-App-Volume.zip"),
                ("Per-App-Volume.zip.sig", dl + "Per-App-Volume.zip.sig")]
    let r = UpdateLogic.release(fromJSON: latest(tag: "v1.6.0", assets: full), repo: "someone/per-app-volume")
    check(r?.version == "1.6.0" && r?.zip?.absoluteString == dl + "Per-App-Volume.zip" && r?.signature?.absoluteString == dl + "Per-App-Volume.zip.sig"
          && r?.installable == true, "the release's zip and its signature")
    check(r?.page.absoluteString == "https://github.com/someone/per-app-volume/releases/tag/v1.6.0", "the release page is this repo's")
    // A release the app can't install itself is still announced; it only points to the page.
    func announced(_ assets: [(String, String)], repo: String = "someone/per-app-volume") -> Bool {
        let r = UpdateLogic.release(fromJSON: latest(tag: "v1.6.0", assets: assets), repo: repo)
        return r?.version == "1.6.0" && r?.installable == false && r?.zip == nil && r?.signature == nil
    }
    check(announced(Array(full.prefix(2))), "a release without a signature can't be installed")
    check(announced(Array(full.prefix(1))), "a release with only the disk image (before 1.5)")
    check(announced(full, repo: "other/per-app-volume"), "files that aren't this repo's downloads are not used")
    check(announced([full[0], ("Per-App-Volume.zip", "https://example.com/Per-App-Volume.zip"), full[2]]), "a zip from elsewhere is not used")
    check(UpdateLogic.release(fromJSON: latest(tag: "nightly", assets: full), repo: "someone/per-app-volume") == nil, "a tag that isn't a version")
    check(UpdateLogic.release(fromJSON: Data("not json".utf8), repo: "someone/per-app-volume") == nil, "not JSON")

    // Signatures: only what was signed with the key the app was built with is installed.
    let key = Curve25519.Signing.PrivateKey(), other = Curve25519.Signing.PrivateKey()
    let pub = key.publicKey.rawRepresentation.base64EncodedString()
    let zip = Data("the zipped app".utf8)
    let sig = try! key.signature(for: zip).base64EncodedString()
    check(UpdateLogic.verify(zip, signature: sig, publicKey: pub), "a download signed with the app's key")
    check(UpdateLogic.verify(zip, signature: sig + "\n", publicKey: pub), "the signature file ends with a newline")
    check(!UpdateLogic.verify(zip + Data([0]), signature: sig, publicKey: pub), "a download that was changed")
    check(!UpdateLogic.verify(zip, signature: try! other.signature(for: zip).base64EncodedString(), publicKey: pub), "signed with another key")
    check(!UpdateLogic.verify(zip, signature: "", publicKey: pub) && !UpdateLogic.verify(zip, signature: "not base64!", publicKey: pub)
          && !UpdateLogic.verify(zip, signature: sig, publicKey: "") && !UpdateLogic.verify(zip, signature: sig, publicKey: "AAAA"),
          "no or broken signature, no or broken key")

    let now = Date()
    check(UpdateLogic.checkDue(last: nil, now: now) && UpdateLogic.checkDue(last: now.addingTimeInterval(-25 * 3600), now: now), "never checked, or a day ago")
    check(!UpdateLogic.checkDue(last: now.addingTimeInterval(-3600), now: now), "checked an hour ago")
    check(UpdateLogic.checkDue(last: now.addingTimeInterval(3600), now: now), "the clock went back: check")

    let all: (String) -> Bool = { _ in true }
    check(UpdateLogic.canReplace(bundlePath: "/Applications/Per-App Volume.app", writable: all), "in Applications")
    check(!UpdateLogic.canReplace(bundlePath: "/Volumes/Per-App Volume/Per-App Volume.app", writable: all), "run from the disk image")
    check(!UpdateLogic.canReplace(bundlePath: "/private/var/folders/x/AppTranslocation/1234/d/Per-App Volume.app", writable: all),
          "run from where macOS put a quarantined copy")
    check(!UpdateLogic.canReplace(bundlePath: "/Applications/Per-App Volume.app", writable: { $0 != "/Applications" }), "a folder we can't write to")
    check(!UpdateLogic.canReplace(bundlePath: "/usr/local/bin/tool", writable: all), "not an app bundle")
}

print("volume feedback")
do {
    let down = NSPoint(x: 400, y: 900)
    check(SliderPress.isClick(from: down, to: down), "released where it was pressed: a click")
    check(SliderPress.isClick(from: down, to: NSPoint(x: 402, y: 901)), "a hand that isn't perfectly still: a click")
    check(!SliderPress.isClick(from: down, to: NSPoint(x: 430, y: 900)), "released somewhere else: a drag")
    check(!SliderPress.isClick(from: down, to: NSPoint(x: 400, y: 897)), "moved off sideways and let go: a drag")
    check(!SliderPress.isClick(from: nil, to: down), "no press seen: the setting decides, like after a drag")
}

print("constants shared with the driver")
do {
    check(kPropClients == 0x6170_636C && kPropVolumes == 0x6170_766C && kPropLatency == 0x6170_6C74, "property selectors")
    check(kVirtualDeviceUID == "PerAppVolume_UID", "device UID")
    check(kPropMaster == 0x6170_6D73 && kPAVMasterInDriver == 0 && kPAVMasterOnDevice == 1, "master volume property")
    check(kPropRoutes == 0x6170_7274 && kPAVMaxBuses == 10 && kPAVRoutesKeyRoutes == "routes" && kPAVRoutesKeySurfaces == "surfaces",
          "per-app outputs")
    check(PAVNearestSampleRate(24000) == 24000 && PAVNearestSampleRate(16000) == 16000, "headset rates are matched exactly")
    check(PAVNearestSampleRate(47999.5) == 48000 && PAVNearestSampleRate(384000) == 192000, "nearest supported rate")
}

print(failures == 0 ? "app: all passed" : "app: \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
