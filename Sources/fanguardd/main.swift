import Foundation
import IOKit
import IOKit.pwr_mgt
import FanGuardCore

// fanguardd: root daemon. Reads GPU temperature from `macmon pipe`, applies the
// curve from /Users/Shared/FanGuard/config.json to all fans through Stats' `smc`
// tool, and writes /Users/Shared/FanGuard/status.json every sample.
// Safety: fans go back to macOS automatic on start, on SIGTERM/SIGINT, when the
// sensor stream stops for 10 s, and whenever the curve says so.

let libexec = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/usr/local/libexec/fanguard"
let macmonPath = "\(libexec)/macmon"
let smcPath = "\(libexec)/smc"
let intervalMS = 2000

let logPath = ProcessInfo.processInfo.environment["FANGUARD_LOG"] ?? "/var/log/fanguard.log"   // override for testing
let logLock = NSLock()
var logDay = ""

/// Moves the log to fanguard.log.1 (replacing the previous one) and points stdout/stderr
/// at a fresh file, so at most two log files ever exist.
func rotateLog() {
    // Only when stderr really is our log file (as under launchd); never when run by hand.
    var a = stat(), b = stat()
    guard fstat(2, &a) == 0, stat(logPath, &b) == 0, a.st_ino == b.st_ino else { return }
    try? FileManager.default.removeItem(atPath: logPath + ".1")
    guard rename(logPath, logPath + ".1") == 0 else { return }
    let fd = open(logPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    guard fd >= 0 else { return }
    dup2(fd, 1); dup2(fd, 2); close(fd)
}

func log(_ s: String) {
    logLock.lock(); defer { logLock.unlock() }
    let now = Date()
    let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"
    let today = day.string(from: now)
    if logDay.isEmpty || today != logDay { rotateLog(); logDay = today }   // first line after start, then daily
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    FileHandle.standardError.write("\(f.string(from: now)) \(s)\n".data(using: .utf8)!)
}

@discardableResult
func smc(_ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: smcPath)
    p.arguments = args
    let out = Pipe(); p.standardOutput = out; p.standardError = out
    do { try p.run() } catch { log("smc \(args) failed to start: \(error)"); return false }
    p.waitUntilExit()
    let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    if text.contains("failed") || text.contains("ERROR") || p.terminationStatus != 0 {
        log("smc \(args.joined(separator: " ")): \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        return false
    }
    return true
}

final class Controller {
    private let lock = NSLock()
    private var curve = Curve()
    private var burst = ThrottleBurst()
    private let gpu = GPUThrottle()
    private var burstWasOn = false
    private var held: Double?          // rpm currently forced, nil = automatic
    private var fanCount = 0
    private(set) var lastSample = Date.distantPast
    private var lastTemp = Double.nan
    private var lastMaxRPM = 3625.0
    /// Why FanGuard is not controlling the fans right now (sleep, dark wake, pre-sleep cool-down), nil = normal.
    private var paused: String?
    private var coolingDown = false

    /// Full wake has the Graphics capability (bit 2) in IOPMrootDomain's "System Capabilities"; a dark wake
    /// (maintenance, or the SMC's thermal-emergency loop) does not. During a dark wake the fans must stay on
    /// macOS, which runs them "silent".
    static func fullyAwake() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return true }
        defer { IOObjectRelease(root) }
        guard let v = IORegistryEntryCreateCFProperty(root, "System Capabilities" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Int else { return true }
        return v & 0x2 != 0
    }

    /// System is about to sleep. If the GPU is hot, run the fans at full speed for up to `maxCool` seconds
    /// (macOS waits up to 30 s for the reply), so it does not go to sleep hot and fall into the SMC's
    /// thermal-emergency sleep/wake loop. Then hand the fans to macOS, forget burst/curve state, and reply.
    func prepareForSleep(maxCool: TimeInterval = 25, reply: @escaping () -> Void) {
        lock.lock()
        let config = Config.load().sanitized(maxRPM: lastMaxRPM)
        let hot = config.mode != .auto && lastTemp.isFinite && lastTemp >= config.startTemp
        if hot && !coolingDown {
            coolingDown = true; paused = "pre-sleep cool-down"
            let n = max(fanCount, 2), rpm = Int(lastMaxRPM)
            if held == nil { for f in 0..<n { smc(["fan", "\(f)", "-v", "\(rpm)"]) }; for f in 0..<n { smc(["fan", "\(f)", "-m", "1"]) } }
            for f in 0..<n { smc(["fan", "\(f)", "-v", "\(rpm)"]) }
            held = lastMaxRPM
            log(String(format: "system sleep requested while hot (GPU %.1f C): full speed for up to %.0f s first", lastTemp, maxCool))
            let start = Date(), release = config.releaseTemp
            lock.unlock()
            func check() {
                lock.lock(); let t = lastTemp; lock.unlock()
                let waited = Date().timeIntervalSince(start)
                if waited >= maxCool || (t.isFinite && t < release) {
                    log(String(format: "cool-down done after %.0f s (GPU %.1f C)", waited, t))
                    self.enterSleep(reply: reply)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: check)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: check)
            return
        }
        lock.unlock()
        enterSleep(reply: reply)
    }

    func enterSleep(reply: () -> Void) {
        lock.lock()
        coolingDown = false; paused = "system asleep"
        autoLocked(reason: "system sleep")
        curve = Curve(); burst = ThrottleBurst(); burstWasOn = false
        lock.unlock()
        reply()
    }

    /// The system woke (fully or dark). Control resumes from the sensor loop once a full wake is seen.
    func didWake() {
        lock.lock(); if paused != nil { paused = "waking" }; lock.unlock()
    }

    /// Gives a freshly started sensor stream the full watchdog window.
    func streamStarted() { lock.lock(); lastSample = Date(); lock.unlock() }

    /// `force` also writes when FanGuard is not holding the fans (used at start).
    func toAuto(reason: String, force: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        if held != nil || force { autoLocked(reason: reason) }
    }

    private func autoLocked(reason: String) {
        let n = max(fanCount, 2)
        for f in 0..<n { smc(["fan", "\(f)", "-m", "0"]) }
        smc(["reset"])
        if held != nil { log("fans -> automatic (\(reason))") }
        held = nil
    }

    func handle(sample d: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        lastSample = Date()
        let temp = ((d["temp"] as? [String: Any])?["gpu_temp_avg"] as? Double) ?? .nan
        let fans = (d["fans"] as? [[String: Any]]) ?? []
        fanCount = fans.count
        let rpms = fans.map { ($0["rpm"] as? Double) ?? Double(($0["rpm"] as? Int) ?? 0) }
        let maxRPM = fans.compactMap { ($0["max_rpm"] as? Double) ?? ($0["max_rpm"] as? Int).map(Double.init) }.min() ?? 3625
        let config = Config.load().sanitized(maxRPM: maxRPM)
        lastTemp = temp; lastMaxRPM = maxRPM
        var note = ""
        var want: Double?
        let cltm = gpu.sample()
        // Sleep, dark wake and pre-sleep cool-down: leave the fans alone (the cool-down holds them itself).
        let awake = Controller.fullyAwake()
        if !awake && paused == nil { paused = "dark wake" }
        if paused != nil && !coolingDown {
            if awake {
                log("full wake: fan control resumes (\(paused!))")
                paused = nil
                curve = Curve(); burst = ThrottleBurst(); burstWasOn = false
            } else {
                if held != nil { autoLocked(reason: paused!) }
                return
            }
        }
        if coolingDown { return }
        let busyNow = d["gpu_active_ratio"] as? Double
        let burstLeft = burst.update(cltm: cltm, config: config, now: Date(), gpuBusy: busyNow)
        if (burstLeft != nil) != burstWasOn {
            log(burstLeft != nil
                ? "throttle burst: full speed for \(Int(config.throttleBurstSeconds)) s (GPU CLTM \(Int(cltm ?? 0))%)"
                : "throttle burst ended (GPU CLTM \(Int(cltm ?? 0))%)")
            burstWasOn = burstLeft != nil
        }
        if temp.isFinite && temp > 5 && !fans.isEmpty {
            want = curve.target(temp: temp, config: config, maxRPM: maxRPM, now: Date())
            if burstLeft != nil { want = maxRPM }
        } else {
            note = "no GPU temperature; fans left to macOS"
            curve = Curve()
        }
        if let w = want {
            let rounded = Swift.min((w / 50).rounded() * 50, maxRPM)
            if held == nil {
                // Set the target before switching to manual: in manual mode without a target the SMC
                // runs the fans at a high default (often maximum), which made an audible spike at takeover.
                for f in 0..<fans.count { smc(["fan", "\(f)", "-v", "\(Int(rounded))"]) }
                for f in 0..<fans.count { smc(["fan", "\(f)", "-m", "1"]) }
                log("boost on at \(String(format: "%.1f", temp)) C")
            }
            if held == nil || abs(rounded - held!) >= 50 {
                var ok = true
                for f in 0..<fans.count { ok = smc(["fan", "\(f)", "-v", "\(Int(rounded))"]) && ok }
                log("fans -> \(Int(rounded)) rpm (GPU \(String(format: "%.1f", temp)) C)")
                held = rounded
                if !ok { note = "fan write failed" }
            }
        } else if held != nil {
            autoLocked(reason: config.mode == .auto ? "mode auto" : String(format: "GPU %.1f C", temp))
        }
        let busy = (d["gpu_active_ratio"] as? Double) ?? 0
        let mhz = (d["gpu_freq_mhz"] as? Double) ?? Double((d["gpu_freq_mhz"] as? Int) ?? 0)
        if note.isEmpty && (cltm ?? 0) > config.throttleCLTMPercent { note = "GPU thermally capped (throttling)" }
        let cpu = (d["pcpu_freq_mhz"] as? Double) ?? Double((d["pcpu_freq_mhz"] as? Int) ?? 0)
        let status = Status(time: Date(), gpuTemp: temp, gpuMHz: mhz, gpuBusy: busy,
                            gpuWatts: (d["gpu_power"] as? Double) ?? 0, fanRPM: rpms, maxRPM: maxRPM,
                            targetRPM: held, mode: config.mode, note: note,
                            cltm: cltm, gpuMaxMHz: gpu.maxMHz, cpuMHz: cpu > 0 ? cpu : nil, burstRemaining: burstLeft)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .secondsSince1970
        if let data = try? enc.encode(status) {
            try? FileManager.default.createDirectory(at: Paths.dir, withIntermediateDirectories: true)
            try? data.write(to: Paths.status, options: .atomic)
            chmod(Paths.status.path, 0o644)
        }
    }
}

let controller = Controller()
var current: Process?

func readerLoop() {
    var failures = 0          // macmon runs that ended without delivering a sample
    var backoff: UInt32 = 3
    while true {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: macmonPath)
        p.arguments = ["pipe", "-i", "\(intervalMS)"]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { log("macmon failed to start: \(error)"); sleep(5); continue }
        current = p
        controller.streamStarted()
        var buffer = Data()
        var samples = 0
        let h = out.fileHandleForReading
        // This thread never returns to a run loop, so nothing drains its autorelease pool: each
        // iteration gets its own pool, or the Foundation objects made by reads, JSON parsing and
        // the per-sample work accumulate forever (~1.2 MB/min).
        var streamEnded = false
        while !streamEnded {
            autoreleasepool {
                let chunk = h.availableData
                if chunk.isEmpty {
                    // An empty read while macmon still runs is not EOF; give it a moment.
                    if p.isRunning { usleep(200_000); if p.isRunning { return } }
                    streamEnded = true
                    return
                }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                        controller.handle(sample: obj)
                        samples += 1
                    }
                }
            }
        }
        controller.toAuto(reason: "sensor stream ended")
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        p.waitUntilExit()
        // Close both ends of both pipes so restarts never leak file descriptors.
        for handle in [out.fileHandleForReading, out.fileHandleForWriting,
                       err.fileHandleForWriting] { try? handle.close() }
        let errText = String(data: (try? err.fileHandleForReading.readToEnd()) ?? Data(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try? err.fileHandleForReading.close()
        let reason = p.terminationReason == .uncaughtSignal ? "signal" : "exit"
        failures = samples == 0 ? failures + 1 : 0
        backoff = samples == 0 ? min(backoff * 2, 30) : 3
        log("macmon ended (\(reason) \(p.terminationStatus), \(samples) samples)"
            + (errText.isEmpty ? "" : ": " + String(errText.suffix(300)))
            + "; restarting in \(backoff) s")
        if failures >= 10 {
            // Repeated failures without data: start over in a fresh process (launchd restarts us).
            log("macmon failed 10 times in a row; restarting fanguardd")
            controller.toAuto(reason: "restarting", force: true)
            exit(1)
        }
        sleep(backoff)
    }
}

// Start from a known state.
try? FileManager.default.createDirectory(at: Paths.dir, withIntermediateDirectories: true)
chmod(Paths.dir.path, 0o777)
if !FileManager.default.fileExists(atPath: Paths.config.path) {
    try? Config().save()
    chmod(Paths.config.path, 0o666)
}
controller.toAuto(reason: "start", force: true)
log("fanguardd started (macmon \(macmonPath), smc \(smcPath))")

var _signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        if let p = current, p.isRunning { kill(p.processIdentifier, SIGKILL) }
        controller.toAuto(reason: "stopping")
        log("stopped")
        exit(0)
    }
    src.resume()
    _signalSources.append(src)
}

// Watchdog: no sample for 10 s -> automatic, and kill macmon so it restarts.
let watchdog = DispatchSource.makeTimerSource(queue: .main)
watchdog.schedule(deadline: .now() + 15, repeating: 5)
watchdog.setEventHandler {
    if Date().timeIntervalSince(controller.lastSample) > 10 {
        controller.toAuto(reason: "no sensor data for 10 s")
        if let p = current, p.isRunning { kill(p.processIdentifier, SIGKILL) }   // a stopped process ignores SIGTERM
    }
}
watchdog.resume()

// System sleep/wake notifications (IOKit message codes: iokit_common_msg(0x270/0x280/0x300)).
var powerRootPort: io_connect_t = 0
var powerNotifyPort: IONotificationPortRef?
var powerNotifier: io_object_t = 0
powerRootPort = IORegisterForSystemPower(nil, &powerNotifyPort, { _, _, messageType, messageArgument in
    let id = Int(bitPattern: messageArgument)
    switch messageType {
    case 0xE000_0270:   // kIOMessageCanSystemSleep: never veto idle sleep
        IOAllowPowerChange(powerRootPort, id)
    case 0xE000_0280:   // kIOMessageSystemWillSleep: hand fans back, reset state, reply
        // Hand the fans to macOS at once (a pre-sleep cool-down cannot cool a GPU that is still
        // working, and only delayed sleep; prepareForSleep is kept for an idle-GPU variant).
        controller.enterSleep { IOAllowPowerChange(powerRootPort, id) }
    case 0xE000_0300:   // kIOMessageSystemHasPoweredOn (full or dark wake)
        controller.didWake()
    default: break
    }
}, &powerNotifier)
if powerRootPort != 0, let p = powerNotifyPort {
    IONotificationPortSetDispatchQueue(p, .main)
} else {
    log("could not register for sleep/wake notifications; dark-wake check still applies")
}

Thread.detachNewThread { readerLoop() }
dispatchMain()
