// CC Sessions — every Claude Code session's status line in one window.
//
// The status line spools its render arguments on each redraw; `cc-statusline.js
// live` turns that spool into drawn rows plus parsed fields. This app watches the
// spool directory and re-runs that command when it changes, so the window
// repaints exactly as often as the bars do and never on a timer of its own —
// apart from a slow tick that ages the countdowns and retires ended sessions.
//
// Rendering stays in the Node renderer rather than being reimplemented here:
// one definition of what a bar looks like, shared with the terminal.

import AppKit
import AudioToolbox
import AVFoundation
import Carbon.HIToolbox
import CryptoKit
import Foundation
import MacAppBase
import MacAppStyle

// MARK: - Paths

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser

/// Which file a path holds: an install that writes a new executable, at the same path or not,
/// changes its inode or its modification date.
typealias FileIdentity = SelfRelaunch.FileIdentity

func fileIdentity(_ path: String) -> FileIdentity? { FileIdentity(path: path) }

/// The executable this process started from, read before anything else runs: `replacedBundle`
/// compares it with what is on disk now.
let launchedExecutable: FileIdentity? = Bundle.main.executablePath.flatMap(fileIdentity)

/// A self-test run (CC_SESSIONS_SELFTEST=1) builds the window over fixture sessions and keeps
/// every file it writes in `selfTestRoot`, never in the real cache, support or log folders. A snapshot run
/// (CC_SESSIONS_SNAPSHOT=<path prefix>, set by `project-lifecycle snapshot`) is one too: it draws that fixture window.
let snapshotBase = MacAppStyle.Snapshot.requestedBase(variable: "CC_SESSIONS_SNAPSHOT")
let selfTest = ProcessInfo.processInfo.environment["CC_SESSIONS_SELFTEST"] == "1" || snapshotBase != nil
let selfTestRoot = fm.temporaryDirectory.appendingPathComponent("cc-sessions-selftest-\(getpid())")

/// An XDG base dir from the environment, else the conventional location under $HOME.
func xdgDir(_ key: String, fallback: String) -> URL {
    if let v = ProcessInfo.processInfo.environment[key], !v.isEmpty {
        return URL(fileURLWithPath: (v as NSString).expandingTildeInPath)
    }
    return home.appendingPathComponent(fallback)
}

let cacheDir: URL = {
    if selfTest { return selfTestRoot.appendingPathComponent("cache") }
    if let v = ProcessInfo.processInfo.environment["CC_STATUSLINE_CACHE_DIR"], !v.isEmpty {
        return URL(fileURLWithPath: (v as NSString).expandingTildeInPath)
    }
    return xdgDir("XDG_CACHE_HOME", fallback: ".cache").appendingPathComponent("cc-statusline")
}()
let spoolDir = cacheDir.appendingPathComponent("live")
let logURL = selfTest
    ? selfTestRoot.appendingPathComponent("cc-sessions.log")
    : home.appendingPathComponent("Library/Logs/cc-sessions.log")

/// The checkout this bundle was built from; the build writes it into Info.plist.
let repoDir: URL = {
    if let p = Checkout.directory(infoPlistKey: "CCStatuslineRepo") {
        return URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
    }
    return home.appendingPathComponent("dev/cc-statusline")
}()

func log(_ message: String) {
    LogFile.append(message, to: logURL)
}

// MARK: - Model

/// The spend cap's month: the 1st at 00:00 UTC to the next 1st, as claude.ai states the reset
/// (the usage response has no field for it).
func spendMonthUTC(_ now: Date = Date()) -> (start: Date, end: Date) {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC") ?? .current
    let start = utc.date(from: utc.dateComponents([.year, .month], from: now)) ?? now
    return (start, utc.date(byAdding: .month, value: 1, to: start) ?? start.addingTimeInterval(30 * 86400))
}

struct Limit: Decodable {
    let percent: Double?
    let resets_at: Double?
}

struct CacheState: Decodable {
    let warm: Bool
    let expires_at: Double?
    let ttl: String?
    let rebuild: Double?
    let hit_ratio: Double?
    let requests: Double?
    let misses: Double?
    let last_miss_at: Double?
    let last_miss_causes: [String]?
}

struct LineCount: Decodable {
    let added: Double
    let removed: Double
}

struct Tokens: Decodable {
    let input: Double
    let cache_write: Double
    let cache_read: Double
    let output: Double
    let total: Double
}

struct Agents: Decodable {
    let total: Int
    let running: Int
}

/// What the transcript says the session is doing; see transcriptScan in the script.
struct TranscriptState: Decodable {
    let state: String?
    let state_at: Double?
    let tool: String?
    let mode: String?
    let tokens: Tokens?
    let agents: Agents?
}

struct RedrawCost: Decodable {
    let cpu_ms: Double?
}

struct GitState: Decodable {
    let branch: String?
    let ahead: Int?
    let behind: Int?
    let staged: Int?
    let unstaged: Int?
    let untracked: Int?
    let conflicts: Int?
    let action: String?
}

struct Summary: Decodable {
    let session_id: String?
    let model: String?
    /// The name with its version, e.g. `Opus 5.5`; the strip shows only the tier.
    let model_full: String?
    /// The id Claude Code runs, e.g. `claude-opus-5-5`, for resuming with it.
    let model_id: String?
    let effort: String?
    let started_at: Double?
    let context: Double?
    /// Before the first reply of a resumed session: the last reply's share of the window, read from its transcript.
    let context_estimate: Double?
    let five_hour: Limit?
    let seven_day: Limit?
    let fable: Limit?
    let fable_error: String?
    let cache: CacheState?
    let topic: String?
    let topic_is_new: Bool?
    let cwd: String?
    /// Where the session was launched, which is where it resumes.
    let project_dir: String?
    let git: GitState?
    let lines: LineCount?
    let session_name: String?
    let version: String?
    let fast_mode: Bool?
}

/// The drawn segments of a session's first row, each with its escapes intact.
struct Segments: Decodable {
    let model: String?
    let effort: String?
    let started: String?
    let context: String?
    let five_hour: String?
    let seven_day: String?
    let fable: String?
    let cache: String?
}

/// A view whose content starts at the top, for a scroll view's document.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Calls a closure when a control it targets fires.
final class PopupAction: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

struct Ended: Decodable {
    let reason: String?
    let at: Double?
}

struct Session: Decodable {
    let updated_at: Double
    /// The later of the last redraw and the last transcript write: a busy
    /// session can go minutes without redrawing.
    let active_at: Double?
    let tty: String?
    /// The Claude Code process that owns the terminal.
    let pid: Int32?
    /// What the latest status line redraw cost.
    let redraw: RedrawCost?
    let transcript: TranscriptState?
    /// The name other sessions message this one by, e.g. `finance-be`.
    let peer_name: String?
    /// Claude Code's own word for the session: busy, idle or waiting.
    let peer_status: String?
    /// While waiting, what for: `input needed`, `dialog open`, …
    let peer_waiting_for: String?
    /// For a background session (`claude --bg`), the id `claude attach` takes: it has no terminal tab to focus.
    let peer_attach_id: String?
    /// How a finished session ended: Claude Code's SessionEnd reason, or
    /// `crashed` when its process went without one.
    let ended: Ended?
    let rows: [String]
    let summary: Summary
    let segments: Segments
}

/// The account's Fable quota, read from the shared usage cache.
struct FableQuota: Decodable {
    let percent: Double?
    let resets_at: Double?
    let read_at: Double?
}

/// A credit grant from the account's usage response: dollars, and when it lapses.
struct CreditGrant: Decodable {
    let limit: Double
    let used: Double?
    let remaining: Double?
    let expires_at: Double?
}

struct SpendCap: Decodable {
    let used: Double?
    let limit: Double?
    let enabled: Bool?
    let disabled_reason: String?
    /// The usage-credits toggle on claude.ai; absent in a cache from before it was kept.
    let user_disabled: Bool?
}

struct SurfaceShare: Decodable {
    let name: String
    let percent: Double
}

struct FableShare: Decodable {
    let used: Double
    let allowance: Double
}

/// The Console API credit, estimated by `cc-statusline.js` as the grant minus the API spend
/// since it was granted (`api-credit.json` in the cache). Absent until set-api-credit.zsh ran.
struct ApiCredit: Decodable {
    let grant: Double?
    let spent: Double?
    let remaining: Double?
    let expires_at: Double?
    let data_refreshed_at: Double?
    let fetched_at: Double?
    /// The period was rolled forward from the configured renewal day, not read from the Console.
    let assumed: Bool?
    let error: String?

    static func load() -> ApiCredit? {
        guard let data = try? Data(contentsOf: cacheDir.appendingPathComponent("api-credit.json")) else { return nil }
        return try? JSONDecoder().decode(ApiCredit.self, from: data)
    }
}


/// What the Usage window shows beyond the quota bar, from the shared usage cache.
/// Every field is optional: a cache written before they existed has none.
struct UsageSummary: Decodable {
    let read_at: Double?
    let error: String?
    /// A refusal's pause: the script asks nothing of the endpoint before this moment.
    let retry_after_at: Double?
    let credits: [CreditGrant]?
    let spend: SpendCap?
    let surfaces: [SurfaceShare]?
    let fable_share: FableShare?
}

/// An outside format that stopped matching what the tool reads; see health.json.
struct HealthIssue: Decodable {
    let key: String
    let problem: String
    let version: String?
    let first_seen: Double
    let last_seen: Double?
    let count: Int
    let example: String?
}

struct Snapshot: Decodable {
    let live: [Session]
    let history: [Session]
    let fable: FableQuota?
    /// The account's overall weekly quota, from the same cache.
    let weekly: FableQuota?
    let usage: UsageSummary?
    let health: [HealthIssue]?
}

/// The app's half of the format checks, for what only it reads: hook events and
/// the npm registry. Same file and rules as the script's checkFormat: a failure
/// is written when it appears and at most once a minute after, a pass clears it.
func checkFormat(_ key: String, _ ok: Bool, _ problem: String, example: String? = nil) {
    let file = cacheDir.appendingPathComponent("health.json")
    var health = (try? Data(contentsOf: file)).flatMap {
        (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
    } ?? [:]
    let known = health[key] as? [String: Any]
    let now = Date().timeIntervalSince1970 * 1000
    if ok {
        guard known != nil else { return }
        health.removeValue(forKey: key)
        log("format ok again: \(key)")
    } else {
        if let last = known?["last_seen"] as? Double, now - last < 60000 { return }
        health[key] = [
            "problem": problem,
            "version": known?["version"] ?? NSNull(),
            "first_seen": known?["first_seen"] ?? now,
            "last_seen": now,
            "count": ((known?["count"] as? Int) ?? 0) + 1,
            "example": example.map { String($0.prefix(300)) } ?? known?["example"] ?? NSNull(),
        ]
        if known == nil { log("format: \(key): \(problem)") }
    }
    if let data = try? JSONSerialization.data(withJSONObject: health) { try? data.write(to: file, options: .atomic) }
}

// MARK: - Reading the spool

/// Runs `cc-statusline.js live` and decodes its one JSON document. The script is
/// the only thing that knows how a row is drawn, so the app never parses a bar.
func readSnapshot(columns: Int) -> Snapshot? {
    let script = repoDir.appendingPathComponent("cc-statusline.js")
    guard fm.isExecutableFile(atPath: script.path) else {
        log("cc-statusline.js not executable at \(script.path)")
        Reporter.event("statusline-script-missing", severity: .error)
        return nil
    }

    let task = scriptProcess(script, ["live", "--columns", String(columns)])
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice

    do {
        try task.run()
    } catch {
        log("spawn failed: \(error.localizedDescription)")
        return nil
    }
    return finishSnapshot(task, pipe)
}

/// The script as a process, with a PATH that can find node.
func scriptProcess(_ script: URL, _ arguments: [String]) -> Process {
    let task = Process()
    task.executableURL = script
    task.arguments = arguments
    // Launched from Finder the app inherits launchd's bare PATH, which has no
    // node: the script's `env node` line then fails with 127. Put the usual
    // shims back, as the other local apps' launchers do.
    var env = ProcessInfo.processInfo.environment
    let shims = [
        "\(home.path)/.local/bin", "\(home.path)/.asdf/shims", "/opt/homebrew/bin", "/usr/local/bin",
        "\(home.path)/bin", "/usr/bin", "/bin",
    ]
    env["PATH"] = (shims + [env["PATH"] ?? ""]).filter { !$0.isEmpty }.joined(separator: ":")
    task.environment = env
    return task
}

/// Rebuilds the token leaderboard once; the script gates it to one run per five minutes and
/// takes about ten seconds, so call it off the main thread.
func refreshLeaderboardOnce() {
    let script = repoDir.appendingPathComponent("cc-statusline.js")
    guard fm.isExecutableFile(atPath: script.path) else { return }
    let task = scriptProcess(script, ["refresh-leaderboard"])
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
        task.waitUntilExit()
    } catch {
        log("leaderboard refresh failed: \(error.localizedDescription)")
    }
}

/// Rebuilds pace-models.json (the hourly per-model spend the Usage window's pace split reads) once; the
/// script gates it to one run per 30 minutes and takes about a minute, so call it off the main thread.
func refreshPaceModelsOnce() {
    let script = repoDir.appendingPathComponent("cc-statusline.js")
    guard fm.isExecutableFile(atPath: script.path) else { return }
    let task = scriptProcess(script, ["refresh-pace-models"])
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
        task.waitUntilExit()
    } catch {
        log("pace models refresh failed: \(error.localizedDescription)")
    }
}

/// Fetches the account's usage once, for the Fable quota: it only moves while
/// Fable runs, and a Fable session keeps the shared cache fresh by itself, so
/// one reading at launch covers the rest. Blocks; call it off the main thread.
func refreshUsageOnce() {
    let script = repoDir.appendingPathComponent("cc-statusline.js")
    guard fm.isExecutableFile(atPath: script.path) else { return }
    let task = scriptProcess(script, ["refresh-usage"])
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
        task.waitUntilExit()
    } catch {
        log("usage refresh failed: \(error.localizedDescription)")
    }
}

/// A Query now click: one request to that source's endpoint, past the automatic age gate but
/// not past the script's 15-second floor or a refusal's pause. Blocks; call it off the main thread.
func queryUsageSourceNow(_ source: UsageSource) {
    let script = repoDir.appendingPathComponent("cc-statusline.js")
    guard fm.isExecutableFile(atPath: script.path) else { return }
    let task = scriptProcess(script, source == .claude ? ["refresh-usage", "--force"] : ["refresh-api-credit"])
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
        task.waitUntilExit()
    } catch {
        log("usage query (\(source)) failed: \(error.localizedDescription)")
    }
}

/// Whether the current run of failed snapshots has been reported: one event per streak,
/// not one per refresh.
private var snapshotFailureReported = false

private func reportSnapshotFailure(_ name: String, _ attributes: [String: String] = [:]) {
    guard !snapshotFailureReported else { return }
    snapshotFailureReported = true
    Reporter.event(name, attributes, severity: .error)
}

private func finishSnapshot(_ task: Process, _ pipe: Pipe) -> Snapshot? {
    let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
        let hint = task.terminationStatus == 127 ? " (node not found on PATH)" : ""
        log("cc-statusline.js live exited \(task.terminationStatus)\(hint)")
        reportSnapshotFailure("snapshot-failed", ["exit": String(task.terminationStatus)])
        return nil
    }
    do {
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        snapshotFailureReported = false
        return snapshot
    } catch {
        log("decode failed: \(error)")
        reportSnapshotFailure("snapshot-decode-failed")
        return nil
    }
}

// MARK: - Reading processes

/// Memory and CPU of each session's Claude Code process and everything under it,
/// read from the kernel: no ps, no subprocess. Listing processes with ps costs
/// ~0.4 s of system time here, far more than everything else the app does.
final class ProcessSampler {
    struct Reading {
        /// What Activity Monitor calls Memory: resident plus compressed.
        let footprint: UInt64
        /// Share of one core since the last reading; nil on the first.
        let cpuPercent: Double?
        /// CPU the session's own process has used since it started.
        let cpuSeconds: Double
        let processes: Int
        /// When the youngest process under the session started, epoch seconds:
        /// an approved shell command starts one, a pending prompt does not.
        let newestChild: Double?
    }

    /// rusage times are in mach ticks, which are not nanoseconds on Apple silicon.
    private let tick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom)
    }()
    private var previous: [pid_t: UInt64] = [:]
    private var previousAt: UInt64 = 0

    /// The pid still runs and still owns the session's terminal. A pid is reused
    /// once its process exits; the terminal is what ties it to the session.
    func owns(pid: pid_t, tty: String?) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        guard let tty = tty else { return true }
        var st = stat()
        guard stat(tty, &st) == 0 else { return false }
        return info.e_tdev == UInt32(bitPattern: st.st_rdev)
    }

    private func usage(_ pid: pid_t) -> rusage_info_v2? {
        var info = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) == 0
            }
        }
        return ok ? info : nil
    }

    private func tree(_ root: pid_t) -> [pid_t] {
        var out = [root]
        var i = 0
        while i < out.count && out.count < 512 {
            var buffer = [pid_t](repeating: 0, count: 256)
            let n = proc_listchildpids(out[i], &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
            if n > 0 { out += buffer.prefix(Int(n)).filter { $0 > 0 && !out.contains($0) } }
            i += 1
        }
        return out
    }

    /// One reading per root pid. CPU is the change since the previous call, per
    /// process, so a child that exits between readings is simply not counted.
    func sample(_ roots: [pid_t]) -> [pid_t: Reading] {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = previousAt == 0 ? 0 : Double(now - previousAt)
        var seen: [pid_t: UInt64] = [:]
        var out: [pid_t: Reading] = [:]
        for root in roots {
            var footprint: UInt64 = 0
            var spent: Double = 0
            var own: Double = 0
            var count = 0
            var newest: Double? = nil
            for pid in tree(root) {
                guard let u = usage(pid) else { continue }
                if pid != root {
                    var info = proc_bsdinfo()
                    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                    if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
                        let started = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
                        newest = max(newest ?? 0, started)
                    }
                }
                let cpu = UInt64(Double(u.ri_user_time + u.ri_system_time) * tick)
                footprint += u.ri_phys_footprint
                if let before = previous[pid], cpu >= before { spent += Double(cpu - before) }
                if pid == root { own = Double(cpu) / 1e9 }
                seen[pid] = cpu
                count += 1
            }
            guard count > 0 else { continue }
            out[root] = Reading(
                footprint: footprint, cpuPercent: elapsed > 0 ? 100 * spent / elapsed : nil,
                cpuSeconds: own, processes: count, newestChild: newest)
        }
        previous = seen
        previousAt = now
        return out
    }
}

/// What this tool costs the machine: the app, the `live` snapshots it runs, and
/// the status line redraws in every session, as a share of one core over the
/// last few minutes.
final class SelfCost {
    private static let window: Double = 300
    private var appSamples: [(at: Double, cpu: Double)] = []
    private var redraws: [(at: Double, cpu: Double)] = []
    private var lastRedraw: [String: Double] = [:]
    private let started = Date().timeIntervalSince1970

    /// CPU of the app and of the children it has waited for: the snapshots.
    private func appCpu() -> Double {
        func seconds(_ who: Int32) -> Double {
            var r = rusage()
            getrusage(who, &r)
            return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec)
                + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6
        }
        return seconds(RUSAGE_SELF) + seconds(RUSAGE_CHILDREN)
    }

    func footprint() -> UInt64 {
        var info = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0) == 0
            }
        }
        return ok ? info.ri_phys_footprint : 0
    }

    /// Each spool keeps only its latest redraw, so a redraw is counted when its
    /// timestamp moves. The first snapshot only sets the baseline.
    func record(_ sessions: [Session]) {
        let now = Date().timeIntervalSince1970
        let first = lastRedraw.isEmpty
        for session in sessions {
            guard let id = session.summary.session_id else { continue }
            if !first, let seen = lastRedraw[id], session.updated_at > seen, let cpu = session.redraw?.cpu_ms {
                redraws.append((now, cpu / 1000))
            }
            lastRedraw[id] = session.updated_at
        }
        appSamples.append((now, appCpu()))
        appSamples.removeAll { now - $0.at > Self.window }
        redraws.removeAll { now - $0.at > Self.window }
    }

    /// Shares of one core: (status line redraws, the app and its snapshots).
    func load() -> (redraws: Double, app: Double)? {
        let now = Date().timeIntervalSince1970
        let span = min(Self.window, now - started)
        guard span >= 30, let oldest = appSamples.first, let newest = appSamples.last, newest.at > oldest.at
        else { return nil }
        let app = 100 * (newest.cpu - oldest.cpu) / (newest.at - oldest.at)
        let drawn = 100 * redraws.reduce(0) { $0 + $1.cpu } / span
        return (drawn, app)
    }
}

// MARK: - Session events and sounds

/// Whether this Mac's profile, one word in ~/.config/tools/profile (the tools repo's file), is
/// "work". On a work machine the app asks no third party for anything: no npm registry check for
/// Claude Code's latest version, no sound-pack registry or downloads. Installed packs still play.
let workMachine: Bool = {
    let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent(".config")
    let text = try? String(contentsOf: base.appendingPathComponent("tools/profile"), encoding: .utf8)
    return text?.trimmingCharacters(in: .whitespacesAndNewlines) == "work"
}()

/// The app's own files: the sound packs and their settings.
let supportDir: URL = selfTest ? selfTestRoot.appendingPathComponent("support") :
    (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? home.appendingPathComponent("Library"))
    .appendingPathComponent("Agent Bar Hopping")  // the app's original name, kept so existing tags and packs stay found
/// Where hooks/event.zsh leaves one file per Claude Code event.
let eventsDir = cacheDir.appendingPathComponent("events")

/// A guard switched off for every session: its hook skips the ask while
/// <config>/<hook>/bypass-all-sessions exists. The Guards menu makes and removes
/// the file, and it stays until removed, across sessions and restarts.
enum GuardBypassAll {
    static let ssh = "ssh-request-guard"
    static let spawn = "subagent-guard"

    static func file(_ hook: String) -> URL {
        (selfTest ? selfTestRoot.appendingPathComponent("config") : xdgDir("CLAUDE_CONFIG_DIR", fallback: ".claude"))
            .appendingPathComponent(hook).appendingPathComponent("bypass-all-sessions")
    }

    static func on(_ hook: String) -> Bool { fm.fileExists(atPath: file(hook).path) }

    static func toggle(_ hook: String) {
        let url = file(hook)
        if on(hook) {
            try? fm.removeItem(at: url)
        } else {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data())
        }
    }
}

/// The subagent-guard hook's approval for a session. Past its spawn budget the
/// hook asks once, then leaves <config>/subagent-guard/sessions/<session id>.asked
/// and asks no more for that session; making that file here is approving in advance,
/// and removing it makes the hook ask again past the budget. The nesting ban stays.
/// The path is the hook's own (agents-shared, hooks/subagent-guard.sh): the one place.
enum SpawnGuard {
    static func file(_ session: String) -> URL {
        (selfTest ? selfTestRoot.appendingPathComponent("config") : xdgDir("CLAUDE_CONFIG_DIR", fallback: ".claude"))
            .appendingPathComponent("subagent-guard/sessions").appendingPathComponent("\(session).asked")
    }

    /// Off for this session, by its own file or for every session.
    static func bypassed(_ session: String) -> Bool {
        GuardBypassAll.on(GuardBypassAll.spawn) || fm.fileExists(atPath: file(session).path)
    }

    static func toggleBypass(for session: String) {
        let url = file(session)
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        } else {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data())
        }
    }
}

/// The subagent-guard hook's spawn budget for each Claude account on this machine. Its file,
/// <XDG config>/agents-shared/subagent-spawn-budget, has one reader and writer: agents-shared's
/// scripts/subagent-spawn-budget. The Guards menu calls its --list and --set, so none of the file's
/// rules (format, defaults, accounts, bad lines) live here. The script is found through the
/// subagent-guard hook link in the Claude config folder, so the menu edits what that hook reads.
enum SpawnBudget {
    static let all = "*"

    /// One row of --list: a name (* or an account), the budget the hook uses, and where it comes
    /// from ("own", "all", "default"; empty when the file could not be read).
    struct Row { let name: String; let value: String; let source: String }

    static var hookLink: URL {
        xdgDir("CLAUDE_CONFIG_DIR", fallback: ".claude").appendingPathComponent("hooks/subagent-guard.sh")
    }

    /// The script beside the hook the link resolves to, or nil when the hook is not installed.
    static var script: URL? {
        let url = hookLink.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/subagent-spawn-budget")
        return fm.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Runs the script; the self-test points it at its own config folder, never the real file.
    static func run(_ args: [String]) -> (ok: Bool, out: String, err: String) {
        guard let script else {
            return (false, "", "agents-shared's subagent-spawn-budget is not found through \(hookLink.path); the subagent-guard hook is not installed here")
        }
        let process = Process()
        process.executableURL = script
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        if selfTest { env["XDG_CONFIG_HOME"] = selfTestRoot.appendingPathComponent("xdg").path }
        process.environment = env
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return (false, "", "could not run \(script.path): \(error.localizedDescription)") }
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "subagent-spawn-budget: ", with: "")
            .replacingOccurrences(of: home.path, with: "~")
        return (process.terminationStatus == 0, String(decoding: stdout, as: UTF8.self), message)
    }

    /// The rows the hook would use, or the script's reason it cannot read the file.
    static func list() -> (rows: [Row], error: String?) {
        let result = run(["--list"])
        guard result.ok else { return ([], result.err.isEmpty ? "subagent-spawn-budget --list failed" : result.err) }
        let rows = result.out.split(separator: "\n").compactMap { line -> Row? in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return fields.count == 3 ? Row(name: fields[0], value: fields[1], source: fields[2]) : nil
        }
        return (rows, nil)
    }

    /// Sets a name's line to `value` (empty removes it); the script's refusal, or nil.
    @discardableResult
    static func set(_ name: String, _ value: String) -> String? {
        let result = run(["--set", name, value])
        return result.ok ? nil : (result.err.isEmpty ? "subagent-spawn-budget --set failed" : result.err)
    }

    static func describe(_ source: String) -> String {
        switch source {
        case "own": return "from its own line"
        case "all": return "from the all-accounts line"
        default: return "the default"
        }
    }

    static func title(_ row: Row) -> String {
        let name = row.name == all ? "All accounts" : row.name
        switch row.source {
        case "": return "\(name)\u{2026}"
        case "own": return "\(name): \(row.value)\u{2026}"
        case "all": return "\(name): \(row.value) (all accounts)\u{2026}"
        default: return "\(name): \(row.value) (default)\u{2026}"
        }
    }

    /// The Guards menu's submenu, rebuilt from --list each time it opens: All accounts, then each
    /// account. When the file has a bad line, the script's reason leads (every spawn asks until it
    /// is fixed) and only All accounts stays settable, since the account names are not known.
    final class Menu: NSObject, NSMenuDelegate {
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            var (rows, error) = SpawnBudget.list()
            if let error {
                let warning = NSMenuItem(title: "\u{26A0}\u{FE0E} \(error)", action: nil, keyEquivalent: "")
                warning.toolTip = "subagent-guard asks on every spawn until this is fixed"
                warning.isEnabled = false
                menu.addItem(warning)
                rows = [Row(name: SpawnBudget.all, value: "", source: "")]
            }
            for row in rows {
                let item = NSMenuItem(
                    title: SpawnBudget.title(row), action: #selector(SessionsWindow.editSpawnBudget(_:)), keyEquivalent: "")
                item.representedObject = row
                item.toolTip = "Spawns a session makes before subagent-guard asks once; set through agents-shared's subagent-spawn-budget"
                menu.addItem(item)
            }
        }
    }

    static func selfTestProblems() -> [String] {
        guard script != nil else { return ["spawn budget: agents-shared's script is not found through \(hookLink.path)"] }
        let folder = selfTestRoot.appendingPathComponent("xdg/agents-shared")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? "work /nowhere/work\npersonal /nowhere/personal\n"
            .write(to: folder.appendingPathComponent("claude-accounts"), atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: folder) }
        var problems: [String] = []
        func titles() -> [String] {
            let menu = NSMenu()
            Menu().menuNeedsUpdate(menu)
            return menu.items.map(\.title)
        }
        let dots = "\u{2026}"
        var want = ["All accounts: 8 (default)\(dots)", "work: 8 (default)\(dots)", "personal: 8 (default)\(dots)"]
        if titles() != want { problems.append("spawn budget menu with no file reads \(titles())") }
        set(all, "42")
        set("personal", "unlimited")
        want = ["All accounts: 42\(dots)", "work: 42 (all accounts)\(dots)", "personal: unlimited\(dots)"]
        if titles() != want { problems.append("spawn budget menu after sets reads \(titles())") }
        if set("work", "lots") == nil { problems.append("spawn budget set takes a value the hook refuses") }
        try? "* lots\n".write(to: folder.appendingPathComponent("subagent-spawn-budget"), atomically: true, encoding: .utf8)
        let bad = titles()
        if bad.count != 2 || !bad[0].hasPrefix("\u{26A0}\u{FE0E}") || !bad[0].contains("line 1") || bad[1] != "All accounts\(dots)" {
            problems.append("spawn budget menu over a bad line reads \(bad)")
        }
        return problems
    }
}

/// The ssh-request-guard hook's asks, and the hosts cleared for each session.
/// The hook appends one JSON line per ask to asks.jsonl; a host is cleared for a
/// session by a line in session-allow/<session id>, the file
/// allow-ssh-host-for-session writes. Clearing here is you acting, which is what
/// the guard asks for; an agent never reaches this app.
final class SSHGuard {
    struct Ask {
        let host: String
        let at: Double
    }

    private let dir = xdgDir("CLAUDE_CONFIG_DIR", fallback: ".claude").appendingPathComponent("ssh-request-guard")
    private var asksFile: URL { dir.appendingPathComponent("asks.jsonl") }
    private var allowDir: URL { dir.appendingPathComponent("session-allow") }
    /// Clearable asks per session, newest first, one entry per host.
    private(set) var asks: [String: [Ask]] = [:]
    private var seen: [String: Date] = [:]
    private var timer: Timer?
    /// Called on the main queue after an ask or a clearance changed.
    var onChange: (() -> Void)?
    /// How much of the log's end is read: recent asks only.
    private static let tailBytes = 256 * 1024

    func start() {
        reload()
        // Neither file can be watched while it does not exist yet, and a
        // two-second look at two modification times costs nothing.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.reload() }
    }

    private func stamp(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private func reload() {
        let marks = ["asks": stamp(asksFile), "allow": stamp(allowDir), "all": stamp(GuardBypassAll.file(GuardBypassAll.ssh))]
        var changed = false
        for (key, mark) in marks where seen[key] != mark {
            seen[key] = mark
            changed = true
        }
        guard changed else { return }
        asks = readAsks()
        onChange?()
    }

    private func readAsks() -> [String: [Ask]] {
        guard let handle = try? FileHandle(forReadingFrom: asksFile) else { return [:] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > UInt64(Self.tailBytes) ? size - UInt64(Self.tailBytes) : 0)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return [:] }
        let iso = ISO8601DateFormatter()
        var found: [String: [Ask]] = [:]
        for line in text.split(separator: "\n").reversed() {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                let session = row["session"] as? String, !session.isEmpty,
                let host = row["host"] as? String, !host.isEmpty,
                row["clearable"] as? Bool == true,
                let at = (row["at"] as? String).flatMap({ iso.date(from: $0) })?.timeIntervalSince1970
            else { continue }
            if found[session]?.contains(where: { $0.host == host }) == true { continue }
            found[session, default: []].append(Ask(host: host, at: at))
        }
        return found
    }

    /// Whether the session has every ssh host cleared, a `*` line, or every session has.
    func bypassed(_ session: String) -> Bool {
        GuardBypassAll.on(GuardBypassAll.ssh) || clearedHosts(session).contains("*")
    }

    /// Clears every host in every session, or takes that back.
    func toggleBypassAll() {
        GuardBypassAll.toggle(GuardBypassAll.ssh)
        seen = [:]
        reload()
    }

    private func clearedHosts(_ session: String) -> [String] {
        guard let text = try? String(contentsOf: allowDir.appendingPathComponent(session), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    /// Clears every host for the session, or takes that back; hosts cleared
    /// one by one with the script stay as they are.
    func toggleBypass(for session: String) {
        var hosts = clearedHosts(session)
        if hosts.contains("*") { hosts.removeAll { $0 == "*" } } else { hosts.append("*") }
        try? fm.createDirectory(at: allowDir, withIntermediateDirectories: true)
        let file = allowDir.appendingPathComponent(session)
        if hosts.isEmpty {
            try? fm.removeItem(at: file)
        } else {
            try? (hosts.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        seen = [:]
        reload()
    }
}

/// sounds.json in the support directory; written with these defaults when absent.
struct SoundSettings: Codable {
    var enabled = true
    /// A directory under packs/ holding an openpeon.json manifest and its sounds.
    var pack = "rick"
    var volume: Float = 0.35
    var categories: [String: Bool] = [
        "task.complete": true, "task.error": true, "input.required": true,
        "resource.limit": true, "user.spam": true,
    ]
    /// A reply that took less than this is not announced: you were watching.
    var silent_window_seconds: Double = 7
    /// This many prompts to one session inside the window is spam.
    var annoyed_threshold = 3
    var annoyed_window_seconds: Double = 10
    /// Per-session overrides of `enabled`, by session id: true plays for that
    /// session whatever the switch says, false mutes it. Dropped when the
    /// session ends.
    var sessions: [String: Bool] = [:]

    init() {}

    /// Every field optional, so a file written before a field existed still
    /// loads, with the default for what it lacks.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SoundSettings()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        pack = try c.decodeIfPresent(String.self, forKey: .pack) ?? d.pack
        volume = try c.decodeIfPresent(Float.self, forKey: .volume) ?? d.volume
        categories = try c.decodeIfPresent([String: Bool].self, forKey: .categories) ?? d.categories
        silent_window_seconds = try c.decodeIfPresent(Double.self, forKey: .silent_window_seconds) ?? d.silent_window_seconds
        annoyed_threshold = try c.decodeIfPresent(Int.self, forKey: .annoyed_threshold) ?? d.annoyed_threshold
        annoyed_window_seconds = try c.decodeIfPresent(Double.self, forKey: .annoyed_window_seconds) ?? d.annoyed_window_seconds
        sessions = try c.decodeIfPresent([String: Bool].self, forKey: .sessions) ?? d.sessions
    }
}

/// Whether this Mac can decode a sound file. Ogg Vorbis is the one format
/// packs use that depends on the system: Core Audio decodes it on macOS 15 and
/// not on older releases, so ask for its decoder rather than a version.
func playable(_ file: String) -> Bool {
    file.lowercased().hasSuffix(".ogg") ? vorbisDecodes : true
}

let vorbisDecodes: Bool = {
    var size: UInt32 = 0
    guard AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &size) == noErr else { return false }
    var ids = [AudioFormatID](repeating: 0, count: Int(size) / MemoryLayout<AudioFormatID>.size)
    guard AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &size, &ids) == noErr else { return false }
    return ids.contains(0x766F_7262)  // 'vorb'
}()

/// The colours a tag can take: few enough to tell apart at a glance down a
/// column, each light enough to read on the dark background.
struct TagColour {
    let name: String
    let hex: String

    var color: NSColor {
        let v = UInt32(hex, radix: 16) ?? 0x7D828F
        return NSColor(
            srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
            blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    static let all = [
        TagColour(name: "Red", hex: "E06C75"), TagColour(name: "Orange", hex: "D19A66"),
        TagColour(name: "Yellow", hex: "E5C07B"), TagColour(name: "Green", hex: "98C379"),
        TagColour(name: "Blue", hex: "61AFEF"), TagColour(name: "Purple", hex: "C678DD"),
        TagColour(name: "Grey", hex: "7D828F"),
    ]
}

/// A label with a colour, made once and put on any number of sessions.
struct Tag: Codable, Equatable {
    var name: String
    /// Written out so the status line script draws the same colour without a
    /// table of its own.
    var hex: String

    var color: NSColor { TagColour(name: "", hex: hex).color }
}

/// A folder as local-repos-list reports it: its tags, and the colours of
/// those that have one.
struct RepoEntry: Codable, Equatable {
    /// What local-repos-list calls the folder, and takes in its tag commands:
    /// its name under the dev root, or a relative path for a nested repo.
    var name: String = ""
    var path: String
    var tags: [String] = []
    var colors: [String: String] = [:]
    /// The tag git decides (my, fork, third-party), which untag cannot take off.
    var auto_tag: String?
    var container: Bool = false

    init(name: String, path: String, tags: [String], colors: [String: String], auto_tag: String?, container: Bool) {
        self.name = name
        self.path = path
        self.tags = tags
        self.colors = colors
        self.auto_tag = auto_tag
        self.container = container
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try c.decode(String.self, forKey: .path)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        // local-repos-list writes "#RRGGBB"; the app's colours are the bare digits.
        colors = (try c.decodeIfPresent([String: String].self, forKey: .colors) ?? [:])
            .mapValues { $0.replacingOccurrences(of: "#", with: "").uppercased() }
        auto_tag = try c.decodeIfPresent(String.self, forKey: .auto_tag)
        container = try c.decodeIfPresent(Bool.self, forKey: .container) ?? false
    }

    /// Set by local-repos-list itself: the git-derived tag while no manual
    /// ownership tag replaces it, and "container".
    func isAutomatic(_ tag: String) -> Bool { tag == auto_tag || (tag == "container" && container) }

    func covers(_ dir: String) -> Bool { dir == path || dir.hasPrefix(path + "/") }
}

/// What local-repos-list's `api snapshot` prints, and every `api` change
/// prints once it is written: each folder under the dev root, and each tag
/// with its colour and the folders carrying it. A colour belongs to the tag,
/// so the folders carry none of their own.
struct RepoSnapshot: Decodable, Equatable {
    struct Folder: Decodable, Equatable {
        var name: String
        var path: String
        var tags: [String]
        var auto_tag: String?
        var container: Bool

        init(name: String, path: String, tags: [String], auto_tag: String?, container: Bool) {
            self.name = name
            self.path = path
            self.tags = tags
            self.auto_tag = auto_tag
            self.container = container
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            path = try c.decode(String.self, forKey: .path)
            tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
            auto_tag = try c.decodeIfPresent(String.self, forKey: .auto_tag)
            container = try c.decodeIfPresent(Bool.self, forKey: .container) ?? false
        }

        private enum CodingKeys: String, CodingKey { case name, path, tags, auto_tag, container }

        /// On this folder because git or the tree says so: untag cannot take it off.
        func isAutomatic(_ tag: String) -> Bool { tag == auto_tag || (tag == "container" && container) }
    }

    struct TagInfo: Decodable, Equatable {
        /// The bare upper-case digits, as the app keeps colours; nil for none.
        var color: String?
        var folders: [String]
        /// Set by local-repos-list itself (my, fork, third-party, container)
        /// on the folders git or the tree decides; it can still be set by hand.
        var automatic: Bool

        init(color: String?, folders: [String], automatic: Bool) {
            self.color = color
            self.folders = folders
            self.automatic = automatic
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            color = try c.decodeIfPresent(String.self, forKey: .color)
                .map { $0.replacingOccurrences(of: "#", with: "").uppercased() }
            folders = try c.decodeIfPresent([String].self, forKey: .folders) ?? []
            automatic = try c.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
        }

        private enum CodingKeys: String, CodingKey { case color, folders, automatic }
    }

    var root: String
    /// The file local-repos-list keeps tags in; its directory is what the app watches.
    var overrides: String?
    var folders: [Folder]
    var tags: [String: TagInfo]

    init(root: String, overrides: String?, folders: [Folder], tags: [String: TagInfo]) {
        self.root = root
        self.overrides = overrides
        self.folders = folders
        self.tags = tags
    }

    /// From an older local-repos-list's `--json` list, which has no `api`: the
    /// tag map is put together from the folders' own colours.
    init(root: String, overrides: String?, entries: [RepoEntry]) {
        var tags: [String: TagInfo] = [:]
        for entry in entries {
            for name in entry.tags {
                var info = tags[name] ?? TagInfo(color: nil, folders: [], automatic: false)
                info.color = info.color ?? entry.colors[name]
                info.folders.append(entry.name)
                info.automatic = info.automatic || entry.isAutomatic(name)
                tags[name] = info
            }
        }
        self.init(
            root: root, overrides: overrides,
            folders: entries.map {
                Folder(name: $0.name, path: $0.path, tags: $0.tags, auto_tag: $0.auto_tag, container: $0.container)
            },
            tags: tags)
    }

    private enum CodingKeys: String, CodingKey { case root, overrides, folders, tags }

    /// The folders as tags.json keeps them for the status line, each with the
    /// colours of its tags.
    var entries: [RepoEntry] {
        folders.map { folder in
            RepoEntry(
                name: folder.name, path: folder.path, tags: folder.tags,
                colors: folder.tags.reduce(into: [String: String]()) { $0[$1] = tags[$1]?.color },
                auto_tag: folder.auto_tag, container: folder.container)
        }
    }

    func folder(named name: String) -> Folder? { folders.first { $0.name == name } }

    /// Every tag, alphabetically.
    var tagNames: [String] { tags.keys.sorted() }
}

struct TagFile: Codable {
    var tags: [Tag] = []
    /// Session id to the named tags set on it by hand. Keyed by id because
    /// `claude --resume` keeps it: a session restarted after an update is
    /// still tagged.
    var sessions: [String: [String]] = [:]
    /// Session id to the preset colour dots set on it by hand, by hex.
    var dots: [String: [String]] = [:]
    /// local-repos-list's folders, copied in by the app so the status line
    /// reads them from this one file instead of running the tool per redraw.
    var repos: [RepoEntry] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tags = try c.decodeIfPresent([Tag].self, forKey: .tags) ?? []
        sessions = Self.lists(c, CodingKeys.sessions)
        dots = Self.lists(c, CodingKeys.dots)
        repos = (try? c.decodeIfPresent([RepoEntry].self, forKey: .repos)) ?? []
    }

    /// A list per session, or a single value from before a session could
    /// have several.
    private static func lists<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> [String: [String]] {
        if let many = try? c.decodeIfPresent([String: [String]].self, forKey: key) { return many }
        if let one = try? c.decodeIfPresent([String: String].self, forKey: key) { return one.mapValues { [$0] } }
        return [:]
    }
}

/// One mark on a session: a name, and a colour unless it has none.
struct Mark: Equatable {
    let name: String
    let hex: String?

    var color: NSColor { hex.map { TagColour(name: "", hex: $0).color } ?? Palette.dim }
}

/// What a session works on, as a hook of its repo wrote it: a name, and the task and colour when it gave them.
/// The files are <config>/session-labels/<session id>.json; the status line script reads the same ones.
struct SessionLabel: Codable, Equatable {
    var name: String
    var hex: String?
    var task: String?

    static let folder = (selfTest ? selfTestRoot.appendingPathComponent("config") : xdgDir("CLAUDE_CONFIG_DIR", fallback: ".claude"))
        .appendingPathComponent("session-labels")

    /// The name and the task, each a mark of its own, so the list can be narrowed to either.
    var marks: [Mark] {
        let colour = hex.map { $0.replacingOccurrences(of: "#", with: "").uppercased() }
            .flatMap { $0.count == 6 && UInt32($0, radix: 16) != nil ? $0 : nil }
        return [name, task ?? ""].filter { !$0.isEmpty }.map { Mark(name: $0, hex: colour) }
    }

    /// Every label by session id. A file that is not a label is passed over.
    static func readAll() -> [String: SessionLabel] {
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.reduce(into: [:]) { found, file in
            guard file.pathExtension == "json", let data = try? Data(contentsOf: file),
                let label = try? JSONDecoder().decode(SessionLabel.self, from: data), !label.name.isEmpty
            else { return }
            found[file.deletingPathExtension().lastPathComponent] = label
        }
    }
}

/// What the list is narrowed to: one colour of dot, or one tag by name.
enum TagFilter: Equatable {
    case dot(String)
    case tag(String)
}

/// Owns tags.json beside sounds.json: the app is its single writer, and the
/// status line script reads it on every redraw.
final class TagStore {
    private(set) var file = TagFile()
    private let url = supportDir.appendingPathComponent("tags.json")
    /// What each session works on, read anew with every refresh.
    var labels: [String: SessionLabel] = [:]

    init() {
        if let data = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(TagFile.self, from: data) {
            file = f
        }
    }

    var tags: [Tag] { file.tags }

    // MARK: By hand

    func manualDots(_ sessionId: String) -> [String] { file.dots[sessionId] ?? [] }
    func manualTags(_ sessionId: String) -> [String] { file.sessions[sessionId] ?? [] }

    func toggleDot(_ hex: String, for sessionId: String) {
        var dots = manualDots(sessionId)
        if let i = dots.firstIndex(of: hex) { dots.remove(at: i) } else { dots.append(hex) }
        file.dots[sessionId] = dots.isEmpty ? nil : dots
        save()
    }

    func toggleTag(_ name: String, for sessionId: String) {
        var names = manualTags(sessionId)
        if let i = names.firstIndex(of: name) { names.remove(at: i) } else { names.append(name) }
        file.sessions[sessionId] = names.isEmpty ? nil : names
        save()
    }

    /// Every dot and tag set by hand; the repo's tags stay.
    func clear(_ sessionId: String) {
        file.dots[sessionId] = nil
        file.sessions[sessionId] = nil
        save()
    }

    // MARK: Named tags

    /// A new tag, or the existing one of that name recoloured.
    func create(_ name: String, hex: String) {
        if let i = file.tags.firstIndex(where: { $0.name == name }) {
            file.tags[i].hex = hex
        } else {
            file.tags.append(Tag(name: name, hex: hex))
        }
        save()
    }

    /// Gone from every session that had it.
    func delete(_ name: String) {
        file.tags.removeAll { $0.name == name }
        file.sessions = file.sessions.compactMapValues { names in
            let kept = names.filter { $0 != name }
            return kept.isEmpty ? nil : kept
        }
        save()
    }

    // MARK: local-repos-list

    /// Saved only when they changed, so an unchanged refresh writes nothing.
    func setRepos(_ repos: [RepoEntry]) {
        guard repos != file.repos else { return }
        file.repos = repos
        save()
    }

    /// The most specific folder over a launch directory, `~` or absolute: a
    /// repo nested in a container beats the container.
    func repo(for projectDir: String?) -> RepoEntry? {
        guard let dir = projectDir.map({ ($0 as NSString).expandingTildeInPath }) else { return nil }
        return file.repos.filter { $0.covers(dir) }.max { $0.path.count < $1.path.count }
    }

    /// Every tag local-repos-list uses, for the filter.
    var repoTags: [String] { Array(Set(file.repos.flatMap(\.tags))).sorted() }

    /// Each local-repos-list tag's colour: a colour belongs to the tag, so any
    /// folder carrying it says what it is.
    var repoColours: [String: String] {
        file.repos.reduce(into: [String: String]()) { $0.merge($1.colors) { a, _ in a } }
    }

    // MARK: What a session shows

    /// The hue a tag without a colour is drawn in: spread over the wheel from a hash of the name,
    /// so the same tag is the same colour in every session and on every run.
    static func autoHex(_ name: String) -> String {
        var h: UInt32 = 2166136261
        for byte in name.utf8 { h = (h ^ UInt32(byte)) &* 16777619 }
        let c = NSColor(hue: CGFloat(h % 360) / 360, saturation: 0.45, brightness: 0.85, alpha: 1).usingColorSpace(.sRGB) ?? .gray
        func part(_ v: CGFloat) -> Int { Int((v * 255).rounded()) }
        return String(format: "%02X%02X%02X", part(c.redComponent), part(c.greenComponent), part(c.blueComponent))
    }

    /// Its dots and tags: what it works on, the preset dots and named tags set by hand, then its
    /// repo's tags, each of those with a colour also a dot. A colour shows as
    /// one dot however many marks share it.
    func marks(_ sessionId: String?, _ projectDir: String?) -> (dots: [Mark], tags: [Mark]) {
        let manualHexes = Set(sessionId.map(manualDots) ?? [])
        let names = Set(sessionId.map(manualTags) ?? [])
        var dots = TagColour.all.filter { manualHexes.contains($0.hex) }.map { Mark(name: $0.name, hex: $0.hex) }
        var tags = file.tags.filter { names.contains($0.name) }.map { Mark(name: $0.name, hex: $0.hex) }
        if let work = sessionId.flatMap({ labels[$0] })?.marks, let first = work.first {
            tags = work + tags
            if first.hex != nil { dots.insert(first, at: 0) }
        }
        if let repo = repo(for: projectDir) {
            for name in repo.tags {
                let hex = repo.colors[name]
                tags.append(Mark(name: name, hex: hex))
                // A tag nobody coloured still gets a dot, a hue fixed by its name; `container` only marks structure.
                if let hex = hex ?? (name == "container" ? nil : Self.autoHex(name)) { dots.append(Mark(name: name, hex: hex)) }
            }
        }
        var seen = Set<String>()
        dots = dots.filter { seen.insert($0.hex ?? "").inserted }
        return (dots, tags)
    }

    /// Whether a session passes the list's filter: any of its marks will do.
    func matches(_ filter: TagFilter?, _ sessionId: String?, _ projectDir: String?) -> Bool {
        guard let filter = filter else { return true }
        let m = marks(sessionId, projectDir)
        switch filter {
        case .dot(let hex): return m.dots.contains { $0.hex == hex }
        case .tag(let name): return m.tags.contains { $0.name == name }
        }
    }

    private func save() {
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Atomic: the status line script must never read half of it.
        try? encoder.encode(file).write(to: url, options: .atomic)
    }
}

/// Reads local-repos-list's folders and tags into the tag store through its
/// versioned `api`: at launch, within a moment of its overrides file changing
/// (whoever changed it), and every few minutes for folders cloned or removed.
/// Every change goes through the same `api` and prints the snapshot it left,
/// which is applied as it comes, so nothing is read twice. The dev root is
/// $DEV_ROOT, else ~/dev, as local-repos-list's own GUI takes it.
final class RepoTags {
    private let store: TagStore
    /// Called on the main queue whenever the snapshot changes.
    var onChange: (() -> Void)?
    /// What local-repos-list said last; nil until it has answered once.
    private(set) var snapshot: RepoSnapshot?
    /// Whether this local-repos-list has the `api` commands: nil until asked.
    /// Without them the app reads its older `--json` list and changes tags
    /// through its older commands, and says so in the log once.
    private(set) var hasAPI: Bool?
    /// One run at a time, in order: a snapshot applied is never older than
    /// one applied before it.
    private let queue = DispatchQueue(label: "cc-sessions.local-repos-list", qos: .utility)
    private var watcher: DispatchSourceFileSystemObject?
    private var watchedDir: String?
    private var pendingRead: DispatchWorkItem?
    private var timer: Timer?
    private static let refreshSeconds: Double = 300
    /// local-repos-list writes its file once but the directory fires more than once.
    private static let settleSeconds: Double = 0.3

    init(store: TagStore) { self.store = store }

    /// Where an older local-repos-list keeps its overrides, for the watch
    /// when no snapshot names the file.
    private var defaultOverrides: String {
        xdgDir("XDG_CONFIG_HOME", fallback: ".config").appendingPathComponent("local-repos-list/overrides.toml").path
    }

    let root = ProcessInfo.processInfo.environment["DEV_ROOT"].map { ($0 as NSString).expandingTildeInPath }
        ?? home.appendingPathComponent("dev").path

    /// The first read, then one every few minutes; the watch starts with the
    /// first snapshot, which names the file.
    func start() {
        read()
        timer = Timer.scheduledTimer(withTimeInterval: Self.refreshSeconds, repeats: true) { [weak self] _ in
            self?.read()
        }
    }

    /// Everything again, off the main thread; applied when it changed.
    func read() {
        let root = self.root
        let fallback = defaultOverrides
        queue.async { [weak self] in
            let (snapshot, api) = Self.fetch(root: root, overrides: fallback)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.noteAPI(api)
                if let snapshot = snapshot {
                    self.apply(snapshot)
                } else {
                    // A file local-repos-list cannot read yet is still watched, so its fix is seen.
                    self.watch(self.snapshot?.overrides ?? fallback)
                }
            }
        }
    }

    /// A snapshot from local-repos-list: into tags.json when it differs, and
    /// the watch moved if the file moved.
    private func apply(_ snapshot: RepoSnapshot) {
        watch(snapshot.overrides ?? defaultOverrides)
        guard snapshot != self.snapshot else { return }
        self.snapshot = snapshot
        store.setRepos(snapshot.entries)
        onChange?()
    }

    private func noteAPI(_ api: Bool?) {
        guard let api = api, api != hasAPI else { return }
        if !api { log("local-repos-list has no api command; reading its --json list and using its older commands") }
        hasAPI = api
    }

    // MARK: Watching

    /// local-repos-list replaces its overrides file by renaming a new one over
    /// it, which a watch on the file itself would lose, so the watch is on its
    /// directory. A directory that does not exist yet is watched from the first
    /// read after it appears; until then the periodic read stands in.
    private func watch(_ overrides: String) {
        let dir = (overrides as NSString).deletingLastPathComponent
        guard watcher == nil || watchedDir != dir else { return }
        watcher?.cancel()
        watcher = nil
        watchedDir = nil
        let fd = open(dir, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self = self, let source = source else { return }
            // The directory itself moved or went: watch it afresh once it is back.
            if !source.data.isDisjoint(with: [.rename, .delete]) {
                source.cancel()
                self.watcher = nil
            }
            self.scheduleRead()
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        watcher = source
        watchedDir = dir
    }

    private func scheduleRead() {
        pendingRead?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.read() }
        pendingRead = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleSeconds, execute: work)
    }

    // MARK: Changing

    /// Adds or takes off a tag on a folder, by the name local-repos-list gives it.
    func setTag(_ tag: String, on folder: String, _ on: Bool, done: @escaping (String?) -> Void) {
        let verb = on ? "tag" : "untag"
        change([verb, folder, tag], legacy: [verb, folder, tag, "--root", root], done: done)
    }

    /// A tag's colour, for every folder carrying it; nil clears it.
    func setColor(_ tag: String, _ hex: String?, done: @escaping (String?) -> Void) {
        let colour = hex.map { ["#" + $0] } ?? ["--clear"]
        change(["color", tag] + colour, legacy: ["color", tag] + colour, done: done)
    }

    /// A tag off every folder, and its colour gone; git's own tags stay where git puts them.
    func deleteTag(_ tag: String, done: @escaping (String?) -> Void) {
        change(["delete-tag", tag], legacy: nil, done: done)
    }

    /// Changes local-repos-list through its own commands, so its overrides
    /// file stays the one place folder tags and colours live, and applies the
    /// snapshot the change prints. An older local-repos-list gets its older
    /// command, where there is one, and is read again after it. `done` gets
    /// the error, if any.
    private func change(_ arguments: [String], legacy: [String]?, done: @escaping (String?) -> Void) {
        let root = self.root
        let fallback = defaultOverrides
        queue.async(qos: .userInitiated) { [weak self] in
            let finish = { (snapshot: RepoSnapshot?, api: Bool?, error: String?) in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.noteAPI(api)
                    if let snapshot = snapshot { self.apply(snapshot) }
                    if let error = error { log("local-repos-list \(arguments.joined(separator: " ")): \(error)") }
                    done(error)
                }
            }
            switch Self.reply(Self.run(["api"] + arguments + ["--root", root])) {
            case .snapshot(let snapshot):
                finish(snapshot, true, nil)
            case .failed(let message):
                finish(nil, true, message)
            case .noAPI:
                guard let legacy = legacy else {
                    return finish(nil, false, "This needs a newer local-repos-list, with its api commands")
                }
                let (status, _, err) = Self.run(legacy)
                let message = err.trimmingCharacters(in: .whitespacesAndNewlines)
                guard status == 0 else { return finish(nil, false, message.isEmpty ? "local-repos-list failed" : message) }
                finish(Self.readList(root: root, overrides: fallback), false, nil)
            }
        }
    }

    /// The address of local-repos-list's own page with a folder selected. The
    /// tool starts its server when none is running, which can take seconds, so
    /// this runs off the main thread; `done` gets the address or an error.
    func guiURL(project: String, done: @escaping (URL?, String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, data, err) = Self.run(["api", "gui-url", "--project", project])
            let answer = try? JSONDecoder().decode(GuiAnswer.self, from: data)
            let url = answer?.url.flatMap(URL.init(string:))
            var error: String?
            if url == nil {
                let message = err.trimmingCharacters(in: .whitespacesAndNewlines)
                error = answer?.error
                    ?? (answer == nil && status != 0 ? "This needs a newer local-repos-list, with its api commands" : nil)
                    ?? (message.isEmpty ? "local-repos-list gave no address" : message)
                log("local-repos-list api gui-url: \(error ?? "")")
            }
            DispatchQueue.main.async { done(url, error) }
        }
    }

    // MARK: Running the tool

    private struct GuiAnswer: Decodable {
        var url: String?
        var error: String?
    }

    /// Only the envelope: whether this is the `api` answering, and with an error.
    private struct Envelope: Decodable {
        var api: Int
        var error: String?
    }

    private enum Reply {
        case snapshot(RepoSnapshot)
        case failed(String)
        /// Not the `api` answering: a local-repos-list from before it.
        case noAPI
    }

    /// What an `api` command printed. Its answers are JSON with an `api` key,
    /// errors included; anything else is an older tool rejecting the command.
    private static func reply(_ result: (Int32, Data, String)) -> Reply {
        let (status, data, _) = result
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            return status == 0 ? .failed("local-repos-list: output not understood") : .noAPI
        }
        if let error = envelope.error { return .failed(error) }
        guard let snapshot = try? JSONDecoder().decode(RepoSnapshot.self, from: data) else {
            return .failed("local-repos-list: snapshot not understood")
        }
        return .snapshot(snapshot)
    }

    /// `api snapshot`, else an older tool's `--json` list: the snapshot, or nil
    /// to keep what was read last; and whether the `api` answered, nil when
    /// the tool could not be asked at all.
    private static func fetch(root: String, overrides: String) -> (RepoSnapshot?, Bool?) {
        switch reply(run(["api", "snapshot", "--root", root])) {
        case .snapshot(let snapshot):
            return (snapshot, true)
        case .failed(let message):
            log("local-repos-list api snapshot: \(message)")
            return (nil, true)
        case .noAPI:
            // Neither answering means no local-repos-list at all, not an old one.
            let list = readList(root: root, overrides: overrides)
            return (list, list == nil ? nil : false)
        }
    }

    /// `local-repos-list <arguments>`, found on the same PATH the status line
    /// script gets: its exit status, output and error output.
    private static func run(_ arguments: [String]) -> (Int32, Data, String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = ["local-repos-list"] + arguments
        task.environment = scriptProcess(URL(fileURLWithPath: "/usr/bin/true"), []).environment
        let out = Pipe()
        let err = Pipe()
        task.standardOutput = out
        task.standardError = err
        do { try task.run() } catch { return (-1, Data(), error.localizedDescription) }
        // Error output first would stall a tool writing a full pipe of output,
        // so the output is read to its end before it.
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        let message = String(decoding: (try? err.fileHandleForReading.readToEnd()) ?? Data(), as: UTF8.self)
        task.waitUntilExit()
        return (task.terminationStatus, data, message)
    }

    /// An older local-repos-list's `--root <root> --json`; nil when the tool
    /// is missing or fails, which keeps what was read last.
    private static func readList(root: String, overrides: String) -> RepoSnapshot? {
        let (status, data, message) = run(["--root", root, "--json"])
        guard status == 0 else {
            log("local-repos-list exited \(status): \(message.trimmingCharacters(in: .whitespacesAndNewlines))")
            return nil
        }
        guard let list = try? JSONDecoder().decode([RepoEntry].self, from: data) else {
            log("local-repos-list: output not understood")
            return nil
        }
        return RepoSnapshot(root: root, overrides: overrides, entries: list)
    }
}

/// A filled circle in a tag's colour, for menus.
func tagDot(_ color: NSColor) -> NSImage {
    NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
        color.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
        return true
    }
}

/// Turns Claude Code's hook events into sounds, and remembers the one thing the
/// transcript cannot show: a permission prompt waiting on the user.
final class EventCenter {
    private var settings = SoundSettings()
    /// Sound files per category, from the pack's manifest.
    private var sounds: [String: [URL]] = [:]
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    /// Which play is the latest, so only its end stops the engine.
    private var playCount = 0
    /// The last file per category, so a category never repeats itself.
    private var lastPlayed: [String: URL] = [:]
    /// The last completion in any session: several finishing together chime once.
    private var lastComplete: Double = 0
    private static let completeDebounceSeconds: Double = 5
    private var watcher: DispatchSourceFileSystemObject?
    private var promptStarted: [String: Double] = [:]
    private var prompts: [String: [Double]] = [:]
    /// When each session last asked for a permission, in epoch seconds.
    private(set) var permissionAt: [String: Double] = [:]
    /// Called on the main queue after events change what a row should show.
    var onChange: (() -> Void)?

    /// Events older than this when read were missed while the app was closed:
    /// too late to announce, and a stale permission would mislead.
    private static let freshSeconds: Double = 60

    init() {
        loadSettings()
        loadPack()
        try? fm.createDirectory(at: eventsDir, withIntermediateDirectories: true)
        let fd = open(eventsDir.path, O_EVTONLY)
        guard fd >= 0 else {
            log("cannot watch \(eventsDir.path)")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename], queue: .main)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        watcher = source
        // A device change (wake, a display's audio coming and going) stops the
        // engine behind our back; drop the sound in flight rather than play into it.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.playCount += 1
            self.player.stop()
            self.engine.stop()
        }
        drain()
    }

    private let settingsFile = supportDir.appendingPathComponent("sounds.json")

    private func loadSettings() {
        if let data = try? Data(contentsOf: settingsFile),
            let s = try? JSONDecoder().decode(SoundSettings.self, from: data)
        {
            settings = s
        }
        save()
    }

    private func save() {
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(settings).write(to: settingsFile)
    }

    // MARK: Settings, for the controls

    var current: SoundSettings { settings }

    /// Applies a change and writes it straight away: there is no save button.
    func update(_ change: (inout SoundSettings) -> Void) {
        let pack = settings.pack
        change(&settings)
        if settings.pack != pack {
            sounds = [:]
            loadPack()
        }
        save()
        // What is already sounding follows: muted stops it, a new volume applies to it.
        if !settings.enabled { stopPlayback() } else { player.volume = settings.volume }
    }

    /// Whether a sound is sounding now.
    var isPlaying: Bool { engine.isRunning && player.isPlaying }

    private func stopPlayback() {
        guard engine.isRunning else { return }
        playCount += 1
        player.stop()
        engine.stop()
    }

    /// Reads the pack again, for when its files changed under the same name.
    func reloadPack() {
        sounds = [:]
        loadPack()
    }

    /// Drops what was read of a pack, after it was installed again or removed.
    func forget(_ pack: String) {
        otherPacks[pack] = nil
        previewed = previewed.filter { !$0.key.hasPrefix(pack + "/") }
        if pack == settings.pack { reloadPack() }
    }

    /// The installed packs, by directory name.
    var packs: [String] {
        let dir = supportDir.appendingPathComponent("packs")
        return ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted()
    }

    /// A sample of the pack, whatever the switches say: picking a pack should
    /// let you hear it.
    func preview() {
        play("task.complete", session: nil, force: true)
    }

    /// Where each pack's category preview is in its list, by "pack/category":
    /// previews play a pack's sounds in order, so each can be heard, where
    /// events pick at random.
    private var previewed: [String: Int] = [:]
    /// Installed packs other than the one in use, read when first previewed.
    private var otherPacks: [String: [String: [URL]]] = [:]

    private func sounds(of pack: String) -> [String: [URL]] {
        if pack == settings.pack { return sounds }
        if let read = otherPacks[pack] { return read }
        let read = Self.readPack(pack)
        otherPacks[pack] = read
        return read
    }

    func soundCount(_ category: String, pack: String? = nil) -> Int {
        sounds(of: pack ?? settings.pack)[category]?.count ?? 0
    }

    /// Plays the category's next sound in the pack's order, whatever the
    /// switches say. Returns its place, 1-based, and how many there are.
    func previewNext(_ category: String, pack: String? = nil) -> (index: Int, count: Int)? {
        let pack = pack ?? settings.pack
        guard let list = sounds(of: pack)[category], !list.isEmpty else { return nil }
        let key = pack + "/" + category
        let i = (previewed[key] ?? 0) % list.count
        previewed[key] = i + 1
        playFile(list[i])
        return (i + 1, list.count)
    }

    func override(for session: String) -> Bool? { settings.sessions[session] }

    func setOverride(_ value: Bool?, for session: String) {
        update { $0.sessions[session] = value }
    }

    /// Overrides of sessions no longer open go.
    func prune(keeping live: Set<String>) {
        guard settings.sessions.keys.contains(where: { !live.contains($0) }) else { return }
        update { $0.sessions = $0.sessions.filter { live.contains($0.key) } }
    }

    private func loadPack() {
        sounds = Self.readPack(settings.pack)
        if sounds.isEmpty { log("no playable sound pack at packs/\(settings.pack)") }
    }

    /// Reads an openpeon (CESP 1.0) manifest the way peon-ping does: a path with
    /// a slash is relative to the pack, a bare name lives in sounds/, and nothing
    /// may resolve outside the pack. A malformed entry is skipped, not the whole
    /// pack, and so is a file this Mac cannot decode.
    static func readPack(_ name: String) -> [String: [URL]] {
        let dir = supportDir.appendingPathComponent("packs").appendingPathComponent(name)
        let manifest = ["openpeon.json", "manifest.json"].lazy
            .compactMap { try? Data(contentsOf: dir.appendingPathComponent($0)) }
            .compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            .first
        guard let categories = manifest?["categories"] as? [String: Any] else { return [:] }
        let root = dir.standardizedFileURL.path + "/"
        var found: [String: [URL]] = [:]
        for (category, value) in categories {
            let entries = ((value as? [String: Any])?["sounds"] as? [Any]) ?? []
            let files: [URL] = entries.compactMap { entry in
                guard let file = (entry as? [String: Any])?["file"] as? String, !file.isEmpty else { return nil }
                let url = (file.contains("/") ? dir.appendingPathComponent(file)
                    : dir.appendingPathComponent("sounds").appendingPathComponent(file)).standardizedFileURL
                guard url.path.hasPrefix(root), playable(url.path), fm.fileExists(atPath: url.path) else { return nil }
                return url
            }
            if !files.isEmpty { found[category] = files }
        }
        return found
    }

    /// Reads every waiting event in arrival order, then deletes it.
    private func drain() {
        guard let names = try? fm.contentsOfDirectory(atPath: eventsDir.path) else { return }
        let now = Date().timeIntervalSince1970
        var changed = false
        for name in names.filter({ $0.hasSuffix(".json") }).sorted() {
            let file = eventsDir.appendingPathComponent(name)
            defer { try? fm.removeItem(at: file) }
            let at = (Double(name.prefix { $0.isNumber }) ?? 0) / 1e6
            guard now - at < Self.freshSeconds,
                let data = try? Data(contentsOf: file),
                let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            changed = handle(event, at: at) || changed
        }
        if changed { onChange?() }
    }

    /// Returns whether the event changed what a row shows.
    /// The events hooks/event.zsh is registered for; anything else means a name
    /// changed under us.
    private static let registered: Set<String> = [
        "UserPromptSubmit", "Stop", "StopFailure", "PostToolUseFailure", "PermissionRequest", "PreToolUse",
        "Notification", "PreCompact", "SessionEnd",
    ]

    private func handle(_ event: [String: Any], at: Double) -> Bool {
        let name = event["hook_event_name"] as? String ?? ""
        let session = event["session_id"] as? String ?? ""
        checkFormat(
            "hooks/event", Self.registered.contains(name) && !session.isEmpty,
            name.isEmpty || session.isEmpty
                ? "hook events have no hook_event_name or session_id" : "unknown hook event \(name)",
            example: event.keys.sorted().joined(separator: ","))
        switch name {
        case "UserPromptSubmit":
            promptStarted[session] = at
            let recent = (prompts[session] ?? []).filter { at - $0 < settings.annoyed_window_seconds } + [at]
            prompts[session] = recent
            // Every prompt past the threshold inside the window is spam again.
            if recent.count >= settings.annoyed_threshold { play("user.spam", session: session) }
            return permissionAt.removeValue(forKey: session) != nil
        case "Stop":
            let started = promptStarted.removeValue(forKey: session)
            let quick = started.map { at - $0 < settings.silent_window_seconds } ?? false
            if !quick && at - lastComplete >= Self.completeDebounceSeconds {
                play("task.complete", session: session)
                lastComplete = at
            }
            return permissionAt.removeValue(forKey: session) != nil
        case "StopFailure":
            play("task.error", session: session)
        case "PostToolUseFailure":
            // Every tool reports failures here, and a shell command with an error
            // is the one worth hearing about.
            if event["tool_name"] as? String == "Bash", let error = event["error"] as? String, !error.isEmpty {
                play("task.error", session: session)
            }
        case "PermissionRequest":
            play("input.required", session: session)
            permissionAt[session] = at
            return true
        case "PreToolUse":
            // Registered only for AskUserQuestion and ExitPlanMode: a question
            // or a plan now waits on the user.
            play("input.required", session: session)
        case "Notification":
            if event["notification_type"] as? String == "elicitation_dialog" { play("input.required", session: session) }
        case "PreCompact":
            play("resource.limit", session: session)
        default: break
        }
        return false
    }

    /// One sound at a time: a new one cuts the last short, as the events it
    /// announces are newer. Never the same file twice running when a category
    /// has more than one.
    private func play(_ category: String, session: String?, force: Bool = false) {
        // A session's own override beats the switch, both ways.
        let on = session.flatMap { settings.sessions[$0] } ?? settings.enabled
        guard force || (on && settings.categories[category] == true),
            var choices = sounds[category], !choices.isEmpty
        else { return }
        if choices.count > 1, let last = lastPlayed[category] { choices.removeAll { $0 == last } }
        guard let url = choices.randomElement() else { return }
        playFile(url)
        lastPlayed[category] = url
    }

    /// Through an engine rather than NSSound: NSSound and AVAudioPlayer open an
    /// Ogg Vorbis file and then refuse to play it, where decoding it into a
    /// buffer works. The engine runs only while a sound does, so the audio
    /// device is not held open between them.
    func playFile(_ url: URL) {
        guard let file = try? AVAudioFile(forReading: url),
            let frames = AVAudioFrameCount(exactly: file.length),
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
            (try? file.read(into: buffer)) != nil
        else { return log("cannot decode \(url.lastPathComponent)") }
        player.stop()
        if player.engine == nil { engine.attach(player) }
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: buffer.format)
        do { if !engine.isRunning { try engine.start() } } catch { return log("audio engine: \(error.localizedDescription)") }
        playCount += 1
        let count = playCount
        player.volume = settings.volume
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, self.playCount == count else { return }
                self.player.stop()
                self.engine.stop()
            }
        }
        // play() on a stopped engine raises an Objective-C exception Swift cannot
        // catch, and a device change can stop it between start() and here.
        guard engine.isRunning else { return log("audio engine stopped before play") }
        player.play()
    }
}

/// The newest Claude Code release, from npm's public registry: one small request
/// every six hours at most, cached in the cache dir so a relaunch does not ask
/// again, and an hour's pause after a failure rather than a retry per refresh.
final class LatestVersion {
    private let file = cacheDir.appendingPathComponent("claude-latest.json")
    private static let url = URL(string: "https://registry.npmjs.org/@anthropic-ai/claude-code/latest")!
    private static let freshFor: Double = 6 * 3600
    private static let pauseAfterFailure: Double = 3600
    private struct Cache: Codable {
        var version: String?
        var fetched_at: Double
        var failed_at: Double?
    }
    private var cache: Cache
    private var inFlight = false
    var version: String? { cache.version }
    /// Called on the main queue when a fetch brought a new version.
    var onChange: (() -> Void)?

    init() {
        cache =
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Cache.self, from: $0) }
            ?? Cache(version: nil, fetched_at: 0, failed_at: nil)
    }

    func refreshIfDue() {
        guard !selfTest, !workMachine else { return }
        let now = Date().timeIntervalSince1970
        guard !inFlight, now - cache.fetched_at > Self.freshFor,
            now - (cache.failed_at ?? 0) > Self.pauseAfterFailure
        else { return }
        inFlight = true
        var request = URLRequest(url: Self.url)
        request.timeoutInterval = 10
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            let version = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?["version"] as? String
            let status = (response as? HTTPURLResponse)?.statusCode
            let ok = status == 200 && version != nil
            // An answer without a version is a changed format; no answer is an outage.
            if let status = status {
                checkFormat(
                    "npm/latest", ok, "npm registry: HTTP \(status)\(version == nil ? ", no version field" : "")")
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.inFlight = false
                let now = Date().timeIntervalSince1970
                if ok {
                    let changed = self.cache.version != version
                    self.cache = Cache(version: version, fetched_at: now, failed_at: nil)
                    if changed { self.onChange?() }
                } else {
                    self.cache.failed_at = now
                    log("latest version: fetch failed")
                }
                if let data = try? JSONEncoder().encode(self.cache) { try? data.write(to: self.file) }
            }
        }.resume()
    }
}

// MARK: - Sound pack registry

/// One pack in the openpeon registry, as far as browsing and installing needs.
struct RegistryPack: Decodable {
    let name: String
    let display_name: String?
    let description: String?
    let language: String?
    let sound_count: Int?
    let total_size_bytes: Int?
    let source_repo: String
    let source_ref: String
    let source_path: String?
    let manifest_sha256: String?
    /// The events the pack has sounds for.
    let categories: [String]?

    /// An installed pack the registry does not list.
    init(local name: String) {
        self.name = name
        display_name = nil
        description = "installed here, not in the registry"
        language = nil
        sound_count = nil
        total_size_bytes = nil
        source_repo = ""
        source_ref = ""
        source_path = nil
        manifest_sha256 = nil
        categories = nil
    }
}

/// Browses and installs packs from the openpeon registry, the one peon-ping's
/// `peon packs install` uses. The index is fetched when the browser opens, at
/// most daily, and an hour's pause follows a failure. An install fetches the
/// manifest and each sound from the pack's GitHub repo — what peon-ping does —
/// but also checks the sha256 the registry and the manifest publish, which
/// peon-ping does not. It stops at the first refusal, skips ogg (macOS cannot
/// play it), and builds the pack in a hidden directory, so a failed install
/// leaves nothing half-made in packs/.
final class PackStore {
    private static let indexURL = URL(string: "https://peonping.github.io/registry/index.json")!
    private let cache = supportDir.appendingPathComponent("registry.json")
    private let packsDir = supportDir.appendingPathComponent("packs")
    private var failedAt: Double = 0

    /// The cached index, whatever its age.
    var packs: [RegistryPack] {
        struct Index: Decodable { let packs: [RegistryPack] }
        guard let data = try? Data(contentsOf: cache) else { return [] }
        return (try? JSONDecoder().decode(Index.self, from: data))?.packs ?? []
    }

    var installed: Set<String> {
        Set(((try? fm.contentsOfDirectory(atPath: packsDir.path)) ?? []).filter { !$0.hasPrefix(".") })
    }

    /// Fetches the index if the cached one is a day old; calls back on the main
    /// queue either way, with an error when there was one.
    func refreshIndex(_ done: @escaping (String?) -> Void) {
        let age = Date().timeIntervalSince(
            ((try? fm.attributesOfItem(atPath: cache.path))?[.modificationDate] as? Date) ?? .distantPast)
        let now = Date().timeIntervalSince1970
        guard age > 86400, now - failedAt > 3600 else { return done(nil) }
        fetch(Self.indexURL) { [weak self] data, error in
            guard let self = self else { return }
            let decoded = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = (decoded?["packs"] as? [Any])?.isEmpty == false
            if data != nil { checkFormat("registry/index", ok, "sound pack registry: no packs[] in its index") }
            if let data = data, ok {
                try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
                try? data.write(to: self.cache, options: .atomic)
                done(nil)
            } else {
                self.failedAt = now
                done(error ?? "the registry answered in an unexpected shape")
            }
        }
    }

    /// Where the pack's files are on GitHub, or nil for a path that could escape.
    private static func base(_ pack: RegistryPack) -> String? {
        guard !pack.source_repo.isEmpty else { return nil }
        var base = "https://raw.githubusercontent.com/\(pack.source_repo)/\(pack.source_ref)"
        if let path = pack.source_path, !path.isEmpty, path != "." {
            guard safe(path) else { return nil }
            base += "/" + path
        }
        return base
    }

    /// The manifest's sounds per category, as peon-ping names them under
    /// sounds/: a path there keeps its folders, anything else is its base name.
    /// Unsafe names and files this Mac cannot decode are left out.
    private static func sounds(_ manifest: Data) -> [String: [(rel: String, sha: String?)]]? {
        guard let root = (try? JSONSerialization.jsonObject(with: manifest)) as? [String: Any],
            let categories = root["categories"] as? [String: Any]
        else { return nil }
        var found: [String: [(rel: String, sha: String?)]] = [:]
        for (name, value) in categories {
            guard let category = value as? [String: Any] else { continue }
            for case let sound as [String: Any] in (category["sounds"] as? [Any]) ?? [] {
                guard let file = sound["file"] as? String else { continue }
                let rel = file.hasPrefix("sounds/") ? String(file.dropFirst(7)) : (file as NSString).lastPathComponent
                guard safe(rel), playable(rel) else { continue }
                found[name, default: []].append((rel, sound["sha256"] as? String))
            }
        }
        return found
    }

    /// The pack's manifest, checked against the registry's checksum.
    private func manifest(_ pack: RegistryPack, base: String, _ done: @escaping (Data?, String?) -> Void) {
        fetch(URL(string: base + "/openpeon.json")!) { data, error in
            guard let manifest = data else { return done(nil, error ?? "no manifest") }
            if let expected = pack.manifest_sha256, Self.sha256(manifest) != expected.lowercased() {
                return done(nil, "the manifest does not match the registry's checksum")
            }
            done(manifest, nil)
        }
    }

    private static func url(base: String, _ rel: String) -> URL? {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "?!()"))
        return rel.addingPercentEncoding(withAllowedCharacters: allowed).flatMap { URL(string: base + "/sounds/" + $0) }
    }

    /// Previews of packs not installed: each manifest's sounds once read, and
    /// each sound fetched only the first time it is played.
    private var previewManifests: [String: [String: [(rel: String, sha: String?)]]] = [:]
    private let previewDir = cacheDir.appendingPathComponent("pack-previews")

    /// Fetches the category's sound at `index` (wrapping) of a pack that is not
    /// installed: one request for the manifest the first time, then one for
    /// the sound unless it was fetched before. Calls back with the file and
    /// its place, 1-based, of how many, or an error.
    func previewSound(
        _ pack: RegistryPack, _ category: String, index: Int,
        _ done: @escaping (_ file: URL?, _ place: Int, _ count: Int, _ error: String?) -> Void
    ) {
        guard let base = Self.base(pack), Self.safe(pack.name), !pack.name.contains("/") else {
            return done(nil, 0, 0, "unsafe source path")
        }
        guard let listed = previewManifests[pack.name] else {
            return manifest(pack, base: base) { [weak self] data, error in
                guard let self = self else { return }
                guard let data = data else { return done(nil, 0, 0, error) }
                guard let sounds = Self.sounds(data) else { return done(nil, 0, 0, "the manifest has no categories") }
                self.previewManifests[pack.name] = sounds
                self.previewSound(pack, category, index: index, done)
            }
        }
        guard let list = listed[category], !list.isEmpty else { return done(nil, 0, 0, "no sounds for this") }
        let i = index % list.count
        let (rel, sha) = list[i]
        let dest = previewDir.appendingPathComponent(pack.name).appendingPathComponent(rel)
        if fm.fileExists(atPath: dest.path) { return done(dest, i + 1, list.count, nil) }
        guard let url = Self.url(base: base, rel) else { return done(nil, 0, 0, "bad file name \(rel)") }
        fetch(url) { data, error in
            guard let data = data else { return done(nil, 0, 0, "\(rel): \(error ?? "no data")") }
            if let sha = sha, Self.sha256(data) != sha.lowercased() {
                return done(nil, 0, 0, "\(rel) does not match its checksum")
            }
            try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            do { try data.write(to: dest) } catch { return done(nil, 0, 0, error.localizedDescription) }
            done(dest, i + 1, list.count, nil)
        }
    }

    /// Installs a pack; `progress` gets (done, total) sounds, `done` an error or nil.
    func install(
        _ pack: RegistryPack, progress: @escaping (Int, Int) -> Void, done finish: @escaping (String?) -> Void
    ) {
        busyJobs.begin("pack install")
        let done = { (error: String?) in busyJobs.end("pack install"); finish(error) }
        guard let base = Self.base(pack) else { return done("unsafe source path") }
        let staging = packsDir.appendingPathComponent(".\(pack.name).partial")
        try? fm.removeItem(at: staging)
        manifest(pack, base: base) { [weak self] data, error in
            guard let self = self else { return }
            guard let manifest = data else { return done(error) }
            guard let categories = Self.sounds(manifest) else { return done("the manifest has no categories") }
            // Each sound once, though several events may share it.
            var files: [(rel: String, sha: String?)] = []
            var seen = Set<String>()
            for sound in categories.values.joined() where seen.insert(sound.rel).inserted { files.append(sound) }
            guard !files.isEmpty else { return done("no sounds macOS can play") }
            do {
                try fm.createDirectory(at: staging.appendingPathComponent("sounds"), withIntermediateDirectories: true)
                try manifest.write(to: staging.appendingPathComponent("openpeon.json"))
            } catch { return done(error.localizedDescription) }
            // One at a time: a pack is a few dozen small files, and a refusal
            // should end it before the next request goes out.
            func next(_ i: Int) {
                progress(i, files.count)
                guard i < files.count else {
                    let target = self.packsDir.appendingPathComponent(pack.name)
                    try? fm.removeItem(at: target)
                    do { try fm.moveItem(at: staging, to: target) } catch { return done(error.localizedDescription) }
                    return done(nil)
                }
                let (rel, sha) = files[i]
                guard let url = Self.url(base: base, rel) else {
                    try? fm.removeItem(at: staging)
                    return done("bad file name \(rel)")
                }
                self.fetch(url) { data, error in
                    guard let data = data else {
                        try? fm.removeItem(at: staging)
                        return done("\(rel): \(error ?? "no data")")
                    }
                    if let sha = sha, Self.sha256(data) != sha.lowercased() {
                        try? fm.removeItem(at: staging)
                        return done("\(rel) does not match its checksum")
                    }
                    let dest = staging.appendingPathComponent("sounds").appendingPathComponent(rel)
                    try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data.write(to: dest)
                    next(i + 1)
                }
            }
            next(0)
        }
    }

    /// Deletes an installed pack's directory.
    func remove(_ name: String) -> String? {
        guard Self.safe(name), !name.contains("/") else { return "unsafe pack name" }
        do {
            try fm.removeItem(at: packsDir.appendingPathComponent(name))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func safe(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z0-9._?!() /-]+$", options: .regularExpression) != nil
            && !name.contains("..") && !name.hasPrefix("/")
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A GET whose answer arrives on the main queue: the body on a 200, else why not.
    private func fetch(_ url: URL, _ done: @escaping (Data?, String?) -> Void) {
        if workMachine {
            return DispatchQueue.main.async { done(nil, "sound packs are not downloaded on a work machine") }
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        URLSession.shared.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            DispatchQueue.main.async {
                if status == 200, let data = data { return done(data, nil) }
                done(nil, status.map { "HTTP \($0)" } ?? error?.localizedDescription ?? "no answer")
            }
        }.resume()
    }
}

/// The global sound settings as controls: the switch and the volume on one
/// row, which events sound on another, each with a ▶ to hear it. The sessions
/// window and the pack browser each hold a copy; a change in either redraws
/// both. The app's own colours throughout, not the system accent: a blue
/// switch and blue boxes would be the only colour that means nothing.
final class SoundControls: NSObject {
    /// The events that can sound, in the order the toggles show them.
    static let events: [(key: String, title: String)] = [
        ("task.complete", "done"), ("task.error", "error"), ("input.required", "needs you"),
        ("resource.limit", "limit"), ("user.spam", "spam"),
    ]
    static func title(_ key: String) -> String { events.first { $0.key == key }?.title ?? key }
    /// Posted after a control changes a setting or the pack in use changes.
    static let changed = Notification.Name("SoundControlsChanged")

    let volumeRow = NSStackView()
    let eventRow = NSStackView()
    private let center: EventCenter
    /// The speaker glyph the Sound column uses, as the switch for every session.
    private let soundSwitch = NSButton(title: "", target: nil, action: nil)
    private let volumeSlider = NSSlider(value: 0.35, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let volumeLabel = NSTextField(labelWithString: "")
    private var eventBoxes: [NSButton] = []
    private var previewButtons: [NSButton] = []

    /// What ▶ plays and whether it has anything to; the pack in use when unset.
    var previewer: ((String) -> Void)?
    var previewable: ((String) -> Bool)?
    /// What a volume change plays; the pack in use when unset.
    var sampler: (() -> Void)?
    /// Where a line of feedback goes.
    var report: (String) -> Void = { _ in }

    /// `roomy` for the pack browser, where ▶ is the point of the window, on a
    /// target the size of a small button. The header's has to fit beside the
    /// quotas, so it has no ▶: the toggles alone.
    init(center: EventCenter, roomy: Bool = false) {
        self.center = center
        super.init()
        soundSwitch.isBordered = false
        soundSwitch.target = self
        soundSwitch.action = #selector(soundSwitched)
        volumeSlider.controlSize = .mini
        volumeSlider.trackFillColor = Palette.dim
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged)
        volumeSlider.isContinuous = false
        volumeSlider.widthAnchor.constraint(equalToConstant: 80).isActive = true
        volumeSlider.setAccessibilityLabel("Volume")
        // The share, as the quota bars carry theirs; muted reads 0%, because
        // that is what comes out.
        volumeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        volumeLabel.alignment = .right
        volumeLabel.translatesAutoresizingMaskIntoConstraints = false
        volumeLabel.widthAnchor.constraint(equalToConstant: 32).isActive = true
        for view in [soundSwitch, volumeSlider, volumeLabel] { volumeRow.addArrangedSubview(view) }
        volumeRow.spacing = 8

        // Text toggles rather than checkboxes: ● on, ○ off, in the palette.
        eventBoxes = Self.events.map { event in
            let box = NSButton(title: "", target: self, action: #selector(eventToggled))
            box.isBordered = false
            box.identifier = NSUserInterfaceItemIdentifier(event.key)
            return box
        }
        // A ▶ beside each, in the pack browser only: its sounds one by one, in
        // the pack's order. The header keeps just the toggles.
        previewButtons = roomy ? Self.events.map { event in
            let play = NSButton(title: "", target: self, action: #selector(previewEvent))
            play.isBordered = false
            play.attributedTitle = NSAttributedString(
                string: "▶",
                attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: Palette.text])
            play.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                play.widthAnchor.constraint(equalToConstant: 26),
                play.heightAnchor.constraint(equalToConstant: 22),
            ])
            play.identifier = NSUserInterfaceItemIdentifier(event.key)
            play.toolTip = "Play the next \(event.title) sound"
            play.setAccessibilityLabel("Preview \(event.title) sounds")
            return play
        } : []
        if roomy {
            for (box, play) in zip(eventBoxes, previewButtons) {
                let pair = NSStackView(views: [box, play])
                pair.spacing = 2
                // ▶ centres on the label: on a shared baseline it rides low.
                pair.alignment = .centerY
                eventRow.addArrangedSubview(pair)
            }
        } else {
            for box in eventBoxes { eventRow.addArrangedSubview(box) }
        }
        eventRow.spacing = roomy ? 6 : 8
        redraw()
        NotificationCenter.default.addObserver(
            forName: Self.changed, object: nil, queue: .main) { [weak self] _ in self?.redraw() }
    }

    /// Everything from the settings, and ▶ only where there is a sound to play.
    func redraw() {
        let settings = center.current
        let on = settings.enabled
        soundSwitch.attributedTitle = NSAttributedString(
            string: on ? "\u{F057E}" : "\u{F0581}",
            attributes: [.font: barFont, .foregroundColor: on ? Palette.text : Palette.dim])
        soundSwitch.toolTip = on ? "Sounds on — click to turn them off" : "Sounds off — click to turn them on"
        soundSwitch.setAccessibilityLabel("Sounds for every session, \(on ? "on" : "off")")
        volumeSlider.floatValue = settings.volume
        let percent = on ? Int((settings.volume * 100).rounded()) : 0
        volumeLabel.stringValue = "\(percent)%"
        volumeLabel.textColor = percent == 0 ? Palette.dim : Palette.text
        volumeLabel.setAccessibilityLabel("Volume \(percent) percent")
        for box in eventBoxes {
            let key = box.identifier?.rawValue ?? ""
            let on = settings.categories[key] == true
            box.attributedTitle = NSAttributedString(
                string: (on ? "● " : "○ ") + Self.title(key),
                attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: on ? Palette.text : Palette.dim])
            box.setAccessibilityLabel("\(Self.title(key)) sounds, \(on ? "on" : "off")")
        }
        for play in previewButtons {
            let key = play.identifier?.rawValue ?? ""
            play.isEnabled = previewable?(key) ?? (center.soundCount(key) > 0)
        }
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    @objc private func soundSwitched() {
        center.update { $0.enabled.toggle() }
        changed()
        // Unmuting is heard, as a volume change is.
        if center.current.enabled, !center.isPlaying {
            if let sampler = sampler { sampler() } else { center.preview() }
        }
    }

    @objc private func volumeChanged() {
        let volume = volumeSlider.floatValue
        // Dragged to nothing is muted, and up from nothing is on: the switch
        // says so too.
        center.update {
            $0.volume = volume
            if volume == 0 { $0.enabled = false } else if !$0.enabled { $0.enabled = true }
        }
        changed()
        // A sound already playing takes the new volume as it is; a sample would cut it off.
        guard !center.isPlaying else { return }
        if let sampler = sampler { sampler() } else { center.preview() }
    }

    @objc private func eventToggled(_ box: NSButton) {
        guard let key = box.identifier?.rawValue else { return }
        center.update { $0.categories[key] = $0.categories[key] != true }
        changed()
    }

    @objc private func previewEvent(_ play: NSButton) {
        guard let key = play.identifier?.rawValue else { return }
        if let previewer = previewer { return previewer(key) }
        guard let place = center.previewNext(key) else { return }
        report("\(center.current.pack) · \(Self.title(key)) \(place.index) of \(place.count)")
    }
}

/// The registry, searchable, in a window of its own, with the installed packs
/// first: pick one to hear it with the same controls the sessions window has,
/// then Use it, or Install it first.
final class PackBrowser: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let store: PackStore
    private let events: EventCenter
    private let controls: SoundControls
    private let table = NSTableView()
    private let search = NSSearchField()
    private let status = NSTextField(labelWithString: "")
    private let actionButton = NSButton(title: "Install", target: nil, action: nil)
    private let removeButton = NSButton(title: "Remove", target: nil, action: nil)
    private var shown: [RegistryPack] = []
    private var installed: Set<String> = []
    private var busy = false
    /// Where each not-installed pack's category preview is, by "pack/category".
    private var previewPlace: [String: Int] = [:]

    init(store: PackStore, events: EventCenter) {
        self.store = store
        self.events = events
        controls = SoundControls(center: events, roomy: true)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 500),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Sound packs"
        // The controls draw in the sessions window's palette, which is dark.
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 700, height: 300)
        super.init(window: window)
        build()
        status.stringValue = "Loading the registry…"
        filter(selecting: events.current.pack)
        store.refreshIndex { [weak self] error in
            guard let self = self else { return }
            self.filter(selecting: self.selected?.name ?? events.current.pack)
            if let error = error { self.status.stringValue = "Registry not refreshed: \(error)" }
        }
        NotificationCenter.default.addObserver(
            forName: SoundControls.changed, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var selected: RegistryPack? {
        let row = table.selectedRow
        return row >= 0 && row < shown.count ? shown[row] : nil
    }

    private func build() {
        guard let content = window?.contentView else { return }
        search.placeholderString = "Search name, language or description"
        search.delegate = self
        let columns: [(String, String, CGFloat)] = [
            ("name", "Pack", 210), ("id", "ID", 130), ("language", "Lang", 50), ("sounds", "Sounds", 60), ("size", "Size", 70),
            ("installed", "State", 64),
        ]
        for (key, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title
            column.headerCell = PaddedHeaderCell(textCell: title)
            column.width = width
            column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(act)
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 22
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        actionButton.target = self
        actionButton.action = #selector(act)
        actionButton.keyEquivalent = "\r"
        removeButton.target = self
        removeButton.action = #selector(removeSelected)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        controls.previewer = { [weak self] key in self?.preview(key) }
        controls.previewable = { [weak self] key in self?.canPreview(key) ?? false }
        controls.sampler = { [weak self] in self?.sample() }
        controls.report = { [weak self] line in self?.status.stringValue = line }
        let gap = NSView()
        gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let soundRow = NSStackView(views: [controls.volumeRow, gap, controls.eventRow])
        soundRow.distribution = .fill
        for view in [search, scroll, soundRow, status, actionButton, removeButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: soundRow.topAnchor, constant: -10),
            soundRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            soundRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            soundRow.bottomAnchor.constraint(equalTo: actionButton.topAnchor, constant: -10),
            actionButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            actionButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            removeButton.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -8),
            removeButton.centerYAnchor.constraint(equalTo: actionButton.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            status.centerYAnchor.constraint(equalTo: actionButton.centerYAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: removeButton.leadingAnchor, constant: -12),
        ])
    }

    /// Opens on the pack in use, whatever was searched last time.
    func present() {
        search.stringValue = ""
        filter(selecting: events.current.pack)
        showWindow(nil)
        window?.makeFirstResponder(table)
    }

    func controlTextDidChange(_ obj: Notification) { filter(selecting: selected?.name) }

    /// The installed packs first, those the registry does not list among them,
    /// then the rest in the registry's order.
    private func filter(selecting name: String?) {
        installed = store.installed
        let registry = store.packs
        let listed = Set(registry.map(\.name))
        let local = installed.subtracting(listed).sorted().map { RegistryPack(local: $0) }
        let all = local + registry
        let term = search.stringValue.lowercased()
        let matching = all.filter { pack in
            term.isEmpty
                || [pack.name, pack.display_name, pack.language, pack.description].compactMap { $0 }
                    .contains { $0.lowercased().contains(term) }
        }
        shown = matching.filter { installed.contains($0.name) } + matching.filter { !installed.contains($0.name) }
        // A clicked header overrides the default order, installed packs first.
        if let descriptor = table.sortDescriptors.first, let key = descriptor.key {
            func text(_ pack: RegistryPack) -> String {
                switch key {
                case "name": return pack.display_name ?? pack.name
                case "id": return pack.name
                default: return pack.language ?? ""
                }
            }
            func number(_ pack: RegistryPack) -> Int {
                switch key {
                case "sounds": return pack.sound_count ?? 0
                case "size": return pack.total_size_bytes ?? 0
                // In use, then installed, then not: ascending puts what is here first.
                default: return pack.name == events.current.pack ? 0 : installed.contains(pack.name) ? 1 : 2
                }
            }
            let isText = ["name", "id", "language"].contains(key)
            // Stable, so ties keep the default order.
            let ordered = shown.enumerated().sorted { l, r in
                let result: ComparisonResult = isText
                    ? text(l.element).localizedStandardCompare(text(r.element))
                    : number(l.element) < number(r.element) ? .orderedAscending
                    : number(l.element) > number(r.element) ? .orderedDescending : .orderedSame
                if result == .orderedSame { return l.offset < r.offset }
                return (result == .orderedAscending) == descriptor.ascending
            }
            shown = ordered.map(\.element)
        }
        table.reloadData()
        if let name = name, let row = shown.firstIndex(where: { $0.name == name }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        refresh()
        guard !busy else { return }
        if selected != nil { describeSelected() } else {
            status.stringValue = "\(shown.count) of \(all.count) packs · \(installed.count) installed"
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refresh()
        if !busy { describeSelected() }
    }

    /// The status line names the selected pack, and whether it is here: the
    /// ▶s play whichever pack this says.
    private func describeSelected() {
        guard let pack = selected else { return }
        let name = pack.display_name ?? pack.name
        let where_ = pack.name == events.current.pack ? "in use"
            : installed.contains(pack.name) ? "installed"
            : "not installed" + (pack.sound_count.map { " · \($0) sounds" } ?? "")
                + (pack.total_size_bytes.map { ", \(bytes(UInt64($0)))" } ?? "")
        status.stringValue = "\(name) — \(where_)"
    }

    /// The buttons and the ▶s for the selected pack, and the in-use mark.
    private func refresh() {
        let pack = selected
        let current = events.current.pack
        let isInstalled = pack.map { installed.contains($0.name) } == true
        if pack?.name == current {
            actionButton.title = "In use"
            actionButton.isEnabled = false
        } else {
            actionButton.title = isInstalled ? "Use" : "Install"
            actionButton.isEnabled = !busy && pack != nil
        }
        removeButton.isEnabled = !busy && isInstalled && pack?.name != current
        controls.redraw()
        if let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "installed" }),
            !shown.isEmpty
        {
            table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<shown.count), columnIndexes: [column])
        }
    }

    private func canPreview(_ key: String) -> Bool {
        guard let pack = selected else { return false }
        if installed.contains(pack.name) { return events.soundCount(key, pack: pack.name) > 0 }
        return pack.categories?.contains(key) ?? true
    }

    /// The selected pack's next sound for the event: from disk when installed,
    /// else fetched from the pack's repo the first time it is played.
    private func preview(_ key: String) {
        guard let pack = selected else { return }
        let title = SoundControls.title(key)
        let name = pack.display_name ?? pack.name
        if installed.contains(pack.name) {
            guard let place = events.previewNext(key, pack: pack.name) else { return }
            status.stringValue = "\(name) · \(title) \(place.index) of \(place.count)"
            return
        }
        let slot = pack.name + "/" + key
        let index = previewPlace[slot] ?? 0
        status.stringValue = "\(name) · \(title): fetching from GitHub…"
        store.previewSound(pack, key, index: index) { [weak self] file, place, count, error in
            guard let self = self else { return }
            guard let file = file else {
                self.status.stringValue = "\(name) · \(title): \(error ?? "no sound")"
                return
            }
            self.previewPlace[slot] = place
            self.events.playFile(file)
            self.status.stringValue = "\(name) · \(title) \(place) of \(count), not installed"
        }
    }

    /// A volume change plays the selected pack when its sounds are here, and
    /// the pack in use otherwise: a slider is no reason to fetch anything.
    private func sample() {
        if let pack = selected, installed.contains(pack.name), events.previewNext("task.complete", pack: pack.name) != nil {
            return
        }
        events.preview()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        filter(selecting: selected?.name)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let key = tableColumn?.identifier.rawValue, row < shown.count else { return nil }
        let pack = shown[row]
        let text: String
        switch key {
        case "name": text = pack.display_name ?? pack.name
        case "id": text = pack.name
        case "language": text = pack.language ?? ""
        case "sounds": text = pack.sound_count.map(String.init) ?? ""
        case "size": text = pack.total_size_bytes.map { bytes(UInt64($0)) } ?? ""
        case "installed":
            text = pack.name == events.current.pack ? "in use" : installed.contains(pack.name) ? "✓" : ""
        default: text = ""
        }
        let field = NSTextField(labelWithString: text)
        field.lineBreakMode = .byTruncatingTail
        if key == "id" {
            field.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            field.textColor = .secondaryLabelColor
        }
        field.toolTip = key == "name" ? [pack.name, pack.description].compactMap { $0 }.joined(separator: "\n") : nil
        return CentredCell(field, leading: 2, trailing: 2)
    }

    /// Return, a double-click and the button: use an installed pack, install
    /// one that is not and use it.
    @objc private func act() {
        guard !busy, let pack = selected, pack.name != events.current.pack else { return }
        if installed.contains(pack.name) { return use(pack.name) }
        busy = true
        refresh()
        // Says what it is about to fetch before it does.
        status.stringValue = "\(pack.name): \(pack.sound_count.map { "\($0) sounds" } ?? "sounds")"
            + (pack.total_size_bytes.map { ", \(bytes(UInt64($0)))" } ?? "") + " from GitHub…"
        store.install(pack, progress: { [weak self] done, total in
            self?.status.stringValue = "\(pack.name): \(done) of \(total)"
        }, done: { [weak self] error in
            guard let self = self else { return }
            self.busy = false
            if let error = error {
                self.status.stringValue = "\(pack.name) not installed: \(error)"
                self.refresh()
            } else {
                self.events.forget(pack.name)
                self.use(pack.name)
                self.filter(selecting: pack.name)
            }
        })
    }

    private func use(_ name: String) {
        events.update { $0.pack = name }
        NotificationCenter.default.post(name: SoundControls.changed, object: nil)
        events.preview()
        describeSelected()
    }

    @objc private func removeSelected() {
        guard !busy, let pack = selected, installed.contains(pack.name) else { return }
        // Deleting files: asked first, and never the pack now in use.
        guard pack.name != events.current.pack else { return }
        let ask = NSAlert()
        ask.messageText = "Remove the \(pack.display_name ?? pack.name) pack?"
        ask.informativeText = "Its sounds are deleted from disk. You can install it again from here."
        ask.addButton(withTitle: "Remove")
        ask.addButton(withTitle: "Cancel")
        guard ask.runModal() == .alertFirstButtonReturn else { return }
        if let error = store.remove(pack.name) {
            status.stringValue = "\(pack.name) not removed: \(error)"
        } else {
            events.forget(pack.name)
            filter(selecting: pack.name)
        }
    }
}

func bytes(_ n: UInt64) -> String {
    let mb = Double(n) / 1_048_576
    if mb >= 1024 { return String(format: "%.1f GB", mb / 1024) }
    // Under a megabyte, "0 MB" says nothing; a pack of 440 KB is not nothing.
    if mb < 1 { return "\(Int((Double(n) / 1024).rounded())) KB" }
    return "\(Int(mb.rounded())) MB"
}

/// CPU time as the grid spells durations: 45s, 12m, 2.5h.
func cpuTime(_ seconds: Double) -> String {
    if seconds < 60 { return "\(Int(seconds))s" }
    if seconds < 3600 { return "\(Int(seconds / 60))m" }
    return trimmed(seconds / 3600, "h")
}

// MARK: - Colours, matching the status line's own

enum Palette {
    static let background = NSColor(srgbRed: 0.078, green: 0.086, blue: 0.106, alpha: 1)
    static let panel = NSColor(srgbRed: 0.106, green: 0.114, blue: 0.137, alpha: 1)
    static let text = NSColor(srgbRed: 0.843, green: 0.855, blue: 0.878, alpha: 1)
    static let dim = NSColor(srgbRed: 0.490, green: 0.510, blue: 0.561, alpha: 1)
    static let frame = NSColor(srgbRed: 0.259, green: 0.271, blue: 0.314, alpha: 1)
    static let yellow = NSColor(srgbRed: 0.898, green: 0.753, blue: 0.482, alpha: 1)
    static let red = NSColor(srgbRed: 0.878, green: 0.424, blue: 0.459, alpha: 1)
    static let blue = NSColor(srgbRed: 0.494, green: 0.690, blue: 0.918, alpha: 1)
    /// Claude Code's own orange, for the ✻ it draws beside a pending agent.
    static let orange = NSColor(srgbRed: 215 / 255, green: 119 / 255, blue: 87 / 255, alpha: 1)

    /// The status line's own thresholds: faint under 75, yellow from 75, red from 92.
    static func threshold(_ percent: Double?) -> NSColor {
        guard let p = percent else { return dim }
        if p >= 92 { return red }
        if p >= 75 { return yellow }
        return text
    }
}

let barFont: NSFont = {
    for name in ["FiraCode Nerd Font Mono", "FiraCodeNFM-Reg", "FiraCode Nerd Font", "Menlo"] {
        if let f = NSFont(name: name, size: 12) { return f }
    }
    return NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
}()

// MARK: - ANSI to attributed text

/// Turns the escapes the renderer emits into attributes: bold, faint, red,
/// yellow, and the 24-bit grey of the arrows and diamonds.
func attributed(ansi: String, font: NSFont) -> NSAttributedString {
    let out = NSMutableAttributedString()
    var bold = false
    var faint = false
    var colour: NSColor? = nil
    var chunk = ""

    func flush() {
        guard !chunk.isEmpty else { return }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: bold ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font,
            .foregroundColor: colour ?? (faint ? Palette.dim : Palette.text),
        ]
        if colour == nil && faint { attrs[.foregroundColor] = Palette.dim }
        out.append(NSAttributedString(string: chunk, attributes: attrs))
        chunk = ""
    }

    var rest = Substring(ansi)
    while let esc = rest.firstIndex(of: "\u{1b}") {
        chunk += rest[rest.startIndex..<esc]
        rest = rest[rest.index(after: esc)...]
        guard rest.first == "[", let m = rest.firstIndex(of: "m") else { continue }
        let codes = rest[rest.index(after: rest.startIndex)..<m].split(separator: ";").map { Int($0) ?? 0 }
        rest = rest[rest.index(after: m)...]
        flush()
        var i = 0
        while i < codes.count {
            switch codes[i] {
            case 0: bold = false; faint = false; colour = nil
            case 1: bold = true
            case 2: faint = true
            case 31: colour = Palette.red
            case 33: colour = Palette.yellow
            case 38 where i + 4 < codes.count && codes[i + 1] == 2:
                colour = NSColor(
                    srgbRed: CGFloat(codes[i + 2]) / 255, green: CGFloat(codes[i + 3]) / 255,
                    blue: CGFloat(codes[i + 4]) / 255, alpha: 1)
                i += 4
            default: break
            }
            i += 1
        }
    }
    chunk += rest
    flush()
    return out
}

// MARK: - Formatting for the grid

func ago(_ epochMs: Double) -> String {
    let s = max(0, Int(Date().timeIntervalSince1970 - epochMs / 1000))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

/// A whole number keeps no decimal: "2.0d" claims a precision that one decimal
/// place in days — a 2.4 hour step — does not have.
func trimmed(_ value: Double, _ unit: String) -> String {
    let shown = String(format: "%.1f", value)
    return (shown.hasSuffix(".0") ? String(shown.dropLast(2)) : shown) + unit
}

func until(_ epochMs: Double?) -> String {
    guard let ms = epochMs else { return "" }
    let s = Int(ms / 1000 - Date().timeIntervalSince1970)
    if s <= 0 { return "now" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return trimmed(Double(s) / 3600, "h") }
    return trimmed(Double(s) / 86400, "d")
}

/// The moment itself, in the Launched-at column's form: "09/22 14:30".
func clock(_ epochMs: Double) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MM/dd HH:mm"
    return f.string(from: Date(timeIntervalSince1970: epochMs / 1000))
}

/// A moment said the way a person would: "today 3:00 PM", "tomorrow 10:59 AM", "Tue 2:00 AM",
/// and past two days "Nov 12, 10:59 AM".
func plainMoment(_ epochMs: Double, now: Date = Date()) -> String {
    let date = Date(timeIntervalSince1970: epochMs / 1000)
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    let calendar = Calendar.current
    if calendar.isDate(date, inSameDayAs: now) { f.dateFormat = "'today' h:mm a" }
    else if calendar.isDateInTomorrow(date) { f.dateFormat = "'tomorrow' h:mm a" }
    else if date.timeIntervalSince(now) < 6 * 86400 { f.dateFormat = "EEE h:mm a" }
    else { f.dateFormat = "MMM d, h:mm a" }
    return f.string(from: date)
}

func share(_ percent: Double?) -> String {
    guard let p = percent else { return "—" }
    let r = Int(p.rounded())
    return r >= 100 ? "1.0" : String(format: ".%02d", max(0, r))
}

func cacheText(_ c: CacheState?) -> String {
    guard let c = c else { return "—" }
    if !c.warm {
        guard let rebuild = c.rebuild else { return "cold" }
        return "cold · \(tokens(rebuild))"
    }
    guard let expires = c.expires_at else { return "warm" }
    return until(expires)
}

func tokens(_ n: Double) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", n / 1_000_000) }
    if n >= 1000 { return "\(Int((n / 1000).rounded()))k" }
    return "\(Int(n))"
}

func gitText(_ g: GitState?) -> String {
    guard let g = g, let branch = g.branch else { return "—" }
    var out = ""
    if let a = g.ahead, a > 0 { out += "⇡\(a) " }
    if let b = g.behind, b > 0 { out += "⇣\(b) " }
    if (g.conflicts ?? 0) > 0 { out += "~" }
    if (g.staged ?? 0) + (g.unstaged ?? 0) + (g.untracked ?? 0) > 0 { out += "*" }
    out += branch
    if let action = g.action, !action.isEmpty { out += " (\(action))" }
    return out
}

/// The share of a cache's life already spent, so the cell colours like a bar.
func cacheElapsed(_ c: CacheState?) -> Double? {
    guard let c = c else { return nil }
    guard c.warm else { return 100 }
    guard let expires = c.expires_at, let ttl = c.ttl else { return nil }
    let unit = ttl.last
    let value = Double(ttl.dropLast()) ?? 0
    let ttlMs = value * (unit == "h" ? 3_600_000 : unit == "m" ? 60000 : 1000)
    guard ttlMs > 0 else { return nil }
    let left = expires - Date().timeIntervalSince1970 * 1000
    return 100 * (1 - max(0, left) / ttlMs)
}

// MARK: - Jumping to a session's terminal

/// Brings the iTerm2 tab whose session owns this tty to the front. iTerm exposes
/// `tty` on every session, so the lookup is exact rather than a guess from titles.
/// A session inside tmux (every `clo` launch, and the ones clo-web starts from the
/// phone) has a pane's tty, which no iTerm session owns: then the tab of a tmux
/// client attached to that session comes forward, or, with none, the session is
/// attached in a new tab through iTerm's tmux integration. A `tmux -CC` tab (how
/// `clo` opens a session) reports no tty, and its client's tty is iTerm's hidden
/// gateway, which no window holds: that tab is found by its `tmuxWindowPane`.
func focusTerminal(tty: String) {
    if focusITermSession(tty: tty) { return }
    let panes = tmuxOutput(["list-panes", "-a", "-F", tmuxPaneFormat])
    guard let pane = tmuxPane(forTty: tty, in: panes ?? "") else {
        log("focus \(tty): no iTerm tab has this tty and no tmux pane does either (tmux \(panes == nil ? "gave no output" : "listed \(panes!.split(separator: "\n").count) panes"))")
        return
    }
    if focusITermTmuxPane(pane.paneNumber, label: "focus \(tty) as tmux pane %\(pane.paneNumber)") { return }
    for clientTty in tmuxClientTtys(in: tmuxOutput(["list-clients", "-t", "=\(pane.session)", "-F", "#{client_tty}"]) ?? "") {
        if focusITermSession(tty: clientTty) { return }
    }
    log("focus \(tty): tmux session \(pane.session) has no terminal; attaching it in a new tab")
    runInNewTab(attachShellCommand(pane.session))
}

/// What `list-panes -a -F` prints for `tmuxPane(forTty:in:)`.
let tmuxPaneFormat = "#{pane_tty}\t#{session_name}\t#{pane_id}"

/// The tmux session and pane number (`%22` → "22") of the pane with this tty.
func tmuxPane(forTty tty: String, in panes: String) -> (session: String, paneNumber: String)? {
    for line in panes.split(separator: "\n") {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 3, parts[0] == tty, parts[2].hasPrefix("%") { return (parts[1], String(parts[2].dropFirst())) }
    }
    return nil
}

/// The ttys of the clients attached to a session, from `list-clients -F '#{client_tty}'`.
func tmuxClientTtys(in clients: String) -> [String] {
    clients.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("/dev/") }
}

/// What `list-panes -a -F` prints for `detachedTtys(in:)` and `launchersByTty(in:)`.
/// `@launched_by` is the tmux user option a launcher (`clo launch --launched-by`, a
/// script's `set-option`) puts on a session another agent started: that agent's peer name.
let tmuxAttachedFormat = "#{pane_tty}\t#{session_attached}\t#{@launched_by}"

/// The ttys of panes whose tmux session has no client attached: a session that runs
/// on without any terminal showing it. A `tmux -CC` tab counts as attached.
func detachedTtys(in panes: String) -> Set<String> {
    var ttys: Set<String> = []
    for line in panes.split(separator: "\n") {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 2, parts[0].hasPrefix("/dev/"), parts[1] == "0" { ttys.insert(parts[0]) }
    }
    return ttys
}

/// The peer name of the agent that launched each pane's tmux session, by pane tty; panes
/// with no `@launched_by` are left out.
func launchersByTty(in panes: String) -> [String: String] {
    var launchers: [String: String] = [:]
    for line in panes.split(separator: "\n") {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0].hasPrefix("/dev/") else { continue }
        let by = parts[2].trimmingCharacters(in: .whitespaces)
        if !by.isEmpty { launchers[parts[0]] = by }
    }
    return launchers
}

/// The ttys of detached tmux panes as of the last poll; read on the main thread.
var detachedPaneTtys: Set<String> = []
/// The launcher of each agent-launched pane, by tty, as of the last poll; read on the main thread.
var paneLaunchers: [String: String] = [:]

/// Ttys of sessions that appeared since the last tmux poll, each with the number of the first poll
/// that started after it did. macOS hands a closed pane's tty to the next session, so until such a
/// poll has run, what the last one said about that tty describes the previous holder.
var unverifiedTtys: [String: Int] = [:]
var tmuxPollsStarted = 0
/// A poll was asked for while one was out; it runs when that one ends.
var tmuxPollWanted = false

/// The entries still unverified once poll `poll` has finished.
func unverifiedAfter(poll: Int, _ unverified: [String: Int]) -> [String: Int] { unverified.filter { $0.value > poll } }

/// The peer name of the session that launched this one, when an agent did.
func launcher(tty: String?) -> String? {
    guard let tty = tty, unverifiedTtys[tty] == nil else { return nil }
    return paneLaunchers[tty]
}

/// Whether the tty is a tmux pane with no terminal attached, as of a poll that saw its session.
func isDetachedTty(_ tty: String?) -> Bool {
    guard let tty = tty, unverifiedTtys[tty] == nil else { return false }
    return detachedPaneTtys.contains(tty)
}
/// Whether a tmux poll for it is still out; read and written on the main thread.
var pollingDetachedPanes = false

/// The glyph of a live session's dot: a hollow diamond (◇) when its tmux session has no terminal attached.
func liveDotGlyph(tty: String?) -> String {
    isDetachedTty(tty) ? "◇" : "●"
}

/// tmux's output for these arguments, or nil without a tmux or a tmux server.
/// `-u` because launchd starts the app with no locale, and tmux in a non-UTF-8
/// locale prints a format's tab as `_`, which no lookup here can split.
func tmuxOutput(_ arguments: [String], environment: [String: String]? = nil) -> String? {
    guard let tmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: { fm.isExecutableFile(atPath: $0) }) else { return nil }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: tmux)
    task.arguments = ["-u"] + arguments
    if let environment = environment { task.environment = environment }
    let out = Pipe()
    task.standardOutput = out
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return nil }
    let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { return nil }
    return String(data: data, encoding: .utf8)
}

/// The tmux lookups, exercised by the self-test on fixed output.
func tmuxLookupProblems() -> [String] {
    var problems: [String] = []
    let panes = "/dev/ttys004\tproject-a-72\t%0\n/dev/ttys009\tproject-b-3f\t%22\n"
    let found = tmuxPane(forTty: "/dev/ttys009", in: panes)
    if found?.session != "project-b-3f" || found?.paneNumber != "22" { problems.append("tmux pane tty did not map to its session and pane") }
    if tmuxPane(forTty: "/dev/ttys001", in: panes) != nil { problems.append("a tty no pane has mapped to a session") }
    if tmuxPane(forTty: "/dev/ttys004", in: "") != nil { problems.append("empty tmux output mapped to a session") }
    if tmuxPane(forTty: "/dev/ttys004", in: "/dev/ttys004_project-a-72_%0\n") != nil { problems.append("tmux output without tabs mapped to a session") }
    if detachedTtys(in: "/dev/ttys004\t0\n/dev/ttys009\t2\n/dev/ttys011\t0\nbroken\n") != ["/dev/ttys004", "/dev/ttys011"] { problems.append("detached panes were not read") }
    if launchersByTty(in: "/dev/ttys004\t0\torchestrator-1f\n/dev/ttys009\t1\t\nbroken\n") != ["/dev/ttys004": "orchestrator-1f"] { problems.append("agent launchers were not read") }
    if tmuxClientTtys(in: "/dev/ttys002\n\n/dev/ttys007\n") != ["/dev/ttys002", "/dev/ttys007"] { problems.append("client ttys were not read") }
    let resume = resumeShellCommand(directory: "'/tmp/a b'", arguments: "--resume x --effort low")
    if resume != "cd '/tmp/a b' && if command -v clo >/dev/null; then command clo --run-claude --resume x --effort low; else claude --resume x --effort low; fi" {
        problems.append("resume did not go through clo --run-claude: \(resume)")
    }
    problems += restartProblems()
    problems += recoverProblems()
    problems += itermTabsProblems()
    for (mode, want) in [("default", "manual"), ("manual", "manual"), ("plan", "plan"), ("auto", "auto"), ("acceptEdits", "acceptEdits"), ("bypassPermissions", nil), (nil, nil)] as [(String?, String?)] where remoteMode(mode) != want {
        problems.append("remoteMode(\(mode ?? "nil")) was \(remoteMode(mode) ?? "nil"), not \(want ?? "nil")")
    }
    // The app runs with launchd's bare environment: with a tmux server up, its
    // real output must still split into fields there.
    if let live = tmuxOutput(["list-panes", "-a", "-F", tmuxPaneFormat], environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"]),
       let line = live.split(separator: "\n").first, line.split(separator: "\t").count != 3 {
        problems.append("tmux output under launchd's environment did not split on tabs: \(line)")
    }
    return problems
}

/// The iTerm tab owning this tty, brought forward; false when no session has it.
@discardableResult
func focusITermSession(tty: String) -> Bool {
    focusITermSession(where: "tty of s is \"\(tty)\"", label: "focus \(tty)")
}

/// The iTerm tab showing this tmux pane through `tmux -CC`, brought forward.
/// `tmuxWindowPane` is the pane number without its tmux server, so this is exact
/// only while one server has a `-CC` client: the default one, which is the only
/// server `tmuxOutput` lists. clo leaves `-CC` off whenever it uses another socket
/// (`CLO_TMUX_SOCKET`); a `tmux -CC -L other` started by hand would make the match ambiguous.
func focusITermTmuxPane(_ paneNumber: String, label: String) -> Bool {
    focusITermSession(where: "((variable named \"tmuxWindowPane\") of s as text) is \"\(paneNumber)\"", label: label)
}

/// The first iTerm session `s` meeting this AppleScript condition, brought forward.
func focusITermSession(where condition: String, label: String) -> Bool {
    let script = """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if \(condition) then
                  select t
                  select s
                  -- A hidden hotkey window ignores `select` and reveals itself,
                  -- bringing iTerm forward; `activate` on top of that can make
                  -- iTerm open a fresh tab, so each case gets one or the other.
                  if is hotkey window of w then
                    reveal hotkey window
                  else
                    select w
                    activate
                  end if
                  return "ok"
                end if
              end repeat
            end repeat
          end repeat
        end tell
        return "not found"
        """
    guard runScript(script, label: label) == "ok" else { return false }
    // The script selects the tab, but a hotkey window hides again unless iTerm is
    // the active app — and AppleScript's own `activate` makes iTerm open a fresh
    // tab when that window is hidden.
    bringITermForward(label: label)
    return true
}

/// The shell command that opens a finished session again: from the directory it
/// was launched in, since Claude Code files a transcript under that directory,
/// and with the model, effort and permission mode it last ran.
func resumeCommand(_ s: Summary, mode: String?) -> String? {
    guard let id = s.session_id, let dir = s.project_dir else { return nil }
    return resumeCommand(id: id, dir: dir, model: s.model_id, effort: s.effort, mode: mode)
}

/// The same, from the fields a saved record keeps.
func resumeCommand(id: String, dir: String, model: String?, effort: String?, mode: String?) -> String {
    let quote = { (text: String) in "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    var args = ["--resume", id]
    if let model = model, !model.isEmpty { args += ["--model", quote(model)] }
    if let effort = effort, !effort.isEmpty { args += ["--effort", effort] }
    let mode = mode.flatMap { $0.isEmpty ? nil : $0 }
    // The transcript still says `default` for what the command line calls `manual`.
    if let mode = mode { args += ["--permission-mode", mode == "default" ? "manual" : mode] }
    return resumeShellCommand(directory: quote((dir as NSString).expandingTildeInPath), arguments: args.joined(separator: " "))
}

/// Resumes through `clo --run-claude` where clo is installed, so the session runs
/// inside tmux as every clo launch does and clo-remote can reach it; plain
/// `claude` otherwise. `command` skips the shell function `clo --init zsh` defines.
func resumeShellCommand(directory: String, arguments: String) -> String {
    "cd \(directory) && if command -v clo >/dev/null; then command clo --run-claude \(arguments); else claude \(arguments); fi"
}

// MARK: Recovering closed sessions

/// Whether a session ended against the user's will: killed outright, or its tab, iTerm or the Mac
/// went away under it. /exit, /clear, a logout and a resume elsewhere are the user's own doing.
func endedInvoluntarily(_ reason: String?) -> Bool { reason == "crashed" || reason == "other" }

/// How many of `ends` (epoch ms, newest first) ended together with the newest: each within
/// `gapMs` of the one after it, as a crash, a tmux restart or a reboot closes them.
func lastBatchCount(_ ends: [Double], gapMs: Double = 60_000) -> Int {
    guard !ends.isEmpty else { return 0 }
    var count = 1
    while count < ends.count, ends[count - 1] - ends[count] <= gapMs { count += 1 }
    return count
}

/// When this Mac last started, in epoch ms.
func bootTimeMs() -> Double? {
    var boot = timeval()
    var size = MemoryLayout<timeval>.size
    var mib = [CTL_KERN, KERN_BOOTTIME]
    guard sysctl(&mib, 2, &boot, &size, nil, 0) == 0 else { return nil }
    return Double(boot.tv_sec) * 1000 + Double(boot.tv_usec) / 1000
}

/// One finished session the recovery sheet can open again.
struct RecoverCandidate {
    let id: String
    let name: String
    let folder: String
    let state: String
    let endedAt: Double
    let involuntary: Bool
    let command: String
    let dir: String
    let model: String?
    let effort: String?
    let mode: String?
}

/// What a range of the recovery sheet shows: the sessions that ended together most recently,
/// or those that ended after a time.
enum RecoverRange {
    case lastBatch
    case since(Double)
}

/// The candidates a range shows, newest first, before any are unticked.
func recoverShown(_ all: [RecoverCandidate], range: RecoverRange, includeChosen: Bool) -> [RecoverCandidate] {
    let pool = all.filter { includeChosen || $0.involuntary }.sorted { $0.endedAt > $1.endedAt }
    switch range {
    case .lastBatch: return Array(pool.prefix(lastBatchCount(pool.map(\.endedAt))))
    case .since(let cutoff): return pool.filter { $0.endedAt >= cutoff }
    }
}

/// The checks of what the recovery sheet offers, on made-up sessions.
func recoverProblems() -> [String] {
    var problems: [String] = []
    if !endedInvoluntarily("crashed") || !endedInvoluntarily("other") { problems.append("a crash or a closed tab did not count as involuntary") }
    for reason in ["prompt_input_exit", "clear", "resume", "logout", nil] as [String?] where endedInvoluntarily(reason) {
        problems.append("\(reason ?? "no reason") counted as involuntary")
    }
    if lastBatchCount([]) != 0 || lastBatchCount([5_000_000]) != 1 { problems.append("a batch of none or one was miscounted") }
    if lastBatchCount([10_000_000, 9_970_000, 9_920_000, 9_000_000]) != 3 { problems.append("ends a minute apart did not form one batch") }
    if lastBatchCount([10_000_000, 9_000_000, 8_999_000]) != 1 { problems.append("a lone newest end took in an older batch") }
    func candidate(_ id: String, at: Double, involuntary: Bool) -> RecoverCandidate {
        RecoverCandidate(id: id, name: id, folder: "f", state: involuntary ? "crashed" : "exited", endedAt: at, involuntary: involuntary,
                         command: "cmd", dir: "/tmp", model: nil, effort: nil, mode: nil)
    }
    let all = [candidate("old", at: 1_000_000, involuntary: true), candidate("exit", at: 9_990_000, involuntary: false),
               candidate("a", at: 10_000_000, involuntary: true), candidate("b", at: 9_950_000, involuntary: true)]
    if recoverShown(all, range: .lastBatch, includeChosen: false).map(\.id) != ["a", "b"] { problems.append("the last batch was not the newest crashed and closed sessions") }
    if recoverShown(all, range: .lastBatch, includeChosen: true).map(\.id) != ["a", "exit", "b"] { problems.append("the last batch left out sessions the user ended when asked to include them") }
    if recoverShown(all, range: .since(5_000_000), includeChosen: false).map(\.id) != ["a", "b"] { problems.append("a time range took in an older or chosen end") }
    let command = resumeCommand(id: "x", dir: "/tmp/a", model: "m", effort: "", mode: "default")
    if !command.contains("--resume x --model 'm' --permission-mode manual") || command.contains("--effort") {
        problems.append("a saved record's resume command was wrong: \(command)")
    }
    return problems
}

/// The recovery sheet's controls: which range, whether sessions the user ended count, where they
/// open, and a ticked list of the sessions that match. It lives as long as its alert.
final class RecoverSheet: NSObject {
    let alert = NSAlert()
    private let all: [RecoverCandidate]
    private let ranges: [(title: String, range: RecoverRange)]
    private let rangePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let includeChosen = NSButton(checkboxWithTitle: "Also sessions you ended yourself (exited, cleared, logged out)", target: nil, action: nil)
    private let openPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let list = NSStackView()
    private var unticked: Set<String> = []
    private(set) var shown: [RecoverCandidate] = []
    static let width: CGFloat = 540

    var ticked: [RecoverCandidate] { shown.filter { !unticked.contains($0.id) } }
    var detached: Bool { openPopup.indexOfSelectedItem == 1 }

    init(_ all: [RecoverCandidate], now: Double, boot: Double?, detachedAvailable: Bool) {
        self.all = all
        var ranges: [(String, RecoverRange)] = [("The last batch", .lastBatch)]
        ranges += [("15 minutes", 900.0), ("hour", 3600), ("6 hours", 21600), ("day", 86400), ("week", 604800)]
            .map { ("Ended in the last \($0.0)", .since(now - $0.1 * 1000)) }
        if let boot = boot {
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDate(Date(timeIntervalSince1970: boot / 1000), inSameDayAs: Date()) ? "HH:mm" : "EEE d MMM HH:mm"
            ranges.append(("Ended since this Mac started (\(f.string(from: Date(timeIntervalSince1970: boot / 1000))))", .since(boot)))
        }
        self.ranges = ranges
        super.init()
        rangePopup.addItems(withTitles: ranges.map(\.0))
        rangePopup.target = self
        rangePopup.action = #selector(changed)
        includeChosen.target = self
        includeChosen.action = #selector(changed)
        includeChosen.toolTip = "Off: only sessions that crashed, or whose tab, iTerm or Mac closed under them"
        openPopup.autoenablesItems = false
        openPopup.addItems(withTitles: ["Open each in a new iTerm tab", "Open detached, through clo-remote"])
        openPopup.item(at: 1)?.isEnabled = detachedAvailable
        if !detachedAvailable { openPopup.item(at: 1)?.title = "Open detached, through clo-remote (not answering)" }
        alert.addButton(withTitle: "Resume")
        alert.addButton(withTitle: "Cancel")
        // Opens on the last day: crashes come one at a time as often as together, so the last batch
        // alone missed all but the newest of four crashes hours apart.
        rangePopup.selectItem(at: ranges.firstIndex { $0.0 == "Ended in the last day" } ?? 0)
        alert.accessoryView = buildView()
        update()
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: 12)
        field.textColor = .secondaryLabelColor
        return field
    }

    private func link(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.isBordered = false
        button.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.linkColor])
        return button
    }

    private func buildView() -> NSView {
        let width = Self.width
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 4
        list.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: document.topAnchor, constant: 6),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 8),
            list.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor, constant: -8),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -6),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            scroll.widthAnchor.constraint(equalToConstant: width),
            scroll.heightAnchor.constraint(equalToConstant: 220),
        ])
        let tickRow = NSStackView(views: [label("Tick:"), link("all", #selector(tickAll)), link("none", #selector(tickNone))])
        tickRow.spacing = 8
        let stack = NSStackView(views: [rangePopup, includeChosen, scroll, tickRow, openPopup])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(4, after: scroll)
        stack.setCustomSpacing(12, after: tickRow)
        stack.frame = NSRect(origin: .zero, size: NSSize(width: width, height: stack.fittingSize.height))
        return stack
    }

    @objc private func changed() { update() }
    @objc private func tickAll() { shown.forEach { unticked.remove($0.id) }; update() }
    @objc private func tickNone() { shown.forEach { unticked.insert($0.id) }; update() }
    @objc private func toggled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if sender.state == .on { unticked.remove(id) } else { unticked.insert(id) }
        update(rebuild: false)
    }

    /// Selects the range at `index`, as a click on the popup would.
    func chooseRange(_ index: Int) { rangePopup.selectItem(at: index); update() }

    private func update(rebuild: Bool = true) {
        let include = includeChosen.state == .on
        let batch = recoverShown(all, range: .lastBatch, includeChosen: include)
        let batchTitle: String
        if let first = batch.first {
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(Date(timeIntervalSince1970: first.endedAt / 1000)) ? "HH:mm" : "EEE d MMM HH:mm"
            batchTitle = "The last batch: \(batch.count) ended together at \(f.string(from: Date(timeIntervalSince1970: first.endedAt / 1000)))"
        } else {
            batchTitle = "The last batch: none"
        }
        rangePopup.item(at: 0)?.title = batchTitle
        rangePopup.synchronizeTitleAndSelectedItem()
        shown = recoverShown(all, range: ranges[max(0, rangePopup.indexOfSelectedItem)].range, includeChosen: include)
        if rebuild {
            list.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for c in shown {
                let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggled(_:)))
                box.identifier = NSUserInterfaceItemIdentifier(c.id)
                box.alignment = .left
                box.state = unticked.contains(c.id) ? .off : .on
                // Cut short so the folder, the state and the age stay in view.
                let name = c.name.count > 56 ? String(c.name.prefix(55)) + "\u{2026}" : c.name
                let title = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
                title.append(NSAttributedString(string: "   \(c.folder) · \(c.state) · \(ago(c.endedAt)) ago",
                    attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
                // A button's title is centred unless told otherwise.
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .left
                paragraph.lineBreakMode = .byTruncatingTail
                title.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: title.length))
                box.attributedTitle = title
                (box.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
                box.widthAnchor.constraint(lessThanOrEqualToConstant: Self.width - 36).isActive = true
                box.toolTip = c.dir
                list.addArrangedSubview(box)
            }
            if shown.isEmpty {
                list.addArrangedSubview(label(includeChosen.state == .on ? "None ended in that time, or each is open again."
                    : "None crashed or closed in that time, or each is open again."))
            }
        }
        let n = ticked.count
        alert.messageText = shown.isEmpty ? "No closed sessions to resume"
            : "Resume \(n == shown.count ? "" : "\(n) of ")\(shown.count) closed session\(shown.count == 1 ? "" : "s")?"
        alert.informativeText = "Each opens with its model, effort and permission mode, from the folder it was launched in."
        alert.buttons.first?.isEnabled = n > 0
    }
}

/// One live Claude session in a tmux pane, as a restart needs it.
struct RestartItem {
    let name: String
    let id: String
    let pid: pid_t
    let tty: String
    let command: String
    let dir: String
    let model: String
    let effort: String?
    let mode: String?
    let attached: Bool
    let busy: Bool
}

/// What a restart does to the outside world, so the order of its steps can be checked without any.
struct RestartSteps {
    var exitClaude: (RestartItem) -> Bool
    var endServer: () -> Void
    var hosted: () -> Bool
    var openTab: (RestartItem) -> Void
    var startDetached: (RestartItem) -> String?
    var pause: (Double) -> Void
    var log: (String) -> Void
    var report: (String, Double) -> Void
    var hostWaitSeconds = 60
}

/// Ends every Claude cleanly, ends the old tmux server, waits for the host to run the next one, then
/// brings every session back: iTerm ones in new tabs first, then the detached ones. Nothing is ended
/// unless every Claude exited. If the host never starts the new server, every session still returns,
/// on whatever server is there, and the report says it is not hosted. Returns the final report.
@discardableResult
func runRestart(_ items: [RestartItem], _ steps: RestartSteps) -> String {
    steps.log("restarting \(items.count) sessions: \(items.map(\.name).joined(separator: ", "))")
    steps.report("Restarting \(items.count) sessions: ending Claude in each", 60)
    var stuck: [String] = []
    for item in items {
        let ok = steps.exitClaude(item)
        steps.log("\(item.name): \(ok ? "claude exited" : "claude did not exit")")
        if !ok { stuck.append(item.name) }
    }
    guard stuck.isEmpty else {
        let message = "Not restarted: \(stuck.joined(separator: ", ")) did not exit; the tmux server was left running"
        steps.log(message); steps.report(message, 30)
        return message
    }
    steps.endServer()
    steps.log("old tmux server ended")
    steps.report("Waiting for clo-tmux-host to start the next tmux server", 90)
    var hosted = false
    for _ in 0..<max(1, steps.hostWaitSeconds) where !hosted {
        hosted = steps.hosted()
        if !hosted { steps.pause(1) }
    }
    steps.log(hosted ? "the next tmux server is hosted by clo-tmux-host" : "no hosted tmux server after \(steps.hostWaitSeconds) s; resuming on whatever server is there")
    for (i, item) in items.filter(\.attached).enumerated() {
        if i > 0 { steps.pause(1.5) }
        steps.openTab(item)
        steps.log("\(item.name): opened in a new iTerm tab")
    }
    var failed: [String] = []
    for item in items where !item.attached {
        if let why = steps.startDetached(item) { failed.append("\(item.name): \(why)"); steps.log("\(item.name): detached resume failed: \(why)") }
        else { steps.log("\(item.name): resumed detached") }
    }
    var message = "Restarted \(items.count) sessions"
    if !hosted { message += ", but the new tmux server is not hosted by clo-tmux-host: protected folders will ask again" }
    if !failed.isEmpty { message += "; detached sessions not resumed: " + failed.joined(separator: "; ") }
    steps.log(message); steps.report(message, 60)
    return message
}

/// The checks of a restart's order, on stand-in steps.
func restartProblems() -> [String] {
    var problems: [String] = []
    func item(_ name: String, attached: Bool) -> RestartItem {
        RestartItem(name: name, id: name + "-id", pid: 1, tty: "/dev/x", command: "cmd-" + name, dir: "/tmp", model: "m", effort: nil, mode: nil, attached: attached, busy: false)
    }
    let items = [item("a", attached: true), item("b", attached: false), item("c", attached: true)]
    func run(exit: @escaping (String) -> Bool, hostedAfter: Int?, wait: Int) -> (calls: [String], result: String) {
        var calls: [String] = [], polls = 0
        let steps = RestartSteps(
            exitClaude: { calls.append("exit \($0.name)"); return exit($0.name) },
            endServer: { calls.append("end") },
            hosted: { polls += 1; calls.append("poll"); return hostedAfter.map { polls >= $0 } ?? false },
            openTab: { calls.append("tab \($0.name)") },
            startDetached: { calls.append("detached \($0.name)"); return nil },
            pause: { _ in }, log: { _ in }, report: { _, _ in }, hostWaitSeconds: wait)
        let result = runRestart(items, steps)
        return (calls, result)
    }
    let normal = run(exit: { _ in true }, hostedAfter: 3, wait: 10)
    if normal.calls != ["exit a", "exit b", "exit c", "end", "poll", "poll", "poll", "tab a", "tab c", "detached b"] {
        problems.append("restart order was \(normal.calls)")
    }
    let stuck = run(exit: { $0 != "b" }, hostedAfter: 1, wait: 10)
    if stuck.calls.contains("end") || stuck.calls.contains(where: { $0.hasPrefix("tab") || $0.hasPrefix("detached") }) {
        problems.append("a Claude that did not exit still let the server end or sessions start: \(stuck.calls)")
    }
    let unhosted = run(exit: { _ in true }, hostedAfter: nil, wait: 4)
    if unhosted.calls.filter({ $0 == "poll" }).count != 4 || !unhosted.calls.contains("tab a") || !unhosted.calls.contains("tab c") || !unhosted.calls.contains("detached b") {
        problems.append("with no hosted server the sessions were not all resumed after the wait: \(unhosted.calls)")
    }
    if !unhosted.result.contains("not hosted") { problems.append("an unhosted restart did not say so: \(unhosted.result)") }
    return problems
}

/// The permission mode clo-remote's start call takes for a transcript's mode, nil when it takes none.
func remoteMode(_ mode: String?) -> String? {
    switch mode {
    case "default", "manual": return "manual"
    case "plan", "auto", "acceptEdits": return mode
    default: return nil
    }
}

/// True when the tmux server answering on the default socket is a child of `clo-tmux-host`,
/// the signed program that hosts it: the server a takeover waits for.
func tmuxServerIsHosted() -> Bool {
    guard let pid = tmuxOutput(["display-message", "-p", "#{pid}"])?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty else { return false }
    let run = { (args: [String]) -> String in
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = args
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return "" }
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        task.waitUntilExit()
        return (String(data: data ?? Data(), encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let parent = run(["-o", "ppid=", "-p", pid])
    return !parent.isEmpty && run(["-o", "comm=", "-p", parent]).hasSuffix("clo-tmux-host")
}

/// True when launchd runs the job: `launchctl list <label>` shows a PID.
func launchdJobRunning(_ label: String) -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    task.arguments = ["list", label]
    let out = Pipe()
    task.standardOutput = out
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return false }
    let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
    task.waitUntilExit()
    return task.terminationStatus == 0 && (String(data: data ?? Data(), encoding: .utf8) ?? "").contains("\"PID\"")
}

/// True when clo-remote's server answers its health check.
func cloRemoteAnswers() -> Bool {
    let port = ProcessInfo.processInfo.environment["CLO_WEB_PORT"] ?? "8731"
    guard let url = URL(string: "http://127.0.0.1:\(port)/api/health") else { return false }
    var ok = false
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 3)) { _, response, _ in
        ok = (response as? HTTPURLResponse)?.statusCode == 200
        done.signal()
    }.resume()
    _ = done.wait(timeout: .now() + 4)
    return ok
}

/// Starts a Claude session again through clo-remote's server, so it comes back in tmux with no
/// terminal attached, as a session started from the phone does. nil on success, else why not.
func startDetached(dir: String, model: String, effort: String?, mode: String?, resume: String) -> String? {
    let port = ProcessInfo.processInfo.environment["CLO_WEB_PORT"] ?? "8731"
    guard let url = URL(string: "http://127.0.0.1:\(port)/api/sessions") else { return "bad address" }
    var body: [String: Any] = ["dir": dir, "model": model, "resume": resume]
    if let effort = effort { body["effort"] = effort }
    if let mode = remoteMode(mode) { body["mode"] = mode }
    var request = URLRequest(url: url, timeoutInterval: 30)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    var failure: String? = "no answer"
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: request) { data, response, error in
        if let error = error { failure = error.localizedDescription }
        else if let http = response as? HTTPURLResponse, http.statusCode == 201 { failure = nil }
        else {
            let text = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["error"] as? String
            failure = text ?? "refused"
        }
        done.signal()
    }.resume()
    _ = done.wait(timeout: .now() + 35)
    return failure
}

/// The iTerm profile of the hotkey window (dev-env's iterm-profiles/hotkey-window.json).
let hotkeyProfileName = "Hotkey Window"

/// Runs a command in a new tab of iTerm's hotkey window, and shows that window;
/// with no hotkey window, in a new window. The tab starts with the command rather
/// than having it typed: text written into a fresh tab races the shell's startup,
/// and a terminal reply landing in front of it garbled the first word. The shell
/// is interactive so aliases and functions load, and replaces itself with a
/// plain login shell afterwards so the tab outlives the command.
/// The tab runs `clo --run-claude`, which attaches tmux in control mode (-CC). iTerm appends
/// that tmux tab at the end of the window; clo's place_iterm_tmux_tab (agents-shared
/// scripts/iterm-place-tmux-tab.py, via iTerm's Python API) moves it into the slot of the tab
/// that opened it. Tabs opened one after another land in the order they are opened; no tab
/// position is recorded anywhere.
@discardableResult
func runInNewTab(_ command: String) -> Bool {
    let shell = getpwuid(getuid()).flatMap { String(validatingUTF8: $0.pointee.pw_shell) } ?? "/bin/zsh"
    let quote = { (text: String) in "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let launch = "\(shell) -lic \(quote("\(command); exec \(shell) -l"))"
    let text = launch.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let script = """
        tell application "iTerm2"
          set target to missing value
          repeat with w in windows
            if is hotkey window of w then set target to w
          end repeat
          -- iTerm makes its hotkey window on the first press of the key, so right after
          -- iTerm starts there is none: make it, with its own profile, as the key would.
          -- A tmux -CC tab draws its windows with the profile it was opened with, so the
          -- tab takes the hotkey window's profile, never the default one.
          if target is missing value then
            try
              set target to (create hotkey window with profile "\(hotkeyProfileName)")
            on error
              set target to (create window with default profile command "\(text)")
              select target
              activate
              return "window"
            end try
          end if
          tell target to create tab with profile "\(hotkeyProfileName)" command "\(text)"
          reveal hotkey window
          return "ok"
        end tell
        """
    let result = runScript(script, label: "resume")
    if result == "ok" { bringITermForward(label: "resume") }
    return result == "ok" || result == "window"
}

/// Types a command into the iTerm session on this tty, as if at its prompt.
/// "ok", or "not found" when no session has the tty any more.
func typeInTerminal(tty: String, _ command: String) -> String {
    let text = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let script = """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is "\(tty)" then
                  tell s to write text "\(text)"
                  return "ok"
                end if
              end repeat
            end repeat
          end repeat
        end tell
        return "not found"
        """
    return runScript(script, label: "restart \(tty)")
}

/// Types a command into this tmux pane (`%22` → "22") and presses Return; false
/// when the pane is gone. A pane reached by the phone or a `-CC` tab has no iTerm
/// session with its tty, so `typeInTerminal` cannot reach it.
func typeInTmuxPane(_ paneNumber: String, _ command: String) -> Bool {
    guard tmuxOutput(["send-keys", "-t", "%\(paneNumber)", "-l", "--", command]) != nil else { return false }
    let entered = tmuxOutput(["send-keys", "-t", "%\(paneNumber)", "Enter"]) != nil
    log("restart: typed into tmux pane %\(paneNumber): \(entered ? "ok" : "Return failed")")
    return entered
}

/// A run's closing `result` event in a few words: Claude Code's error or the model's last reply,
/// on one line.
func relayEnding(_ event: [String: Any]) -> String {
    let said = (event["result"] as? String) ?? (event["subtype"] as? String) ?? ""
    let line = said.split(whereSeparator: \.isNewline).first.map(String.init) ?? "no reply"
    return String(((event["is_error"] as? Bool == true ? "claude failed: " : "the relay replied: ") + line).prefix(80))
}

/// The shared headless spend ledger (README, "Headless spend ledger"): where a line goes. The same
/// derivation as cc-statusline.js's `headlessLedgerPath`; nothing machine-specific is committed.
func headlessLedgerPath() -> String {
    let env = ProcessInfo.processInfo.environment
    if let set = env["CLAUDE_HEADLESS_SPEND_LEDGER"], !set.isEmpty { return set }
    let state = env["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        ?? NSHomeDirectory() + "/.local/state"
    return state + "/claude-headless/spend.jsonl"
}

private var headlessLedgerWarned = false

/// One ledger line for a headless call's `result` event, or nil when it cannot be built. Under 1 KB:
/// the item is cut first, so one `O_APPEND` write lands whole.
func headlessSpendLine(_ event: [String: Any], tool: String, repo: String, item: String, model: String,
                       started: Date) -> Data? {
    func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }
    let usage = event["usage"] as? [String: Any] ?? [:]
    let cache = usage["cache_creation"] as? [String: Any] ?? [:]
    let details = usage["output_tokens_details"] as? [String: Any] ?? [:]
    let used = event["modelUsage"] as? [String: Any] ?? [:]
    let best = used.max { number(($0.value as? [String: Any])?["costUSD"]) < number(($1.value as? [String: Any])?["costUSD"]) }
    let stamp = ISO8601DateFormatter()
    stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var entry: [String: Any] = [
        "v": 1, "at": stamp.string(from: Date()), "tool": tool, "repo": repo, "item": String(item.prefix(200)),
        "model": best?.key ?? model,
        "cost_usd": (event["total_cost_usd"] as? NSNumber).map { $0.doubleValue as Any } ?? NSNull(),
        "tokens": [
            "input": Int(number(usage["input_tokens"])), "cache_write": Int(number(usage["cache_creation_input_tokens"])),
            "cache_write_1h": Int(number(cache["ephemeral_1h_input_tokens"])),
            "cache_read": Int(number(usage["cache_read_input_tokens"])), "output": Int(number(usage["output_tokens"])),
            "thinking": Int(number(details["thinking_tokens"])),
        ],
        "ms": Int(number(event["duration_ms"]) > 0 ? number(event["duration_ms"]) : Date().timeIntervalSince(started) * 1000),
        "ok": event["is_error"] as? Bool != true,
        "session_id": event["session_id"] as? String ?? NSNull(),
    ]
    while true {
        guard var data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        data.append(10)
        let cut = (entry["item"] as? String) ?? ""
        if data.count <= 1024 || cut.isEmpty { return data }
        entry["item"] = String(cut.prefix(max(0, cut.count - 50)))
    }
}

/// Appends one line to the ledger: `O_APPEND` and a single `write`, no lock. A failure never reaches
/// the caller; it is one log line per process.
func recordHeadlessSpend(_ event: [String: Any], tool: String, repo: String = "cc-statusline", item: String,
                         model: String = "haiku", started: Date) {
    let path = headlessLedgerPath()
    func fail(_ why: String) {
        guard !headlessLedgerWarned else { return }
        headlessLedgerWarned = true
        log("spend ledger: \(why) (\(path))")
    }
    guard let line = headlessSpendLine(event, tool: tool, repo: repo, item: item, model: model, started: started)
    else { return fail("could not build the line") }
    let folder = (path as NSString).deletingLastPathComponent
    do {
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch { return fail(error.localizedDescription) }
    let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard fd >= 0 else { return fail(String(cString: strerror(errno))) }
    defer { close(fd) }
    let written = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }
    if written != line.count { fail("short write") }
}

/// Self-test for the ledger writer: a made-up `result` event into a temp path, never the real ledger.
enum HeadlessLedgerCheck {
    static func selfTestProblems() -> [String] {
        let dir = NSTemporaryDirectory() + "cc-sessions-ledger-\(UUID().uuidString)"
        defer { try? fm.removeItem(atPath: dir) }
        let previous = ProcessInfo.processInfo.environment["CLAUDE_HEADLESS_SPEND_LEDGER"]
        defer { if let previous { setenv("CLAUDE_HEADLESS_SPEND_LEDGER", previous, 1) } else { unsetenv("CLAUDE_HEADLESS_SPEND_LEDGER") } }
        let path = dir + "/state/spend.jsonl"
        setenv("CLAUDE_HEADLESS_SPEND_LEDGER", path, 1)
        var problems: [String] = []
        let event: [String: Any] = [
            "type": "result", "is_error": false, "duration_ms": 2310, "total_cost_usd": 0.000912, "session_id": "stub-session",
            "usage": ["input_tokens": 1840, "cache_creation_input_tokens": 7, "cache_read_input_tokens": 9,
                      "cache_creation": ["ephemeral_1h_input_tokens": 5], "output_tokens": 212,
                      "output_tokens_details": ["thinking_tokens": 3]],
            "modelUsage": ["claude-haiku-5-5": ["costUSD": 0.0009], "claude-other": ["costUSD": 0.00001]],
        ]
        recordHeadlessSpend(event, tool: "cc-sessions-relay", item: String(repeating: "x", count: 300), started: Date())
        var failed = event
        failed["is_error"] = true
        recordHeadlessSpend(failed, tool: "cc-sessions-relay", item: "2 sessions", started: Date())
        let lines = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n")
        guard lines.count == 2,
              let first = try? JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any],
              let second = try? JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
        else { return ["ledger writer: wanted 2 parseable lines, got \(lines.count)"] }
        let tokens = first["tokens"] as? [String: Int] ?? [:]
        if first["v"] as? Int != 1 || first["tool"] as? String != "cc-sessions-relay" || first["repo"] as? String != "cc-statusline" {
            problems.append("ledger writer: wrong v, tool or repo")
        }
        if relayLedgerItem(1) != "1 session" || relayLedgerItem(2) != "2 sessions" { problems.append("ledger writer: relay item wording") }
        if (first["item"] as? String)?.count != 200 { problems.append("ledger writer: item not cut to 200") }
        if first["model"] as? String != "claude-haiku-5-5" { problems.append("ledger writer: model is not the costliest key") }
        if abs(((first["cost_usd"] as? Double) ?? 0) - 0.000912) > 1e-9 || first["ms"] as? Int != 2310 || first["ok"] as? Bool != true
            || first["session_id"] as? String != "stub-session" { problems.append("ledger writer: cost, ms, ok or session_id wrong") }
        if tokens != ["input": 1840, "cache_write": 7, "cache_write_1h": 5, "cache_read": 9, "output": 212, "thinking": 3] {
            problems.append("ledger writer: tokens wrong: \(tokens)")
        }
        if second["ok"] as? Bool != false { problems.append("ledger writer: an error result is not ok:false") }
        let mode = ((try? fm.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        if mode & 0o777 != 0o600 { problems.append("ledger writer: file mode is \(String(mode, radix: 8)), want 600") }
        // A path that is a folder cannot be written: the call goes on, nothing is thrown.
        let blocked = dir + "/is-a-folder"
        try? fm.createDirectory(atPath: blocked, withIntermediateDirectories: true)
        setenv("CLAUDE_HEADLESS_SPEND_LEDGER", blocked, 1)
        recordHeadlessSpend(event, tool: "cc-sessions-relay", item: "x", started: Date())
        return problems
    }
}

/// The ledger's item for one relay run: the names that run was asked to send to.
func relayLedgerItem(_ pending: Int) -> String { "\(pending) session\(pending == 1 ? "" : "s")" }

/// Sends one message to several sessions by name, through a headless Haiku
/// session that calls SendMessage: Claude Code's own channel between sessions,
/// so nothing is typed into a terminal and a session busy or at a prompt gets it
/// at its next step. The relay runs under the name `cc-sessions-relay`, which the
/// shared rules read as the user's own words. Its PreToolUse hook
/// (`cc-statusline.js relay-hook`) puts the exact text into every send and lets
/// it go only to these names, once each, so the model cannot reword or misroute
/// it; the user's own settings and hooks are not loaded. Returns, per name, nil
/// when it was delivered, else why not.
func relayMessage(_ text: String, to names: [String], as relayName: String = "cc-sessions-relay") -> [String: String?] {
    var outcome: [String: String?] = Dictionary(uniqueKeysWithValues: names.map { ($0, "not sent") })
    let dir = fm.temporaryDirectory.appendingPathComponent("cc-sessions-relay-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: dir) }
    let relay = dir.appendingPathComponent("relay.json")
    do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["text": text, "to": names]).write(to: relay)
    } catch {
        log("relay: \(error.localizedDescription)")
        return outcome.mapValues { _ in "could not start the relay" }
    }
    let quote = { (text: String) in "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let hook = quote(repoDir.appendingPathComponent("cc-statusline.js").path) + " relay-hook"
    let settings: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": hook]]]]]]
    guard let settingsJSON = (try? JSONSerialization.data(withJSONObject: settings)).flatMap({ String(data: $0, encoding: .utf8) })
    else { return outcome }
    // A name the model skipped gets one more run. `ended` is how the last run finished, which is
    // the only account there is of a name that never got a SendMessage answer.
    var ended = ""
    for _ in 0..<2 {
        let pending = names.filter { outcome[$0] == "not sent" }
        guard !pending.isEmpty else { break }
        let prompt = "Call SendMessage once for each of these names, all at once in one parallel batch: "
            + pending.joined(separator: ", ")
            + ". Set `to` to the name and `message` to \"-\": the text is filled in for you. Call no other tool,"
            + " retry nothing, and reply only \"done\"."
        let task = scriptProcess(URL(fileURLWithPath: "/usr/bin/env"), [
            "claude", "-p", "--model", "haiku", "--name", relayName,
            "--setting-sources", "project", "--settings", settingsJSON,
            // SendMessage alone, so it is loaded from the start: left to be looked up, the lookup
            // is a tool call the hook refuses, and nothing is sent.
            "--tools", "SendMessage", "--allowedTools", "SendMessage", "--no-session-persistence",
            "--output-format", "stream-json", "--verbose",
        ])
        task.currentDirectoryURL = dir
        task.environment?["CC_SESSIONS_RELAY"] = relay.path
        let started = Date()
        let input = Pipe(), output = Pipe()
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch {
            log("relay: claude did not start: \(error.localizedDescription)")
            return outcome.mapValues { $0 == "not sent" ? "claude did not start" : $0 }
        }
        input.fileHandleForWriting.write(Data(prompt.utf8))
        try? input.fileHandleForWriting.close()
        let deadline = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: deadline)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        deadline.cancel()
        // The stream's SendMessage calls, by id, and what each one returned.
        var callTo: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            else { continue }
            if event["type"] as? String == "result" {
                ended = relayEnding(event)
                // Each run costs money, delivered or not.
                recordHeadlessSpend(event, tool: "cc-sessions-relay", item: relayLedgerItem(pending.count), started: started)
            }
            guard let blocks = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for block in blocks {
                if block["type"] as? String == "tool_use", block["name"] as? String == "SendMessage",
                   let id = block["id"] as? String, let to = (block["input"] as? [String: Any])?["to"] as? String {
                    callTo[id] = to
                } else if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String,
                          let to = callTo[id], outcome[to] != nil {
                    let content = block["content"] as? String
                        ?? (block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
                    // A send answers JSON, {success, message}; a refusal by the hook, plain text.
                    let answer = (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any]
                    if block["is_error"] as? Bool != true, answer?["success"] as? Bool == true {
                        outcome[to] = .some(nil)
                    } else if outcome[to] == "not sent" {
                        let why = answer?["message"] as? String ?? content.replacingOccurrences(of: "Error: ", with: "")
                        outcome[to] = String((why.split(separator: "\n").first ?? "refused").prefix(80))
                    }
                }
            }
        }
        if task.terminationReason == .uncaughtSignal { ended = "timed out after 120 s" }
        else if ended.isEmpty { ended = "claude exited \(task.terminationStatus) without a result" }
    }
    outcome = outcome.mapValues { $0 == "not sent" && !ended.isEmpty ? "not sent: \(ended)" : $0 }
    log("relay: \(names.count) names, \(outcome.values.filter { $0 == nil }.count) delivered")
    for why in Set(outcome.values.compactMap { $0 }) { log("relay: \(why)") }
    return outcome
}

/// True once the process is gone, false if it outlasts the wait.
func waitForExit(_ pid: pid_t, seconds: Double) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        usleep(100_000)
    }
    return false
}

/// Waits until the processes on a terminal have stopped changing and stopped
/// using CPU for a second: the shell is back at its prompt. Text typed while it
/// still starts up races its queries to the terminal, whose replies can land in
/// front of the command and garble it.
func waitForQuietTerminal(_ tty: String, seconds: Double) {
    var st = stat()
    guard stat(tty, &st) == 0 else { return }
    let device = UInt32(bitPattern: st.st_rdev)
    func snapshot() -> (pids: [pid_t], cpu: UInt64) {
        var pids = [pid_t](repeating: 0, count: 4096)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var mine: [pid_t] = []
        var cpu: UInt64 = 0
        for pid in pids.prefix(max(0, n)) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.e_tdev == device else { continue }
            mine.append(pid)
            var usage = rusage_info_v2()
            let ok = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) == 0 }
            }
            if ok { cpu += usage.ri_user_time + usage.ri_system_time }
        }
        return (mine.sorted(), cpu)
    }
    let deadline = Date().addingTimeInterval(seconds)
    var last = snapshot()
    var quietSince = Date()
    while Date() < deadline {
        usleep(250_000)
        let now = snapshot()
        if now.pids != last.pids || now.cpu != last.cpu { quietSince = Date() }
        last = now
        if Date().timeIntervalSince(quietSince) >= 1 { return }
    }
}

extension Notification.Name {
    /// A message for the sessions window's status line from code that has no window: `userInfo["message"]`.
    static let tellWindow = Notification.Name("CCSessionsTellWindow")
}

func tellWindow(_ message: String) {
    DispatchQueue.main.async { NotificationCenter.default.post(name: .tellWindow, object: nil, userInfo: ["message": message]) }
}

/// Long jobs a relaunch would cut short (an iTerm restart, Restart All, a resume, a pack install),
/// counted from any thread. The self-relaunch waits until none runs.
final class BusyJobs: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func begin(_ name: String) { lock.lock(); counts[name, default: 0] += 1; lock.unlock() }
    func end(_ name: String) {
        lock.lock()
        let left = (counts[name] ?? 1) - 1
        counts[name] = left > 0 ? left : nil
        lock.unlock()
    }
    var running: [String] { lock.lock(); defer { lock.unlock() }; return counts.keys.sorted() }
}
let busyJobs = BusyJobs()

/// Set when this copy was started by a reinstalled copy relaunching itself: whether that copy's
/// window was on screen. Nil for an ordinary launch.
let relaunchedWindowShown: Bool? = CommandLine.arguments.contains("--relaunched-shown") ? true
    : CommandLine.arguments.contains("--relaunched-hidden") ? false : nil

/// Whether the app at this path is a copy a reinstall has replaced, which macOS refuses Apple events
/// whatever the Automation grant says. An install may swap the old bundle aside as `.previous`,
/// delete it, or write the new one over it at the same path; the last is caught only by the
/// executable no longer being the file this process started from.
func replacedBundle(at path: String, executable: String? = Bundle.main.executablePath,
                    launched: FileIdentity? = launchedExecutable) -> Bool {
    SelfRelaunch.isReplaced(bundlePath: path, executable: executable, launched: launched)
}

/// Runs an AppleScript and returns what it printed. Apple Events can be refused
/// silently, so whatever osascript says is logged; `logOutput: false` leaves out what it
/// printed (a terminal's screen text, which can hold secrets) and logs only its size.
@discardableResult
func runScript(_ script: String, label: String, retrying: Bool = false, logOutput: Bool = true, logSuccess: Bool = true) -> String {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    task.arguments = ["-e", script]
    let out = Pipe()
    let err = Pipe()
    task.standardOutput = out
    task.standardError = err
    do {
        try task.run()
    } catch {
        log("\(label): \(error.localizedDescription)")
        return ""
    }
    let stdout = String(data: (try? out.fileHandleForReading.readToEnd()) ?? Data(), encoding: .utf8) ?? ""
    let stderr = String(data: (try? err.fileHandleForReading.readToEnd()) ?? Data(), encoding: .utf8) ?? ""
    task.waitUntilExit()
    let result = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if logSuccess || task.terminationStatus != 0 {
        log("\(label): exit \(task.terminationStatus) out=\(logOutput ? result : "<\(result.utf8.count) bytes, not logged>") err=\(stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
    // -1743: macOS refuses this process's Apple events. A copy that a reinstall replaced while it
    // ran is refused whatever the grant says, and wiping the grant would only lose the user's real
    // one: that copy has to be reopened. Otherwise the grant is down as refused and macOS answers
    // without asking again; clearing the entry puts it back to "not asked", so the same call
    // raises the permission prompt.
    if stderr.contains("-1743") {
        if replacedBundle(at: Bundle.main.bundlePath) {
            log("\(label): this copy was replaced by a reinstall; its grant is left as it is")
            tellWindow("CC Sessions was reinstalled while open: quit and reopen it to control iTerm again")
        } else if !retrying, let bundle = Bundle.main.bundleIdentifier {
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", "AppleEvents", bundle]
            if (try? reset.run()) != nil {
                reset.waitUntilExit()
                log("\(label): reset the Automation grant to ask again")
                return runScript(script, label: label, retrying: true, logOutput: logOutput, logSuccess: logSuccess)
            }
        } else {
            tellWindow("Could not reach iTerm: allow CC Sessions under Privacy & Security > Automation")
        }
    }
    return result
}

/// Brings iTerm to the front, so a hotkey window it just revealed stays up.
/// `open -a` on an app that is already running just brings it forward, and does
/// so from inside a bundle where NSRunningApplication's lookup came back empty.
func bringITermForward(label: String) {
    let bring = Process()
    bring.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    bring.arguments = ["-a", "iTerm"]
    do {
        try bring.run()
        bring.waitUntilExit()
        if bring.terminationStatus != 0 {
            log("\(label): open -a iTerm exited \(bring.terminationStatus)")
            Reporter.event("iterm-activation-failed", ["exit": String(bring.terminationStatus)], severity: .warn)
        }
    } catch {
        log("\(label): open -a iTerm failed: \(error.localizedDescription)")
        Reporter.event("iterm-activation-failed", severity: .warn)
    }
}

/// A drawn progress bar. The terminal's ASCII bar earns its place in a row of
/// text; in a window a real bar reads faster and takes less room.
final class BarView: NSView {
    var fraction: Double = 0 { didSet { shown = CGFloat(fraction) } }
    /// What is drawn: `fraction`, or a value on its way there.
    @objc dynamic var shown: CGFloat = 0 { didSet { needsDisplay = true } }
    /// What this bar's predecessor showed before a refresh rebuilt it. Once on
    /// screen the bar eases from there, so a new reading moves rather than jumps.
    var glideFrom: Double?

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == "shown" ? CABasicAnimation() : super.defaultAnimation(forKey: key)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let from = glideFrom else { return }
        glideFrom = nil
        guard abs(from - fraction) > 0.001 else { return }
        shown = CGFloat(from)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().shown = CGFloat(fraction)
        }
    }
    var colour: NSColor = .white { didSet { needsDisplay = true } }
    /// Equal parts marked on the bar: 5 for a 5-hour window, 7 for a week, so
    /// each tick is an hour or a day. 0 draws none.
    var divisions = 0 { didSet { needsDisplay = true } }
    /// The tick drawn in white instead of cut out: the end of the current hour
    /// or day, the share a steady pace would have used by then.
    var markedTick: Int? { didSet { needsDisplay = true } }
    /// A blue tick at this share of the bar: where the pace row's projection
    /// lands by the reset. At 100% or more it is red, on the bar's last pixel.
    /// Nil draws none.
    var projection: Double? { didSet { needsDisplay = true } }

    static let thickness: CGFloat = 4

    private func drawBar() {
        let height = Self.thickness
        let track = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
        let radius = height / 2
        NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
        let filled = max(0, min(1, Double(shown)))
        guard filled > 0 else { return }
        let width = max(height, track.width * CGFloat(filled))
        colour.setFill()
        NSBezierPath(
            roundedRect: NSRect(x: track.minX, y: track.minY, width: width, height: height),
            xRadius: radius, yRadius: radius
        ).fill()
    }

    /// Ticks are gaps cut in the background colour, so they read on the filled
    /// part and the empty track alike.
    override func draw(_ dirtyRect: NSRect) {
        drawBar()
        // Only as tall as the bar itself, not the frame around it.
        func tick(_ x: CGFloat) {
            NSRect(x: x, y: (bounds.height - Self.thickness) / 2, width: 1, height: Self.thickness).fill()
        }
        if divisions > 1 {
            for i in 1..<divisions {
                (i == markedTick ? Palette.text : Palette.background).setFill()
                tick((bounds.width * CGFloat(i) / CGFloat(divisions)).rounded())
            }
            // The last hour or day ends at the bar's end, which is no gap.
            if markedTick == divisions {
                Palette.text.setFill()
                tick(bounds.width - 1)
            }
        }
        // Drawn last, so it wins where it falls on an hour or day.
        if let projection = projection, projection > 0 {
            // Past the end the tick stops at the last pixel, in red.
            (projection < 1 ? Palette.blue : Palette.red).setFill()
            tick(min(bounds.width - 1, (bounds.width * CGFloat(projection)).rounded()))
        }
    }
}

/// A column header whose text keeps clear of the separators on either side,
/// which a right- or left-aligned title otherwise touches.
final class PaddedHeaderCell: NSTableHeaderCell {
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        super.drawInterior(withFrame: cellFrame.insetBy(dx: 4, dy: 0), in: controlView)
    }
}

/// A menu item that runs a closure, for menus built per cell.
final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { run() }
}

/// A cell that acts on a click and says so with the cursor.
class ClickableCell: NSView {
    var onClick: (() -> Void)? {
        didSet { setAccessibilityRole(onClick == nil ? .group : .button) }
    }

    /// A cell with its own click action keeps the event, so the table never
    /// sees the double-click; the cell passes that on itself.
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, onClick != nil, let onDoubleClick = onDoubleClick {
            onDoubleClick()
        } else if event.clickCount == 1, let onClick = onClick {
            onClick()
        } else {
            super.mouseDown(with: event)
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
        if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }

    /// A short highlight, so a copy that changes nothing on screen is still felt.
    /// The written confirmation in the header is the static cue, so skipping the
    /// flash under reduced motion loses nothing.
    func flash() {
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.898, green: 0.753, blue: 0.482, alpha: 0.22).cgColor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

/// One session cell of text: the label and its constraints are made once and refilled, so scrolling
/// a long list reuses a handful of these instead of building and solving a few thousand.
final class SessionTextCell: ClickableCell {
    let field = NSTextField(labelWithString: "")
    private var leading: NSLayoutConstraint!
    private var trailing: NSLayoutConstraint!
    private var centre: NSLayoutConstraint!
    private var extras: [NSView] = []

    static func identifier(_ key: String) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("session-text-" + key)
    }

    init(key: String) {
        super.init(frame: .zero)
        identifier = Self.identifier(key)
        // Selectable text steals the click and re-styles itself when focused, so
        // the cells act on a click instead of letting text be dragged over.
        field.isSelectable = false
        field.maximumNumberOfLines = 2
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        leading = field.leadingAnchor.constraint(equalTo: leadingAnchor)
        trailing = field.trailingAnchor.constraint(equalTo: trailingAnchor)
        centre = field.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([leading, trailing, centre])
    }

    required init?(coder: NSCoder) { fatalError("SessionTextCell is built in code") }

    /// Back to a blank cell: nothing of the session it showed before survives.
    func reset(leading: CGFloat, trailing: CGFloat, drop: CGFloat) {
        onClick = nil
        onDoubleClick = nil
        menu = nil
        toolTip = nil
        field.toolTip = nil
        layer?.backgroundColor = NSColor.clear.cgColor
        for view in extras { view.removeFromSuperview() }
        extras = []
        self.leading.constant = leading
        self.trailing.constant = -trailing
        centre.constant = drop
    }

    /// A stripe or a dot beside the text, gone again at the next reset.
    func addExtra(_ view: NSView) {
        addSubview(view)
        extras.append(view)
    }
}

/// Draws its own selection band. AppKit's emphasised highlight rewrites the
/// attributes of every label in the row, which undoes the fonts and colours the
/// cells set for themselves.
final class SessionRowView: NSTableRowView {
    /// Set on the first finished row, to mark where the live sessions end.
    static let identifier = NSUserInterfaceItemIdentifier("session-row")
    var drawsBoundary = false
    /// Extra height on that row, so the line sits in clear space.
    static let boundaryPadding: CGFloat = 26
    /// Set on a finished row from a different day than the one above it.
    var startsDay = false
    /// Set on the first live session another agent launched: draws the group's heading above it.
    var agentHeading = false
    /// Extra height on that row, which holds the heading.
    static let headingPadding: CGFloat = 24
    static let headingText = "Agent-launched"

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if startsDay {
            // Faint and dashed, so it reads as a date and never as the boundary.
            let line = NSBezierPath()
            line.move(to: NSPoint(x: 12, y: 0.5))
            line.line(to: NSPoint(x: bounds.width - 12, y: 0.5))
            line.lineWidth = 1
            line.setLineDash([3, 4], count: 2, phase: 0)
            NSColor(srgbRed: 0.42, green: 0.44, blue: 0.51, alpha: 0.35).setStroke()
            line.stroke()
        }
        if agentHeading {
            // A small caps label in the padding above the row's own content, left-aligned
            // with the topic: a heading, not a session.
            let label = NSAttributedString(string: Self.headingText.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor(srgbRed: 0.62, green: 0.64, blue: 0.71, alpha: 1),
                .kern: 0.8,
            ])
            let size = label.size()
            label.draw(at: NSPoint(x: 16, y: ((Self.headingPadding - size.height) / 2).rounded() + 2))
        }
        guard drawsBoundary else { return }
        NSColor(srgbRed: 0.42, green: 0.44, blue: 0.51, alpha: 0.9).setFill()
        // Centred in the padding: half the gap above the line, half below it,
        // before this row's own text.
        NSRect(x: 0, y: (Self.boundaryPadding / 2).rounded(), width: bounds.width, height: 1).fill()
    }

    override var isSelected: Bool {
        didSet { needsDisplay = true }
    }

    /// Under the mouse, 0 to 1; animated in and out.
    @objc dynamic var hover: CGFloat = 0 { didSet { needsDisplay = true } }
    /// A state change, 1 when it lands and fading to 0.
    @objc dynamic var pulse: CGFloat = 0 { didSet { needsDisplay = true } }
    var pulseColour = Palette.text

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == "hover" || key == "pulse" ? CABasicAnimation() : super.defaultAnimation(forKey: key)
    }

    /// Where hover, pulse and selection draw: inset from the table's edges and
    /// rounded, and on the boundary row only the part below the line.
    private var band: NSBezierPath {
        let top = (drawsBoundary ? Self.boundaryPadding : 0) + (agentHeading ? Self.headingPadding : 0)
        let rect = NSRect(x: 4, y: top + 1, width: bounds.width - 8, height: bounds.height - top - 2)
        return NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
    }

    /// The keyboard's place in the table. A 6% wash measured 1.17:1 against the
    /// background, which is no indicator at all; the bar on the leading edge
    /// carries the contrast and the wash carries the row. Hover is a lighter
    /// wash with no bar, so the two never read as the same thing.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let band = self.band
        if pulse > 0 {
            pulseColour.withAlphaComponent(0.16 * pulse).setFill()
            band.fill()
        }
        let wash = (isSelected ? 0.10 : 0) + 0.04 * hover
        if wash > 0 {
            NSColor(srgbRed: 1, green: 1, blue: 1, alpha: wash).setFill()
            band.fill()
        }
        guard isSelected else { return }
        // The bar follows the band's rounded corners rather than poking out.
        NSGraphicsContext.saveGraphicsState()
        band.addClip()
        Palette.text.withAlphaComponent(0.8).setFill()
        NSRect(x: band.bounds.minX, y: band.bounds.minY, width: 3, height: band.bounds.height).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// A tag's colour as a swatch to click: ringed when it is the one in use.
func colourSwatch(_ color: NSColor, ringed: Bool) -> NSImage {
    NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        color.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 3, dy: 3)).fill()
        if ringed {
            Palette.text.setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
            ring.lineWidth = 1.5
            ring.stroke()
        }
        return true
    }
}

/// A line of feedback that takes no room while it is empty.
final class StatusLabel: NSTextField {
    override var stringValue: String { didSet { isHidden = stringValue.isEmpty; changed?() } }
    /// Told after every new value, so the strip it sits in can show or go.
    var changed: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isEditable = false
        isBordered = false
        drawsBackground = false
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}

/// `clo`, found on the PATH the other CLIs get (`scriptProcess`): nil when it
/// is not installed. Logged once per run, as a missing cc-statusline.js is.
let cloPath: String? = {
    let path = scriptProcess(URL(fileURLWithPath: "/usr/bin/true"), []).environment?["PATH"] ?? ""
    for dir in path.split(separator: ":") {
        let candidate = String(dir) + "/clo"
        if fm.isExecutableFile(atPath: candidate) { return candidate }
    }
    log("clo not on PATH")
    Reporter.event("clo-missing", severity: .warn)
    return nil
}()

/// Single-quotes a word for the shell, so a folder or a first message with
/// quotes, spaces or `$` reaches `clo` as one argument.
func shellQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

struct CloMenuError: Error {
    /// A sentence for the sheet.
    let message: String
}

/// What `clo --menu-json` prints: the model menu, the last model picked, and
/// each model's remembered effort.
struct CloMenu: Decodable {
    struct Model: Decodable {
        let value: String
        let label: String
    }
    let models: [Model]
    let last: String?
    let effort: [String: String]?

    /// The models smallest to largest, as clo's number shortcuts run (1 Haiku, 2 Sonnet,
    /// 3 Opus, 4 Fable): by the family word in a model's value or label, a model of no
    /// known family last, the rest keeping the order clo gave them.
    func ordered() -> CloMenu {
        let families = ["haiku", "sonnet", "opus", "fable"]
        func rank(_ model: Model) -> Int {
            let text = (model.value + " " + model.label).lowercased()
            return families.firstIndex { text.contains($0) } ?? families.count
        }
        let sorted = models.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
        return CloMenu(models: sorted.map(\.element), last: last, effort: effort)
    }

    /// Runs `clo --menu-json`. Blocks; call it off the main thread. The error
    /// is a sentence for the sheet.
    static func load() -> Result<CloMenu, CloMenuError> {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = ["clo", "--menu-json"]
        task.environment = scriptProcess(URL(fileURLWithPath: "/usr/bin/true"), []).environment
        let out = Pipe()
        let err = Pipe()
        task.standardOutput = out
        task.standardError = err
        task.standardInput = FileHandle.nullDevice
        do { try task.run() } catch {
            log("clo --menu-json: \(error.localizedDescription)")
            return .failure(CloMenuError(message: "clo did not start: \(error.localizedDescription)"))
        }
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        let message = String(decoding: (try? err.fileHandleForReading.readToEnd()) ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            log("clo --menu-json exited \(task.terminationStatus): \(message)")
            return .failure(CloMenuError(message: "clo --menu-json failed (exit \(task.terminationStatus)). \(message)"))
        }
        guard let menu = try? JSONDecoder().decode(CloMenu.self, from: data), !menu.models.isEmpty else {
            log("clo --menu-json: output not understood")
            return .failure(CloMenuError(message: "clo --menu-json printed something this app does not understand."))
        }
        return .success(menu)
    }
}

/// A key and the modifiers held with it: a system-wide shortcut, for New Session or
/// for showing the list. There is no default; it is whatever the owner recorded.
struct Shortcut: Codable, Equatable {
    var keyCode: Int
    /// Any of "control", "option", "shift", "command".
    var modifiers: [String]
    /// The key as typed, for showing it: "N", "Space", "F5".
    var label: String

    enum CodingKeys: String, CodingKey {
        case keyCode = "key_code"
        case modifiers
        case label
    }

    /// The modifiers as Carbon's hot key API takes them.
    var carbonModifiers: UInt32 {
        var flags: UInt32 = 0
        if modifiers.contains("control") { flags |= UInt32(controlKey) }
        if modifiers.contains("option") { flags |= UInt32(optionKey) }
        if modifiers.contains("shift") { flags |= UInt32(shiftKey) }
        if modifiers.contains("command") { flags |= UInt32(cmdKey) }
        return flags
    }

    /// Control, Option or Command: a shortcut without one would fire while typing.
    var hasStrongModifier: Bool { !modifiers.filter { $0 != "shift" }.isEmpty }

    /// `⌃⌥N`: the modifiers in the order macOS writes them, then the key.
    var display: String {
        let glyphs = [("control", "\u{2303}"), ("option", "\u{2325}"), ("shift", "\u{21E7}"), ("command", "\u{2318}")]
        return glyphs.filter { modifiers.contains($0.0) }.map(\.1).joined() + label
    }

    /// How a key is written when its character is not a letter or digit.
    private static let keyNames: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
        kVK_ForwardDelete: "Fn-Delete", kVK_LeftArrow: "\u{2190}", kVK_RightArrow: "\u{2192}",
        kVK_UpArrow: "\u{2191}", kVK_DownArrow: "\u{2193}", kVK_Home: "Home", kVK_End: "End",
        kVK_PageUp: "Page Up", kVK_PageDown: "Page Down",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    /// The shortcut a key event makes, or nil for a key with no name to show it by.
    init?(event: NSEvent) {
        let code = Int(event.keyCode)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let name = Self.keyNames[code] ?? event.charactersIgnoringModifiers?.uppercased() ?? ""
        guard !name.isEmpty, !name.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return nil }
        keyCode = code
        label = name
        modifiers = [
            flags.contains(.control) ? "control" : nil, flags.contains(.option) ? "option" : nil,
            flags.contains(.shift) ? "shift" : nil, flags.contains(.command) ? "command" : nil,
        ].compactMap { $0 }
    }
}

/// shortcut.json beside sounds.json: the global shortcuts, or none. A missing
/// or unreadable file means none; the app never invents one.
final class ShortcutStore {
    private struct File: Codable {
        /// New Session.
        var shortcut: Shortcut?
        /// Show or hide the sessions list.
        var listShortcut: Shortcut?
        /// A second shortcut for the same.
        var listShortcut2: Shortcut?

        enum CodingKeys: String, CodingKey {
            case shortcut
            case listShortcut = "list_shortcut"
            case listShortcut2 = "list_shortcut_2"
        }
    }

    private let url = supportDir.appendingPathComponent("shortcut.json")
    private(set) var current: Shortcut?
    private(set) var list: Shortcut?
    private(set) var list2: Shortcut?

    init() {
        if let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) {
            current = file.shortcut
            list = file.listShortcut
            list2 = file.listShortcut2
        }
    }

    func save(_ shortcut: Shortcut?) {
        current = shortcut
        write()
    }

    func saveList(_ shortcut: Shortcut?) {
        list = shortcut
        write()
    }

    func saveList2(_ shortcut: Shortcut?) {
        list2 = shortcut
        write()
    }

    private func write() {
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Atomic, like the other settings files.
        try? encoder.encode(File(shortcut: current, listShortcut: list, listShortcut2: list2)).write(to: url, options: .atomic)
    }
}

/// The system-wide hot key, through Carbon's RegisterEventHotKey: it needs no
/// Accessibility permission and works from any app.
final class GlobalHotKey {
    /// Called on the main queue when the shortcut is pressed.
    var onPress: (() -> Void)?
    private(set) var active: Shortcut?
    private var reference: EventHotKeyRef?
    private let id: UInt32
    /// Every hot key by its id: one Carbon handler serves them all.
    private static var instances: [UInt32: GlobalHotKey] = [:]
    private static var handlerInstalled = false

    init(id: UInt32) {
        self.id = id
        Self.instances[id] = self
        guard !Self.handlerInstalled else { return }
        Self.handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                var pressed = EventHotKeyID()
                GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                DispatchQueue.main.async { GlobalHotKey.instances[pressed.id]?.onPress?() }
                return noErr
            }, 1, &spec, nil, nil)
    }

    /// Makes `shortcut` the hot key, or none with nil. Returns why it could not be,
    /// and then the previous one stays.
    func set(_ shortcut: Shortcut?) -> String? {
        let previous = active
        unregister()
        guard let shortcut = shortcut else { return nil }
        if let error = register(shortcut) {
            if let previous = previous { _ = register(previous) }
            return error
        }
        return nil
    }

    private func register(_ shortcut: Shortcut) -> String? {
        var made: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4343_5353), id: id)
        let status = RegisterEventHotKey(
            UInt32(shortcut.keyCode), shortcut.carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &made)
        guard status == noErr, let made = made else {
            return status == OSStatus(eventHotKeyExistsErr)
                ? "\(shortcut.display) is already taken by another app."
                : "macOS refused \(shortcut.display) (error \(status))."
        }
        reference = made
        active = shortcut
        return nil
    }

    private func unregister() {
        if let reference = reference { UnregisterEventHotKey(reference) }
        reference = nil
        active = nil
    }
}

/// A button that records the next key combination typed while it is armed.
final class ShortcutRecorder: NSButton {
    /// A recorded combination; returns why it was refused, or nil.
    var onRecord: ((Shortcut) -> String?)?
    /// Said inline in the window: a refusal, or nothing.
    var onMessage: ((String) -> Void)?
    private var recording = false
    var shortcut: Shortcut? { didSet { drawTitle() } }

    override var acceptsFirstResponder: Bool { true }

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(arm)
        drawTitle()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func drawTitle() {
        title = recording ? "Type the new combination\u{2026}" : shortcut?.display ?? "Unset"
    }

    @objc private func arm() {
        recording = true
        window?.makeFirstResponder(self)
        drawTitle()
    }

    override func resignFirstResponder() -> Bool {
        recording = false
        drawTitle()
        return super.resignFirstResponder()
    }

    /// While armed, every combination is the recorder's, even ones a menu would take.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording else { return super.performKeyEquivalent(with: event) }
        record(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if recording { record(event) } else { super.keyDown(with: event) }
    }

    private func record(_ event: NSEvent) {
        if Int(event.keyCode) == kVK_Escape {
            recording = false
            drawTitle()
            return
        }
        guard let combination = Shortcut(event: event), combination.hasStrongModifier else {
            onMessage?("Hold Control, Option or Command with the key.")
            return
        }
        recording = false
        if let refusal = onRecord?(combination) {
            onMessage?(refusal)
        } else {
            onMessage?("")
        }
        drawTitle()
    }
}

/// New Session Shortcut: the window where the global shortcut is recorded,
/// cleared, and its refusal shown. Nothing is set until something is recorded.
/// Usage, from the Tools menu or a click on the quota bar: what the account's
/// usage endpoint says beyond the three quotas drawn there — Fable's share of the
/// week, credit grants, the monthly spend cap and where the week went. A titled
/// window, not a popover, so the capture script can read it.
/// What the Usage window reads from, one section each.
enum UsageSource: Int, Hashable {
    case claude, console
}

final class UsageWindow: NSWindowController {
    /// Replaced on every update: NSGridView refuses to remove a row that holds merged cells.
    fileprivate var grid = NSGridView()
    /// Holds the grid in a scroll view, so a window kept to the screen's height still reaches every row.
    fileprivate let page = FlippedView()
    /// Runs the queries for these sources and calls back when done; set by the app.
    var onQuery: ((Set<UsageSource>, @escaping () -> Void) -> Void)?
    private var querying: Set<UsageSource> = []
    private var shownUsage: UsageSummary?
    private var shownWeekly: FableQuota?
    /// Seconds an automatic query waits after the last one: the script's REFRESH_MS and
    /// API_CREDIT_REFRESH_MS, said in the window's "next automatic query".
    private static let claudeEvery: Double = 5 * 60
    private static let consoleEvery: Double = 30 * 60

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Usage"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        guard let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = Palette.background.cgColor
        let scroll = NSScrollView(frame: content.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.documentView = page
        page.appearance = NSAppearance(named: .darkAqua)
        page.wantsLayer = true
        page.layer?.backgroundColor = Palette.background.cgColor
        content.addSubview(scroll)
        update(nil)
    }

    private func installFreshGrid() {
        grid.removeFromSuperview()
        grid = NSGridView()
        grid.rowSpacing = 6
        grid.columnSpacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: page.topAnchor, constant: 18),
            grid.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: 18),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func money(_ dollars: Double?) -> String {
        guard let d = dollars else { return "—" }
        return String(format: "$%.2f", d)
    }

    private func label(_ text: String, _ colour: NSColor = Palette.text, size: CGFloat = 12, weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        field.textColor = colour
        return field
    }

    /// `limit` bars take the quota thresholds' yellow and red; a share of the week is
    /// statistics, not a limit, and stays neutral however high it is.
    private func bar(_ percent: Double, limit: Bool = true) -> BarView {
        let view = BarView()
        view.fraction = max(0, min(1, percent / 100))
        view.colour = limit ? Palette.threshold(percent) : Palette.text
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: 120).isActive = true
        view.heightAnchor.constraint(equalToConstant: 12).isActive = true
        return view
    }

    private func heading(_ text: String) {
        if grid.numberOfRows > 0 { grid.addRow(with: [label(" ", size: 6)]) }
        grid.addRow(with: [label(text, Palette.dim, size: 11)])
    }

    /// One row: name, a bar, and the reading in words. A nil bar leaves the cell empty.
    private func row(_ name: String, bar percent: Double?, limit: Bool = true, _ reading: String, _ note: String = "") {
        grid.addRow(with: [
            label(name, Palette.dim, size: 11),
            percent.map { bar($0, limit: limit) } ?? NSView(),
            label(reading, weight: .medium),
            label(note, Palette.dim, size: 11),
        ])
    }

    /// When the monthly cap resets, in local time.
    private func nextMonthStart() -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US")
        format.setLocalizedDateFormatFromTemplate("EEEMMMd jm")
        return format.string(from: spendMonthUTC().end)
    }

    /// Why extra spending can or cannot happen, in a sentence: the toggle and the
    /// balance are two facts, and an empty balance is not the same as switched off.
    private func spendNote(_ spend: SpendCap) -> String {
        if spend.enabled == true { return "on" }
        if spend.user_disabled == true { return "switched off" }
        switch spend.disabled_reason {
        case "out_of_credits": return "no credits bought, so nothing can be spent"
        case let reason?: return "off: \(reason.replacingOccurrences(of: "_", with: " "))"
        case nil: return "off"
        }
    }

    private func button(_ title: String, _ action: Selector, enabled: Bool = true) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = NSFont.systemFont(ofSize: 11)
        b.isEnabled = enabled
        return b
    }

    @objc private func queryClaude() { query([.claude]) }
    @objc private func queryConsole() { query([.console]) }
    @objc private func queryAll() { query([.claude, .console]) }

    private func query(_ sources: Set<UsageSource>) {
        let fresh = sources.subtracting(querying)
        guard !fresh.isEmpty, let run = onQuery else { return }
        querying.formUnion(fresh)
        redraw()
        run(fresh) { [weak self] in
            guard let self = self else { return }
            self.querying.subtract(fresh)
            self.redraw()
        }
    }

    private func redraw() { update(shownUsage, weekly: shownWeekly) }

    /// A row spanning the window's columns, with an optional button in the last one.
    private func spanRow(_ view: NSView, button: NSButton? = nil) {
        if let button = button {
            let row = grid.addRow(with: [view, NSGridCell.emptyContentView, NSGridCell.emptyContentView, button])
            row.mergeCells(in: NSRange(location: 0, length: 3))
        } else {
            let row = grid.addRow(with: [view, NSGridCell.emptyContentView, NSGridCell.emptyContentView, NSGridCell.emptyContentView])
            row.mergeCells(in: NSRange(location: 0, length: 4))
        }
    }

    /// One data source's heading: its endpoint and a Query now button, then when it was last
    /// queried, how that went, and when the next automatic query runs.
    private func sourceHeader(_ title: String, endpoint: String, source: UsageSource, queriedAt: Double?,
                              error: String?, pausedUntil: Double?, every: Double, extra: String = "",
                              enabled: Bool = true) {
        if grid.numberOfRows > 0 { grid.addRow(with: [label(" ", size: 8)]) }
        let now = Date().timeIntervalSince1970 * 1000
        let busy = querying.contains(source)
        let action = source == .claude ? #selector(queryClaude) : #selector(queryConsole)
        spanRow(label("\(title)  ·  \(endpoint)", Palette.text, size: 11, weight: .semibold),
                button: button(busy ? "Querying…" : "Query now", action, enabled: enabled && !busy))
        var parts: [String] = []
        var colour = Palette.dim
        if let at = queriedAt {
            parts.append("queried \(ago(at)) ago")
            if let error = error { parts.append("failed: \(error)"); colour = Palette.yellow } else { parts.append("ok") }
            if let until = pausedUntil, until > now {
                parts.append("paused after a refusal until \(plainMoment(until))"); colour = Palette.yellow
            } else {
                let due = at + every * 1000
                parts.append(due <= now ? "next automatic query within 30s" : "next automatic query in \(until(due))")
            }
        } else {
            parts.append("never queried")
        }
        if !extra.isEmpty { parts.append(extra) }
        spanRow(label(parts.joined(separator: " · "), colour, size: 11))
    }

    /// The readings the pace chart draws; the self-test swaps in made-up weeks.
    var readings: () -> [QuotaPoint] = { QuotaPace.load() }
    /// The end of the one week the pace chart focuses on; nil shows every week the readings cover.
    var paceFocus: Double?
    /// The models the pace chart splits the weekly limit by, all of them until the owner unticks some; none
    /// draws the readings alone. Kept across launches.
    var paceModels: Set<PaceModel> = UserDefaults.standard.stringArray(forKey: "paceModels").map {
        Set($0.compactMap { PaceModel(rawValue: $0) })
    } ?? Set(PaceModel.allCases)
    /// The hourly per-model spend the split is priced from; the self-test swaps in made-up hours.
    var modelSpend: () -> ModelSpend? = { QuotaPace.loadModelSpend() }
    private var loadingModelSpend = false

    @objc private func togglePaceModel(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let model = PaceModel(rawValue: id) else { return }
        if sender.state == .on { paceModels.insert(model) } else { paceModels.remove(model) }
        UserDefaults.standard.set(paceModels.map { $0.rawValue }.sorted(), forKey: "paceModels")
        redraw()
    }

    /// The spend file is rebuilt in the background when a model is ticked and it is missing or older than the
    /// script's 30-minute gate; the window redraws when the file lands.
    private func refreshModelSpendIfNeeded(_ spend: ModelSpend?) {
        guard !loadingModelSpend, onQuery != nil else { return }
        let age = spend.map { Date().timeIntervalSince1970 * 1000 - $0.readAt } ?? .infinity
        guard age > 30 * 60 * 1000 else { return }
        loadingModelSpend = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            refreshPaceModelsOnce()
            DispatchQueue.main.async {
                self?.loadingModelSpend = false
                self?.redraw()
            }
        }
    }

    @objc private func pickPaceWeek(_ sender: NSPopUpButton) {
        paceFocus = (sender.selectedItem?.representedObject as? NSNumber)?.doubleValue
        redraw()
    }

    /// The week picker: every week, or one week to focus on, newest first.
    private func weekPicker(_ weeks: [QuotaPace.Week], now: Double) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = .small
        popup.font = NSFont.systemFont(ofSize: 11)
        popup.target = self
        popup.action = #selector(pickPaceWeek(_:))
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "MMM d"
        popup.addItem(withTitle: "All weeks")
        for week in weeks.reversed() {
            let title = "\(format.string(from: Date(timeIntervalSince1970: week.start / 1000))) – "
                + "\(format.string(from: Date(timeIntervalSince1970: week.end / 1000)))" + (week.end > now ? " (this week)" : "")
            popup.addItem(withTitle: title)
            popup.lastItem?.representedObject = NSNumber(value: week.end)
        }
        if let focus = paceFocus, let item = popup.itemArray.first(where: { ($0.representedObject as? NSNumber)?.doubleValue == focus }) {
            popup.select(item)
        }
        return popup
    }

    /// "Split by model" and one checkbox per family, each in its own colour, to tick any number of them;
    /// a share says how much of the weeks shown that model spent.
    private func modelBoxes(shares: [PaceModel: Double]) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 14
        stack.addArrangedSubview(label("Split by model", Palette.dim, size: 11))
        for model in PaceModel.allCases {
            let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(togglePaceModel(_:)))
            box.identifier = NSUserInterfaceItemIdentifier(model.rawValue)
            box.attributedTitle = NSAttributedString(
                string: model.title + (shares[model].map { String(format: " %.0f%%", $0) } ?? ""),
                attributes: [.foregroundColor: model.colour, .font: NSFont.systemFont(ofSize: 11)])
            box.state = paceModels.contains(model) ? .on : .off
            box.controlSize = .small
            stack.addArrangedSubview(box)
        }
        return stack
    }

    /// How fast the weekly limit has been filling, as a chart and a sentence about where it leads: every
    /// week the readings cover, or the one the owner focused on.
    private func paceSection(now: Double) {
        let all = readings()
        guard let current = QuotaPace.week(all, now: now), current.points.count > 1 else { return }
        let every = QuotaPace.weeks(all)
        let focused = paceFocus.flatMap { end in every.first { $0.end == end } }
        let weeks = focused.map { [$0] } ?? every
        let allWeeks = focused == nil
        if grid.numberOfRows > 0 { grid.addRow(with: [label(" ", size: 6)]) }
        spanRow(label(allWeeks ? "PACE, ALL WEEKS (points of the weekly limit per hour, and the percentage)"
                               : "PACE, ONE WEEK (points of the weekly limit per hour, and the percentage)", Palette.dim, size: 11),
                button: weekPicker(every, now: now))
        let spend = modelSpend()
        refreshModelSpendIfNeeded(spend)
        // Every model is estimated, so the shares and the hover box are over all of them; the boxes ticked
        // choose which are drawn.
        var splits: [QuotaPace.Split] = []
        var shares: [PaceModel: Double] = [:]
        var calibration: QuotaPace.Calibration?
        if let spend = spend,
            let found = QuotaPace.calibrate(spend.slices, week: current, now: now, fableUsed: shownUsage?.fable_share?.used)
        {
            calibration = found
            splits = weeks.map { QuotaPace.split($0, slices: spend.slices, models: PaceModel.allCases, calibration: found, now: now) }
            var points = Array(repeating: 0.0, count: PaceModel.allCases.count)
            for split in splits { if let last = split.cumulative.last { for k in points.indices { points[k] += last.values[k] } } }
            let total = points.reduce(0, +)
            if total > 0 { for (k, model) in PaceModel.allCases.enumerated() { shares[model] = points[k] / total * 100 } }
        }
        spanRow(modelBoxes(shares: shares))
        let chosen = PaceModel.allCases.filter { paceModels.contains($0) }
        let chart = PaceChartView(weeks: weeks, now: now, allWeeks: allWeeks, splits: splits, models: chosen)
        chart.onPickWeek = { [weak self] end in
            self?.paceFocus = end
            self?.redraw()
        }
        spanRow(chart)
        var parts: [String] = []
        if allWeeks {
            let peak = weeks.flatMap { week in QuotaPace.series(week, now: min(now, week.end)) }.max { $0.pace < $1.pace }
            parts.append("\(weeks.count) week\(weeks.count == 1 ? "" : "s") of readings")
            if let peak = peak { parts.append(String(format: "fastest %.1f points an hour, ", peak.pace) + plainMoment(peak.t)) }
            let resets = weeks.reduce(0) { $0 + $1.drops.count }
            parts.append("\(resets) reset\(resets == 1 ? "" : "s") pressed")
        } else if let week = focused, week.end <= now {
            let peak = QuotaPace.series(week, now: week.end).max { $0.pace < $1.pace }
            parts.append("reached \(Int((week.points.map { $0.percent }.max() ?? 0).rounded()))%")
            if let peak = peak { parts.append(String(format: "fastest %.1f points an hour, ", peak.pace) + plainMoment(peak.t)) }
            parts.append("\(week.drops.count) reset\(week.drops.count == 1 ? "" : "s") pressed")
        } else {
            parts.append(String(format: "%.1f points an hour over the last 6 h", QuotaPace.pace(current, at: now)))
            if let run = QuotaPace.projection(current, now: now) {
                if let out = run.runOut {
                    parts.append("at that pace 100% \(plainMoment(out)), in \(until(out)), before the reset")
                } else {
                    parts.append("at that pace \(Int(run.atReset.rounded()))% at the reset")
                }
            } else {
                parts.append("too slow to project")
            }
        }
        spanRow(label(parts.joined(separator: " · "), Palette.dim, size: 11))
        if let found = calibration {
            spanRow(label(String(format: "model split is an estimate: $%.0f of list-price spend fills the limit, ", found.cap)
                + (found.measured ? String(format: "Fable counts ×%.1f (from the account's Fable share)", found.fableWeight)
                                  : "Fable at its list price (the account's Fable share is not known)"), Palette.dim, size: 10))
        } else {
            spanRow(label(spend == nil ? "model split: reading the transcripts…" : "model split: not enough spend this week to estimate", Palette.dim, size: 10))
        }
        let legend: String
        if !chosen.isEmpty, calibration != nil {
            legend = "colours: estimated points per model · white line: the real readings · orange: a reset pressed"
                + (allWeeks || (focused?.end ?? .infinity) <= now ? "" : " · dashed: at the current pace")
        } else if allWeeks {
            legend = "blue: pace · line below: weekly percentage, a week from the left tick to the next · orange: a reset pressed"
        } else {
            legend = "blue: pace · white: weekly percentage · dashed: at the current pace · orange: a reset pressed"
        }
        spanRow(label(legend + " · hover for the numbers" + (allWeeks ? ", click a week to focus on it" : ""), Palette.dim, size: 10))
    }

    func update(_ usage: UsageSummary?, weekly: FableQuota? = nil) {
        shownUsage = usage
        shownWeekly = weekly
        installFreshGrid()
        spanRow(label("Usage by data source", Palette.dim, size: 11),
                button: button(querying.isEmpty ? "Query all" : "Querying…", #selector(queryAll), enabled: querying.isEmpty))

        sourceHeader("CLAUDE ACCOUNT", endpoint: "GET /api/oauth/usage", source: .claude,
                     queriedAt: usage?.read_at, error: usage?.error, pausedUntil: usage?.retry_after_at,
                     every: Self.claudeEvery)
        if let week = weekly, let percent = week.percent {
            let now = Date().timeIntervalSince1970 * 1000
            // A reading past its reset describes the week before: the new one starts empty.
            let current = (week.resets_at ?? now + 1) < now ? 0 : percent
            heading("WEEKLY LIMIT (all products)")
            row("this week", bar: current, "\(Int(current.rounded()))% used",
                week.resets_at.map { "resets \(plainMoment($0))" } ?? "")
        }
        paceSection(now: Date().timeIntervalSince1970 * 1000)
        if let usage = usage {
            if let share = usage.fable_share {
                heading("FABLE (inside the weekly limit)")
                row("Fable's part", bar: share.allowance > 0 ? share.used / share.allowance * 100 : nil,
                    "\(Int(share.used.rounded()))% of the \(Int(share.allowance.rounded()))% it may use", "")
            }
            if let credits = usage.credits, !credits.isEmpty {
                heading("CLOUD CREDIT (Claude Code on the web)")
                for grant in credits {
                    let used = grant.limit > 0 ? (grant.used ?? 0) / grant.limit * 100 : 0
                    row("left", bar: used,
                        "\(money(grant.remaining)) of \(money(grant.limit)) left",
                        grant.expires_at.map { "expires \(plainMoment($0))" } ?? "no expiry")
                }
            }
            if let spend = usage.spend, let limit = spend.limit {
                heading("EXTRA SPENDING (only after the weekly limit is hit)")
                let used = spend.used ?? 0
                row("this month", bar: limit > 0 ? used / limit * 100 : nil, "\(money(used)) of the \(money(limit)) cap",
                    "\(spendNote(spend)) · resets \(nextMonthStart())")
            }
            if let surfaces = usage.surfaces, !surfaces.isEmpty {
                heading("WHERE THIS WEEK WENT (share of what was used)")
                for surface in surfaces { row(surface.name, bar: surface.percent, limit: false, "\(Int(surface.percent.rounded()))%") }
            }
        } else {
            grid.addRow(with: [label("No usage reading yet.", Palette.dim)])
        }

        let credit = ApiCredit.load()
        sourceHeader("CONSOLE", endpoint: "GET /v1/organizations/analytics/cost", source: .console,
                     queriedAt: credit?.fetched_at, error: credit?.error, pausedUntil: nil, every: Self.consoleEvery,
                     extra: credit == nil ? "not set up: run scripts/set-api-credit.zsh"
                         : (credit?.data_refreshed_at.map { "report data up to \(ago($0)) ago" } ?? ""),
                     enabled: credit != nil)
        if let credit = credit {
            heading("API CREDIT (API, Agent SDK, Managed Agents)")
            let expired = (credit.expires_at ?? .infinity) < Date().timeIntervalSince1970 * 1000
            if let remaining = credit.remaining, let grant = credit.grant, let spent = credit.spent {
                row("left (estimate)", bar: grant > 0 ? spent / grant * 100 : nil,
                    "\(money(remaining)) of \(money(grant)) left",
                    credit.expires_at.map {
                        (expired ? "expired \(plainMoment($0))" : "expires \(plainMoment($0))")
                            + (credit.assumed == true ? " (renewal assumed)" : "")
                    } ?? "")
                row("spent since the grant", bar: nil, money(spent), "")
            }
        }
        heading("")
        window?.layoutIfNeeded()
        if let window = window {
            let size = NSSize(width: max(420, grid.fittingSize.width + 36), height: grid.fittingSize.height + 36)
            page.setFrameSize(size)
            // As tall as the content, but never taller than the screen it is on.
            let room = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? .infinity
            let shown = NSSize(width: size.width, height: min(size.height, room - 60))
            if window.contentView?.frame.size != shown { window.setContentSize(shown) }
        }
    }

    /// The window over a fixture reading, for the self-test: it must decode, draw every
    /// section and fit its content. `CC_SESSIONS_USAGE_PNG=<path>` also saves the picture,
    /// which is how the layout is read without opening the app.
    static func selfTestProblems() -> [String] {
        let json = """
            {"read_at": \(Date().timeIntervalSince1970 * 1000 - 90000), "error": null,
             "credits": [{"limit": 250, "used": 62.5, "remaining": 187.5, "expires_at": \(Date().timeIntervalSince1970 * 1000 + 3 * 86400000)}],
             "spend": {"used": 0, "limit": 60, "enabled": false, "disabled_reason": "out_of_credits", "user_disabled": false},
             "surfaces": [{"name": "Claude Code", "percent": 92}, {"name": "Chats", "percent": 8}],
             "fable_share": {"used": 7, "allowance": 50}}
            """
        guard let usage = try? JSONDecoder().decode(UsageSummary.self, from: Data(json.utf8)) else {
            return ["usage fixture did not decode"]
        }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let credit = """
            {"grant": 200, "spent": 42.47, "remaining": 157.53, "expires_at": \(nowMs + 9 * 86400000),
             "data_refreshed_at": \(nowMs - 3 * 3600000), "fetched_at": \(nowMs), "error": null}
            """
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let creditFile = cacheDir.appendingPathComponent("api-credit.json")
        try? credit.write(to: creditFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: creditFile) }
        let window = UsageWindow()
        window.readings = { QuotaPace.fixture(now: nowMs, weeksBack: 3) }
        window.modelSpend = { ModelSpend(readAt: nowMs, slices: QuotaPace.fixtureSlices(now: nowMs, weeksBack: 3)) }
        if let models = ProcessInfo.processInfo.environment["CC_SESSIONS_USAGE_PACE_MODELS"] {
            window.paceModels = Set(models.split(separator: ",").compactMap { PaceModel(rawValue: String($0)) })
        }
        if ProcessInfo.processInfo.environment["CC_SESSIONS_USAGE_PACE_FOCUS"] == "current" {
            window.paceFocus = nowMs + 5 * 86400000
        }
        window.update(usage, weekly: FableQuota(percent: 1, resets_at: nowMs + 5 * 86400000, read_at: nil))
        var problems: [String] = QuotaPace.selfTestProblems()
        if window.grid.numberOfRows < 16 { problems.append("usage window drew \(window.grid.numberOfRows) rows, want 16 or more") }
        if window.window?.contentView != nil {
            let page = window.page
            page.layoutSubtreeIfNeeded()
            if window.grid.frame.maxX > page.bounds.maxX || window.grid.frame.minY < 0 {
                problems.append("usage window's content does not fit it")
            }
            if let path = ProcessInfo.processInfo.environment["CC_SESSIONS_USAGE_PNG"],
                let rep = page.bitmapImageRepForCachingDisplay(in: page.bounds)
            {
                page.cacheDisplay(in: page.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        window.update(nil)
        return problems
    }
}

// MARK: - Format problems

/// The Format Problems window: every expectation the status line or the app could not
/// meet (the red ! on each status line), in words, with when it began, how often, the
/// Claude Code version that brought it and what to do. Read-only text; the issues come
/// from health.json through the snapshot, the log tail from error.log.
final class HealthWindow: NSWindowController {
    private let text = NSTextView()

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Format Problems"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 260)
        super.init(window: window)
        guard let content = window.contentView else { return }
        let scroll = NSScrollView(frame: content.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = true
        text.backgroundColor = Palette.background
        text.textContainerInset = NSSize(width: 14, height: 12)
        text.frame = NSRect(origin: .zero, size: scroll.contentSize)
        text.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        content.addSubview(scroll)
        update([])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// What a problem means and whether the reader has anything to do. `action` is the
    /// verdict line, `needed` colours it, `meaning` says why.
    static func advice(_ issue: HealthIssue, now: Double = Date().timeIntervalSince1970 * 1000)
        -> (action: String, needed: Bool, meaning: String)
    {
        let hours = (now - issue.first_seen) / 3_600_000
        if issue.problem.contains("http 401") {
            let meaning = "The login token was refused. Claude Code renews it on its next API call and the "
                + "status line retries by itself."
            if hours >= 1 {
                return ("Yes: run /login in Claude Code. This has stood for over an hour, so the token is not renewing by itself.",
                    true, meaning)
            }
            return ("No, not yet. If it is still here in an hour, run /login in Claude Code.", false, meaning)
        }
        if issue.problem.contains("http 429") {
            return ("No. The usage endpoint asked for a pause; requests resume by themselves.", false,
                "Too many usage requests were made.")
        }
        if issue.problem.contains("network") {
            return ("No. The usage endpoint could not be reached; it is retried on the next refresh.", false,
                "A network failure, usually a dropped connection.")
        }
        return ("Nothing to do in Claude Code. The tool needs an update to read the new format: ask a session in this repo to fix it.",
            true,
            "Anthropic changed a format the tool reads, or a read failed. The matching segment may be missing or wrong until then; the example below shows what arrived.")
    }

    func update(_ issues: [HealthIssue]) {
        let body = NSFont.systemFont(ofSize: 12)
        let bold = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let out = NSMutableAttributedString()
        func add(_ string: String, _ font: NSFont, _ colour: NSColor) {
            out.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: colour]))
        }
        if issues.isEmpty {
            add("No format problems. The red ! is off on every status line.\n", bold, Palette.text)
        }
        for issue in issues {
            add("\(issue.problem)\n", bold, Palette.red)
            var facts = "Since \(clock(issue.first_seen))"
            if let last = issue.last_seen { facts += " · last seen \(clock(last))" }
            facts += " · seen \(issue.count)×"
            if let version = issue.version { facts += " · Claude Code \(version)" }
            add(facts + "\n", body, Palette.dim)
            add("Check: \(issue.key)\n", mono, Palette.dim)
            let advice = Self.advice(issue)
            add("\n" + advice.meaning + "\n", body, Palette.text)
            add("\nAction for you: ", bold, Palette.text)
            add(advice.action + "\n", bold, advice.needed ? Palette.yellow : Palette.dim)
            if let example = issue.example, !example.isEmpty {
                add("\nExample received:\n\(example)\n", mono, Palette.dim)
            }
            add("\nCleared by the next pass that works.\n\n", body, Palette.dim)
        }
        add("Recent log (error.log)\n", bold, Palette.text)
        let log = (try? String(contentsOf: cacheDir.appendingPathComponent("error.log"), encoding: .utf8)) ?? ""
        let tail = log.split(separator: "\n").suffix(12).joined(separator: "\n")
        add((tail.isEmpty ? "empty" : tail) + "\n", mono, Palette.dim)
        text.textStorage?.setAttributedString(out)
    }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// The window over a fixture issue, for the self-test: it must decode and draw the
    /// problem. `CC_SESSIONS_HEALTH_PNG=<path>` saves the picture so the layout can be read.
    static func selfTestProblems() -> [String] {
        let json = """
            [{"key": "usage/response", "problem": "usage endpoint rejected the login token: auth: http 401, token expired or not yet renewed by Claude Code",
              "version": null, "first_seen": \(Date().timeIntervalSince1970 * 1000 - 3600000),
              "last_seen": \(Date().timeIntervalSince1970 * 1000), "count": 2, "example": null}]
            """
        guard let issues = try? JSONDecoder().decode([HealthIssue].self, from: Data(json.utf8)) else {
            return ["health fixture did not decode"]
        }
        let window = HealthWindow()
        window.update(issues)
        var problems: [String] = []
        if !(window.text.string.contains("Action for you")) { problems.append("health window drew no action line") }
        if let content = window.window?.contentView {
            content.layoutSubtreeIfNeeded()
            if let path = ProcessInfo.processInfo.environment["CC_SESSIONS_HEALTH_PNG"],
                let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds)
            {
                content.cacheDisplay(in: content.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        return problems
    }
}

// MARK: - Leaderboard

/// The weekly cap, in list-price dollars, that the quota readings imply: dollars spent between two
/// readings per point gained.
struct LeaderboardCap: Decodable {
    let dollars: Double
    let points: Double
    let pairs: Int
}

struct LeaderboardSession: Decodable {
    let project: String
    let session: String
    let title: String?
    let first: String?
    let last: String?
    let requests: Int?
    let cost: Double?
    let sub: Double?
    let model: String?
}

struct LeaderboardFolder: Decodable {
    let project: String
    let sessions: Int?
    let first: String?
    let last: String?
    let requests: Int?
    let cost: Double?
    let sub: Double?
}

/// One quota day of spend: the 24 hours from `from` to `to`, and what each model cost inside them.
struct LeaderboardDay: Decodable {
    let from: String?
    let to: String?
    let cost: Double?
    let models: [String: Double]?
}

/// One window of time: `since` and `until` in ms (the quota's week; nil `until` while it is still
/// open, nil `since` for all time) and the earliest and latest message inside it.
/// One tool's headless `claude -p` calls inside a view, from the shared spend ledger.
struct LeaderboardHeadless: Decodable {
    let tool: String
    let repo: String?
    let calls: Int?
    let failed: Int?
    let cost: Double?
    let model: String?
    let last: String?
}

struct LeaderboardView: Decodable {
    let since: Double?
    let until: Double?
    let first: String?
    let last: String?
    let total: Double?
    let sub: Double?
    let daily: [LeaderboardDay]?
    let sessions: [LeaderboardSession]?
    let folders: [LeaderboardFolder]?
    /// Absent in a file written before the ledger existed.
    let headless: [LeaderboardHeadless]?
    let headless_total: Double?
    let headless_calls: Int?
}

/// `leaderboard.json`, written by `cc-statusline.js refresh-leaderboard`: the views are `week`,
/// `last_week` and `all`; the cap belongs to the current week.
struct LeaderboardFile: Decodable {
    let read_at: Double?
    let error: String?
    let readings: Int?
    let cap: LeaderboardCap?
    let views: [String: LeaderboardView]?
}

/// What every table cell is built from. A view returned from `viewFor` on its own fills the row,
/// and a label in it draws at the row's top; held here the content sits on the row's middle line.
/// `textCellProblems` fails the self-test for a table that returns a bare label.
final class CentredCell: NSView {
    let content: NSView

    init(_ content: NSView, leading: CGFloat = 4, trailing: CGFloat = 4) {
        self.content = content
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leading),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -trailing),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("CentredCell is built in code") }
}

/// The two ways a row's text goes off-centre that a view check can see: a bare label returned as the
/// cell, and a held label whose middle is not the cell's. `inkProblems` covers what these cannot.
func textCellProblems(_ table: NSTableView, name: String) -> [String] {
    table.layoutSubtreeIfNeeded()
    var problems: [String] = []
    for row in 0..<table.numberOfRows {
        for column in 0..<table.numberOfColumns {
            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) else { continue }
            let id = table.tableColumns[column].identifier.rawValue
            if cell is NSTextField {
                problems.append("\(name) row \(row) column \(id) returns a bare label; wrap it in CentredCell")
            } else if let held = cell as? CentredCell {
                cell.layoutSubtreeIfNeeded()
                if abs(held.content.frame.midY - cell.bounds.midY) > 1 {
                    problems.append("\(name) row \(row) column \(id) content is off the cell's middle")
                }
                if let label = held.content as? NSTextField,
                    abs(label.frame.height - label.intrinsicContentSize.height) > 1
                {
                    problems.append("\(name) row \(row) column \(id) label is \(label.frame.height) pt tall, its text \(label.intrinsicContentSize.height)")
                }
            }
        }
    }
    return problems
}

/// Reads the picture of a table: for each row, the vertical middle of the text's ink in `column`
/// against the row's middle. `tolerance` is in points; correctly centred text sits a point or two
/// high because of its descent, a label drawn at the row's top sits several points high.
func inkProblems(_ table: NSTableView, column: Int, in content: NSView, rep: NSBitmapImageRep,
                 tolerance: CGFloat, name: String) -> [String] {
    var problems: [String] = []
    let scale = CGFloat(rep.pixelsHigh) / content.bounds.height
    let columnX = table.convert(table.rect(ofColumn: column), to: content)
    for row in 0..<table.numberOfRows {
        let rect = table.convert(table.rect(ofRow: row), to: content)
        let top = Int(((content.bounds.height - rect.maxY) * scale).rounded()) + 3
        let bottom = Int(((content.bounds.height - rect.minY) * scale).rounded()) - 3
        let left = Int((columnX.minX * scale).rounded()), right = Int((columnX.maxX * scale).rounded())
        guard top < bottom, right <= rep.pixelsWide, bottom <= rep.pixelsHigh,
            let ground = rep.colorAt(x: left + 1, y: top)?.usingColorSpace(.deviceRGB)
        else { continue }
        var first = Int.max, last = Int.min
        for y in top..<bottom {
            for x in stride(from: left + 2, to: right - 2, by: 1) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if abs(c.brightnessComponent - ground.brightnessComponent) > 0.25 {
                    first = min(first, y)
                    last = max(last, y)
                    break
                }
            }
        }
        guard first <= last else {
            problems.append("\(name) row \(row) shows no text in column \(column)")
            continue
        }
        let offset = (CGFloat(first + last) / 2 - CGFloat(top + bottom) / 2) / scale
        if abs(offset) > tolerance {
            problems.append(String(format: "%@ row %d text sits %.1f pt %@ the row's middle", name, row,
                                   abs(offset), offset < 0 ? "above" : "below"))
        }
    }
    return problems
}

/// $1,234 / $56 / $0.42: dollars with the precision that fits their size.
func moneyText(_ dollars: Double) -> String {
    if dollars >= 100 {
        let grouped = NumberFormatter()
        grouped.locale = Locale(identifier: "en_US")
        grouped.numberStyle = .decimal
        grouped.maximumFractionDigits = 0
        return "$" + (grouped.string(from: NSNumber(value: dollars)) ?? String(format: "%.0f", dollars))
    }
    if dollars >= 10 { return String(format: "$%.0f", dollars) }
    return String(format: "$%.2f", dollars)
}

/// The sessions or folders of one period, ranked by what they cost at list price.
/// One quota day of spend, split by model: the 24 hours from `start` to `end`, in ms.
struct DailySlice {
    let start: Double
    let end: Double
    let models: [(name: String, cost: Double)]
    var total: Double { models.reduce(0) { $0 + $1.cost } }
}

/// The leaderboard's Daily view: one stacked bar per quota day, and a dashed line at a seventh of
/// the weekly cap, which is what an even spend of the quota would cost a day.
final class DailyChartView: NSView {
    var days: [DailySlice] = [] {
        didSet {
            needsDisplay = true
            if let index = hovered, !days.indices.contains(index) { hovered = nil }
        }
    }
    var capLine: Double? { didSet { needsDisplay = true } }
    /// The day under the pointer, which draws a card listing what each model cost.
    private(set) var hovered: Int?
    private var hoverPoint = NSPoint.zero
    override var isFlipped: Bool { true }

    private static let families: [(key: String, colour: NSColor)] = [
        ("opus", Palette.orange), ("sonnet", Palette.blue), ("fable", Palette.yellow),
        ("haiku", NSColor(srgbRed: 0.553, green: 0.780, blue: 0.557, alpha: 1)),
    ]

    /// "claude-opus-5-5" is an opus; a model of no listed family ranks last, as "other".
    private static func rank(_ model: String) -> Int { families.firstIndex { model.contains($0.key) } ?? families.count }
    private static func colour(_ model: String) -> NSColor { families.first { model.contains($0.key) }?.colour ?? Palette.dim }

    private static let gutter = (left: CGFloat(60), right: CGFloat(16), top: CGFloat(34), bottom: CGFloat(30))
    private static let tipFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "EEE MMM d, HH:mm"
        return f
    }()

    private var plot: NSRect {
        let g = Self.gutter
        return NSRect(x: g.left, y: g.top, width: max(bounds.width - g.left - g.right, 1),
                      height: max(bounds.height - g.top - g.bottom, 1))
    }

    /// The top of the y axis and the gap between its gridlines: a round number just above the tallest bar.
    private var axis: (top: Double, step: Double) {
        let peak = max(days.map(\.total).max() ?? 0, capLine ?? 0, 1)
        let raw = peak / 5
        let magnitude = pow(10, floor(log10(raw)))
        let step = [1.0, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= raw } ?? raw
        return (step * ceil(peak / step), step)
    }

    private func slot(_ index: Int) -> NSRect {
        let width = plot.width / CGFloat(max(days.count, 1))
        return NSRect(x: plot.minX + CGFloat(index) * width, y: plot.minY, width: width, height: plot.height)
    }

    private func text(_ string: String, colour: NSColor = Palette.dim) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: colour,
        ])
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.background.setFill()
        bounds.fill()
        guard !days.isEmpty else {
            let note = text("No daily figures yet.")
            note.draw(at: NSPoint(x: bounds.midX - note.size().width / 2, y: bounds.midY - note.size().height / 2))
            return
        }
        let (peak, step) = axis
        func y(_ dollars: Double) -> CGFloat { plot.maxY - CGFloat(dollars / peak) * plot.height }
        var tick = 0.0
        while tick <= peak + step / 1000 {
            Palette.frame.withAlphaComponent(tick == 0 ? 1 : 0.45).setFill()
            NSRect(x: plot.minX, y: y(tick) - 0.5, width: plot.width, height: 1).fill()
            let label = text(tick == 0 ? "$0" : moneyText(tick))
            label.draw(at: NSPoint(x: plot.minX - 8 - label.size().width, y: y(tick) - label.size().height / 2))
            tick += step
        }

        let dayWidth = plot.width / CGFloat(days.count)
        let dateFormat = DateFormatter()
        dateFormat.locale = Locale(identifier: "en_US")
        dateFormat.dateFormat = days.count <= 8 ? "EEE d" : "MMM d"
        let every = max(1, Int(ceil(56 / dayWidth)))
        for (index, day) in days.enumerated() {
            let cell = slot(index)
            let width = min(cell.width * 0.7, 72)
            if hovered == index {
                Palette.frame.withAlphaComponent(0.3).setFill()
                NSRect(x: cell.minX, y: cell.minY, width: cell.width, height: cell.height + Self.gutter.bottom).fill()
            }
            var base = plot.maxY
            let stack = day.models.sorted { (Self.rank($0.name), -$0.cost) < (Self.rank($1.name), -$1.cost) }
            for (name, cost) in stack {
                let height = CGFloat(cost / peak) * plot.height
                guard height > 0 else { continue }
                Self.colour(name).setFill()
                NSRect(x: cell.midX - width / 2, y: base - height, width: width, height: max(height - 0.5, 0.5)).fill()
                base -= height
            }
            if cell.width >= 46 {
                let value = text(moneyText(day.total), colour: Palette.text)
                value.draw(at: NSPoint(x: cell.midX - value.size().width / 2, y: base - value.size().height - 3))
            }
            if index % every == 0 {
                let name = text(dateFormat.string(from: Date(timeIntervalSince1970: day.start / 1000)))
                name.draw(at: NSPoint(x: cell.midX - name.size().width / 2, y: plot.maxY + 8))
            }
        }

        if let line = capLine, line > 0 {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: plot.minX, y: y(line)))
            path.line(to: NSPoint(x: plot.maxX, y: y(line)))
            path.setLineDash([5, 4], count: 2, phase: 0)
            path.lineWidth = 1
            Palette.text.withAlphaComponent(0.7).setStroke()
            path.stroke()
        }

        var x = plot.minX
        let present = Set(days.flatMap { $0.models.map { Self.rank($0.name) } })
        for (rank, family) in (Self.families.map(\.key) + ["other"]).enumerated() where present.contains(rank) {
            (rank < Self.families.count ? Self.families[rank].colour : Palette.dim).setFill()
            NSRect(x: x, y: 11, width: 9, height: 9).fill()
            let name = text(family)
            name.draw(at: NSPoint(x: x + 14, y: 15 - name.size().height / 2))
            x += 14 + name.size().width + 16
        }
        if let line = capLine, line > 0 {
            let dash = NSBezierPath()
            dash.move(to: NSPoint(x: x, y: 15.5))
            dash.line(to: NSPoint(x: x + 16, y: 15.5))
            dash.setLineDash([4, 3], count: 2, phase: 0)
            Palette.text.withAlphaComponent(0.7).setStroke()
            dash.stroke()
            let name = text("weekly cap / 7 = \(moneyText(line))")
            name.draw(at: NSPoint(x: x + 22, y: 15 - name.size().height / 2))
        }
        if let index = hovered, days.indices.contains(index) { drawCard(for: index) }
    }

    /// What the hovered day cost: its start, the total, and each model's dollars and share.
    private func drawCard(for index: Int) {
        let day = days[index]
        let open = day.end > Date().timeIntervalSince1970 * 1000
        let start = Self.tipFormat.string(from: Date(timeIntervalSince1970: day.start / 1000))
        let header = text("\(start) · \(moneyText(day.total))\(open ? " so far" : "")", colour: Palette.text)
        let rows = day.models.filter { $0.cost > 0 }.sorted { $0.cost > $1.cost }
        let names = rows.map { text($0.name.replacingOccurrences(of: "claude-", with: "")) }
        let costs = rows.map { text(moneyText($0.cost), colour: Palette.text) }
        let shares = rows.map { text("\(Int(($0.cost / max(day.total, 0.01) * 100).rounded()))%") }
        func widest(_ strings: [NSAttributedString]) -> CGFloat { strings.map { $0.size().width }.max() ?? 0 }
        let pad: CGFloat = 10
        let lineHeight: CGFloat = 16
        let nameWidth = widest(names), costWidth = widest(costs), shareWidth = widest(shares)
        let width = max(header.size().width, 14 + nameWidth + 14 + costWidth + 12 + shareWidth) + pad * 2
        let height = pad * 2 + lineHeight * CGFloat(rows.count + 1) + 2
        var origin = NSPoint(x: hoverPoint.x + 16, y: hoverPoint.y + 12)
        if origin.x + width > bounds.maxX - 4 { origin.x = hoverPoint.x - 16 - width }
        origin.x = max(4, origin.x)
        origin.y = min(max(4, origin.y), bounds.maxY - height - 4)
        let card = NSRect(x: origin.x, y: origin.y, width: width, height: height)
        let shape = NSBezierPath(roundedRect: card, xRadius: 6, yRadius: 6)
        Palette.panel.setFill()
        shape.fill()
        Palette.frame.setStroke()
        shape.stroke()
        header.draw(at: NSPoint(x: card.minX + pad, y: card.minY + pad))
        for (row, model) in rows.enumerated() {
            let y = card.minY + pad + lineHeight * CGFloat(row + 1) + 2
            Self.colour(model.name).setFill()
            NSRect(x: card.minX + pad, y: y + 3, width: 9, height: 9).fill()
            names[row].draw(at: NSPoint(x: card.minX + pad + 14, y: y))
            let costRight = card.minX + pad + 14 + nameWidth + 14 + costWidth
            costs[row].draw(at: NSPoint(x: costRight - costs[row].size().width, y: y))
            shares[row].draw(at: NSPoint(x: card.maxX - pad - shares[row].size().width, y: y))
        }
    }

    /// The day under `point`, or none: a column of the plot, from its top down to the date labels.
    func hover(at point: NSPoint?) {
        var index: Int?
        if let p = point, !days.isEmpty, p.x >= plot.minX, p.x < plot.maxX, p.y >= plot.minY,
           p.y <= plot.maxY + Self.gutter.bottom {
            index = min(Int((p.x - plot.minX) / (plot.width / CGFloat(days.count))), days.count - 1)
        }
        if let p = point { hoverPoint = p }
        hovered = index
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }

    override func mouseEntered(with event: NSEvent) { hover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseMoved(with event: NSEvent) { hover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { hover(at: nil) }
}

final class LeaderboardWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    /// One table row, a session or a folder.
    struct Row {
        let id: String
        let name: String
        let tip: String
        let folder: String
        let count: Int
        let cost: Double
        let subShare: Double
        let requests: Int
        let model: String
        let last: Double
        var headless = false
    }

    static let periods = [("week", "This week"), ("last_week", "Last week"), ("all", "All time")]
    private static let sessionColumns: [(key: String, title: String, width: CGFloat, right: Bool)] = [
        ("rank", "#", 36, true), ("name", "Session", 270, false), ("folder", "Folder", 110, false),
        ("cost", "Spend", 70, true), ("share", "Share", 100, false), ("sub", "Sub-agents", 84, true),
        ("requests", "Requests", 70, true), ("model", "Model", 90, false), ("last", "Last active", 100, false),
    ]
    private static let folderColumns: [(key: String, title: String, width: CGFloat, right: Bool)] = [
        ("rank", "#", 36, true), ("name", "Folder", 300, false), ("count", "Sessions", 76, true),
        ("cost", "Spend", 70, true), ("share", "Share", 120, false), ("sub", "Sub-agents", 84, true),
        ("requests", "Requests", 76, true), ("last", "Last active", 100, false),
    ]

    private let table = NSTableView()
    private let search = NSSearchField()
    private let kind = NSSegmentedControl(labels: ["Sessions", "Folders", "Daily"], trackingMode: .selectOne, target: nil, action: nil)
    private let chart = DailyChartView()
    private let scroll = NSScrollView()
    private let period = NSSegmentedControl(
        labels: LeaderboardWindow.periods.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
    private let summary = NSTextField(labelWithString: "")
    private let footer = NSTextField(wrappingLabelWithString: "")
    private var file: LeaderboardFile?
    private let fixture: LeaderboardFile?
    private var all: [Row] = []
    private var shown: [Row] = []
    private var topCost = 1.0
    private var showingFolders: Bool { kind.selectedSegment == 1 }
    private var showingDaily: Bool { kind.selectedSegment == 2 }
    private var periodKey: String { LeaderboardWindow.periods[max(0, period.selectedSegment)].0 }
    private var refreshTimer: Timer?
    private var building = false

    /// `fixture` stands in for the file in the self-test, which reads no Claude data.
    init(fixture: LeaderboardFile? = nil) {
        self.fixture = fixture
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Leaderboard"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 820, height: 360)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        build()
        reload()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func build() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = Palette.background.cgColor
        kind.selectedSegment = 0
        period.selectedSegment = 0
        for control in [kind, period] {
            control.target = self
            control.action = #selector(controlsChanged)
            control.segmentStyle = .rounded
        }
        search.placeholderString = "Search a name, folder or model"
        search.delegate = self
        summary.textColor = Palette.dim
        summary.font = NSFont.systemFont(ofSize: 12)
        summary.alignment = .right
        summary.lineBreakMode = .byTruncatingHead
        footer.textColor = Palette.dim
        footer.font = NSFont.systemFont(ofSize: 11)
        footer.maximumNumberOfLines = 3
        footer.preferredMaxLayoutWidth = 980

        table.dataSource = self
        table.delegate = self
        table.backgroundColor = Palette.background
        table.gridColor = Palette.frame
        table.gridStyleMask = [.solidHorizontalGridLineMask]
        table.usesAlternatingRowBackgroundColors = false
        table.rowHeight = 26
        table.intercellSpacing = NSSize(width: 6, height: 0)
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        buildColumns()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Palette.background
        scroll.borderType = .noBorder

        let top = NSStackView(views: [kind, period, search, summary])
        top.orientation = .horizontal
        top.spacing = 12
        top.alignment = .centerY
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        summary.setContentHuggingPriority(.defaultLow, for: .horizontal)
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chart.isHidden = true
        for view in [top, scroll, chart, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
            chart.topAnchor.constraint(equalTo: scroll.topAnchor),
            chart.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            chart.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            chart.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
    }

    /// The columns of the current kind; the sort resets to spend, biggest first.
    private func buildColumns() {
        for column in table.tableColumns { table.removeTableColumn(column) }
        let columns = showingFolders ? Self.folderColumns : Self.sessionColumns
        for (key, title, width, right) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title
            let header = PaddedHeaderCell(textCell: title)
            header.alignment = right ? .right : .left
            column.headerCell = header
            column.width = width
            column.minWidth = 36
            // The share bar is the spend again: only Spend carries the sort arrow.
            if key != "rank" && key != "share" { column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: false) }
            table.addTableColumn(column)
        }
        table.sortDescriptors = [NSSortDescriptor(key: "cost", ascending: false)]
    }

    @objc private func controlsChanged(_ sender: NSSegmentedControl) {
        if sender === kind { showKind() }
        reload()
    }

    /// The table for sessions and folders, the chart for days; the search box only filters the table.
    private func showKind() {
        if !showingDaily { buildColumns() }
        scroll.isHidden = showingDaily
        chart.isHidden = !showingDaily
        search.isEnabled = !showingDaily
    }

    func controlTextDidChange(_ obj: Notification) { filterAndSort() }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { filterAndSort() }

    /// Shows the window, then asks the script for a fresher reading; it is age- and lock-gated,
    /// so opening the window again and again costs no more than one rebuild per five minutes.
    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        reload()
        refresh()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard self?.window?.isVisible == true else { return }
            self?.refresh()
        }
    }

    private func refresh() {
        guard fixture == nil, !building else { return }
        building = true
        updateFooter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            refreshLeaderboardOnce()
            DispatchQueue.main.async {
                self?.building = false
                self?.reload()
            }
        }
    }

    /// Re-reads the file and redraws the rows of the chosen kind and period.
    func reload() {
        file = fixture ?? (try? Data(contentsOf: cacheDir.appendingPathComponent("leaderboard.json")))
            .flatMap { try? JSONDecoder().decode(LeaderboardFile.self, from: $0) }
        let view = file?.views?[periodKey]
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func millis(_ text: String?) -> Double {
            text.flatMap { stamp.date(from: $0) }.map { $0.timeIntervalSince1970 * 1000 } ?? 0
        }
        func share(_ sub: Double?, _ cost: Double?) -> Double {
            (cost ?? 0) > 0 ? (sub ?? 0) / (cost ?? 1) * 100 : 0
        }
        func folderName(_ project: String) -> String { project.replacingOccurrences(of: "dev-", with: "", options: .anchored) }
        if showingDaily {
            chart.days = (view?.daily ?? []).map { d in
                DailySlice(start: millis(d.from), end: millis(d.to),
                           models: (d.models ?? [:]).map { (name: $0.key, cost: $0.value) })
            }
            chart.capLine = file?.cap.map { $0.dollars / 7 }
            updateFooter()
            return
        }
        if showingFolders {
            all = (view?.folders ?? []).map { f in
                Row(id: f.project, name: folderName(f.project), tip: f.project, folder: "", count: f.sessions ?? 0,
                    cost: f.cost ?? 0, subShare: share(f.sub, f.cost), requests: f.requests ?? 0, model: "",
                    last: millis(f.last))
            } + headlessRows(view, folders: true, millis: millis)
        } else {
            all = (view?.sessions ?? []).map { s in
                let name = (s.title?.isEmpty == false ? s.title! : "(untitled) " + String(s.session.prefix(8)))
                return Row(id: s.session, name: name, tip: "\(name)\n\(s.session)", folder: folderName(s.project), count: 0,
                           cost: s.cost ?? 0, subShare: share(s.sub, s.cost), requests: s.requests ?? 0,
                           model: s.model ?? "", last: millis(s.last))
            } + headlessRows(view, folders: false, millis: millis)
        }
        topCost = max(all.map(\.cost).max() ?? 1, 0.01)
        filterAndSort()
    }

    /// One row per tool that made headless calls in the view, ranked with the sessions by spend.
    private func headlessRows(_ view: LeaderboardView?, folders: Bool, millis: (String?) -> Double) -> [Row] {
        (view?.headless ?? []).map { h in
            let calls = h.calls ?? 0
            let tip = "headless claude -p calls by \(h.tool): \(calls) calls, \(h.failed ?? 0) failed, "
                + "\(moneyText(h.cost ?? 0)) at Claude Code's reported cost"
            return Row(id: "headless:\(h.tool)", name: "\(h.tool) (headless)", tip: tip, folder: folders ? "" : (h.repo ?? ""),
                       count: calls, cost: h.cost ?? 0, subShare: 0, requests: calls, model: folders ? "" : (h.model ?? ""),
                       last: millis(h.last), headless: true)
        }
    }

    private func filterAndSort() {
        let term = search.stringValue.lowercased()
        var rows = all.filter { term.isEmpty || [$0.name, $0.folder, $0.model, $0.id].contains { $0.lowercased().contains(term) } }
        if let descriptor = table.sortDescriptors.first, let key = descriptor.key {
            func text(_ r: Row) -> String { key == "name" ? r.name : key == "folder" ? r.folder : r.model }
            func number(_ r: Row) -> Double {
                switch key {
                case "sub": return r.subShare
                case "requests": return Double(r.requests)
                case "count": return Double(r.count)
                case "last": return r.last
                default: return r.cost
                }
            }
            let isText = ["name", "folder", "model"].contains(key)
            // Stable, so ties keep the biggest spender first.
            rows = rows.enumerated().sorted { l, r in
                let result: ComparisonResult = isText
                    ? text(l.element).localizedStandardCompare(text(r.element))
                    : number(l.element) < number(r.element) ? .orderedAscending
                    : number(l.element) > number(r.element) ? .orderedDescending : .orderedSame
                if result == .orderedSame { return l.offset < r.offset }
                return (result == .orderedAscending) == descriptor.ascending
            }.map(\.element)
        }
        shown = rows
        table.reloadData()
        updateFooter()
    }

    /// 4,681 whatever the system's separators are: the figures read the same as the dollars.
    private static let grouped: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US")
        f.numberStyle = .decimal
        return f
    }()

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "MMM d HH:mm"
        return f
    }()

    private static func date(_ ms: Double) -> String { dateFormat.string(from: Date(timeIntervalSince1970: ms / 1000)) }

    private static func date(iso: String?) -> String? {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.flatMap { stamp.date(from: $0) }.map { dateFormat.string(from: $0) }
    }

    /// What the rows are, and how they were counted: the same note a Skill Tree table carries.
    private func updateFooter() {
        guard let file = file, let view = file.views?[periodKey], let total = view.total else {
            summary.stringValue = ""
            footer.stringValue = building ? "Building the leaderboard from the transcripts, about ten seconds…"
                : "No leaderboard yet. It is built from the transcripts when this window opens."
            return
        }
        let subShare = total > 0 ? Int(((view.sub ?? 0) / total * 100).rounded()) : 0
        // The footer says how the spend is counted (list price; headless calls at Claude Code's reported cost).
        summary.stringValue = "\(moneyText(total)) · \(subShare)% from sub-agents"
        if let headless = view.headless_total, headless > 0 { summary.stringValue += " · \(moneyText(headless)) headless" }
        let count = view.sessions?.count ?? 0
        let dayCount = view.daily?.count ?? 0
        var window = ""
        if let since = view.since {
            window = "the quota week from \(Self.date(since)) to \(view.until.map { Self.date($0) } ?? "now")"
        } else if let first = Self.date(iso: view.first), let last = Self.date(iso: view.last) {
            window = "all transcripts, from \(first) to \(last)"
        } else {
            window = "all transcripts"
        }
        var text = ""
        if showingDaily {
            text = "\(dayCount) quota day\(dayCount == 1 ? "" : "s") in \(window). "
            text += "A bar is the 24 hours from the weekly reset time, split by model, at list price\(periodKey == "last_week" ? "" : "; the last bar is still filling"). "
            text += "The dashed line is the weekly cap divided by seven, the cost of a day that spends the quota evenly."
        } else {
            text = "\(count) session\(count == 1 ? "" : "s") in \(window). "
            text += "Spend is list price per message by its model: cache writes at the one-hour or five-minute price each request records, cache reads at the model's read price, "
            text += "output counted twice for messages written before Claude Code 2.1.305, whose transcripts keep only a streaming snapshot of it. It is a ranking, not what the plan charges. "
            text += "Sub-agents = the share of a row's spend that came from the agents it spawned."
        }
        if let calls = view.headless_calls, calls > 0 {
            let tools = view.headless?.count ?? 0
            var counted = ["total"]
            if showingDaily { counted.append("Daily bars") }
            if periodKey == "week" { counted.append("cap") }
            let countedText = counted.count == 1 ? counted[0] : counted.dropLast().joined(separator: ", ") + " and " + counted.last!
            text += " Counted in the \(countedText): \(calls) headless call\(calls == 1 ? "" : "s") by \(tools) tool\(tools == 1 ? "" : "s") "
            text += "(\(moneyText(view.headless_total ?? 0)), Claude Code's own cost)."
        }
        if periodKey == "week" {
            if let cap = file.cap {
                text += " Weekly cap ~\(moneyText(cap.dollars)) from \(cap.pairs) pair\(cap.pairs == 1 ? "" : "s") of quota readings."
            } else {
                text += " Weekly cap: calibrating, it needs two quota readings 3 points apart (\(file.readings ?? 0) logged)."
            }
        }
        if let read = file.read_at {
            text += " Read \(ago(read)) ago."
            if building { text = "Refreshing: these figures are the snapshot read \(ago(read)) ago. " + text }
        }
        if let error = file.error { text += " Refresh failed: \(error)" }
        footer.stringValue = text
        footer.textColor = file.error == nil ? Palette.dim : Palette.yellow
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let key = tableColumn?.identifier.rawValue, row < shown.count else { return nil }
        let r = shown[row]
        if key == "share" {
            let bar = BarView()
            bar.fraction = r.cost / topCost
            bar.colour = Palette.text
            bar.heightAnchor.constraint(equalToConstant: 12).isActive = true
            return CentredCell(bar, leading: 4, trailing: 8)
        }
        let text: String
        var colour = Palette.text
        var right = false
        switch key {
        case "rank": text = String(row + 1); colour = Palette.dim; right = true
        case "name": text = r.name
        case "folder": text = r.folder; colour = Palette.dim
        case "count": text = r.headless ? "—" : String(r.count); right = true
        case "cost": text = moneyText(r.cost); right = true
        case "sub": text = r.headless ? "—" : "\(Int(r.subShare.rounded()))%"; colour = Palette.dim; right = true
        case "requests": text = Self.grouped.string(from: NSNumber(value: r.requests)) ?? String(r.requests); colour = Palette.dim; right = true
        case "model": text = r.model; colour = Palette.dim
        default: text = r.last > 0 ? ago(r.last) + " ago" : ""; colour = Palette.dim
        }
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: key == "cost" ? .medium : .regular)
        field.textColor = colour
        field.alignment = right ? .right : .left
        field.lineBreakMode = .byTruncatingTail
        field.toolTip = key == "name" ? r.tip : nil
        return CentredCell(field)
    }

    // MARK: Self-test

    /// The window over a fixture file, for the self-test: every kind and period must decode and draw
    /// rows. `CC_SESSIONS_LEADERBOARD_PNG=<path>` saves each picture, which is how the layout is read.
    static func selfTestProblems() -> [String] {
        let now = Date().timeIntervalSince1970 * 1000
        func iso(_ daysAgo: Double) -> String {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.string(from: Date(timeIntervalSinceNow: -daysAgo * 86400))
        }
        func session(_ id: String, _ title: String, _ cost: Double, _ sub: Double, _ model: String) -> String {
            "{\"project\": \"dev-fixture\", \"session\": \"\(id)-0000\", \"title\": \"\(title)\", \"first\": \"\(iso(3))\", \"last\": \"\(iso(1))\", \"requests\": 1200, \"cost\": \(cost), \"sub\": \(sub), \"model\": \"\(model)\"}"
        }
        func daily(_ count: Int) -> String {
            let slices = (0..<count).map { i -> String in
                let opus = 60 + Double((i * 37) % 90), sonnet = 20 + Double((i * 17) % 40), fable = Double((i * 11) % 25)
                let models = "\"claude-opus-5-5\": \(opus), \"claude-sonnet-5-5\": \(sonnet), \"claude-fable-5-1\": \(fable)"
                return "{\"from\": \"\(iso(Double(count - i)))\", \"to\": \"\(iso(Double(count - i - 1)))\", \"cost\": \(opus + sonnet + fable), \"models\": {\(models)}}"
            }
            return "[" + slices.joined(separator: ",") + "]"
        }
        func view(since: String, until: String, first: String, last: String, days: Int, withHeadless: Bool = true) -> String {
            let headless = withHeadless
                ? ", \"headless\": [{\"tool\": \"cc-statusline-topic\", \"repo\": \"cc-statusline\", \"calls\": 210, \"failed\": 2, \"cost\": 4.2, \"model\": \"haiku-5-5\", \"last\": \"\(last)\"}], \"headless_total\": 4.2, \"headless_calls\": 210"
                : ""
            return """
            {"since": \(since), "until": \(until), "first": "\(first)", "last": "\(last)", "total": 1911, "sub": 990,
             "daily": \(daily(days)),
             "sessions": [\(session("7386be92", "Fixture build", 449.7, 400.1, "opus-5-5")),
                          \(session("2370cc4b", "Character roster and variant generator", 315.1, 240.2, "sonnet-5-5")),
                          \(session("aaaaaaaa", "A third fixture", 90.5, 12, "fable-5-1"))],
             "folders": [{"project": "dev-fixture", "sessions": 13, "first": "\(first)", "last": "\(last)", "requests": 4000, "cost": 900.5, "sub": 700.3},
                         {"project": "dev-other", "sessions": 2, "first": "\(first)", "last": "\(last)", "requests": 40, "cost": 12.5, "sub": 1.3}]\(headless)}
            """
        }
        let json = """
            {"read_at": \(now - 90000), "error": null, "readings": 6, "cap": {"dollars": 3900, "points": 12, "pairs": 3},
             "views": {"week": \(view(since: String(now - 3 * 86400000), until: "null", first: iso(3), last: iso(0.1), days: 5)),
                       "last_week": \(view(since: String(now - 10 * 86400000), until: String(now - 3 * 86400000), first: iso(9), last: iso(4), days: 7)),
                       "all": \(view(since: "null", until: "null", first: iso(36), last: iso(0.1), days: 57))}}
            """
        guard let fixture = try? JSONDecoder().decode(LeaderboardFile.self, from: Data(json.utf8)) else {
            return ["leaderboard fixture did not decode"]
        }
        let board = LeaderboardWindow(fixture: fixture)
        var problems: [String] = []
        // A file written before the ledger existed still decodes and draws its three sessions.
        let old = """
            {"read_at": \(now), "views": {"week": {"since": \(now - 86400000), "until": null, "total": 5, "sub": 1, "daily": [],
             "sessions": [\(session("11111111", "Old file", 5, 1, "opus-5-5"))], "folders": []}}}
            """
        if let file = try? JSONDecoder().decode(LeaderboardFile.self, from: Data(old.utf8)) {
            let oldBoard = LeaderboardWindow(fixture: file)
            oldBoard.reload()
            if oldBoard.table.numberOfRows != 1 { problems.append("leaderboard without headless drew \(oldBoard.table.numberOfRows) rows, want 1") }
        } else {
            problems.append("a leaderboard file without headless did not decode")
        }
        for folders in [false, true] {
            for (key, _) in periods {
                board.kind.selectedSegment = folders ? 1 : 0
                board.showKind()
                board.period.selectedSegment = periods.firstIndex { $0.0 == key } ?? 0
                board.reload()
                let want = folders ? 3 : 4
                if board.table.numberOfRows != want {
                    problems.append("leaderboard \(folders ? "folders" : "sessions") \(key) drew \(board.table.numberOfRows) rows, want \(want)")
                }
                if board.footer.stringValue.isEmpty { problems.append("leaderboard \(key) has no footer") }
                if !board.footer.stringValue.contains("210 headless calls by 1 tool") { problems.append("leaderboard \(key) footer does not name the headless calls") }
                let name = "leaderboard \(folders ? "folders" : "sessions") \(key)"
                // A headless row has no sub-agent share: its cell is an em dash, never "0%".
                let nameColumn = board.table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
                let subColumn = board.table.column(withIdentifier: NSUserInterfaceItemIdentifier("sub"))
                if nameColumn >= 0, subColumn >= 0 {
                    for r in 0..<board.table.numberOfRows {
                        let label = (board.table.view(atColumn: nameColumn, row: r, makeIfNecessary: true) as? CentredCell)?.content as? NSTextField
                        guard label?.stringValue.hasSuffix("(headless)") == true else { continue }
                        let sub = ((board.table.view(atColumn: subColumn, row: r, makeIfNecessary: true) as? CentredCell)?.content as? NSTextField)?.stringValue
                        if sub != "—" { problems.append("leaderboard \(folders ? "folders" : "sessions") \(key) headless row shows \(sub ?? "nothing") under Sub-agents, want an em dash") }
                        // Nor does it have sessions: its calls are in the Requests column.
                        let countColumn = board.table.column(withIdentifier: NSUserInterfaceItemIdentifier("count"))
                        let count = countColumn < 0 ? nil : ((board.table.view(atColumn: countColumn, row: r, makeIfNecessary: true) as? CentredCell)?.content as? NSTextField)?.stringValue
                        if countColumn >= 0, count != "—" { problems.append("leaderboard \(folders ? "folders" : "sessions") \(key) headless row shows \(count ?? "nothing") under Sessions, want an em dash") }
                    }
                }
                problems += textCellProblems(board.table, name: name)
                if let content = board.window?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.layoutSubtreeIfNeeded()
                    content.cacheDisplay(in: content.bounds, to: rep)
                    // The Spend column holds digits only, so its ink has no descenders to pull it off the middle.
                    let spend = board.table.column(withIdentifier: NSUserInterfaceItemIdentifier("cost"))
                    if spend >= 0 {
                        problems += inkProblems(board.table, column: spend, in: content, rep: rep, tolerance: 3, name: name)
                    }
                    if let path = ProcessInfo.processInfo.environment["CC_SESSIONS_LEADERBOARD_PNG"] {
                        try? rep.representation(using: .png, properties: [:])?
                            .write(to: URL(fileURLWithPath: "\(path).\(folders ? "folders" : "sessions").\(key).png"))
                    }
                }
            }
        }
        board.kind.selectedSegment = 2
        board.showKind()
        for (key, _) in periods {
            board.period.selectedSegment = periods.firstIndex { $0.0 == key } ?? 0
            board.reload()
            let want = ["week": 5, "last_week": 7, "all": 57][key] ?? 0
            if board.chart.days.count != want {
                problems.append("leaderboard daily \(key) drew \(board.chart.days.count) days, want \(want)")
            }
            if board.chart.capLine == nil { problems.append("leaderboard daily \(key) has no cap line") }
            board.window?.contentView?.layoutSubtreeIfNeeded()
            // A pointer move over the last column reaches the chart as a real event and lights that day.
            let chart = board.chart
            let over = NSPoint(x: chart.bounds.maxX - 20, y: 150)
            if let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: chart.convert(over, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: board.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
                chart.mouseMoved(with: event)
            }
            if chart.hovered != want - 1 { problems.append("leaderboard daily \(key) hover found day \(String(describing: chart.hovered)), want \(want - 1)") }
            if let content = board.window?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds),
               let path = ProcessInfo.processInfo.environment["CC_SESSIONS_LEADERBOARD_PNG"] {
                content.layoutSubtreeIfNeeded()
                content.cacheDisplay(in: content.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: "\(path).daily.\(key).hover.png"))
            }
            chart.hover(at: NSPoint(x: 2, y: 2))
            if chart.hovered != nil { problems.append("leaderboard daily \(key) hover stays on a day outside the plot") }
            if board.footer.stringValue.isEmpty { problems.append("leaderboard daily \(key) has no footer") }
            if let content = board.window?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds),
               let path = ProcessInfo.processInfo.environment["CC_SESSIONS_LEADERBOARD_PNG"] {
                content.layoutSubtreeIfNeeded()
                content.cacheDisplay(in: content.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: "\(path).daily.\(key).png"))
            }
        }
        return problems
    }
}

final class ShortcutWindow: NSWindowController {
    /// One recordable shortcut: what it is called, what it is now, and how it is applied.
    struct Slot {
        var current: Shortcut?
        var apply: (Shortcut?) -> String?
    }

    private let slots: [Slot]
    private let recorders: [ShortcutRecorder]
    private let note = NSTextField(wrappingLabelWithString: "")
    private let purpose: String

    /// `title` names the window; `purpose` finishes "Press this from any app to ". More
    /// than one slot gives that many alternative shortcuts for the same purpose.
    init(title: String, purpose: String, slots: [Slot]) {
        self.slots = slots
        self.purpose = purpose
        self.recorders = slots.map { _ in ShortcutRecorder() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 150 + 30 * slots.count),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        for (recorder, slot) in zip(recorders, slots) { recorder.shortcut = slot.current }
        build()
    }

    convenience init(title: String, purpose: String, current: Shortcut?, apply: @escaping (Shortcut?) -> String?) {
        self.init(title: title, purpose: purpose, slots: [Slot(current: current, apply: apply)])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func build() {
        guard let content = window?.contentView else { return }
        let intro = NSTextField(wrappingLabelWithString:
            "Press \(slots.count > 1 ? "either" : "this") from any app to \(purpose). "
            + "Click a box, then type a combination that includes Control, Option or Command. Esc cancels.")
        intro.font = NSFont.systemFont(ofSize: 12)
        intro.textColor = .secondaryLabelColor
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = Palette.red
        let done = NSButton(title: "Done", target: self, action: #selector(done))
        done.keyEquivalent = "\r"
        var rows: [NSView] = []
        for (index, recorder) in recorders.enumerated() {
            recorder.onRecord = { [weak self] combination in
                guard let self = self else { return nil }
                if let refusal = self.slots[index].apply(combination) { return refusal }
                recorder.shortcut = combination
                return nil
            }
            recorder.onMessage = { [weak self] message in self?.say(message) }
            let clear = NSButton(title: "Clear", target: self, action: #selector(clear(_:)))
            clear.tag = index
            recorder.widthAnchor.constraint(equalToConstant: 200).isActive = true
            let row = NSStackView(views: [recorder, clear])
            row.spacing = 10
            rows.append(row)
        }
        let list = NSStackView(views: rows)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        for view in [intro, list, note, done] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            intro.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            intro.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            list.topAnchor.constraint(equalTo: intro.bottomAnchor, constant: 14),
            list.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            note.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 8),
            note.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: intro.trailingAnchor),
            done.trailingAnchor.constraint(equalTo: intro.trailingAnchor),
            done.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
    }

    private func say(_ message: String) { note.stringValue = message }

    /// Back to no shortcut in that slot.
    @objc private func clear(_ sender: NSButton) {
        let index = sender.tag
        if let refusal = slots[index].apply(nil) { say(refusal) } else { say(""); recorders[index].shortcut = nil }
    }

    @objc private func done() { window?.close() }
}

/// The New Session cell of the tool's own row: the whole cell is the button, with
/// the pointing-hand cursor and a faint wash under the pointer.
final class PlusCellButton: NSButton {
    private var hovering = false {
        didSet {
            layer?.backgroundColor = (hovering && isEnabled ? Palette.text.withAlphaComponent(0.07) : .clear).cgColor
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }
}

/// A segmented control the keyboard can reach: Left and Right change the
/// segment, Return goes on to the next control, Tab and Shift-Tab move through
/// the sheet as usual, and a ring shows that it has focus.
final class KeyedSegmentedControl: NSSegmentedControl {
    /// Called on Return.
    var onAdvance: (() -> Void)?

    override var acceptsFirstResponder: Bool { isEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case kVK_LeftArrow: step(-1)
        case kVK_RightArrow: step(1)
        case kVK_Return, kVK_ANSI_KeypadEnter: onAdvance?()
        case kVK_Tab:
            if event.modifierFlags.contains(.shift) { window?.selectPreviousKeyView(nil) } else { window?.selectNextKeyView(nil) }
        default: super.keyDown(with: event)
        }
    }

    private func step(_ delta: Int) {
        let next = max(0, min(segmentCount - 1, selectedSegment + delta))
        guard next != selectedSegment else { return }
        for index in 0..<segmentCount { setSelected(index == next, forSegment: index) }
        sendAction(action, to: target)
    }
}

/// A directory sessions were started in, for the New Session sheet's folder list.
struct NewSessionFolder {
    /// Absolute path, what `clo launch --dir` gets.
    let dir: String
    /// The same with `~` for the home folder, what is typed against and shown.
    let shown: String
    /// local-repos-list's tags for it.
    let tags: [String]
}

/// fzf-style matching: the query's characters must appear in order, case
/// ignored. Runs of adjacent characters and characters at the start of a word
/// score higher, and gaps cost. The folder's own name is matched first, since
/// that is what is typed; the whole path is the fallback.
func fuzzyMatch(_ query: String, in path: String) -> (score: Int, positions: [Int])? {
    let wanted = query.lowercased().filter { !$0.isWhitespace }.map { String($0) }
    guard !wanted.isEmpty else { return (0, []) }
    let chars = path.map { String($0).lowercased() }
    let nameStart = (path.lastIndex(of: "/").map { path.distance(from: path.startIndex, to: $0) + 1 }) ?? 0

    func scan(from start: Int) -> (score: Int, positions: [Int])? {
        var positions: [Int] = []
        var score = 0
        var i = start
        for w in wanted {
            guard let found = (i..<chars.count).first(where: { chars[$0] == w }) else { return nil }
            if let last = positions.last {
                score += found == last + 1 ? 12 : -min(found - last - 1, 6)
            }
            if found == 0 || "/-_. ".contains(chars[found - 1]) { score += 8 }
            positions.append(found)
            i = found + 1
        }
        return (score, positions)
    }

    if let byName = scan(from: nameStart) { return (byName.score + 40, byName.positions) }
    return scan(from: 0)
}

/// New Session: a window of its own that picks a folder, a model, an effort
/// and an optional first message, and hands `clo launch ...` to `onLaunch`,
/// which opens it in a new tab. The folder is typed: a field over a list that
/// narrows as the letters come (fuzzy, best match first; Up and Down move,
/// Return picks and goes on to the first message, Esc closes). The folders come
/// from the sessions the app knows; the models and each model's remembered
/// effort from `clo --menu-json`. Command-Return launches.
final class NewSessionWindow: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTableViewDataSource,
    NSTableViewDelegate
{
    /// Called when the window has closed, launched or not.
    var onClose: (() -> Void)?
    private let folders: [NewSessionFolder]
    private let onLaunch: (String) -> Void
    private var cloMenu: CloMenu?
    private let folderField = NSTextField()
    private let folderTable = NSTableView()
    private let folderScroll = NSScrollView()
    /// What the list shows now: the folders that match the field, best first, with
    /// the positions of the matched characters in `shown`.
    private var matches: [(folder: NewSessionFolder, positions: [Int])] = []
    /// The folder Return picked, until the field is typed in again.
    private var chosen: NewSessionFolder?
    private let modelControl = KeyedSegmentedControl()
    private let effortControl = KeyedSegmentedControl()
    private let promptField = NSTextField()
    private let problem = NSTextField(wrappingLabelWithString: "")
    private let launchButton = NSButton(title: "Launch", target: nil, action: nil)
    private static let efforts = ["low", "medium", "high", "xhigh", "max"]
    private static let unset = "unset"

    init(folders: [NewSessionFolder], onLaunch: @escaping (String) -> Void) {
        self.folders = folders
        self.onLaunch = onLaunch
        // Its own window, not a sheet of the sessions window, and non-activating: it can
        // take keyboard focus while another app stays the active one, so the shortcut
        // opens this and nothing else of CC Sessions.
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 360),
            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "New Session"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build()
        filter()
        load()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func build() {
        guard let content = window?.contentView else { return }
        folderField.placeholderString = "Type part of a folder name"
        folderField.delegate = self
        folderField.setAccessibilityLabel("Folder")
        promptField.placeholderString = "Optional"
        promptField.setAccessibilityLabel("First message")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder"))
        folderTable.addTableColumn(column)
        folderTable.headerView = nil
        folderTable.rowHeight = 20
        folderTable.backgroundColor = .clear
        folderTable.dataSource = self
        folderTable.delegate = self
        folderTable.target = self
        folderTable.action = #selector(rowClicked)
        folderScroll.documentView = folderTable
        folderScroll.hasVerticalScroller = true
        folderScroll.drawsBackground = false
        folderScroll.borderType = .bezelBorder
        folderScroll.heightAnchor.constraint(equalToConstant: 140).isActive = true

        modelControl.segmentStyle = .rounded
        modelControl.trackingMode = .selectOne
        effortControl.segmentStyle = .rounded
        effortControl.trackingMode = .selectOne
        let efforts = [Self.unset] + Self.efforts
        effortControl.segmentCount = efforts.count
        for (index, effort) in efforts.enumerated() { effortControl.setLabel(effort, forSegment: index) }
        modelControl.isEnabled = false
        modelControl.segmentCount = 1
        modelControl.setLabel("Loading…", forSegment: 0)
        modelControl.onAdvance = { [weak self] in self?.window?.makeFirstResponder(self?.effortControl) }
        effortControl.onAdvance = { [weak self] in self?.window?.makeFirstResponder(self?.promptField) }
        promptField.delegate = self
        folderTable.refusesFirstResponder = true

        func label(_ text: String) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.font = NSFont.systemFont(ofSize: 12)
            l.textColor = .secondaryLabelColor
            l.alignment = .right
            return l
        }
        let folderBox = NSStackView(views: [folderField, folderScroll])
        folderBox.orientation = .vertical
        folderBox.alignment = .width
        folderBox.spacing = 6
        let grid = NSGridView(views: [
            [label("Folder"), folderBox],
            [label("Model"), modelControl],
            [label("Effort"), effortControl],
            [label("First message"), promptField],
        ])
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 90
        grid.column(at: 1).xPlacement = .fill
        grid.cell(for: modelControl)?.xPlacement = .leading
        grid.cell(for: effortControl)?.xPlacement = .leading
        grid.row(at: 0).yPlacement = .top
        grid.translatesAutoresizingMaskIntoConstraints = false

        problem.font = NSFont.systemFont(ofSize: 11)
        problem.textColor = Palette.red
        problem.isHidden = true
        problem.translatesAutoresizingMaskIntoConstraints = false

        launchButton.target = self
        launchButton.action = #selector(launch)
        launchButton.keyEquivalent = "\r"
        launchButton.keyEquivalentModifierMask = [.command]
        launchButton.isEnabled = false
        launchButton.toolTip = "Command-Return"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [cancel, launchButton])
        buttons.spacing = 10
        buttons.translatesAutoresizingMaskIntoConstraints = false

        for view in [grid, problem, buttons] as [NSView] { content.addSubview(view) }
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            problem.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 14),
            problem.leadingAnchor.constraint(equalTo: grid.leadingAnchor),
            problem.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            buttons.topAnchor.constraint(greaterThanOrEqualTo: problem.bottomAnchor, constant: 16),
            buttons.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        // Folder, model, effort, first message, and round again.
        folderField.nextKeyView = modelControl
        modelControl.nextKeyView = effortControl
        effortControl.nextKeyView = promptField
        promptField.nextKeyView = folderField
        window?.autorecalculatesKeyViewLoop = false
        window?.initialFirstResponder = folderField
        if folders.isEmpty { show("No session has a directory yet, so there is no folder to start in.") }
    }

    // MARK: Folder list

    /// The folders that match the field, best first; the field empty shows them
    /// all, newest first. Highlights the first row.
    private func filter() {
        let query = folderField.stringValue
        if query.allSatisfy({ $0.isWhitespace }) {
            matches = folders.map { ($0, []) }
        } else {
            matches = folders.enumerated().compactMap { index, folder -> (Int, Int, NewSessionFolder, [Int])? in
                fuzzyMatch(query, in: folder.shown).map { ($0.score, index, folder, $0.positions) }
            }
            // Ties keep the newest-first order the folders came in.
            .sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
            .map { ($0.2, $0.3) }
        }
        chosen = nil
        folderTable.reloadData()
        if !matches.isEmpty { select(0) }
    }

    private func select(_ row: Int) {
        guard !matches.isEmpty else { return }
        let clamped = max(0, min(row, matches.count - 1))
        folderTable.selectRowIndexes(IndexSet(integer: clamped), byExtendingSelection: false)
        folderTable.scrollRowToVisible(clamped)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let item = matches[safe: row] else { return nil }
        let text = NSMutableAttributedString(
            string: item.folder.shown,
            attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
        for position in item.positions {
            text.addAttributes(
                [.foregroundColor: Palette.yellow, .font: NSFont.boldSystemFont(ofSize: 12)],
                range: NSRange(location: position, length: 1))
        }
        if !item.folder.tags.isEmpty {
            text.append(NSAttributedString(
                string: "   " + item.folder.tags.joined(separator: " "),
                attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: Palette.dim]))
        }
        let label = NSTextField(labelWithAttributedString: text)
        label.lineBreakMode = .byTruncatingMiddle
        return CentredCell(label, leading: 2, trailing: 2)
    }

    @objc private func rowClicked() {
        pickHighlighted()
    }

    /// Takes the highlighted folder, shows its path in the field and moves on to the model.
    private func pickHighlighted() {
        guard let item = matches[safe: folderTable.selectedRow] else { return }
        chosen = item.folder
        folderField.stringValue = item.folder.shown
        // The model control refuses focus until clo has answered; the message is next then.
        if window?.makeFirstResponder(modelControl) != true { window?.makeFirstResponder(promptField) }
    }

    /// Up, Down, Return and Esc in the folder field act on the list; Return in
    /// the first message launches, and Esc closes the sheet from either.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === promptField {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): launch()
            case #selector(NSResponder.cancelOperation(_:)): cancel()
            default: return false
            }
            return true
        }
        guard control === folderField else { return false }
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            select(folderTable.selectedRow - 1)
        case #selector(NSResponder.moveDown(_:)):
            select(folderTable.selectedRow + 1)
        case #selector(NSResponder.insertNewline(_:)):
            pickHighlighted()
        case #selector(NSResponder.cancelOperation(_:)):
            cancel()
        default:
            return false
        }
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextField) === folderField else { return }
        filter()
    }

    // MARK: Model and effort

    /// Fills the model and effort controls from `clo --menu-json`, off the main thread.
    private func load() {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = CloMenu.load()
            DispatchQueue.main.async { [weak self] in self?.loaded(result) }
        }
    }

    private func loaded(_ result: Result<CloMenu, CloMenuError>) {
        switch result {
        case .failure(let error):
            modelControl.setLabel("\u{2014}", forSegment: 0)
            show(error.message)
        case .success(let received):
            let menu = received.ordered()
            cloMenu = menu
            modelControl.segmentCount = menu.models.count
            for (index, model) in menu.models.enumerated() { modelControl.setLabel(model.label, forSegment: index) }
            let start = menu.models.firstIndex { $0.value == menu.last } ?? 0
            for index in menu.models.indices { modelControl.setSelected(index == start, forSegment: index) }
            modelControl.target = self
            modelControl.action = #selector(modelChanged)
            modelControl.isEnabled = true
            modelChanged()
            launchButton.isEnabled = !folders.isEmpty
        }
    }

    private func show(_ message: String) {
        problem.stringValue = message
        problem.isHidden = false
    }

    private var selectedModel: String? { cloMenu?.models[safe: modelControl.selectedSegment]?.value }

    /// The effort that model last ran with; "unset" when none is remembered.
    @objc private func modelChanged() {
        let remembered = selectedModel.flatMap { cloMenu?.effort?[$0] } ?? Self.unset
        effortControl.selectedSegment = ([Self.unset] + Self.efforts).firstIndex(of: remembered) ?? 0
    }

    // MARK: Launch

    @objc private func launch() {
        guard launchButton.isEnabled, let folder = chosen ?? matches[safe: folderTable.selectedRow]?.folder, let model = selectedModel else {
            return
        }
        var parts = ["clo", "launch", "--dir", shellQuoted(folder.dir), "--model", shellQuoted(model)]
        if let effort = effortControl.label(forSegment: effortControl.selectedSegment), effort != Self.unset {
            parts += ["--effort", shellQuoted(effort)]
        }
        let prompt = promptField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty { parts += ["--prompt", shellQuoted(prompt)] }
        let command = parts.joined(separator: " ")
        cancel()
        onLaunch(command)
    }

    @objc private func cancel() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) { onClose?() }

    /// Centres the window on the screen the pointer is on and gives it the keyboard,
    /// without activating CC Sessions or touching its other windows.
    func show() {
        guard let window = window else { return }
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
        }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        window.makeFirstResponder(folderField)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// Repo Tags: every tag local-repos-list keeps, as a sheet over the list. The
/// tags down the left, each with its colour and how many folders carry it;
/// the selected one's colour and folders on the right. Every change goes
/// straight to local-repos-list, and the sheet redraws from the snapshot the
/// change prints, or from the next read when something else changed the file.
final class RepoTagsWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let repoTags: RepoTags
    /// The folder a new tag goes on unless another is chosen: the one the
    /// session it was opened from was launched in.
    private let folder: String?
    private let tagTable = NSTableView()
    private let folderTable = NSTableView()
    private let newButton = NSButton(title: "New Tag…", target: nil, action: nil)
    private let deleteButton = NSButton(title: "Delete Tag", target: nil, action: nil)
    private let detail = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let kindLabel = NSTextField(wrappingLabelWithString: "")
    private let dotRow = NSStackView()
    private let hexField = NSTextField()
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let foldersTitle = NSTextField(labelWithString: "")
    private let addPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let hint = NSTextField(wrappingLabelWithString: "")
    /// Why the last change did not take, until the next one.
    private let status = NSTextField(labelWithString: "")
    /// The tag table's rows, and the folder table's for the selected tag.
    private var names: [String] = []
    private var folders: [String] = []
    /// Kept by name, so a redraw from a new snapshot keeps it selected.
    private var selectedTag: String?
    /// Set while the tables are reloaded, when a selection change is not the user's.
    private var redrawing = false

    init(repoTags: RepoTags, folder: String?) {
        self.repoTags = repoTags
        self.folder = folder
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "Repo Tags"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 580, height: 400)
        super.init(window: window)
        build()
        redraw()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var snapshot: RepoSnapshot? { repoTags.snapshot }

    private func build() {
        guard let content = window?.contentView else { return }
        let intro = NSTextField(wrappingLabelWithString:
            "The tags local-repos-list keeps for the folders under \((repoTags.root as NSString).abbreviatingWithTildeInPath). "
            + "Every change is saved there at once, so every tool that reads it sees it.")
        intro.font = NSFont.systemFont(ofSize: 12)
        intro.textColor = .secondaryLabelColor

        // Two columns, the tag with "automatic" after it where git sets it, so
        // the list is exactly as wide as what it holds and nothing is cut off.
        for (key, title, width) in [("tag", "Tag", 190.0), ("count", "Folders", 52.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title
            column.width = CGFloat(width)
            if key == "count" { column.headerCell.alignment = .right }
            tagTable.addTableColumn(column)
        }
        tagTable.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        let folderColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder"))
        folderColumn.resizingMask = .autoresizingMask
        folderTable.addTableColumn(folderColumn)
        folderTable.headerView = nil
        folderTable.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for table in [tagTable, folderTable] {
            table.dataSource = self
            table.delegate = self
            table.rowHeight = 24
            table.usesAlternatingRowBackgroundColors = true
        }
        folderTable.allowsEmptySelection = true
        folderTable.selectionHighlightStyle = .none
        let tagScroll = NSScrollView()
        let folderScroll = NSScrollView()
        for (scroll, table) in [(tagScroll, tagTable), (folderScroll, folderTable)] {
            scroll.documentView = table
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
        }

        newButton.target = self
        newButton.action = #selector(makeTag)
        newButton.toolTip = "A new tag, put on a folder, with a colour if you like"
        deleteButton.target = self
        deleteButton.action = #selector(deleteTag)
        let tagButtons = NSStackView(views: [newButton, deleteButton])
        tagButtons.spacing = 8

        nameLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        kindLabel.font = NSFont.systemFont(ofSize: 11)
        kindLabel.textColor = .secondaryLabelColor
        dotRow.spacing = 2
        hexField.placeholderString = "#RRGGBB"
        hexField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        hexField.target = self
        hexField.action = #selector(hexEntered)
        hexField.toolTip = "Any colour as #RRGGBB; Return sets it"
        clearButton.controlSize = .small
        clearButton.target = self
        clearButton.action = #selector(clearColour)
        clearButton.toolTip = "No colour: the tag shows faint"
        let colourRow = NSStackView(views: [dotRow, hexField, clearButton])
        colourRow.spacing = 10
        foldersTitle.font = NSFont.systemFont(ofSize: 11)
        foldersTitle.textColor = .secondaryLabelColor
        addPopup.controlSize = .small
        addPopup.target = self
        addPopup.action = #selector(addFolder)

        for view in [nameLabel, kindLabel, colourRow, foldersTitle, folderScroll, addPopup] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            detail.addSubview(view)
        }
        NSLayoutConstraint.activate([
            nameLabel.topAnchor.constraint(equalTo: detail.topAnchor),
            nameLabel.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: detail.trailingAnchor),
            kindLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            kindLabel.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            kindLabel.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            colourRow.topAnchor.constraint(equalTo: kindLabel.bottomAnchor, constant: 12),
            colourRow.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            colourRow.trailingAnchor.constraint(lessThanOrEqualTo: detail.trailingAnchor),
            hexField.widthAnchor.constraint(equalToConstant: 84),
            foldersTitle.topAnchor.constraint(equalTo: colourRow.bottomAnchor, constant: 16),
            foldersTitle.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            folderScroll.topAnchor.constraint(equalTo: foldersTitle.bottomAnchor, constant: 6),
            folderScroll.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            folderScroll.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            addPopup.topAnchor.constraint(equalTo: folderScroll.bottomAnchor, constant: 8),
            addPopup.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            addPopup.bottomAnchor.constraint(equalTo: detail.bottomAnchor),
        ])

        hint.font = NSFont.systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        status.font = NSFont.systemFont(ofSize: 11)
        status.textColor = Palette.yellow
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let done = NSButton(title: "Done", target: self, action: #selector(finish))
        // Escape, not Return: Return belongs to the colour field.
        done.keyEquivalent = "\u{1b}"

        for view in [intro, tagScroll, tagButtons, detail, hint, status, done] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            intro.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            intro.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            tagScroll.topAnchor.constraint(equalTo: intro.bottomAnchor, constant: 12),
            tagScroll.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            // As wide as the columns, their spacing and the scroller: the list
            // shows every column whole.
            tagScroll.widthAnchor.constraint(equalToConstant:
                tagTable.tableColumns.reduce(0) { $0 + $1.width }
                + tagTable.intercellSpacing.width * CGFloat(tagTable.tableColumns.count)
                + NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) + 4),
            tagScroll.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -12),
            detail.topAnchor.constraint(equalTo: tagScroll.topAnchor),
            detail.leadingAnchor.constraint(equalTo: tagScroll.trailingAnchor, constant: 20),
            detail.trailingAnchor.constraint(equalTo: intro.trailingAnchor),
            detail.bottomAnchor.constraint(equalTo: tagScroll.bottomAnchor),
            hint.topAnchor.constraint(equalTo: detail.topAnchor),
            hint.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            hint.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            tagButtons.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            tagButtons.centerYAnchor.constraint(equalTo: done.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: tagButtons.trailingAnchor, constant: 16),
            status.centerYAnchor.constraint(equalTo: done.centerYAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: done.leadingAnchor, constant: -12),
            done.trailingAnchor.constraint(equalTo: intro.trailingAnchor),
            done.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
    }

    /// Everything again from the latest snapshot, keeping the selected tag
    /// while it still exists.
    func redraw() {
        names = snapshot?.tagNames ?? []
        if let name = selectedTag, !names.contains(name) { selectedTag = nil }
        redrawing = true
        tagTable.reloadData()
        let row = selectedTag.flatMap { names.firstIndex(of: $0) }
        tagTable.selectRowIndexes(row.map { IndexSet(integer: $0) } ?? IndexSet(), byExtendingSelection: false)
        redrawing = false
        drawDetail()
    }

    /// The selected tag's colour and folders; nothing selected, a hint.
    private func drawDetail() {
        guard let snapshot = snapshot, let name = selectedTag, let info = snapshot.tags[name] else {
            detail.isHidden = true
            hint.isHidden = false
            hint.stringValue = snapshot == nil
                ? "local-repos-list has not answered yet. Is it installed and on the PATH?"
                : names.isEmpty ? "No tags yet. Make one with New Tag…" : "Select a tag to change its colour and folders."
            deleteButton.isEnabled = false
            folders = []
            folderTable.reloadData()
            return
        }
        detail.isHidden = false
        hint.isHidden = true
        deleteButton.isEnabled = name != "container"
        deleteButton.toolTip = name == "container"
            ? "local-repos-list puts container on every folder that holds repos; it cannot be deleted"
            : "Take \(name) off every folder in local-repos-list"
        nameLabel.stringValue = name
        nameLabel.textColor = info.color.map { TagColour(name: "", hex: $0).color } ?? Palette.text
        kindLabel.stringValue = !info.automatic ? ""
            : name == "container" ? "Automatic: on every folder that holds repos."
            : "Automatic: git puts it on a folder with no my, fork or third-party set by hand. It can be set by hand too."

        dotRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, colour) in TagColour.all.enumerated() {
            let current = info.color == colour.hex
            let button = NSButton(
                image: colourSwatch(colour.color, ringed: current), target: self, action: #selector(presetChosen(_:)))
            button.isBordered = false
            button.tag = i
            button.toolTip = colour.name + (current ? " (in use)" : "")
            button.setAccessibilityLabel("\(colour.name)\(current ? ", in use" : "")")
            dotRow.addArrangedSubview(button)
        }
        // Not while it is being typed in: a redraw from outside would take the text away.
        if hexField.currentEditor() == nil { hexField.stringValue = info.color.map { "#" + $0 } ?? "" }
        clearButton.isEnabled = info.color != nil

        folders = info.folders
        foldersTitle.stringValue = folders.isEmpty
            ? "On no folder: the tag stays only while it has a colour"
            : "On \(folders.count) folder\(folders.count == 1 ? "" : "s")"
        folderTable.reloadData()

        addPopup.removeAllItems()
        addPopup.addItem(withTitle: "Add Folder…")
        let carrying = Set(folders)
        for folder in snapshot.folders where !carrying.contains(folder.name) { addPopup.addItem(withTitle: folder.name) }
        addPopup.isEnabled = name != "container" && addPopup.numberOfItems > 1
        addPopup.toolTip = name == "container"
            ? "local-repos-list decides which folders are containers" : "Tag one more folder \(name)"
    }

    /// Runs one change; a failure shows beside the buttons until the next.
    private func change(_ run: (@escaping (String?) -> Void) -> Void) {
        status.stringValue = ""
        run { [weak self] error in self?.status.stringValue = error ?? "" }
    }

    @objc private func presetChosen(_ sender: NSButton) {
        guard let name = selectedTag, TagColour.all.indices.contains(sender.tag) else { return }
        let hex = TagColour.all[sender.tag].hex
        change { repoTags.setColor(name, hex, done: $0) }
    }

    @objc private func hexEntered() {
        guard let name = selectedTag else { return }
        let text = hexField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = text.replacingOccurrences(of: "#", with: "").uppercased()
        guard hex != (snapshot?.tags[name]?.color ?? "") else { return }
        guard hex.range(of: "^[0-9A-F]{6}$", options: .regularExpression) != nil else {
            status.stringValue = text.isEmpty ? "" : "Not a colour: \(text)"
            return
        }
        window?.makeFirstResponder(nil)
        change { repoTags.setColor(name, hex, done: $0) }
    }

    @objc private func clearColour() {
        guard let name = selectedTag else { return }
        change { repoTags.setColor(name, nil, done: $0) }
    }

    @objc private func addFolder() {
        guard let name = selectedTag, addPopup.indexOfSelectedItem > 0,
            let folder = addPopup.titleOfSelectedItem
        else { return }
        change { repoTags.setTag(name, on: folder, true, done: $0) }
    }

    @objc private func removeFolder(_ sender: NSButton) {
        guard let name = selectedTag, folders.indices.contains(sender.tag) else { return }
        let folder = folders[sender.tag]
        change { repoTags.setTag(name, on: folder, false, done: $0) }
    }

    /// A name, a colour or none, and the first folder: a tag exists in
    /// local-repos-list only while a folder carries it or it has a colour, so
    /// it starts on one.
    @objc private func makeTag() {
        guard let window = window, let snapshot = snapshot, !snapshot.folders.isEmpty else {
            status.stringValue = "local-repos-list has no folders to tag"
            return
        }
        let alert = NSAlert()
        alert.messageText = "New Tag"
        alert.informativeText = "It starts on one folder and can then be put on any other. "
            + "Lowercase letters, digits and dashes."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 64, width: 260, height: 24))
        field.placeholderString = "Name"
        let colours = NSPopUpButton(frame: NSRect(x: 0, y: 32, width: 260, height: 26), pullsDown: false)
        colours.addItem(withTitle: "No Colour")
        for colour in TagColour.all {
            colours.addItem(withTitle: colour.name)
            colours.lastItem?.image = tagDot(colour.color)
        }
        // The first colour no tag has yet, so a new tag stands out by default.
        let used = Set(snapshot.tags.values.compactMap(\.color))
        colours.selectItem(at: (TagColour.all.firstIndex { !used.contains($0.hex) } ?? -1) + 1)
        let folderPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
        for entry in snapshot.folders { folderPopup.addItem(withTitle: entry.name) }
        if let folder = folder { folderPopup.selectItem(withTitle: folder) }
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 90))
        for view in [field, colours, folderPopup] as [NSView] { box.addSubview(view) }
        alert.accessoryView = box
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn,
                let folder = folderPopup.titleOfSelectedItem
            else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty else { return }
            guard name.range(of: "^[a-z0-9][a-z0-9-]*$", options: .regularExpression) != nil, name != "container" else {
                self.status.stringValue = "Not a tag local-repos-list takes: \(name)"
                return
            }
            let hex = colours.indexOfSelectedItem > 0 ? TagColour.all[colours.indexOfSelectedItem - 1].hex : nil
            let repoTags = self.repoTags
            self.change { done in
                repoTags.setTag(name, on: folder, true) { [weak self] error in
                    if error == nil {
                        self?.selectedTag = name
                        self?.redraw()
                    }
                    guard error == nil, let hex = hex else { return done(error) }
                    repoTags.setColor(name, hex, done: done)
                }
            }
        }
    }

    /// After a confirmation naming what goes: every folder loses it but those
    /// git gives it, and its colour goes with it.
    @objc private func deleteTag() {
        guard let window = window, let snapshot = snapshot, let name = selectedTag, name != "container",
            let info = snapshot.tags[name]
        else { return }
        let kept = info.folders.filter { snapshot.folder(named: $0)?.isAutomatic(name) ?? false }.count
        let losing = info.folders.count - kept
        let alert = NSAlert()
        alert.messageText = "Delete the tag \(name)?"
        var detail = "It comes off \(losing) folder\(losing == 1 ? "" : "s") in local-repos-list"
        detail += info.color != nil ? ", and its colour goes." : "."
        if kept > 0 { detail += " The \(kept) folder\(kept == 1 ? "" : "s") git gives it keep\(kept == 1 ? "s" : "") it." }
        alert.informativeText = detail
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn else { return }
            self.change { self.repoTags.deleteTag(name, done: $0) }
        }
    }

    @objc private func finish() {
        guard let window = window else { return }
        window.sheetParent?.endSheet(window)
    }

    // MARK: Tables

    func numberOfRows(in tableView: NSTableView) -> Int { tableView === tagTable ? names.count : folders.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        tableView === tagTable ? tagCell(tableColumn?.identifier.rawValue ?? "", row) : folderCell(row)
    }

    private func tagCell(_ key: String, _ row: Int) -> NSView? {
        guard row < names.count, let info = snapshot?.tags[names[row]] else { return nil }
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        let font = NSFont.systemFont(ofSize: 12)
        switch key {
        case "tag":
            let colour = info.color.map { TagColour(name: "", hex: $0).color }
            let text = NSMutableAttributedString(
                string: "● ", attributes: [.font: font, .foregroundColor: colour ?? Palette.frame])
            text.append(NSAttributedString(
                string: names[row], attributes: [.font: font, .foregroundColor: colour ?? NSColor.secondaryLabelColor]))
            if info.automatic {
                text.append(NSAttributedString(
                    string: "  automatic",
                    attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.tertiaryLabelColor]))
            }
            field.attributedStringValue = text
            field.toolTip = info.color.map { "#" + $0 } ?? "No colour"
        case "count":
            field.stringValue = "\(info.folders.count)"
            field.alignment = .right
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        default:
            return nil
        }
        return CentredCell(field)
    }

    /// A folder carrying the selected tag, and a button to take it off unless
    /// git put it there.
    private func folderCell(_ row: Int) -> NSView? {
        guard row < folders.count, let name = selectedTag else { return nil }
        let folder = folders[row]
        let label = NSTextField(labelWithString: folder)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = snapshot?.folder(named: folder)?.path
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let automatic = snapshot?.folder(named: folder)?.isAutomatic(name) ?? false
        let remove = NSButton(title: automatic ? "automatic" : "Remove", target: self, action: #selector(removeFolder(_:)))
        remove.controlSize = .small
        remove.bezelStyle = .rounded
        remove.font = NSFont.systemFont(ofSize: 11)
        remove.tag = row
        remove.isEnabled = !automatic
        remove.toolTip = automatic
            ? (name == "container" ? "local-repos-list decides which folders are containers"
                : "Set by local-repos-list from git; a manual my, fork or third-party replaces it")
            : "Take \(name) off \(folder)"
        // The name takes the room, so every button lines up at the right edge.
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        let cell = NSStackView(views: [label, gap, remove])
        cell.spacing = 8
        cell.distribution = .fill
        cell.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 6)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !redrawing, (notification.object as? NSTableView) === tagTable else { return }
        let row = tagTable.selectedRow
        selectedTag = row >= 0 && row < names.count ? names[row] : nil
        status.stringValue = ""
        drawDetail()
    }
}

// MARK: - Window

/// Asks for a name and a colour and makes the tag; a name that already exists
/// takes the new colour. Hands the name on once it is made.
func promptNewTag(store: TagStore, on window: NSWindow, note: String, then: @escaping (String) -> Void) {
    let alert = NSAlert()
    alert.messageText = "New Tag"
    alert.informativeText = note
    alert.addButton(withTitle: "Add")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 220, height: 24))
    field.placeholderString = "Name"
    let colours = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 26), pullsDown: false)
    let used = Set(store.tags.map(\.hex))
    for colour in TagColour.all {
        colours.addItem(withTitle: colour.name)
        colours.lastItem?.image = tagDot(colour.color)
    }
    // The first colour no tag has yet, so a new tag stands out by default.
    colours.selectItem(at: TagColour.all.firstIndex { !used.contains($0.hex) } ?? 0)
    let box = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 56))
    box.addSubview(field)
    box.addSubview(colours)
    alert.accessoryView = box
    alert.window.initialFirstResponder = field
    alert.beginSheetModal(for: window) { response in
        guard response == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        store.create(name, hex: TagColour.all[max(0, colours.indexOfSelectedItem)].hex)
        then(name)
    }
}

/// Decides when the sessions list may keep its old row order: while the user is on a row, for a
/// grace period after, and never longer than `cap` seconds from the first moment of the hold.
struct OrderHold {
    static let cap: TimeInterval = 15
    static let grace: TimeInterval = 1.5
    private var lastActive = Date.distantPast
    private var since: Date?

    mutating func held(interacting: Bool, now: Date) -> Bool {
        if interacting { lastActive = now }
        guard now.timeIntervalSince(lastActive) < Self.grace else {
            since = nil
            return false
        }
        if since == nil { since = now }
        // Past the cap it stays released until the user has been off the rows for the grace period.
        return now.timeIntervalSince(since!) < Self.cap
    }

    /// `rows` with the sessions already on screen in their shown order; new ones follow, as sorted.
    static func keep(
        _ rows: [(session: Session, past: Bool)], like before: [String]
    ) -> [(session: Session, past: Bool)] {
        let place = Dictionary(before.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return rows.enumerated().sorted { a, b in
            let pa = place[a.element.session.summary.session_id ?? ""] ?? Int.max
            let pb = place[b.element.session.summary.session_id ?? ""] ?? Int.max
            return pa != pb ? pa < pb : a.offset < b.offset
        }.map(\.element)
    }
}

/// The list's search: every word must appear somewhere in a session's row, case and accents
/// ignored. `column:word` looks in one column (`model:fable`, `state:working`, `branch:main`),
/// `-word` keeps only rows without it, and quotes hold a phrase together (`doing:"unit runs"`).
struct SessionSearch: Equatable {
    struct Term: Equatable {
        var column: String?
        var word: String
        var negated: Bool
    }

    let terms: [Term]

    /// The names a `column:` prefix may use, each to the field it reads. A prefix not here is part of the word.
    static let columns: [String: String] = [
        "seen": "age", "age": "age", "last": "age",
        "dir": "cwd", "directory": "cwd", "cwd": "cwd", "folder": "cwd", "repo": "cwd", "path": "cwd",
        "doing": "topic", "topic": "topic", "name": "topic", "title": "topic",
        "state": "state", "status": "state",
        "cache": "cache",
        "model": "model",
        "effort": "effort",
        "context": "context", "ctx": "context",
        "sound": "sound",
        "tokens": "tokens", "tok": "tokens",
        "memory": "memory", "mem": "memory",
        "cpu": "cpu",
        "launched": "started", "started": "started", "version": "started", "ver": "started",
        "branch": "git", "git": "git",
        "tag": "tag", "tags": "tag",
        "id": "id", "session": "id",
    ]

    init(_ query: String) {
        var tokens: [String] = []
        var current = ""
        var quoted = false
        for ch in query {
            if ch == "\"" { quoted.toggle(); continue }
            if ch.isWhitespace, !quoted {
                if !current.isEmpty { tokens.append(current) }
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        terms = tokens.compactMap { token in
            var word = Substring(token)
            let negated = word.count > 1 && word.hasPrefix("-")
            if negated { word = word.dropFirst() }
            var column: String?
            if let colon = word.firstIndex(of: ":"), let key = Self.columns[word[..<colon].lowercased()] {
                column = key
                word = word[word.index(after: colon)...]
            }
            return word.isEmpty ? nil : Term(column: column, word: String(word), negated: negated)
        }
    }

    var isEmpty: Bool { terms.isEmpty }

    /// `fields` holds each column's text by key, as the row shows it.
    func matches(_ fields: [String: String]) -> Bool {
        terms.allSatisfy { term in
            let found = (term.column.map { [fields[$0] ?? ""] } ?? Array(fields.values)).contains {
                $0.range(of: term.word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            return found != term.negated
        }
    }
}

/// The sessions table, telling the window before it reloads.
final class ReloadingTable: NSTableView {
    var willReload: (() -> Void)?

    override func reloadData() {
        willReload?()
        super.reloadData()
    }

    override func reloadData(forRowIndexes rowIndexes: IndexSet, columnIndexes: IndexSet) {
        willReload?()
        super.reloadData(forRowIndexes: rowIndexes, columnIndexes: columnIndexes)
    }
}

/// The tool row's search cell: one view kept for the window's life, so the table re-placing it on a
/// reload does not end the typing. It takes the keyboard back when it lands again within a moment.
final class SearchCell: NSView {
    let content: NSView
    let field: NSSearchField
    private var editing: (range: NSRange, at: Date)?

    init(_ content: NSView, field: NSSearchField) {
        self.content = content
        self.field = field
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("SearchCell is built in code") }

    /// Called before the table reloads: by the time the cell hears it is leaving the window, the
    /// window has already taken the keyboard back.
    func holdFocus() {
        if let editor = field.currentEditor() { editing = (editor.selectedRange, Date()) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, let kept = editing else { return }
        editing = nil
        guard field.currentEditor() == nil, Date().timeIntervalSince(kept.at) < 0.3 else { return }
        window.makeFirstResponder(field)
        let length = (field.stringValue as NSString).length
        field.currentEditor()?.selectedRange = NSRange(location: min(kept.range.location, length), length: 0)
    }
}

final class SessionsWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation,
    NSMenuDelegate, NSTextFieldDelegate, NSSearchFieldDelegate
{
    private let statusLabel = StatusLabel()
    private let quotaBar = NSStackView()
    private let gridScroll = NSScrollView()
    private let table = ReloadingTable()

    private var rows: [(session: Session, past: Bool)] = []
    /// Memory and CPU per Claude Code pid, from the latest reading.
    private var loads: [pid_t: ProcessSampler.Reading] = [:]
    /// Snapshots run one at a time, so the sampler's CPU deltas stay in order.
    private let worker = DispatchQueue(label: "cc-sessions.reload", qos: .userInitiated)
    private let sampler = ProcessSampler()
    private let selfCost = SelfCost()
    private let events = EventCenter()
    private let sshGuard = SSHGuard()
    private let soundBar = NSStackView()
    private lazy var soundControls = SoundControls(center: events)
    /// The pack in use; a click opens the browser to hear and choose others.
    private let packButton = NSButton(title: "", target: nil, action: nil)
    private let packStore = PackStore()
    private var packBrowser: PackBrowser?
    private let latest = LatestVersion()
    /// tags.json: the labels put on sessions from their right-click menu.
    private let tagStore = TagStore()
    /// Shows only the sessions with one dot or tag; nil shows every session.
    private var tagFilter: TagFilter?
    /// The filter behind each popup entry, in order; nil for "All sessions"
    /// and for separators.
    private var filterChoices: [TagFilter?] = []
    /// local-repos-list's tags for the folders sessions are launched in.
    private lazy var repoTags = RepoTags(store: tagStore)
    /// Repo Tags, while it is open as a sheet over the list.
    private var repoTagsSheet: RepoTagsWindow?
    /// Opens Repo Tags, beside the filter it feeds.
    private let repoTagsButton = NSButton(title: "", target: nil, action: nil)
    private var newSessionWindow: NewSessionWindow?
    /// The system-wide shortcut for New Session, and the window that sets it.
    private let shortcutStore = ShortcutStore()
    private let hotKey = GlobalHotKey(id: 1)
    private var shortcutWindow: ShortcutWindow?
    /// The system-wide shortcut that shows and hides this list, and the window that sets it.
    private let listHotKey = GlobalHotKey(id: 2)
    private let listHotKey2 = GlobalHotKey(id: 3)
    private var listShortcutWindow: ShortcutWindow?
    private var usageWindow: UsageWindow?
    private var healthWindow: HealthWindow?
    private var durationsWindow: DurationsWindow?
    private var leaderboardWindow: LeaderboardWindow?
    /// The info icon beside the quotas that opens the Usage window.
    private let usageButton = NSButton(title: "", target: nil, action: nil)
    /// At the right end of the table's header row: reads everything again now instead of at the next change or tick.
    private let refreshButton = NSButton(title: "", target: nil, action: nil)
    /// The newest usage reading, kept so the window opens with it at once.
    private var lastUsage: UsageSummary?
    private var lastWeekly: FableQuota?
    /// The tag filter and repo tags: what the list
    /// status line show, not how anything sounds.
    private let listControls = NSStackView()
    private let guardsLabel = NSTextField(labelWithString: "")
    /// The send bar over the guards line, under the table; each shows only while it has something.
    private let bottomStack = NSStackView()
    private let bottomLine = NSBox()
    /// The table reaches the window's bottom, or stops above the bottom strip while it shows.
    private var tableToBottom: NSLayoutConstraint?
    private var tableToStrip: NSLayoutConstraint?
    /// Select mode: a checkbox on each live row and the send bar, to type one
    /// message into several sessions.
    private var selecting = false
    /// The ticked sessions, by id, so a tick stays with its session as rows re-sort.
    private var picked: Set<String> = []
    private let sendBar = NSStackView()
    private let pickedLabel = NSTextField(labelWithString: "")
    private let tagPick = NSPopUpButton(frame: .zero, pullsDown: true)
    /// The filter behind each tag pick entry, in order; nil for the title and separators.
    private var tagPickChoices: [TagFilter?] = []
    private let messageField = NSTextField()
    private let sendButton = NSButton(title: "Send", target: nil, action: nil)
    private let filterPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    /// The search in the tool's row, with the counts after it; ⌘F puts the keyboard in it.
    private let searchField = NSSearchField()
    private let countsLabel = NSTextField(labelWithString: "")
    private lazy var searchCell: SearchCell = {
        table.willReload = { [weak self] in self?.searchCell.holdFocus() }
        searchField.controlSize = .small
        searchField.font = NSFont.systemFont(ofSize: 11)
        searchField.placeholderString = "Search  \u{2318}F"
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.delegate = self
        searchField.toolTip = [
            "Every word must appear in the row; case and accents are ignored.",
            "column:word looks in one column: dir:, doing:, state:, model:, effort:, branch:, tag:, id:, cache:, cpu:, launched:",
            "-word hides the rows that have it; \"two words\" keeps a phrase together.",
            "Esc clears; Esc again or \u{2193} goes back to the list.",
        ].joined(separator: "\n")
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.widthAnchor.constraint(equalToConstant: 130).isActive = true
        countsLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countsLabel.lineBreakMode = .byTruncatingTail
        countsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [searchField, countsLabel])
        stack.orientation = .horizontal
        stack.spacing = 8
        return SearchCell(stack, field: searchField)
    }()
    private var search = SessionSearch("")
    /// Every session in the last snapshot; `rows` is what the filter lets through.
    private var allRows: [(session: Session, past: Bool)] = []
    private var watcher: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var sessionsWatcher: DispatchSourceFileSystemObject?
    private var paintedOnce = false
    private var noteToken: UUID?
    private var counts = ""
    private let emptyLabel = NSTextField(labelWithString: "No session has drawn a status line yet.")

    /// `fixture` stands in for the live snapshot in a self-test run, which starts no watcher,
    /// timer, subprocess or request.
    init(fixture: Snapshot? = nil) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1560, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "CC Sessions"
        // Closing the list leaves the app running (see applicationShouldTerminateAfterLastWindowClosed).
        window.isReleasedWhenClosed = false
        window.subtitle = "Agent Bar Hopping"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Palette.background
        window.clearFocusAtLaunch()
        super.init(window: window)
        build()
        // The window is exactly as wide as its columns, the spacing between them
        // and the scroller beside them — miss any of those and the table
        // overflows by a hair and grows a horizontal scroll bar.
        let scroller = NSScroller.scrollerWidth(
            for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle)
        let fitted =
            columns.reduce(0) { $0 + $1.width }
            + table.intercellSpacing.width * CGFloat(columns.count)
            + max(scroller, 16) + 2
        window.contentMinSize = NSSize(width: 720, height: 280)
        // Fills the screen's usable area (Dock and menu bar stay visible) on every launch.
        WindowPlacement.apply(window, launch: .maximized, minSize: window.contentMinSize, autosave: "AgentBarHopping")
        window.setFrameAutosaveName("AgentBarHopping")
        // A frame saved before a column was added would cut the new one off.
        if let restored = window.contentView?.frame.width, restored < fitted {
            window.setContentSize(NSSize(width: fitted, height: window.contentView?.frame.height ?? 720))
        }
        if selfTest {
            apply(fixture, loads: [:], reused: [], cost: nil, footprint: 0)
            return
        }
        startWatching()
        NotificationCenter.default.addObserver(forName: .tellWindow, object: nil, queue: .main) { [weak self] n in
            if let message = n.userInfo?["message"] as? String { self?.note(message, seconds: 12) }
        }
        events.onChange = { [weak self] in self?.refreshTable() }
        sshGuard.onChange = { [weak self] in self?.refreshTable() }
        sshGuard.start()
        repoTags.onChange = { [weak self] in
            self?.tagsChanged()
            self?.repoTagsSheet?.redraw()
        }
        repoTags.start()
        latest.onChange = { [weak self] in self?.refreshTable(full: true) }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            refreshUsageOnce()
            DispatchQueue.main.async { self?.reload() }
        }
        reload()
        startHotKey()    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func build() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = Palette.background.cgColor

        // A line of feedback, in its own bar under the table: whole, on as many lines as it needs.
        statusLabel.textColor = .labelColor
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 0
        statusLabel.cell?.wraps = true
        statusLabel.cell?.isScrollable = false
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        // The account-wide quotas, once, above a table whose rows may run long.
        quotaBar.orientation = .horizontal
        // Each quota is two rows, the reading and its pace; their tops line up.
        quotaBar.alignment = .top
        quotaBar.spacing = 32
        quotaBar.translatesAutoresizingMaskIntoConstraints = false
        quotaBar.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openUsage)))
        usageButton.isBordered = false
        // Sized to the 11pt caption it sits beside: a default button is taller than the
        // line and its image overflows above it.
        usageButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Usage")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .regular))
        usageButton.imagePosition = .imageOnly
        usageButton.imageScaling = .scaleProportionallyDown
        usageButton.contentTintColor = Palette.dim
        usageButton.target = self
        usageButton.action = #selector(openUsage)
        usageButton.toolTip = "Usage: weekly limit, cloud credit, extra spending, Fable's share and where the week went"
        usageButton.translatesAutoresizingMaskIntoConstraints = false
        refreshButton.isBordered = false
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh now")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .regular))
        refreshButton.imagePosition = .imageOnly
        refreshButton.imageScaling = .scaleProportionallyDown
        refreshButton.contentTintColor = Palette.dim
        refreshButton.target = self
        refreshButton.action = #selector(forceRefresh)
        refreshButton.toolTip = "Refresh now: read every session, the detached tmux sessions and the quotas again"
        refreshButton.setAccessibilityLabel("Refresh now")
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        buildColumns()
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = Palette.background
        table.gridColor = Palette.frame
        table.gridStyleMask = [.solidHorizontalGridLineMask]
        // Two lines in every cell: what the status line draws, and what it means.
        table.rowHeight = ceil(barFont.boundingRectForFont.height) + 16 + 12
        table.usesAlternatingRowBackgroundColors = false
        // AppKit's own highlight rewrites the fonts and colours of the labels
        // inside a row, so the band is drawn by SessionRowView instead. Selection
        // itself stays on: it is how the keyboard reaches a row.
        table.selectionHighlightStyle = .none
        table.allowsTypeSelect = false
        table.allowsEmptySelection = true
        // ⌘-click and ⇧-click select several rows, for Resume Selected Sessions.
        table.allowsMultipleSelection = true
        table.target = self
        // A double-click on the columns that name a session goes to its terminal.
        table.doubleAction = #selector(showClickedTerminal)
        // Right-click anywhere on a row: built when it opens, for the clicked row.
        let rowMenu = NSMenu()
        rowMenu.delegate = self
        table.menu = rowMenu
        // The default spacing plus per-cell padding is most of the row's width.
        table.intercellSpacing = NSSize(width: 4, height: 0)
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.setAccessibilityLabel("Sessions")
        // Hover follows the mouse, and the scroll under a still mouse.
        table.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
        gridScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: gridScroll.contentView, queue: .main
        ) { [weak self] _ in self?.updateHover() }
        gridScroll.documentView = table
        gridScroll.hasVerticalScroller = true
        gridScroll.hasHorizontalScroller = false
        gridScroll.drawsBackground = false
        gridScroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.textColor = Palette.dim
        emptyLabel.font = NSFont.systemFont(ofSize: 13)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        buildSoundBar()
        content.addSubview(quotaBar)
        content.addSubview(usageButton)
        content.addSubview(soundBar)
        content.addSubview(gridScroll)
        content.addSubview(emptyLabel)
        content.addSubview(refreshButton)
        // Its own strip under the table, so the controls at the top never move for it.
        guardsLabel.textColor = Palette.yellow
        guardsLabel.font = NSFont.systemFont(ofSize: 11)
        guardsLabel.toolTip = "Turned off in the Guards menu; each stays off until turned back on there"
        buildSendBar()
        bottomStack.orientation = .vertical
        bottomStack.alignment = .leading
        bottomStack.spacing = 8
        bottomStack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 10, right: 16)
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        bottomStack.addArrangedSubview(sendBar)
        bottomStack.addArrangedSubview(guardsLabel)
        bottomStack.addArrangedSubview(statusLabel)
        content.addSubview(bottomStack)
        bottomLine.boxType = .separator
        bottomLine.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bottomLine)
        tableToBottom = gridScroll.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        tableToStrip = gridScroll.bottomAnchor.constraint(equalTo: bottomStack.topAnchor)

        NSLayoutConstraint.activate([
            bottomStack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomStack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomStack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sendBar.widthAnchor.constraint(equalTo: bottomStack.widthAnchor, constant: -32),
            guardsLabel.trailingAnchor.constraint(lessThanOrEqualTo: bottomStack.trailingAnchor, constant: -16),
            statusLabel.widthAnchor.constraint(equalTo: bottomStack.widthAnchor, constant: -32),
            bottomLine.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomLine.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomLine.topAnchor.constraint(equalTo: bottomStack.topAnchor),
            quotaBar.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            quotaBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            usageButton.leadingAnchor.constraint(equalTo: quotaBar.trailingAnchor, constant: 8),
            usageButton.topAnchor.constraint(equalTo: quotaBar.topAnchor, constant: 1),
            usageButton.widthAnchor.constraint(equalToConstant: 12),
            usageButton.heightAnchor.constraint(equalToConstant: 12),
            usageButton.trailingAnchor.constraint(lessThanOrEqualTo: soundBar.leadingAnchor, constant: -16),
            // The sound settings take the space right of the quotas.
            soundBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            // Level with the bottom of the quotas, so it sits on the table.
            soundBar.bottomAnchor.constraint(equalTo: quotaBar.bottomAnchor),
            gridScroll.topAnchor.constraint(equalTo: quotaBar.bottomAnchor, constant: 12),
            gridScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            gridScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: gridScroll.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: gridScroll.topAnchor, constant: 60),
            // On the header row, at its right end.
            refreshButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            refreshButton.centerYAnchor.constraint(equalTo: gridScroll.topAnchor, constant: (table.headerView?.frame.height ?? 28) / 2),
            refreshButton.widthAnchor.constraint(equalToConstant: 18),
            refreshButton.heightAnchor.constraint(equalToConstant: 18),
        ])
        statusLabel.changed = { [weak self] in self?.fitBottomStrip() }
        drawGuardsLabel()
    }

    private struct Column {
        let key: String
        let title: String
        let width: CGFloat
    }

    // Widths are the content's, not round numbers: the row has twelve columns and
    // every spare point pushes the last one off the screen.
    // Widths are the content's, not round numbers: every spare point pushes the
    // last column off the screen. The account-wide quotas are not here — they are
    // the same for every session, so they live in the bar above the table.
    private let columns: [Column] = [
        Column(key: "age", title: "Last Seen", width: 74),
        // Beside the directory, as the heat stripe sits beside the cache: the
        // session's dots, stacked, without a title.
        Column(key: "dots", title: "", width: 12),
        Column(key: "cwd", title: "Directory", width: 164),
        Column(key: "topic", title: "Doing", width: 300),
        Column(key: "state", title: "State", width: 112),
        // Beside the state: what a session is doing and how long its cache has
        // are read together.
        Column(key: "cache", title: "Cache", width: 140),
        Column(key: "heat", title: "", width: 10),
        Column(key: "model", title: "Model", width: 74),
        Column(key: "effort", title: "Effort", width: 60),
        Column(key: "context", title: "Context", width: 82),
        Column(key: "sound", title: "Sound", width: 60),
        Column(key: "tokens", title: "Tokens", width: 88),
        Column(key: "memory", title: "Memory", width: 72),
        Column(key: "cpu", title: "CPU", width: 60),
        Column(key: "started", title: "Launched at", width: 112),
        Column(key: "git", title: "Branch", width: 132),
    ]

    private func buildColumns() {
        for spec in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(spec.key))
            column.title = spec.title
            column.headerCell = PaddedHeaderCell(textCell: spec.title)
            column.width = spec.width
            column.minWidth = 16
            // A header follows its cells, or the two disagree. Model and effort
            // face each other across the gap, so the pair reads as one unit.
            switch spec.key {
            case "context", "sound": column.headerCell.alignment = .center
            case "age": column.headerCell.alignment = .right
            case "model", "cache", "tokens", "memory", "cpu": column.headerCell.alignment = .right
            case "effort": column.headerCell.alignment = .left
            default: break
            }
            // Each column sorts by what it means, not by the text it shows:
            // model by capability, effort by level, cache by time left.
            column.sortDescriptorPrototype = NSSortDescriptor(key: spec.key, ascending: true)
            table.addTableColumn(column)
        }
        // The caches about to go cold first, until a header is clicked; with
        // nothing warm that is the most recently active first.
        table.sortDescriptors = [NSSortDescriptor(key: "cache", ascending: true)]
        table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("cache"))?.title = "Cache · soonest"
    }

    // MARK: Sound settings

    /// The global sound settings, in the header's spare room: the switch, the
    /// volume and the pack on one line, which events sound on the next.
    /// Everything applies at once; a session can override the switch in the
    /// Sound column.
    private func buildSoundBar() {
        soundBar.orientation = .vertical
        soundBar.alignment = .trailing
        soundBar.spacing = 6
        soundBar.translatesAutoresizingMaskIntoConstraints = false
        soundControls.report = { [weak self] line in self?.note(line) }
        packButton.isBordered = false
        packButton.target = self
        packButton.action = #selector(openPacks)
        // A fixed width, so the name's length never moves the volume row beside it:
        // 130pt holds 21 characters, which covers 95% of the registry's ids; the
        // longest (31) is cut at the end and shown whole in the tooltip.
        packButton.translatesAutoresizingMaskIntoConstraints = false
        packButton.widthAnchor.constraint(equalToConstant: 130).isActive = true
        packButton.alignment = .right
        packButton.lineBreakMode = .byTruncatingTail
        drawPackButton()
        // The switch changes the Sound column; a new pack changes the button.
        NotificationCenter.default.addObserver(
            forName: SoundControls.changed, object: nil, queue: .main
        ) { [weak self] _ in
            self?.drawPackButton()
            self?.refreshTable()
        }
        // The pack sits at the right edge, over the end of the event row; the
        // gap before it takes up the difference. The list's own controls are
        // not here: they sit in the top row, beside the counts they narrow.
        let gap = NSView()
        gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        filterPopup.controlSize = .small
        filterPopup.font = NSFont.systemFont(ofSize: 11)
        filterPopup.isBordered = false
        filterPopup.target = self
        filterPopup.action = #selector(filterChanged)
        filterPopup.toolTip = "Show only the sessions with one tag"
        drawFilterPopup()
        repoTagsButton.isBordered = false
        repoTagsButton.attributedTitle = NSAttributedString(
            string: "repo tags", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: Palette.dim])
        repoTagsButton.target = self
        repoTagsButton.action = #selector(openRepoTags)
        repoTagsButton.toolTip = "Repo Tags: every tag in local-repos-list, its colour and its folders"
        let top = NSStackView(views: [soundControls.volumeRow, gap, packButton])
        listControls.setViews([filterPopup, repoTagsButton], in: .leading)
        // As wide as its controls: nothing else fixes its width, and stretched it
        // keeps them at its left, away from the right edge.
        listControls.setHuggingPriority(.defaultHigh, for: .horizontal)
        listControls.spacing = 12
        listControls.translatesAutoresizingMaskIntoConstraints = false
        top.spacing = 8
        top.distribution = .fill
        // The list's controls, one row above the sound controls.
        soundBar.addArrangedSubview(listControls)
        soundBar.addArrangedSubview(top)
    }

    /// The plus in the first cell of the tool's own row: opens New Session.
    private func newSessionCell() -> NSView {
        let available = cloPath != nil
        let image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New session")
        image?.isTemplate = true
        // The button is the whole cell, so a click anywhere in it counts; the table sizes it.
        let button = PlusCellButton(frame: .zero)
        button.image = image
        button.target = self
        button.action = #selector(openNewSession)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        button.contentTintColor = Palette.dim
        button.isEnabled = available
        button.toolTip = available ? "New session" + (hotKey.active.map { "  " + $0.display } ?? "") : "clo not on PATH"
        button.setAccessibilityLabel("New session")
        return button
    }

    /// One entry per distinct session directory, newest Last Seen first, as `~/…`
    /// with the repo tags local-repos-list gives it; folders gone from disk are left out.
    private func newSessionFolders() -> [NewSessionFolder] {
        var newest: [String: Double] = [:]
        for row in allRows {
            guard let dir = row.session.summary.project_dir, !dir.isEmpty else { continue }
            let full = (dir as NSString).expandingTildeInPath
            newest[full] = max(newest[full] ?? 0, row.session.active_at ?? row.session.updated_at)
        }
        return newest.sorted { $0.value > $1.value }.compactMap { dir, _ in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return nil }
            return NewSessionFolder(
                dir: dir, shown: (dir as NSString).abbreviatingWithTildeInPath,
                tags: tagStore.marks(nil, dir).tags.map(\.name))
        }
    }

    /// Registers the recorded shortcut, if there is one, and answers its presses.
    private func startHotKey() {
        hotKey.onPress = { [weak self] in self?.openNewSession() }
        if let error = hotKey.set(shortcutStore.current) { log("new session shortcut: \(error)") }
        listHotKey.onPress = { [weak self] in self?.toggleSessionsList() }
        if let error = listHotKey.set(shortcutStore.list) { log("sessions list shortcut: \(error)") }
        listHotKey2.onPress = { [weak self] in self?.toggleSessionsList() }
        if let error = listHotKey2.set(shortcutStore.list2) { log("sessions list shortcut 2: \(error)") }
    }

    /// The list shortcut, like a hotkey window: brings the list forward, and hides the
    /// app again, returning focus to the one before, when the list is already in front.
    @objc func toggleSessionsList() {
        guard let window = window else { return }
        if NSApp.isActive, window.isVisible, window.isKeyWindow {
            NSApp.hide(nil)
            return
        }
        NSApp.unhide(nil)
        if window.isMiniaturized { window.deminiaturize(nil) }
        AppWindow.show(window)
    }

    /// Session ▸ Show Sessions Shortcut…
    @objc func openListShortcutSettings() {
        if listShortcutWindow == nil {
            listShortcutWindow = ShortcutWindow(
                title: "Show Sessions Shortcuts", purpose: "show this list, and again to hide it",
                slots: [
                    .init(current: listHotKey.active) { [weak self] in self?.applyListShortcut($0) },
                    .init(current: listHotKey2.active) { [weak self] in self?.applyListShortcut2($0) },
                ])
        }
        listShortcutWindow?.showWindow(nil)
        listShortcutWindow?.window?.makeKeyAndOrderFront(nil)
    }

    /// Makes `shortcut` the list's hot key and keeps it; the reason it was refused otherwise.
    private func applyListShortcut(_ shortcut: Shortcut?) -> String? {
        if let refusal = listHotKey.set(shortcut) { return refusal }
        shortcutStore.saveList(shortcut)
        return nil
    }

    private func applyListShortcut2(_ shortcut: Shortcut?) -> String? {
        if let refusal = listHotKey2.set(shortcut) { return refusal }
        shortcutStore.saveList2(shortcut)
        return nil
    }

    /// Session ▸ Format Problems…, and a click on the red tool row: every broken
    /// expectation in words, with what to do.
    @objc func openFormatProblems() {
        if healthWindow == nil {
            healthWindow = HealthWindow()
            healthWindow?.window?.center()
        }
        healthWindow?.update(healthIssues)
        healthWindow?.show()
    }

    /// Session ▸ Agent Durations…: running units against their forecasts, and the repos that have units.
    @objc func openDurations() {
        if durationsWindow == nil {
            durationsWindow = DurationsWindow()
            durationsWindow?.window?.center()
        }
        durationsWindow?.show()
    }

    /// Session ▸ Usage…, and a click on the quota bar: shows the Usage window with the
    /// last reading, then asks for a fresher one; the call is age- and lock-gated.
    @objc func openUsage() {
        if usageWindow == nil {
            usageWindow = UsageWindow()
            usageWindow?.window?.center()
            usageWindow?.onQuery = { [weak self] sources, done in
                DispatchQueue.global(qos: .utility).async {
                    for source in sources.sorted(by: { $0.rawValue < $1.rawValue }) { queryUsageSourceNow(source) }
                    DispatchQueue.main.async {
                        done()
                        self?.reload()
                    }
                }
            }
        }
        usageWindow?.update(lastUsage, weekly: lastWeekly)
        usageWindow?.show()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            refreshUsageOnce()
            DispatchQueue.main.async { self?.reload() }
        }
    }

    /// Session ▸ Leaderboard…: the sessions and folders ranked by what they cost, this week, last week or ever.
    @objc func openLeaderboard() {
        if leaderboardWindow == nil {
            leaderboardWindow = LeaderboardWindow()
            leaderboardWindow?.window?.center()
        }
        leaderboardWindow?.present()
    }

    /// Session ▸ New Session Shortcut…
    @objc func openShortcutSettings() {
        if shortcutWindow == nil {
            shortcutWindow = ShortcutWindow(
                title: "New Session Shortcut", purpose: "open the New Session window", current: hotKey.active
            ) { [weak self] shortcut in
                self?.applyShortcut(shortcut)
            }
        }
        shortcutWindow?.showWindow(nil)
        shortcutWindow?.window?.makeKeyAndOrderFront(nil)
    }

    /// Makes `shortcut` the hot key and keeps it; the reason it was refused otherwise.
    private func applyShortcut(_ shortcut: Shortcut?) -> String? {
        if let refusal = hotKey.set(shortcut) { return refusal }
        shortcutStore.save(shortcut)
        // The plus button's tooltip names the combination.
        table.reloadData(forRowIndexes: IndexSet(integer: 0), columnIndexes: IndexSet(table.tableColumns.indices))
        return nil
    }

    /// Shows the New Session window, the plus button's and the shortcut's one path: a
    /// second press focuses the one already open. It touches no other window.
    @objc func openNewSession() {
        guard cloPath != nil else { return }
        if let open = newSessionWindow, open.window?.isVisible == true {
            open.show()
            return
        }
        let created = NewSessionWindow(folders: newSessionFolders()) { command in runInNewTab(command) }
        created.onClose = { [weak self] in self?.newSessionWindow = nil }
        newSessionWindow = created
        created.show()
    }

    /// "All sessions", then one entry per tag with its dot. A filter on a tag
    /// that has since been deleted falls back to all.
    private func drawFilterPopup() {
        if case .tag(let name)? = tagFilter, !tagStore.tags.contains(where: { $0.name == name }),
            !tagStore.repoTags.contains(name), !shownLabels.contains(where: { $0.name == name })
        {
            tagFilter = nil
        }
        filterPopup.removeAllItems()
        filterChoices = []
        let menu = filterPopup.menu ?? NSMenu()
        func add(_ title: String, _ image: NSImage?, _ choice: TagFilter?) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = image
            menu.addItem(item)
            filterChoices.append(choice)
        }
        add("All sessions", nil, nil)
        menu.addItem(.separator())
        filterChoices.append(nil)
        for colour in TagColour.all { add(colour.name, tagDot(colour.color), .dot(colour.hex)) }
        if !tagStore.tags.isEmpty {
            menu.addItem(.separator())
            filterChoices.append(nil)
            for tag in tagStore.tags { add(tag.name, tagDot(tag.color), .tag(tag.name)) }
        }
        // What the sessions in the list work on.
        let own = Set(tagStore.tags.map(\.name))
        let work = shownLabels.filter { !own.contains($0.name) }
        if !work.isEmpty {
            menu.addItem(.separator())
            filterChoices.append(nil)
            for mark in work { add(mark.name, tagDot(mark.color), .tag(mark.name)) }
        }
        // local-repos-list's tags, each with its colour when it has one.
        let repoTags = tagStore.repoTags.filter { !own.contains($0) }
        if !repoTags.isEmpty {
            menu.addItem(.separator())
            filterChoices.append(nil)
            let colours = tagStore.file.repos.reduce(into: [String: String]()) { $0.merge($1.colors) { a, _ in a } }
            for name in repoTags {
                add(name, tagDot(colours[name].map { TagColour(name: "", hex: $0).color } ?? .clear), .tag(name))
            }
        }
        filterPopup.selectItem(at: filterChoices.firstIndex { $0 == tagFilter && $0 != nil } ?? 0)
    }

    /// The names of what the listed sessions work on, each once, in order.
    private var shownLabels: [Mark] {
        let marks = allRows.compactMap { $0.session.summary.session_id.flatMap { tagStore.labels[$0] }?.marks.first }
        var seen = Set<String>()
        return marks.filter { seen.insert($0.name).inserted }.sorted { $0.name < $1.name }
    }

    @objc private func filterChanged() {
        let index = filterPopup.indexOfSelectedItem
        tagFilter = index >= 0 && index < filterChoices.count ? filterChoices[index] : nil
        applyFilter()
    }

    /// The filter in words, for the empty list.
    private var filterWords: String {
        switch tagFilter {
        case .dot(let hex)?: return "the \(TagColour.all.first { $0.hex == hex }?.name.lowercased() ?? "") dot"
        case .tag(let name)?: return "the tag \(name)"
        case nil: return "that tag"
        }
    }

    /// Whether a session gets through the tag filter and the search.
    private func passes(_ entry: (session: Session, past: Bool)) -> Bool {
        let s = entry.session.summary
        guard tagStore.matches(tagFilter, s.session_id, s.project_dir) else { return false }
        return search.isEmpty || search.matches(searchFields(entry.session, past: entry.past))
    }

    /// What the empty list says when the filters leave nothing.
    private var emptyWords: String {
        if allRows.isEmpty { return "No session has drawn a status line yet." }
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        if search.isEmpty { return "No session has \(filterWords)." }
        return tagFilter == nil ? "No session matches \u{201C}\(query)\u{201D}." : "No session with \(filterWords) matches \u{201C}\(query)\u{201D}."
    }

    @objc private func searchChanged() {
        let next = SessionSearch(searchField.stringValue)
        guard next != search else { return }
        search = next
        applyFilter()
        table.reloadData(forRowIndexes: IndexSet(integer: 0), columnIndexes: IndexSet(table.tableColumns.indices))
    }

    /// The search as if typed, for the window's picture.
    func typeSearch(_ query: String) {
        searchField.stringValue = query
        searchChanged()
    }

    /// ⌘F: the keyboard to the search, its text selected to type over.
    @objc func focusSearch() {
        table.scrollRowToVisible(0)
        window?.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectAll(nil)
    }

    /// Esc in the search clears it, and on an empty search hands the keyboard back to the list.
    private func clearSearch() {
        if searchField.stringValue.isEmpty {
            focusTable()
            return
        }
        searchField.stringValue = ""
        searchChanged()
    }

    /// Rows from the last snapshot through the tag filter, sorted and drawn.
    private func applyFilter() {
        let keep = keptSelection
        rows = allRows.filter(passes)
        emptyLabel.stringValue = emptyWords
        emptyLabel.isHidden = !rows.isEmpty
        sortRows()
        refreshTable(full: true)
        select(keep)
    }

    /// After a tag changes: the popup lists it, and the rows show it.
    private func tagsChanged() {
        finishedSearchText = [:]
        drawFilterPopup()
        drawTagPick()
        applyFilter()
    }

    private func drawPackButton() {
        let title = NSMutableAttributedString(
            string: events.current.pack, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: Palette.text])
        title.append(NSAttributedString(
            string: " ›", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: Palette.dim]))
        packButton.attributedTitle = title
        packButton.setAccessibilityLabel("Sound pack \(events.current.pack), choose another")
        packButton.toolTip = "\(events.current.pack): hear, choose and install sound packs"
    }

    @objc private func openPacks() {
        if packBrowser == nil {
            packBrowser = PackBrowser(store: packStore, events: events)
            packBrowser?.window?.center()
        }
        packBrowser?.present()
    }

    // MARK: Loading

    /// The width the whole row would be drawn at. The grid shows segments rather
    /// than rows, so this only decides how the unused `rows` come back.
    private func rowColumns() -> Int { 120 }

    /// The table takes focus on launch: arrow keys should work without a click.
    func focusTable() {
        window?.makeFirstResponder(table)
    }

    /// The problems a self-test run finds in this window, built over fixture sessions.
    /// Checks the columns, the filter, the empty label, the buttons and the window's layout.
    /// Milliseconds a refresh with nothing changed, a full one, and drawing every row's cells take.
    func benchReport() -> String {
        func ms(_ body: () -> Void) -> Int {
            let start = DispatchTime.now().uptimeNanoseconds
            body()
            return Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        window?.contentView?.layoutSubtreeIfNeeded()
        let same = ms { refreshTable() }
        let full = ms { refreshTable(full: true) }
        let cells = ms {
            for row in 0..<table.numberOfRows { for col in table.tableColumns.indices { _ = table.view(atColumn: col, row: row, makeIfNecessary: true) } }
        }
        let sorted = ms { sortRows() }
        // A keystroke in the search, then clearing it.
        searchField.stringValue = "fixture 1"
        let searched = ms { searchChanged() }
        searchField.stringValue = "fixture 12"
        let typed = ms { searchChanged() }
        let matched = rows.count
        searchField.stringValue = ""
        searchChanged()
        // A flick through the whole list, fifteen rows a frame.
        refreshTable(full: true)
        table.scroll(NSPoint.zero)
        table.layoutSubtreeIfNeeded()
        var frames = 0
        let scroll = ms {
            var y: CGFloat = 0
            while y < table.bounds.height {
                table.enclosingScrollView?.contentView.scroll(to: NSPoint(x: 0, y: y))
                table.enclosingScrollView.map { $0.reflectScrolledClipView($0.contentView) }
                table.layoutSubtreeIfNeeded()
                y += table.rowHeight * 15
                frames += 1
            }
        }
        return "bench: \(rows.count) rows: refresh unchanged \(same)ms, full \(full)ms, every cell \(cells)ms, sort \(sorted)ms, search first \(searched)ms, next key \(typed)ms (\(matched) match), "
            + "scroll \(scroll)ms over \(frames) frames (\(frames > 0 ? scroll * 1000 / frames : 0)us a frame)"
    }

    func selfTestProblems(fixture: Snapshot) -> [String] {
        var problems: [String] = []
        guard let window else { return ["no window"] }
        let auto = ["my", "fork", "generated", "sample-tag", "third-party"].map(TagStore.autoHex)
        if Set(auto).count != auto.count || TagStore.autoHex("my") != auto[0] || auto.contains(where: { $0.count != 6 }) {
            problems.append("auto tag colours are not distinct and stable: \(auto)")
        }
        window.layoutIfNeeded()

        // A bundle a reinstall replaced is told apart from the installed one.
        if !replacedBundle(at: "/x/CC Sessions.app.previous") || !replacedBundle(at: "/nonexistent/CC Sessions.app")
            || replacedBundle(at: NSHomeDirectory()) {
            problems.append("replacedBundle misjudges a swapped-aside, a missing or an existing bundle")
        }
        let jobs = BusyJobs(); jobs.begin("a"); jobs.begin("a"); jobs.end("a")
        if jobs.running != ["a"] { problems.append("busy jobs miscount") }
        jobs.end("a"); jobs.end("a")
        if !jobs.running.isEmpty { problems.append("busy jobs stay busy") }
        // An install that writes a new executable over the old path, as the one on Nov 23 did, is a
        // replacement too: missing it once cost the user's iTerm Automation grant.
        do {
            let bundle = selfTestRoot.appendingPathComponent("Replaced.app")
            let executable = bundle.appendingPathComponent("Contents/MacOS/Replaced")
            try? fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("old".utf8).write(to: executable)
            let launched = fileIdentity(executable.path)
            let sameBefore = replacedBundle(at: bundle.path, executable: executable.path, launched: launched)
            let fresh = bundle.appendingPathComponent("Contents/MacOS/Replaced.new")
            try? Data("new".utf8).write(to: fresh)
            _ = try? fm.replaceItemAt(executable, withItemAt: fresh)
            let replacedAfter = replacedBundle(at: bundle.path, executable: executable.path, launched: launched)
            if launched == nil || sameBefore || !replacedAfter {
                problems.append("replacedBundle misses a new executable written over the bundle's own path")
            }
        }
        // iTerm's stock "Default" beside a synced "Default": a restored tab asks for the default profile
        // itself, never the shared name, or it comes back in the stock profile's font.
        do {
            let plist = selfTestRoot.appendingPathComponent("iterm2.plist")
            let prefs: [String: Any] = [
                "Default Bookmark Guid": "SYNCED",
                "New Bookmarks": [["Name": "Default", "Guid": "STOCK"], ["Name": "Default", "Guid": "SYNCED"],
                                  ["Name": "Hotkey Window", "Guid": "HOTKEY"]],
            ]
            try? PropertyListSerialization.data(fromPropertyList: prefs, format: .binary, options: 0).write(to: plist)
            let profiles = itermProfileNames(plist: plist.path)
            if profiles.counts["Default"] != 2 || profiles.defaultName != "Default"
                || itermProfileClause("Default", profiles) != "default profile"
                || itermProfileClause("Hotkey Window", profiles) != "profile \"Hotkey Window\"" {
                problems.append("a restored tab under a profile name iTerm has twice is not made with the default profile")
            }
        }

        // A session with no reported context shows the transcript's estimate, marked as one.
        if let row = rows.firstIndex(where: { $0.session.summary.session_id == "fixture-b" }) {
            let cell = content("context", row: row)
            if cell.percent != 41 || !cell.estimated { problems.append("the context cell shows \(String(describing: cell.percent)) (estimated: \(cell.estimated)), want an estimate of 41") }
        } else {
            problems.append("fixture-b is not in the list")
        }

        // The refresh button sits at the right end of the table's header row.
        if let header = table.headerView, let content = window.contentView {
            let button = content.convert(refreshButton.bounds, from: refreshButton)
            let strip = content.convert(header.bounds, from: header)
            if abs(button.midY - strip.midY) > 2 { problems.append("refresh button is not on the header row: \(button) vs \(strip)") }
            if content.bounds.maxX - button.maxX > 16 || button.minX < content.bounds.midX { problems.append("refresh button is not at the right end: \(button)") }
        } else {
            problems.append("no table header to hold the refresh button")
        }

        // Order hold: kept order while interacting, released after the grace period and at the cap.
        var hold = OrderHold()
        let t0 = Date()
        if hold.held(interacting: false, now: t0) { problems.append("order held with no interaction") }
        if !hold.held(interacting: true, now: t0) { problems.append("order not held while on a row") }
        if !hold.held(interacting: false, now: t0 + 1) { problems.append("order released inside the grace period") }
        if hold.held(interacting: false, now: t0 + 3) { problems.append("order still held after the grace period") }
        _ = hold.held(interacting: true, now: t0 + 10)
        if !hold.held(interacting: true, now: t0 + 10 + OrderHold.cap - 1) { problems.append("hold ended before the cap") }
        if hold.held(interacting: true, now: t0 + 10 + OrderHold.cap + 1) { problems.append("hold outlasts the cap") }
        let kept = OrderHold.keep(Array(rows.reversed()), like: rows.compactMap { $0.session.summary.session_id })
        if kept.map({ $0.session.summary.session_id }) != rows.map({ $0.session.summary.session_id }) {
            problems.append("kept order differs from the shown order")
        }

        // A tty that appeared since the last poll carries no launcher or detached state until a poll has run after it.
        do {
            let savedTtys = detachedPaneTtys, savedLaunchers = paneLaunchers, savedUnverified = unverifiedTtys
            detachedPaneTtys = ["/dev/fixture-attached"]
            paneLaunchers = ["/dev/fixture-attached": "orchestrator-1f"]
            unverifiedTtys = ["/dev/fixture-attached": 5]
            if launcher(tty: "/dev/fixture-attached") != nil || liveDotGlyph(tty: "/dev/fixture-attached") != "●" {
                problems.append("an unverified tty still shows a launcher or the detached dot")
            }
            if unverifiedAfter(poll: 4, unverifiedTtys).count != 1 || !unverifiedAfter(poll: 5, unverifiedTtys).isEmpty {
                problems.append("a poll verifies the wrong ttys")
            }
            unverifiedTtys = [:]
            if launcher(tty: "/dev/fixture-attached") != "orchestrator-1f" || liveDotGlyph(tty: "/dev/fixture-attached") != "◇" {
                problems.append("a verified tty loses its launcher or detached dot")
            }
            detachedPaneTtys = savedTtys
            paneLaunchers = savedLaunchers
            unverifiedTtys = savedUnverified
        }

        // Live sessions: attached first, detached after, under any sort.
        do {
            let savedTtys = detachedPaneTtys, savedLaunchers = paneLaunchers
            detachedPaneTtys = ["/dev/fixture-attached"]
            paneLaunchers = [:]
            sortRows()
            let live = rows.filter { !$0.past }.map { $0.session.summary.session_id }
            if live != ["fixture-b", "fixture-a"] { problems.append("live order is \(live), want attached fixture-b first") }
            detachedPaneTtys = savedTtys
            // An agent-launched session goes below the owner's own, under a heading, naming its launcher.
            paneLaunchers = ["/dev/fixture-attached": "orchestrator-1f"]
            sortRows()
            let grouped = rows.filter { !$0.past }.map { $0.session.summary.session_id }
            if grouped != ["fixture-b", "fixture-a"] { problems.append("live order with an agent-launched session is \(grouped), want fixture-a last") }
            if !startsAgentGroup(1) || startsAgentGroup(0) { problems.append("the Agent-launched heading is not on the first agent-launched row") }
            // The heading row is taller once the reorder lands, though the row count did not change.
            refreshTable(full: true)
            table.layoutSubtreeIfNeeded()
            if table.rect(ofRow: 2).height != table.rowHeight + SessionRowView.headingPadding {
                problems.append("the Agent-launched row is \(table.rect(ofRow: 2).height) high after a reorder, want \(table.rowHeight + SessionRowView.headingPadding)")
            }
            if !content("topic", row: 1).text.string.contains("orchestrator-1f launched") { problems.append("an agent-launched row does not name its launcher") }
            paneLaunchers = savedLaunchers
            sortRows()
            // Finished sessions stay newest first even under Doing, whose names would put "fourth" before "third".
            let savedSort = table.sortDescriptors
            settingSort = true
            table.sortDescriptors = [NSSortDescriptor(key: "topic", ascending: true)]
            settingSort = false
            sortRows()
            let past = rows.filter { $0.past }.map { $0.session.summary.session_id }
            if past != ["fixture-c", "fixture-d"] { problems.append("finished order under Doing is \(past), want newest first") }
            settingSort = true
            table.sortDescriptors = savedSort
            settingSort = false
            sortRows()
        }

        // Columns: every declared column is in the table, in order, with its title.
        // A sorted column's title carries its order after the name ("Cache · soonest").
        let shown = table.tableColumns.map(\.title)
        if shown.count != columns.count || zip(shown, columns).contains(where: { !$0.hasPrefix($1.title) }) {
            problems.append("table columns read \(shown)")
        }
        if table.tableColumns.contains(where: { $0.width < 16 }) { problems.append("a column is narrower than 16pt") }
        problems += textCellProblems(table, name: "sessions table")

        // Rows: the tool's own row, then one per fixture session.
        let total = fixture.live.count + fixture.history.count
        if table.numberOfRows != total + 1 { problems.append("table has \(table.numberOfRows) rows, want \(total + 1)") }
        if !emptyLabel.isHidden { problems.append("the empty label shows over \(total) sessions") }

        // Filter: a dot narrows the list to its sessions; a dot nobody has shows the empty label.
        guard let first = fixture.live.first?.summary.session_id else { return problems + ["fixture has no live session"] }
        let green = TagColour.all[0]
        tagStore.toggleDot(green.hex, for: first)
        tagsChanged()
        func choose(_ filter: TagFilter?) {
            filterPopup.selectItem(at: filterChoices.firstIndex { $0 == filter && (filter != nil) } ?? 0)
            filterChanged()
        }
        choose(.dot(green.hex))
        if rows.count != 1 { problems.append("the \(green.name) dot filter keeps \(rows.count) sessions, want 1") }
        if !emptyLabel.isHidden { problems.append("the empty label shows over a filtered list") }
        tagStore.toggleDot(green.hex, for: first)
        tagsChanged()
        if rows.count != 0 { problems.append("a dot nobody has keeps \(rows.count) sessions, want 0") }
        if emptyLabel.isHidden || !emptyLabel.stringValue.hasPrefix("No session has") {
            problems.append("the empty label does not explain an empty filter: \(emptyLabel.stringValue)")
        }
        choose(nil)
        if rows.count != total { problems.append("All sessions shows \(rows.count), want \(total)") }

        // What a session works on: its name and task are tags, the name is in the filter, and its dot comes first.
        tagStore.labels = [first: SessionLabel(name: "Doors", hex: "b096ec", task: "ABC-1")]
        tagsChanged()
        let work = tagStore.marks(first, nil)
        if work.tags.map(\.name) != ["Doors", "ABC-1"] || work.dots.map(\.hex) != ["B096EC"] { problems.append("a session's label shows as \(work)") }
        choose(.tag("Doors"))
        if rows.count != 1 { problems.append("the filter on what a session works on keeps \(rows.count) sessions, want 1") }
        tagStore.labels = [:]
        tagsChanged()
        choose(nil)
        if rows.count != total { problems.append("a label that is gone still narrows the list to \(rows.count)") }

        // Search: words anywhere in the row, column:word in one column, -word for rows without it.
        let parsed = SessionSearch("Model:fable -doing:\"unit runs\" nope:x -")
        let wantTerms = [
            SessionSearch.Term(column: "model", word: "fable", negated: false),
            SessionSearch.Term(column: "topic", word: "unit runs", negated: true),
            SessionSearch.Term(column: nil, word: "nope:x", negated: false),
            SessionSearch.Term(column: nil, word: "-", negated: false),
        ]
        if parsed.terms != wantTerms { problems.append("the search reads \(parsed.terms), want \(wantTerms)") }
        if !SessionSearch("  ").isEmpty || !SessionSearch("model:").isEmpty { problems.append("a blank search or a bare column: filters") }
        func searching(_ query: String) -> [String] {
            searchField.stringValue = query
            searchChanged()
            return rows.compactMap { $0.session.summary.session_id }
        }
        for (query, want) in [
            ("fixture/three", ["fixture-c"]), ("dir:three", ["fixture-c"]), ("id:FIXTURE-B", ["fixture-b"]),
            ("doing:\"second fixture\"", ["fixture-b"]), ("named fixture", ["fixture-a"]), ("model:opus effort:high -dir:fixture/", ["fixture-b"]),
            ("model:fixture", []), ("context:12% dir:one", ["fixture-a"]),
        ] {
            let got = searching(query)
            if Set(got) != Set(want) { problems.append("searching \(query) keeps \(got), want \(want)") }
        }
        _ = searching("zzz-nothing")
        if emptyLabel.isHidden || emptyLabel.stringValue != "No session matches \u{201C}zzz-nothing\u{201D}." {
            problems.append("an empty search shows \"\(emptyLabel.stringValue)\"")
        }
        _ = drawSearchCell()
        if countsLabel.stringValue != "0 of \(total) match" { problems.append("the counts under a search read \"\(countsLabel.stringValue)\"") }
        // Typing survives the table redrawing the row the search sits in.
        _ = searching("fixture")
        table.layoutSubtreeIfNeeded()
        window.makeFirstResponder(searchField)
        if searchField.currentEditor() == nil { problems.append("the search does not take the keyboard") }
        refreshTable(full: true)
        table.reloadData(forRowIndexes: IndexSet(integer: 0), columnIndexes: IndexSet(table.tableColumns.indices))
        table.layoutSubtreeIfNeeded()
        if searchField.currentEditor() == nil { problems.append("a table reload takes the keyboard from the search") }
        clearSearch()
        if rows.count != total || !searchField.stringValue.isEmpty { problems.append("Esc leaves the search at \"\(searchField.stringValue)\" with \(rows.count) rows") }
        clearSearch()
        if window.firstResponder !== table { problems.append("Esc on an empty search does not hand the keyboard to the list") }
        _ = drawSearchCell()
        if countsLabel.stringValue != counts { problems.append("the counts after a search read \"\(countsLabel.stringValue)\", want \"\(counts)\"") }

        // Empty snapshot: the label says no session has drawn a status line yet.
        apply(Snapshot(live: [], history: [], fable: nil, weekly: nil, usage: nil, health: nil), loads: [:], reused: [], cost: nil, footprint: 0)
        if emptyLabel.isHidden || emptyLabel.stringValue != "No session has drawn a status line yet." {
            problems.append("the empty snapshot shows \"\(emptyLabel.stringValue)\"")
        }
        apply(fixture, loads: [:], reused: [], cost: nil, footprint: 0)

        // Buttons: each has a target that answers its action.
        for (name, button) in [("pack", packButton), ("repo tags", repoTagsButton)] {
            guard let action = button.action, let target = button.target, target.responds(to: action) else {
                problems.append("the \(name) button is not wired to an action")
                continue
            }
        }
        if filterPopup.target == nil || filterPopup.action == nil { problems.append("the filter popup is not wired") }

        // Guards: a bypass for all sessions covers each session and says so beside the list's controls.
        for (hook, toggle, bypassed) in [
            (GuardBypassAll.ssh, toggleSSHBypassAll, { self.sshGuard.bypassed(first) }),
            (GuardBypassAll.spawn, toggleSpawnBypassAll, { SpawnGuard.bypassed(first) }),
        ] as [(String, () -> Void, () -> Bool)] {
            if bypassed() { problems.append("\(hook) is bypassed before the Guards menu turned it off") }
            toggle()
            if !bypassed() { problems.append("\(hook) bypassed for all sessions does not cover a session") }
            if guardsLabel.isHidden { problems.append("\(hook) bypassed for all sessions shows no warning") }
            toggle()
            if bypassed() || !guardsLabel.isHidden { problems.append("\(hook) stays bypassed after the Guards menu turned it back on") }
        }

        // The per-session spawn switch makes and removes the file the subagent-guard hook reads.
        let spawnMark = SpawnGuard.file("selftest-session")
        if !spawnMark.path.hasSuffix("/subagent-guard/sessions/selftest-session.asked") {
            problems.append("the spawn guard's session file is \(spawnMark.path), not the hook's sessions/<id>.asked")
        }
        SpawnGuard.toggleBypass(for: "selftest-session")
        if !fm.fileExists(atPath: spawnMark.path) || !SpawnGuard.bypassed("selftest-session") {
            problems.append("the per-session spawn switch leaves no approval file")
        }
        SpawnGuard.toggleBypass(for: "selftest-session")
        if fm.fileExists(atPath: spawnMark.path) || SpawnGuard.bypassed("selftest-session") {
            problems.append("the per-session spawn switch does not remove its approval file")
        }

        problems += selectModeProblems(fixture: fixture)
        problems += messageBarProblems()
        let attachJSON = "{\"updated_at\": 0, \"rows\": [], \"peer_attach_id\": \"0a1b2c3d\", \"summary\": {\"session_id\": \"fixture-bg\"}, \"segments\": {}}"
        if let background = try? JSONDecoder().decode(Session.self, from: Data(attachJSON.utf8)), let other = fixture.live.first {
            problems += backgroundMenuProblems(background: background, other: other)
        } else {
            problems.append("the background session fixture did not decode")
        }

        // The list's controls end at the right edge, level with the pack name under them.
        window.contentView?.layoutSubtreeIfNeeded()
        let controlsEnd = listControls.convert(NSPoint(x: listControls.fittingSize.width, y: 0), to: soundBar).x
        if abs(controlsEnd - soundBar.bounds.width) > 1 {
            problems.append("the list's controls end \(Int(soundBar.bounds.width - controlsEnd))pt short of the right edge")
        }

        // Layout: resizes, fits the screen, shrinks to its minimum.
        problems += WindowChecks.verify(window).map { "window: \($0)" }
        return problems
    }

    /// A message shows in the bar under the table, whole, and leaves no bar behind once cleared.
    private func messageBarProblems() -> [String] {
        var problems: [String] = []
        guard let content = window?.contentView else { return ["no window for the message bar"] }
        statusLabel.stringValue = ""
        let long = String(repeating: "a long message that has to wrap ", count: 20)
        note(long)
        content.layoutSubtreeIfNeeded()
        if bottomStack.isHidden || tableToStrip?.isActive != true { problems.append("a message shows no bar under the table") }
        let bar = statusLabel.convert(statusLabel.bounds, to: content)
        if bar.maxY > gridScroll.frame.minY + 1 || bar.minY < 0 { problems.append("the message is not under the table") }
        if bar.maxX > content.bounds.width { problems.append("the message runs past the window") }
        if statusLabel.frame.height < 30 { problems.append("a long message is not wrapped") }
        statusLabel.stringValue = ""
        if !bottomStack.isHidden || tableToBottom?.isActive != true { problems.append("the message bar stays after the message") }
        return problems
    }

    /// Select mode over the fixture: a checkbox on each live row that has a peer name and none on a
    /// finished one, the bar under the table, Send only with a tick and a message, and all of it gone on leaving.
    private func selectModeProblems(fixture: Snapshot) -> [String] {
        var problems: [String] = []
        guard let pick = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "dots" }) else {
            return ["no dots column"]
        }
        func box(_ id: String) -> NSButton? {
            guard let row = rows.firstIndex(where: { $0.session.summary.session_id == id }) else { return nil }
            return (table.view(atColumn: pick, row: row + 1, makeIfNecessary: true) as? CentredCell)?.content as? NSButton
        }
        if box("fixture-a") != nil || !sendBar.isHidden { problems.append("Select mode shows before it is entered") }
        // The toggle is the tool's own row in the dots column; clicking it is the way in.
        guard let toggle = (table.view(atColumn: pick, row: 0, makeIfNecessary: true) as? CentredCell)?.content as? NSButton
        else { return problems + ["the tool's row has no Select toggle in the dots column"] }
        table.deselectAll(nil)
        toggle.performClick(nil)
        if !selecting { problems.append("the Select toggle does not enter Select mode") }
        if sendBar.isHidden || bottomStack.isHidden { problems.append("Select mode does not show the send bar") }
        if tableToStrip?.isActive != true { problems.append("the table runs under the send bar") }
        problems += textCellProblems(table, name: "sessions table in Select mode")
        guard let withPeer = box("fixture-a") else { return problems + ["the live fixture with a peer name has no checkbox"] }
        if !withPeer.isEnabled { problems.append("a live session with a peer name cannot be ticked") }
        if box("fixture-b")?.isEnabled == true { problems.append("a session with no peer name can be ticked") }
        if box("fixture-c") != nil { problems.append("a finished session has a checkbox") }
        if sendButton.isEnabled { problems.append("Send is enabled with nothing ticked") }
        withPeer.state = .on
        togglePick(withPeer)
        messageField.stringValue = "fixture message"
        drawPickCount()
        if picked != ["fixture-a"] || pickedLabel.stringValue != "1 ticked" {
            problems.append("ticking one session reads \(picked) and \"\(pickedLabel.stringValue)\"")
        }
        if !sendButton.isEnabled { problems.append("Send is disabled with a tick and a message") }
        if tagPickChoices.count != tagPick.numberOfItems { problems.append("the tag pull-down and its choices disagree") }
        pickNone()
        if !picked.isEmpty || sendButton.isEnabled { problems.append("none leaves sessions ticked") }
        // The picture of Select mode keeps its tick and message.
        if ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_SELECTING"] == "1" {
            picked = ["fixture-a"]
            pickedChanged()
            return problems
        }
        messageField.stringValue = ""
        toggleSelectMode()
        if box("fixture-a") != nil || !sendBar.isHidden { problems.append("leaving Select mode leaves it on screen") }
        if tableToBottom?.isActive != true { problems.append("the table does not reach the bottom after Select mode") }
        return problems
    }

    func reload() {
        let cols = rowColumns()
        worker.async { [weak self] in
            guard let self = self else { return }
            let snapshot = readSnapshot(columns: cols)
            var loads: [pid_t: ProcessSampler.Reading] = [:]
            var reused = Set<String>()
            if let snapshot = snapshot {
                // The script knows the pid is alive; only the kernel can say it
                // is still the same process, on the same terminal.
                for s in snapshot.live {
                    if let pid = s.pid, !self.sampler.owns(pid: pid, tty: s.tty), let id = s.summary.session_id {
                        reused.insert(id)
                    }
                }
                let pids = snapshot.live.compactMap { s -> pid_t? in
                    guard let pid = s.pid, !reused.contains(s.summary.session_id ?? "") else { return nil }
                    return pid
                }
                loads = self.sampler.sample(pids)
                self.selfCost.record(snapshot.live + snapshot.history)
            }
            let cost = self.selfCost.load()
            let footprint = self.selfCost.footprint()
            let labels = SessionLabel.readAll()
            DispatchQueue.main.async {
                self.apply(snapshot, loads: loads, reused: reused, cost: cost, footprint: footprint, labels: labels)
            }
        }
    }

    private func apply(
        _ snapshot: Snapshot?, loads: [pid_t: ProcessSampler.Reading], reused: Set<String>,
        cost: (redraws: Double, app: Double)?, footprint: UInt64, labels: [String: SessionLabel] = [:]
    ) {
        guard let snapshot = snapshot else {
            statusLabel.stringValue = "cc-statusline not reachable — see \(logURL.path)"
            return
        }
        if !paintedOnce {
            paintedOnce = true
            log("first paint: \(snapshot.live.count) live, \(snapshot.history.count) finished")
        }
        self.loads = loads
        events.prune(keeping: Set(snapshot.live.compactMap { $0.summary.session_id }))
        let keep = keptSelection
        let ended = { (s: Session) in reused.contains(s.summary.session_id ?? "") }
        let live = snapshot.live.filter { !ended($0) }
        let past = snapshot.live.filter(ended) + snapshot.history
        // A session that just appeared (a finished one resumed, a new one) may hold a tty the last
        // tmux poll saw under another session: it gets no launcher group or detached dot until
        // a poll that started after it has run, and that poll starts now.
        if !selfTest, !allRows.isEmpty {
            let known = Set(allRows.filter { !$0.past }.compactMap { $0.session.summary.session_id })
            let fresh = live.filter { !known.contains($0.summary.session_id ?? "") }.compactMap(\.tty)
            for tty in fresh { unverifiedTtys[tty] = tmuxPollsStarted + 1 }
            if !fresh.isEmpty { pollDetachedPanes() }
        }
        allRows = live.map { ($0, false) } + past.map { ($0, true) }
        if finishedSearchText.count > past.count {
            let kept = Set(past.compactMap(\.summary.session_id))
            finishedSearchText = finishedSearchText.filter { kept.contains($0.key) }
        }
        if labels != tagStore.labels {
            tagStore.labels = labels
            finishedSearchText = [:]
            drawFilterPopup()
        }
        rows = allRows.filter(passes)
        // A tick goes with its session when it ends.
        picked.formIntersection(live.compactMap { $0.summary.session_id })
        if selecting { drawPickCount() }
        counts = "\(live.count) live · \(past.count) finished"
        toolCost = (cost, footprint)
        healthIssues = snapshot.health ?? []
        if healthWindow?.window?.isVisible == true { healthWindow?.update(healthIssues) }
        durationsWindow?.reloadIfVisible()
        latest.refreshIfDue()
        if noteToken == nil { statusLabel.stringValue = "" }
        emptyLabel.stringValue = emptyWords
        emptyLabel.isHidden = !rows.isEmpty
        drawQuotaBar(snapshot)
        fitMinimumWidth()
        lastUsage = snapshot.usage
        lastWeekly = snapshot.weekly
        usageWindow?.update(snapshot.usage, weekly: snapshot.weekly)
        sortRows()
        holdOrderIfInteracting(like: shownOrder)
        refreshTable()
        table.reloadData(forRowIndexes: IndexSet(integer: 0), columnIndexes: IndexSet(table.tableColumns.indices))
        select(keep)
    }

    /// The sessions in the order they were last drawn.
    private var shownOrder: [String] { drawnIds.map { $0.hasSuffix("~") ? String($0.dropLast()) : $0 } }

    /// The window never narrows past the top row: the quotas, the usage icon, a gap and the sound controls side by side.
    private func fitMinimumWidth() {
        guard let window else { return }
        let needed = ceil(16 + quotaBar.fittingSize.width + 8 + usageButton.fittingSize.width + 16 + soundBar.fittingSize.width + 16)
        let minimum = NSSize(width: max(720, needed), height: window.contentMinSize.height)
        guard minimum != window.contentMinSize else { return }
        window.contentMinSize = minimum
        if let content = window.contentView, content.frame.width < minimum.width {
            window.setContentSize(NSSize(width: minimum.width, height: content.frame.height))
        }
    }

    /// What watching all this costs, shown as the table's first row: the status
    /// line redraws in every session and the app with its snapshots.
    private var toolCost: (cpu: (redraws: Double, app: Double)?, footprint: UInt64) = (nil, 0)
    /// Outside formats that stopped matching; the row turns red and says which.
    private var healthIssues: [HealthIssue] = []

    /// The search, then the counts it narrows, or what broke when a format stopped matching.
    private func drawSearchCell() -> NSView {
        countsLabel.gestureRecognizers.forEach(countsLabel.removeGestureRecognizer)
        countsLabel.toolTip = nil
        if let first = healthIssues.first {
            // Loud on purpose: a format changed and something reads wrong.
            countsLabel.stringValue = "⚠ " + first.problem + (healthIssues.count > 1 ? " (+\(healthIssues.count - 1) more)" : "")
            countsLabel.textColor = Palette.red
            countsLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openFormatProblems)))
            countsLabel.toolTip = healthIssues.map { issue in
                let since = clock(issue.first_seen)
                return "\(issue.problem) — since \(since)"
                    + (issue.version.map { ", Claude Code \($0)" } ?? "") + ", seen \(issue.count)×"
            }.joined(separator: "\n") + "\nClick for details; cleared once it works again."
        } else {
            countsLabel.stringValue = search.isEmpty ? counts : "\(rows.count) of \(allRows.count) match"
            countsLabel.textColor = search.isEmpty ? Palette.dim : Palette.yellow
        }
        searchCell.setAccessibilityLabel("Search sessions, " + countsLabel.stringValue)
        return searchCell
    }

    private func toolCell(_ key: String) -> NSView? {
        let text: String
        var colour = Palette.dim
        switch key {
        case "age":
            return newSessionCell()
        case "dots":
            return selectToggleCell()
        case "cwd":
            text = "this tool"
        case "topic":
            return drawSearchCell()
        case "started":
            // Every session's version is held against this one.
            text = "v" + (latest.version ?? "—") + " latest"
        case "memory":
            text = bytes(toolCost.footprint)
            colour = Palette.text.withAlphaComponent(0.8)
        case "cpu":
            text = toolCost.cpu.map { String(format: "%.1f%%", $0.redraws + $0.app) } ?? "—"
            colour = Palette.text.withAlphaComponent(0.8)
        default:
            return nil
        }
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.textColor = colour
        field.alignment = key == "memory" || key == "cpu" ? .right : .left
        field.lineBreakMode = .byTruncatingTail
        let cell = CentredCell(field)
        if key == "cpu", let cpu = toolCost.cpu {
            // The split, for when the total is worth looking into.
            cell.toolTip = String(format: "Status line redraws %.1f%%, app and its snapshots %.1f%%", cpu.redraws, cpu.app)
        } else if key == "cpu" {
            cell.toolTip = "Shown after the app has run for 30 seconds"
        }
        cell.setAccessibilityLabel(key == "cwd" ? "This tool's own cost" : text + (cell.toolTip.map { ", \($0)" } ?? ""))
        return cell
    }

    /// A selection belongs to a session, not to a row number: new data or a new
    /// sort moves rows, and the selected session keeps its highlight wherever it
    /// lands. Gone from the list, nothing stays selected.
    private func select(_ keep: (primary: String?, all: Set<String>)) {
        var wanted = IndexSet()
        var primary: Int?
        for (i, entry) in rows.enumerated() {
            guard let id = entry.session.summary.session_id, keep.all.contains(id) else { continue }
            wanted.insert(i + 1)
            if id == keep.primary { primary = i + 1 }
        }
        guard !wanted.isEmpty else {
            table.deselectAll(nil)
            return
        }
        guard table.selectedRowIndexes != wanted || (primary != nil && table.selectedRow != primary) else { return }
        // The keyboard's row is added last, so it stays the one ⌘C and ⌘↩ act on.
        if let primary = primary {
            table.selectRowIndexes(wanted.subtracting(IndexSet(integer: primary)), byExtendingSelection: false)
            table.selectRowIndexes(IndexSet(integer: primary), byExtendingSelection: true)
        } else {
            table.selectRowIndexes(wanted, byExtendingSelection: false)
        }
    }

    /// The contents each cell was last drawn with, and the rows they belong to.
    private var drawnIds: [String] = []
    /// The rows drawn with extra height (the boundary, the Agent-launched heading) at the last reload.
    private var paddedRows: Set<Int> = []
    /// The table row under the mouse, or -1.
    private var hoveredRow = -1
    private var menuOpen = false
    private var orderHold = OrderHold()
    private var orderPending = false
    private var settleTimer: Timer?

    /// Whether the pointer is on a session row or the row menu is open: the moments a reorder
    /// would put another session under the click.
    private func interacting() -> Bool { menuOpen || hoveredRow > 0 }

    /// A refresh that would reorder rows keeps the order on screen while the user is on a row,
    /// for at most `OrderHold.cap` seconds; cells keep updating in place. The new order lands
    /// once the pointer has been off the rows for the grace period, or the cap runs out.
    private func holdOrderIfInteracting(like before: [String]) {
        guard orderHold.held(interacting: interacting(), now: Date()) else { return }
        rows = OrderHold.keep(rows, like: before)
        daySplits = findDaySplits()
        orderPending = true
        guard settleTimer == nil else { return }
        settleTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.orderPending else { return }
            if self.orderHold.held(interacting: self.interacting(), now: Date()) { return }
            self.settleTimer?.invalidate()
            self.settleTimer = nil
            self.orderPending = false
            let keep = self.keptSelection
            self.sortRows()
            self.refreshTable()
            self.select(keep)
        }
    }

    /// Each live session's state as last drawn, to pulse a row when it changes.
    private var lastState: [String: String] = [:]
    /// What each bar last showed, so its replacement glides on from there.
    private var barMemory: [String: Double] = [:]
    private var drawn: [Int: [String: CellContent]] = [:]

    private func shownContent(_ key: String, row: Int) -> CellContent {
        if let c = drawn[row]?[key] { return c }
        let c = content(key, row: row)
        drawn[row, default: [:]][key] = c
        return c
    }

    /// The session rows whose cells are worth keeping built: those on screen and a margin around them.
    /// The rest are built when they scroll in, so a refresh costs the screen, not the list.
    private func contentWindow() -> Range<Int> {
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return 0..<min(rows.count, 60) }
        let margin = 25
        let low = max(0, visible.location - 1 - margin)
        return low..<max(low, min(rows.count, visible.location + visible.length + margin))
    }

    /// Rebuilds only the cells whose contents changed while the rows stay the
    /// same sessions in the same order; anything else redraws the table. Most
    /// refreshes are one session's redraw, and every cell is a stack of views.
    private func refreshTable(full: Bool = false) {
        drawGuardsLabel()
        let keys = table.tableColumns.map { $0.identifier.rawValue }
        let ids = rows.map { "\($0.session.summary.session_id ?? "")\($0.past ? "~" : "")" }
        let span = contentWindow()
        var next: [Int: [String: CellContent]] = [:]
        for row in span { next[row] = Dictionary(uniqueKeysWithValues: keys.map { ($0, content($0, row: row)) }) }
        let same = !full && ids == drawnIds
        let previous = drawn
        drawn = next
        drawnIds = ids
        defer { pulseChangedStates() }
        // A row's height depends on its neighbours (the boundary line, the Agent-launched heading), so it
        // can change in a refresh that redraws only cells; re-measure the rows that gained or lost padding.
        defer {
            let padded = Set(rows.indices.filter { isBoundary($0) || startsAgentGroup($0) })
            if padded != paddedRows {
                let moved = padded.symmetricDifference(paddedRows).map { $0 + 1 }.filter { $0 < table.numberOfRows }
                paddedRows = padded
                if !moved.isEmpty { table.noteHeightOfRows(withIndexesChanged: IndexSet(moved)) }
            }
        }
        guard same else {
            table.reloadData()
            return
        }
        let onScreen = table.rows(in: table.visibleRect)
        for row in span {
            guard let now = next[row] else { continue }
            // A row never cached was not on screen at the last refresh; if it is now, redraw all of it.
            let changed = IndexSet(keys.indices.filter { index in
                guard let before = previous[row] else { return NSLocationInRange(row + 1, onScreen) }
                return now[keys[index]] != before[keys[index]]
            })
            if !changed.isEmpty { table.reloadData(forRowIndexes: IndexSet(integer: row + 1), columnIndexes: changed) }
        }
    }

    // MARK: Watching

    private func startWatching() {
        try? fm.createDirectory(at: spoolDir, withIntermediateDirectories: true)
        let fd = open(spoolDir.path, O_EVTONLY)
        guard fd >= 0 else {
            log("cannot watch \(spoolDir.path)")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in self?.scheduleReload() }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        watcher = source

        // Claude Code rewrites a session's file when it starts waiting on you,
        // which need not come with a redraw; the table follows it at once.
        let sessionsDir = xdgDir("CLAUDE_CONFIG_DIR", fallback: ".claude").appendingPathComponent("sessions")
        let sfd = open(sessionsDir.path, O_EVTONLY)
        if sfd >= 0 {
            let sessions = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: sfd, eventMask: [.write, .extend, .rename, .delete], queue: .main)
            sessions.setEventHandler { [weak self] in self?.scheduleReload() }
            sessions.setCancelHandler { Darwin.close(sfd) }
            sessions.resume()
            sessionsWatcher = sessions
        }

        // Countdowns keep running while nothing redraws, and a session only
        // becomes "finished" with the passage of time.
        pollDetachedPanes()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(macWillPowerOff), name: NSWorkspace.willPowerOffNotification, object: nil)
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.reload()
            self?.pollDetachedPanes()
            self?.autosaveTabs()
            // The account's quotas, so a reset made on claude.ai reaches the bar with no
            // session redrawing: the script gates it to one request per five minutes.
            DispatchQueue.global(qos: .utility).async { refreshUsageOnce() }
        }
    }

    /// The refresh button: what the watchers and the 30-second tick do, now, and with the new order
    /// applied at once even when the pointer had held the old one.
    @objc private func forceRefresh() {
        orderHold = OrderHold()
        reload()
        pollDetachedPanes()
        DispatchQueue.global(qos: .utility).async { refreshUsageOnce() }
        refreshButton.contentTintColor = Palette.text
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.refreshButton.contentTintColor = Palette.dim }
    }

    /// Which tmux sessions run with nothing attached; redraws the table when that changes.
    private func pollDetachedPanes() {
        // One poll at a time: a hung tmux server would otherwise park a thread and a
        // child process every 30 seconds.
        guard !selfTest else { return }
        guard !pollingDetachedPanes else {
            tmuxPollWanted = true
            return
        }
        pollingDetachedPanes = true
        tmuxPollsStarted += 1
        let number = tmuxPollsStarted
        DispatchQueue.global(qos: .utility).async {
            let panes = tmuxOutput(["list-panes", "-a", "-F", tmuxAttachedFormat]) ?? ""
            let found = detachedTtys(in: panes), launchers = launchersByTty(in: panes)
            DispatchQueue.main.async { [weak self] in
                pollingDetachedPanes = false
                let stillUnverified = unverifiedAfter(poll: number, unverifiedTtys)
                let verified = stillUnverified.count != unverifiedTtys.count
                unverifiedTtys = stillUnverified
                if tmuxPollWanted {
                    tmuxPollWanted = false
                    self?.pollDetachedPanes()
                }
                guard verified || found != detachedPaneTtys || launchers != paneLaunchers else { return }
                detachedPaneTtys = found
                paneLaunchers = launchers
                self?.sortRows()
                self?.refreshTable(full: true)
            }
        }
    }

    /// A redraw writes one file, but the watcher fires more than once for it.
    private func scheduleReload() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reload() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // MARK: Grid

    // Row 0 is the tool's own row; session i is table row i + 1.
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count + 1 }

    /// One line, not two: it is a footnote to the sessions, not one of them.
    private static let toolRowHeight: CGFloat = 22

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if row == 0 { return Self.toolRowHeight }
        return tableView.rowHeight + (isBoundary(row - 1) ? SessionRowView.boundaryPadding : 0)
            + (startsAgentGroup(row - 1) ? SessionRowView.headingPadding : 0)
    }

    /// The first live session another agent launched: the "Agent-launched" heading sits above it.
    private func startsAgentGroup(_ row: Int) -> Bool {
        guard row < rows.count, !rows[row].past, launcher(tty: rows[row].session.tty) != nil else { return false }
        return row == 0 || launcher(tty: rows[row - 1].session.tty) == nil
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { row > 0 }

    /// The first finished row: the live sessions end above it.
    private func isBoundary(_ row: Int) -> Bool {
        row < rows.count && rows[row].past && (row == 0 || !rows[row - 1].past)
    }

    /// Finished rows on a different calendar day from the row above: by launch
    /// under the Started sort, last activity otherwise. Worked out once per sort,
    /// not once per row view.
    private var daySplits: Set<Int> = []

    private func findDaySplits() -> Set<Int> {
        let started = table.sortDescriptors.first?.key == "started"
        let past = rows.indices.filter { rows[$0].past }
        let times = past.map { i -> Double in
            let s = rows[i].session
            return started ? s.summary.started_at ?? 0 : s.active_at ?? s.updated_at
        }
        let days = times.map { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: $0 / 1000)) }
        return Set(past.indices.dropFirst().filter { days[$0] != days[$0 - 1] }.map { past[$0] })
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = (tableView.makeView(withIdentifier: SessionRowView.identifier, owner: nil) as? SessionRowView)
            ?? SessionRowView()
        view.identifier = SessionRowView.identifier
        view.pulse = 0
        // Live sessions always sort above finished ones; the line says where
        // that boundary is without spending a row on a heading.
        view.drawsBoundary = row > 0 && isBoundary(row - 1)
        view.startsDay = row > 0 && daySplits.contains(row - 1)
        view.agentHeading = row > 0 && startsAgentGroup(row - 1)
        // A rebuilt row under a still mouse is already hovered: no fade in.
        view.hover = row == hoveredRow ? 1 : 0
        return view
    }

    // MARK: Motion

    override func mouseMoved(with event: NSEvent) { updateHover() }
    override func mouseEntered(with event: NSEvent) { updateHover() }
    override func mouseExited(with event: NSEvent) { setHover(-1) }

    private func updateHover() {
        guard let window = table.window else { return }
        let point = table.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let row = table.visibleRect.contains(point) ? table.row(at: point) : -1
        // Row 0 is the tool's own row, which is not a session.
        setHover(row > 0 ? row : -1)
    }

    private func setHover(_ row: Int) {
        guard row != hoveredRow else { return }
        let previous = hoveredRow
        hoveredRow = row
        for (index, level) in [(previous, CGFloat(0)), (row, CGFloat(1))] where index > 0 {
            guard let view = table.rowView(atRow: index, makeIfNecessary: false) as? SessionRowView else { continue }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                view.animator().hover = level
            }
        }
    }

    /// A live row whose state just changed tints once and fades, so the eye
    /// finds what moved among many sessions: yellow when it now waits on you.
    /// A running tool's timer is not a change; `Bash 3m` to `Bash 4m` is still Bash.
    private func pulseChangedStates() {
        var seen: [String: String] = [:]
        var changed: [(row: Int, needsYou: Bool)] = []
        for (index, entry) in rows.enumerated() where !entry.past {
            guard let id = entry.session.summary.session_id else { continue }
            let (word, colour) = stateWords(entry.session, past: false)
            let state = word.replacingOccurrences(of: #" \d+(\.\d+)?[smhd]$"#, with: "", options: .regularExpression)
            seen[id] = state
            if let before = lastState[id], before != state {
                changed.append((index + 1, colour == Palette.yellow || word == "your turn"))
            }
        }
        lastState = seen
        guard !changed.isEmpty else { return }
        // After this pass's reload has made its row views.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let visible = self.table.rows(in: self.table.visibleRect)
            for (row, needsYou) in changed where NSLocationInRange(row, visible) {
                guard let view = self.table.rowView(atRow: row, makeIfNecessary: true) as? SessionRowView else { continue }
                view.pulseColour = needsYou ? Palette.yellow : Palette.text
                view.pulse = 1
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 1.0
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    view.animator().pulse = 0
                }
            }
        }
    }

    /// The cache cell's two lines, 12 and 11 point, as the eye measures them:
    /// cap height of the first to baseline of the second. `offset` is how far
    /// that span's centre sits below the centre of the whole text block.
    static let cacheTextSpan: (height: CGFloat, offset: CGFloat) = {
        let first = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let second = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let lineOne = first.ascender - first.descender + first.leading
        let lineTwo = second.ascender - second.descender + second.leading
        let capTop = first.ascender - first.capHeight
        let baseline = lineOne + second.ascender
        // A pixel past each end: measured on screen, the figures' antialiasing
        // reaches one row beyond the metrics.
        return ((baseline - capTop).rounded() + 2, ((capTop + baseline) / 2 - (lineOne + lineTwo) / 2).rounded())
    }()

    /// Hands a rebuilt bar the value its predecessor showed, so it glides on.
    private func remember(_ bar: BarView, _ key: String) {
        bar.glideFrom = barMemory[key]
        barMemory[key] = bar.fraction
    }

    /// Working or running a tool, and not waiting on anyone.
    private func isWorking(_ session: Session) -> Bool {
        guard let state = session.transcript?.state, state == "thinking" || state == "tool",
            session.peer_status != "waiting"
        else { return false }
        return stateWords(session, past: false).1 != Palette.yellow
    }

    /// The dot of a working session, breathing between full and 60% on a
    /// 2-second cycle. Every such dot shares one clock, so they breathe
    /// together and a rebuilt cell picks up mid-breath rather than restarting.
    private func breathingDot(_ colour: NSColor, glyph: String = "●") -> NSTextField {
        let dot = NSTextField(labelWithString: glyph)
        dot.font = barFont
        dot.textColor = colour
        dot.wantsLayer = true
        dot.setAccessibilityElement(false)
        dot.translatesAutoresizingMaskIntoConstraints = false
        let breath = CABasicAnimation(keyPath: "opacity")
        breath.fromValue = 1
        breath.toValue = 0.6
        breath.duration = 1
        breath.autoreverses = true
        breath.repeatCount = .infinity
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breath.beginTime = CACurrentMediaTime() - fmod(CACurrentMediaTime(), 2)
        dot.layer?.add(breath, forKey: "breath")
        return dot
    }

    /// What ⌘C and ⌘↩ act on, and what a click selects.
    private var selected: (session: Session, past: Bool)? {
        let row = table.selectedRow - 1
        return row >= 0 && row < rows.count ? rows[row] : nil
    }

    /// Every selected row: ⌘-click and ⇧-click add to the selection.
    private var selectedEntries: [(session: Session, past: Bool)] {
        table.selectedRowIndexes.compactMap { rows[safe: $0 - 1] }
    }

    /// The finished sessions among the selected rows, when more than one row is selected: what
    /// Resume Selected Sessions opens again.
    private var selectedFinished: [Session] {
        let entries = selectedEntries
        return entries.count > 1 ? entries.filter(\.past).map(\.session).filter { $0.transcript != nil } : []
    }

    /// The selection as session ids, kept across a reload: the row the keyboard is on, and the rest.
    private var keptSelection: (primary: String?, all: Set<String>) {
        (selected?.session.summary.session_id, Set(selectedEntries.compactMap { $0.session.summary.session_id }))
    }

    /// Opens every selected finished session again, a second apart.
    @objc func resumeSelectedSessions() {
        let sessions = selectedFinished
        guard !sessions.isEmpty else { return }
        note("Resuming \(sessions.count) session\(sessions.count == 1 ? "" : "s")", seconds: 6)
        for (i, session) in sessions.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i)) { [weak self] in self?.resume(session) }
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleSSHBypassAll) {
            item.state = GuardBypassAll.on(GuardBypassAll.ssh) ? .on : .off
            return true
        }
        if item.action == #selector(toggleSpawnBypassAll) {
            item.state = GuardBypassAll.on(GuardBypassAll.spawn) ? .on : .off
            return true
        }
        if item.action == #selector(openShortcutSettings) {
            item.title = "New Session Shortcut\u{2026} (\(hotKey.active?.display ?? "Unset"))"
            return true
        }
        if item.action == #selector(openListShortcutSettings) {
            let shown = [listHotKey.active, listHotKey2.active].compactMap { $0?.display }
            item.title = "Show Sessions Shortcuts\u{2026} (\(shown.isEmpty ? "Unset" : shown.joined(separator: ", ")))"
            return true
        }
        if item.action == #selector(toggleSelectMode) {
            item.state = selecting ? .on : .off
            return true
        }
        if item.action == #selector(finishLastRestartAll) { return fm.fileExists(atPath: restartRecordPath) }
        if item.action == #selector(restoreITermTabsAction) { return fm.fileExists(atPath: savedTabsPath) || fm.fileExists(atPath: secondSavedTabsPath) }
        if item.action == #selector(resumeSelectedSessions) {
            let n = selectedFinished.count
            item.title = n > 0 ? "Resume \(n) Selected Session\(n == 1 ? "" : "s")" : "Resume Selected Sessions (⌘-click rows)"
            return n > 0
        }
        guard item.action == #selector(showSelectedTerminal) else { return true }
        item.title = selected?.past == true ? "Resume Session" : "Show Terminal"
        return selected != nil
    }

    @objc func toggleSSHBypassAll() {
        sshGuard.toggleBypassAll()
        refreshTable()
    }

    @objc func toggleSpawnBypassAll() {
        GuardBypassAll.toggle(GuardBypassAll.spawn)
        refreshTable()
    }

    /// One account's (or every account's) subagent spawn budget, from the Guards menu.
    @objc func editSpawnBudget(_ sender: NSMenuItem) {
        guard let row = sender.representedObject as? SpawnBudget.Row else { return }
        let everyone = row.name == SpawnBudget.all
        ask("Subagent spawn budget for \(everyone ? "all accounts" : row.name)",
            "Spawns a session makes before subagent-guard asks once; nesting is refused at any budget. "
                + "A whole number or unlimited; empty removes the line, so \(everyone ? "the default applies" : "the all-accounts line, else the default, applies"). "
                + (row.source.isEmpty ? "" : "Now \(row.value), \(SpawnBudget.describe(row.source)). ")
                + "On this Mac only.",
            placeholder: "", value: row.source == "own" ? row.value : "") { [weak self] input in
            if let error = SpawnBudget.set(row.name, input) { self?.note(error) }
        }
    }

    /// Says, beside the list's controls, which guards are off for every session.
    private func drawGuardsLabel() {
        let off = [(GuardBypassAll.ssh, "ssh guard"), (GuardBypassAll.spawn, "subagent spawn guard")]
            .filter { GuardBypassAll.on($0.0) }.map(\.1)
        guardsLabel.stringValue = off.isEmpty ? "" : "\u{26A0}\u{FE0E} \(off.joined(separator: " and ")) bypassed for all sessions"
        guardsLabel.isHidden = off.isEmpty
        fitBottomStrip()
    }

    /// The table stops above the strip under it while the send bar, the guards line or a message shows.
    private func fitBottomStrip() {
        let empty = sendBar.isHidden && guardsLabel.isHidden && statusLabel.isHidden
        bottomStack.isHidden = empty
        bottomLine.isHidden = empty
        // Off before on, so the two are never active together.
        if empty { tableToStrip?.isActive = false; tableToBottom?.isActive = true }
        else { tableToBottom?.isActive = false; tableToStrip?.isActive = true }
    }

    @objc func copySelectedSessionId() {
        // In the search or the message, ⌘C copies the text chosen there.
        if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor {
            editor.copy(nil)
            return
        }
        guard let id = selected?.session.summary.session_id else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id, forType: .string)
        note("Copied \(id)")
    }

    /// The columns that say which session a row is: a double-click on them goes
    /// to its terminal. The figures to the right stay inert.
    private static let terminalColumns: Set<String> = ["age", "cwd", "topic", "state", "cache", "heat"]

    @objc func showClickedTerminal() {
        let column = table.clickedColumn
        guard column >= 0, Self.terminalColumns.contains(table.tableColumns[column].identifier.rawValue) else { return }
        let row = table.clickedRow - 1
        guard row >= 0, row < rows.count else { return }
        go(to: rows[row])
    }

    @objc func showSelectedTerminal() {
        guard let entry = selected else { return }
        go(to: entry)
    }

    /// A live session's terminal, or a finished one opened again in a new tab.
    private func go(to entry: (session: Session, past: Bool)) {
        if !entry.past {
            if let attach = entry.session.peer_attach_id {
                // A background session's tty belongs to Claude's pty host, not to an iTerm tab.
                if runInNewTab("claude attach \(shellQuote(attach))") { note("Attaching \(attach)") }
                else { note("Could not reach iTerm: allow CC Sessions under Privacy & Security > Automation", seconds: 12) }
                return
            }
            if let tty = entry.session.tty { focusTerminal(tty: tty) }
            return
        }
        resume(entry.session)
    }

    /// Opens a finished session again, unless it is already open elsewhere, in
    /// which case its terminal comes forward instead.
    private func resume(_ session: Session) {
        let id = session.summary.session_id
        if let live = rows.first(where: { !$0.past && $0.session.summary.session_id == id }), let tty = live.session.tty {
            focusTerminal(tty: tty)
            return
        }
        // No transcript means no prompt was ever sent: nothing to resume.
        guard session.transcript != nil else {
            note("Nothing to resume: the session never had a prompt")
            return
        }
        guard let command = resumeCommand(session.summary, mode: session.transcript?.mode) else {
            note("Cannot resume: the session's launch directory was never recorded")
            return
        }
        if runInNewTab(command) {
            note("Resuming \(id ?? "session")")
        } else {
            // runScript has told the window why when macOS refused it; this covers the rest.
            if !replacedBundle(at: Bundle.main.bundlePath) {
                note("Could not reach iTerm: allow CC Sessions under Privacy & Security > Automation", seconds: 12)
            }
        }
    }

    // MARK: Session menu

    func menuWillOpen(_ menu: NSMenu) { if menu === table.menu { menuOpen = true } }
    func menuDidClose(_ menu: NSMenu) { if menu === table.menu { menuOpen = false } }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow - 1
        guard row >= 0, row < rows.count else { return }
        let several = selectedFinished
        if table.selectedRowIndexes.contains(row + 1), !several.isEmpty {
            menu.autoenablesItems = false
            menu.addItem(ActionItem("Resume \(several.count) Selected Session\(several.count == 1 ? "" : "s")") { [weak self] in
                self?.resumeSelectedSessions()
            })
            menu.addItem(.separator())
        }
        fillSessionMenu(menu, rows[row], flash: nil)
    }

    /// What a right-click on a session offers: copies of what names it, its
    /// tag, and opening it again.
    private func fillSessionMenu(_ menu: NSMenu, _ entry: (session: Session, past: Bool), flash: (() -> Void)?) {
        let (session, past) = entry
        let s = session.summary
        menu.autoenablesItems = false
        // The path in full rather than with its ~.
        let path = s.cwd.map { ($0 as NSString).expandingTildeInPath }
        let name = session.peer_name
        let copy = { [weak self] (text: String) in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            flash?()
            self?.note("Copied \(text)")
        }
        menu.addItem(ActionItem("Copy Path", enabled: path != nil) { path.map(copy) })
        menu.addItem(ActionItem("Copy Session Name", enabled: name != nil) { name.map(copy) })
        menu.addItem(.separator())
        if let sid = s.session_id {
            let tagItem = NSMenuItem(title: "Tag", action: nil, keyEquivalent: "")
            tagItem.submenu = tagMenu(for: sid, projectDir: s.project_dir)
            menu.addItem(tagItem)
        }
        let sid = s.session_id
        if let id = sid, !past {
            // Off for every session, a row cannot turn it back on: the Guards menu does.
            let allTip = "Bypassed for all sessions; the Guards menu turns it back on"
            let sshAll = GuardBypassAll.on(GuardBypassAll.ssh)
            let on = sshGuard.bypassed(id)
            let item = ActionItem("Bypass ssh guard for this session", enabled: !sshAll) { [weak self] in
                self?.sshGuard.toggleBypass(for: id)
            }
            item.state = on ? .on : .off
            item.toolTip = sshAll ? allTip : on
                ? "ssh-request-guard does not ask about any host in this session; click to ask again"
                : "Stops ssh-request-guard asking about any host in this session only; tunnels still ask"
            menu.addItem(item)
            let spawnAll = GuardBypassAll.on(GuardBypassAll.spawn)
            let spawnOn = SpawnGuard.bypassed(id)
            let spawn = ActionItem("Bypass subagent spawn guard for this session", enabled: !spawnAll) {
                SpawnGuard.toggleBypass(for: id)
            }
            spawn.state = spawnOn ? .on : .off
            spawn.toolTip = spawnAll ? allTip : spawnOn
                ? "subagent-guard does not ask about spawns past its budget in this session; click to ask again"
                : "Stops subagent-guard asking once this session passes its spawn budget; nesting is still refused"
            menu.addItem(spawn)
            menu.addItem(.separator())
        }
        let launchDir = s.project_dir.map { ($0 as NSString).expandingTildeInPath }
        let gui = ActionItem("Open in local-repos-list", enabled: launchDir != nil) { [weak self] in
            launchDir.map { self?.openInRepoList($0) }
        }
        gui.toolTip = "local-repos-list's own page in the browser, with this session's folder selected"
        menu.addItem(gui)
        menu.addItem(.separator())
        if past {
            menu.addItem(ActionItem("Resume Session", enabled: session.transcript != nil) { [weak self] in self?.resume(session) })
        } else {
            let item = ActionItem("Restart Session", enabled: restartBlocker(session) == nil) { [weak self] in
                self?.restartInPlace(session)
            }
            item.toolTip = restartBlocker(session) ?? "Exits Claude Code here and resumes it where it ran: the same iTerm tab or tmux pane, else a new tab"
            menu.addItem(item)
            if let id = session.peer_attach_id {
                let end = ActionItem("End Background Session") { [weak self] in self?.endBackgroundSession(session) }
                end.toolTip = "Runs claude stop \(id): the process ends and the conversation is kept. Closing its terminal only detaches."
                menu.addItem(end)
            }
        }
    }

    /// Ends a background session, asking first when a turn or an agent would be cut off.
    private func endBackgroundSession(_ session: Session) {
        guard let id = session.peer_attach_id else { return }
        let busy = stateWords(session, past: false).0 != "your turn" || (session.transcript?.agents?.running ?? 0) > 0
        guard busy else { return stopBackgroundSession(id) }
        guard let window = window else { return }
        let alert = NSAlert()
        alert.messageText = "End background session \(session.peer_name ?? id)?"
        alert.informativeText = "It is working, waiting on you or has agents running; that is cut off. The conversation is kept."
        alert.addButton(withTitle: "End Session")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.stopBackgroundSession(id) }
        }
    }

    private func stopBackgroundSession(_ id: String) {
        note("Ending \(id)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            busyJobs.begin("session stop"); defer { busyJobs.end("session stop") }
            let task = scriptProcess(URL(fileURLWithPath: "/usr/bin/env"), ["claude", "stop", id])
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe
            var said = ""
            var ok = false
            do {
                try task.run()
                said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                task.waitUntilExit()
                ok = task.terminationStatus == 0
            } catch {
                said = error.localizedDescription
            }
            log("claude stop \(id): \(ok ? "ok" : "failed") \(said)")
            DispatchQueue.main.async {
                if ok { self?.note("Ended \(id)") } else { self?.note("Not ended: \(said)", seconds: 12) }
            }
        }
    }

    /// A background row's menu offers to end it, any other row's does not.
    private func backgroundMenuProblems(background: Session, other: Session) -> [String] {
        func offers(_ session: Session) -> Bool {
            let menu = NSMenu()
            fillSessionMenu(menu, (session, false), flash: nil)
            return menu.items.contains { $0.title == "End Background Session" }
        }
        var problems: [String] = []
        if !offers(background) { problems.append("a background session's menu has no End Background Session") }
        if offers(other) { problems.append("a terminal session's menu offers End Background Session") }
        return problems
    }

    /// The preset dots, then the named tags, each an on/off toggle for this
    /// session; then, greyed, the tags its folder has in local-repos-list,
    /// which are changed there.
    private func tagMenu(for sessionId: String, projectDir: String?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let dots = tagStore.manualDots(sessionId)
        let names = tagStore.manualTags(sessionId)
        for colour in TagColour.all {
            let hex = colour.hex
            let item = ActionItem(colour.name) { [weak self] in
                self?.tagStore.toggleDot(hex, for: sessionId)
                self?.tagsChanged()
            }
            item.image = tagDot(colour.color)
            item.state = dots.contains(hex) ? .on : .off
            menu.addItem(item)
        }
        if !tagStore.tags.isEmpty { menu.addItem(.separator()) }
        for tag in tagStore.tags {
            let name = tag.name
            let item = ActionItem(name) { [weak self] in
                self?.tagStore.toggleTag(name, for: sessionId)
                self?.tagsChanged()
            }
            item.image = tagDot(tag.color)
            item.state = names.contains(name) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("New Tag…") { [weak self] in self?.newTag(for: sessionId) })
        if !dots.isEmpty || !names.isEmpty {
            menu.addItem(ActionItem("Clear") { [weak self] in
                self?.tagStore.clear(sessionId)
                self?.tagsChanged()
            })
        }
        if !tagStore.tags.isEmpty {
            let delete = NSMenuItem(title: "Delete Tag", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for tag in tagStore.tags {
                let name = tag.name
                let item = ActionItem(name) { [weak self] in
                    self?.tagStore.delete(name)
                    self?.tagsChanged()
                    self?.note("Deleted the tag \(name)")
                }
                item.image = tagDot(tag.color)
                sub.addItem(item)
            }
            delete.submenu = sub
            menu.addItem(delete)
        }
        let repo = tagStore.repo(for: projectDir)
        if let repo = repo { addRepoItems(to: menu, repo) }
        menu.addItem(.separator())
        menu.addItem(ActionItem("Repo Tags…") { [weak self] in self?.showRepoTags(folder: repo?.name) })
        return menu
    }

    /// The launch folder's tags in local-repos-list, changed through its own
    /// commands: every tag in use as a toggle for this folder (the ones git
    /// decides stay on), a new one, and each tag's colour, which every folder
    /// carrying it shares.
    private func addRepoItems(to menu: NSMenu, _ repo: RepoEntry) {
        menu.addItem(.separator())
        let header = NSMenuItem(title: "\(repo.name) in local-repos-list", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        let colours = tagStore.repoColours
        let done = { [weak self] (error: String?) in if let error = error { self?.note(error) } }
        let others = tagStore.repoTags.filter { !repo.tags.contains($0) && $0 != "container" }
        for name in repo.tags + others {
            let has = repo.tags.contains(name)
            let item = ActionItem(name, enabled: !repo.isAutomatic(name)) { [weak self] in
                self?.repoTags.setTag(name, on: repo.name, !has, done: done)
            }
            item.state = has ? .on : .off
            item.indentationLevel = 1
            item.image = tagDot(colours[name].map { TagColour(name: "", hex: $0).color } ?? .clear)
            item.toolTip = repo.isAutomatic(name)
                ? "Set by local-repos-list from git; a manual my, fork or third-party replaces it"
                : "\(has ? "Take \(name) off" : "Tag") \(repo.name) in local-repos-list"
            menu.addItem(item)
        }
        let add = ActionItem("Add Tag to Folder…") { [weak self] in self?.addRepoTag(repo) }
        // A clear dot where there is no colour, so every name starts at the same place.
        add.image = tagDot(.clear)
        add.indentationLevel = 1
        menu.addItem(add)
        guard !repo.tags.isEmpty else { return }
        let colourItem = NSMenuItem(title: "Tag Colours", action: nil, keyEquivalent: "")
        colourItem.indentationLevel = 1
        colourItem.image = tagDot(.clear)
        let sub = NSMenu()
        sub.autoenablesItems = false
        for name in repo.tags {
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.image = tagDot(colours[name].map { TagColour(name: "", hex: $0).color } ?? .clear)
            item.submenu = colourMenu(for: name, current: colours[name], done: done)
            sub.addItem(item)
        }
        colourItem.submenu = sub
        menu.addItem(colourItem)
    }

    /// The preset colours, any other by its hex, or none, for one tag.
    private func colourMenu(for tag: String, current: String?, done: @escaping (String?) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for colour in TagColour.all {
            let hex = colour.hex
            let item = ActionItem(colour.name) { [weak self] in self?.repoTags.setColor(tag, hex, done: done) }
            item.image = tagDot(colour.color)
            item.state = current?.uppercased() == hex ? .on : .off
            menu.addItem(item)
        }
        let custom = current.flatMap { c in TagColour.all.contains { $0.hex == c.uppercased() } ? nil : c }
        let other = ActionItem(custom.map { "Other (#\($0))…" } ?? "Other…") { [weak self] in
            self?.askHex(for: tag, current: current, done: done)
        }
        other.state = custom != nil ? .on : .off
        menu.addItem(.separator())
        menu.addItem(other)
        if current != nil {
            menu.addItem(ActionItem("No Colour") { [weak self] in self?.repoTags.setColor(tag, nil, done: done) })
        }
        return menu
    }

    /// A text field for one line of input, as a sheet; nil when cancelled.
    private func ask(_ title: String, _ detail: String, placeholder: String, value: String = "",
                     then: @escaping (String) -> Void) {
        guard let window = window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = placeholder
        field.stringValue = value
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            then(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func addRepoTag(_ repo: RepoEntry) {
        ask("Tag \(repo.name)", "Added in local-repos-list, so every tool that reads it sees it. "
            + "Lowercase letters, digits and dashes.", placeholder: "tag") { [weak self] tag in
            let name = tag.lowercased()
            guard !name.isEmpty else { return }
            guard name.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil, name != "container" else {
                self?.note("Not a tag local-repos-list takes: \(name)")
                return
            }
            self?.repoTags.setTag(name, on: repo.name, true) { error in if let error = error { self?.note(error) } }
        }
    }

    private func askHex(for tag: String, current: String?, done: @escaping (String?) -> Void) {
        ask("Colour of \(tag)", "Any colour as #RRGGBB, for every folder tagged \(tag).",
            placeholder: "#61AFEF", value: current.map { "#" + $0.replacingOccurrences(of: "#", with: "") } ?? "") {
            [weak self] text in
            let hex = text.replacingOccurrences(of: "#", with: "").uppercased()
            guard hex.range(of: "^[0-9A-F]{6}$", options: .regularExpression) != nil else {
                if !text.isEmpty { self?.note("Not a colour: \(text)") }
                return
            }
            self?.repoTags.setColor(tag, hex, done: done)
        }
    }

    /// A new tag, put straight on the session it was asked from.
    private func newTag(for sessionId: String) {
        guard let window = window else { return }
        promptNewTag(store: tagStore, on: window, note: "It goes on this session, and can then be put on any other.") {
            [weak self] name in
            guard let self = self else { return }
            if !self.tagStore.manualTags(sessionId).contains(name) { self.tagStore.toggleTag(name, for: sessionId) }
            self.tagsChanged()
        }
    }

    // MARK: local-repos-list

    /// Repo Tags from the Tools menu or the header: a new tag offers the
    /// selected session's folder first.
    @objc func openRepoTags() {
        showRepoTags(folder: tagStore.repo(for: selected?.session.summary.project_dir)?.name)
    }

    /// Every local-repos-list tag, as a sheet over the list; `folder` is the
    /// one a new tag goes on unless another is chosen.
    func showRepoTags(folder: String?) {
        guard let window = window, window.attachedSheet == nil else { return }
        let sheet = RepoTagsWindow(repoTags: repoTags, folder: folder)
        repoTagsSheet = sheet
        window.beginSheet(sheet.window!) { [weak self] _ in self?.repoTagsSheet = nil }
    }

    /// local-repos-list's own page in the browser, on a session's folder. The
    /// tool starts its server if it has to, which can take a few seconds.
    private func openInRepoList(_ dir: String) {
        note("Opening local-repos-list")
        repoTags.guiURL(project: dir) { [weak self] url, error in
            if let url = url { NSWorkspace.shared.open(url) } else { self?.note(error ?? "local-repos-list gave no address") }
        }
    }

    // MARK: Restarting in place

    /// Why a live session cannot be restarted now, or nil when it can. Only an
    /// idle one: a restart mid-turn would cut the turn off.
    private func restartBlocker(_ session: Session) -> String? {
        let s = session.summary
        guard s.session_id != nil, session.pid != nil, session.tty != nil else { return "Its process or terminal is unknown" }
        guard session.transcript != nil else { return "Nothing to resume: the session never had a prompt" }
        guard s.project_dir != nil else { return "Its launch directory was never recorded" }
        guard stateWords(session, past: false).0 == "your turn", (session.transcript?.agents?.running ?? 0) == 0 else {
            return "Busy: restart it once it is your turn"
        }
        return nil
    }

    /// Running an older Claude Code than the newest release, or than the newest
    /// any live session runs when the release is unknown.
    private func isOutdated(_ session: Session) -> Bool {
        guard let v = session.summary.version, let reference = latest.version ?? newestVersion else { return false }
        return versionOrder(v, reference)
    }

    /// Every idle live session on an older Claude Code, restarted where it is.
    @objc func restartOutdatedSessions() {
        let outdated = allRows.filter { !$0.past && isOutdated($0.session) }.map(\.session)
        let ready = outdated.filter { restartBlocker($0) == nil }
        let busy = outdated.count - ready.count
        guard !ready.isEmpty else {
            note(outdated.isEmpty
                ? "Every live session runs the newest Claude Code"
                : "\(busy) outdated session\(busy == 1 ? " is" : "s are") busy; none restarted")
            return
        }
        guard let window = window else { return }
        let alert = NSAlert()
        alert.messageText = "Restart \(ready.count) session\(ready.count == 1 ? "" : "s") on an older Claude Code?"
        alert.informativeText = "Each one exits and resumes where it ran, its own iTerm tab or tmux pane, with its model, effort and permission mode."
            + (busy > 0 ? " \(busy) busy session\(busy == 1 ? " is" : "s are") left alone." : "")
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            ready.forEach { self?.restartInPlace($0) }
        }
    }

    /// Every live Claude session in a tmux pane, split by whether an iTerm window shows it, and the
    /// names of tmux sessions that cannot be resumed (shells, sessions without a prompt) and end for good.
    private func restartables() -> (items: [RestartItem], lost: [String]) {
        let panes = tmuxOutput(["list-panes", "-a", "-F", tmuxPaneFormat]) ?? ""
        var attached: [String: Bool] = [:]
        for line in (tmuxOutput(["list-sessions", "-F", "#{session_name}\t#{session_attached}"]) ?? "").split(separator: "\n") {
            let parts = line.split(separator: "\t").map(String.init)
            if parts.count == 2 { attached[parts[0]] = parts[1] != "0" }
        }
        let items: [RestartItem] = allRows.filter { !$0.past }.map(\.session).compactMap { session in
            guard let pid = session.pid, let tty = session.tty, let id = session.summary.session_id,
                  let dir = session.summary.project_dir, let model = session.summary.model_id,
                  session.transcript != nil,
                  let command = resumeCommand(session.summary, mode: session.transcript?.mode),
                  let pane = tmuxPane(forTty: tty, in: panes) else { return nil }
            let busy = stateWords(session, past: false).0 != "your turn" || (session.transcript?.agents?.running ?? 0) > 0
            return RestartItem(name: pane.session, id: id, pid: pid, tty: tty, command: command, dir: (dir as NSString).expandingTildeInPath,
                               model: model, effort: session.summary.effort, mode: session.transcript?.mode,
                               attached: attached[pane.session] ?? false, busy: busy)
        }
        let kept = Set(items.map(\.name))
        return (items, attached.keys.filter { !kept.contains($0) }.sorted())
    }

    /// Why a restart must not start: the job that hosts the next server is not running, its program is
    /// missing, clo-remote does not answer, or the server is already hosted so there is nothing to take over.
    private func restartBlockers() -> [String] {
        var why: [String] = []
        let host = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/clo-web/clo-tmux-host")
        if !fm.isExecutableFile(atPath: host) { why.append("The host program is not built (project-lifecycle install in clo-remote/jobs/clo-tmux)") }
        if !launchdJobRunning("local.clo-tmux") { why.append("The clo-tmux job is not running, so nothing would start the next tmux server") }
        if !cloRemoteAnswers() { why.append("clo-remote does not answer on this Mac, so detached sessions could not return") }
        if tmuxServerIsHosted() { why.append("The tmux server is already hosted by clo-tmux-host: there is nothing to take over") }
        return why
    }

    /// Ends every tmux session and resumes the Claude ones: the takeover of the tmux server by the
    /// signed host, with nothing lost. See `runRestart`.
    @objc func restartAllSessions() {
        guard let window = window else { return }
        let blockers = restartBlockers()
        let (found, lost) = restartables()
        guard blockers.isEmpty, !found.isEmpty else {
            let alert = NSAlert()
            alert.messageText = found.isEmpty && blockers.isEmpty ? "No live Claude session in tmux to restart" : "Not restarting"
            alert.informativeText = blockers.joined(separator: "\n")
            alert.beginSheetModal(for: window)
            return
        }
        let shown = found.filter(\.attached), hidden = found.filter { !$0.attached }, busy = found.filter(\.busy)
        let alert = NSAlert()
        alert.messageText = "Restart \(found.count) session\(found.count == 1 ? "" : "s") and the tmux server?"
        var text = "\(shown.count) in iTerm return in new iTerm tabs, \(hidden.count) detached return through clo-remote. "
        text += "Each Claude exits first; then every tmux session ends and clo-tmux-host starts the next server."
        if !busy.isEmpty { text += "\n\nWorking now, cut off mid-turn: " + busy.map(\.name).joined(separator: ", ") }
        if !lost.isEmpty { text += "\n\nEnd for good, they cannot be resumed: " + lost.joined(separator: ", ") }
        text += "\n\nThe list is saved in Application Support/CC Sessions/restart-all.json first, and each step is logged."
        alert.informativeText = text
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self = self else { return }
            let sampler = self.sampler
            let report = { (message: String, seconds: Double) in DispatchQueue.main.async { [weak self] in self?.note(message, seconds: seconds) } }
            let folder = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/CC Sessions")
            try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let record = found.map { ["name": $0.name, "id": $0.id, "dir": $0.dir, "model": $0.model, "effort": $0.effort ?? "", "mode": $0.mode ?? "", "attached": $0.attached] as [String: Any] }
            if let data = try? JSONSerialization.data(withJSONObject: ["savedAt": ISO8601DateFormatter().string(from: Date()), "sessions": record, "ended for good": lost], options: [.prettyPrinted]) {
                fm.createFile(atPath: (folder as NSString).appendingPathComponent("restart-all.json"), contents: data)
            }
            let steps = RestartSteps(
                exitClaude: { item in
                    if sampler.owns(pid: item.pid, tty: item.tty) { kill(item.pid, SIGTERM) }
                    return waitForExit(item.pid, seconds: 15)
                },
                endServer: { _ = tmuxOutput(["kill-server"]) },
                hosted: { tmuxServerIsHosted() },
                openTab: { item in DispatchQueue.main.async { _ = runInNewTab(item.command) } },
                startDetached: { item in startDetached(dir: item.dir, model: item.model, effort: item.effort, mode: item.mode, resume: item.id) },
                pause: { sleep(UInt32($0)) },
                log: { log("restart-all: \($0)") },
                report: report)
            DispatchQueue.global(qos: .userInitiated).async {
                busyJobs.begin("Restart All"); defer { busyJobs.end("Restart All") }
                runRestart(found, steps)
            }
        }
    }

    /// Records every iTerm window and tab in order, so Restore iTerm Tabs can rebuild them after iTerm
    /// or the Mac restarts. See docs/restart-iterm-keep-tabs.html.
    @objc func saveITermTabsAction() {
        note("Saving iTerm tabs", seconds: 10)
        let seen = seenSessions()
        itermTabsQueue.async {
            let (record, message) = saveITermTabs(seen: seen)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if record == nil { self.tellSheet("iTerm tabs not saved", message) } else { self.note(message, seconds: 8) }
            }
        }
    }

    /// The outcome of an action the owner chose, as a sheet: a status-line note fades before it is read.
    private func tellSheet(_ title: String, _ message: String, lines: [String] = []) {
        note(message, seconds: 15)
        guard let window = window else { return }
        showWindow(nil)
        tabsAlert(title, message, lines: lines).beginSheetModal(for: window)
    }

    /// Opens the saved tabs again in their saved order, after whatever tabs iTerm has now. It asks
    /// first when sessions will be resumed or the Mac restarted since the save, and reports each tab.
    @objc func restoreITermTabsAction() {
        let seen = seenSessions()
        let names = tmuxSessionNames()
        note("Reading the saved iTerm tabs", seconds: 10)
        itermTabsQueue.async {
            let (prepared, why) = prepareITermRestore(seen: seen)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard let prepared = prepared else { self.tellSheet("iTerm tabs not restored", why); return }
                let resumes = prepared.plan.actions.contains { if case .resume = $0 { return true } else { return false } }
                guard prepared.rebooted || resumes, !prepared.plan.actions.isEmpty, let window = self.window else {
                    self.runITermRestore(prepared, names: names)
                    return
                }
                let preview = restorePreview(prepared.plan)
                let alert = tabsAlert(restoreQuestion(prepared), preview.counts, lines: preview.lines)
                alert.addButton(withTitle: "Restore")
                alert.addButton(withTitle: "Cancel")
                self.showWindow(nil)
                alert.beginSheetModal(for: window) { [weak self] response in
                    if response == .alertFirstButtonReturn { self?.runITermRestore(prepared, names: names) }
                }
            }
        }
    }

    private func runITermRestore(_ prepared: PreparedRestore, names: [String: String]) {
        let report = { (message: String, seconds: Double) in DispatchQueue.main.async { [weak self] in self?.note(message, seconds: seconds) } }
        itermTabsQueue.async {
            let result = performITermRestore(prepared, report: report, names: names)
            DispatchQueue.main.async { [weak self] in self?.tellSheet("iTerm tabs restored", result.summary, lines: result.lines) }
        }
    }

    /// Every session the list knows, as a save or restore needs it; one per id, the live one first.
    private func seenSessions() -> [SeenSession] {
        var ids = Set<String>()
        return allRows.compactMap { row in
            let s = row.session.summary
            guard let id = s.session_id, let dir = s.project_dir, ids.insert(id).inserted else { return nil }
            let claude = SavedClaude(id: id, dir: (dir as NSString).expandingTildeInPath, cwd: s.cwd, model: s.model_id, effort: s.effort,
                                     mode: row.session.transcript?.mode, name: s.session_name ?? s.topic, prompted: row.session.transcript != nil)
            return SeenSession(claude: claude, tty: row.session.tty, live: !row.past)
        }
    }

    private var autosaveState = AutosaveState()
    private var autosaveQueued = false
    /// The iTerm process whose acceptance of the status cookie was last checked (itermTabsQueue only).
    nonisolated(unsafe) private var statusCookiePid: pid_t? = nil
    /// Set by a coming shutdown or logout: the tabs closing under it are not the tabs to keep.
    private var autosaveStoppedUntil = Date.distantPast

    /// The 30-second tick's save of the iTerm tabs, once the list has been read.
    private func autosaveTabs() {
        guard paintedOnce, !autosaveQueued, Date() > autosaveStoppedUntil else { return }
        autosaveQueued = true
        let seen = seenSessions()
        itermTabsQueue.async { [weak self] in
            guard let self = self else { return }
            var state = DispatchQueue.main.sync { self.autosaveState }
            autosaveITermTabs(seen: seen, state: &state)
            renewStatusCookieIfNeeded(checkedPid: &self.statusCookiePid)
            DispatchQueue.main.async { self.autosaveState = state; self.autosaveQueued = false }
        }
    }

    @objc private func macWillPowerOff() {
        // A shutdown that is cancelled leaves the app running: saving starts again after five minutes.
        autosaveStoppedUntil = Date().addingTimeInterval(300)
        log("iterm tabs: autosave stopped, the Mac is shutting down or logging out")
    }

    /// Each live session's name as this list shows it, by its tmux session: a restored tab's title
    /// when its pane has none of its own.
    private func tmuxSessionNames() -> [String: String] {
        let panes = tmuxOutput(["list-panes", "-a", "-F", tmuxPaneFormat]) ?? ""
        var names: [String: String] = [:]
        for row in allRows where !row.past {
            let s = row.session.summary
            guard let tty = row.session.tty, let pane = tmuxPane(forTty: tty, in: panes),
                  let name = s.session_name ?? s.topic, !name.isEmpty else { continue }
            names[pane.session] = name
        }
        return names
    }

    /// Saves the tabs, quits iTerm once the owner confirms, and restores them into the next iTerm.
    /// The tmux sessions keep running throughout; a plain tab's process ends with iTerm.
    @objc func restartITermKeepTabs() {
        guard let window = window else { return }
        note("Saving iTerm tabs", seconds: 10)
        let seen = seenSessions()
        itermTabsQueue.async {
            if runningITermPid() != nil, !itermAnswersWithin(3) {
                let record = forceRestartRecord()
                DispatchQueue.main.async { [weak self] in self?.offerForceRestart(record, seen: seen) }
                return
            }
            let (record, message) = saveITermTabs(seen: seen)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard let record = record else { self.tellSheet("iTerm2 was not restarted", message); return }
                let tabs = record.windows.flatMap(\.tabs)
                let plain = tabs.filter { $0.kind == "plain" }, other = tabs.filter { $0.kind == "other" }
                let alert = NSAlert()
                alert.messageText = "Quit iTerm2 and bring back its \(tabs.count) tab\(tabs.count == 1 ? "" : "s")?"
                var text = message + ". The tmux sessions keep running while iTerm2 is closed, and come back in their saved order."
                if !plain.isEmpty {
                    text += "\n\nThese plain tabs' programs end with iTerm2; each returns as a shell in its folder that prints what ran and its last screen lines:\n"
                    text += plain.prefix(12).map { "\u{2022} \($0.name)" + ($0.command.map { " (\($0))" } ?? "") }.joined(separator: "\n")
                }
                if !other.isEmpty { text += "\n\nNot restored, tmux tabs of another server: " + other.map(\.name).joined(separator: ", ") }
                text += "\n\niTerm2 may ask to confirm the quit; answer it there."
                alert.informativeText = text
                alert.addButton(withTitle: "Quit and Restore")
                alert.addButton(withTitle: "Cancel")
                alert.beginSheetModal(for: window) { response in
                    guard response == .alertFirstButtonReturn else { return }
                    let report = { (message: String, seconds: Double) in DispatchQueue.main.async { [weak self] in self?.note(message, seconds: seconds) } }
                    let sessions = Set(tabs.compactMap(\.session))
                    let names = self.tmuxSessionNames()
                    itermTabsQueue.async {
                        let result = runITermRestart(sessions: sessions, liveITermRestartSteps(seen: seen, report: report, names: names))
                        let lines = result.components(separatedBy: "\n")
                        DispatchQueue.main.async { [weak self] in self?.tellSheet("iTerm2 restart", lines[0], lines: Array(lines.dropFirst())) }
                    }
                }
            }
        }
    }

    /// Restart, Keep Tabs on an iTerm that does not answer: the automatic save is brought back after
    /// a force restart, once the owner confirms.
    private func offerForceRestart(_ record: SavedTabs?, seen: [SeenSession]) {
        guard let window = window else { return }
        guard let record = record else {
            tellSheet("iTerm2 was not restarted", "iTerm2 does not answer, and no automatic save of its tabs exists to bring back")
            return
        }
        let tabs = record.windows.flatMap(\.tabs)
        let alert = NSAlert()
        alert.messageText = "iTerm2 does not answer. Force restart it?"
        alert.informativeText = "Force restart hangs up each tmux tab's shell, ends iTerm2, opens it again and brings back the \(tabs.count) tab\(tabs.count == 1 ? "" : "s") saved automatically at \(record.savedAt).\n\nThe tmux sessions keep running. Programs in plain tabs end with iTerm2. A tmux tab running anything besides its shell and tmux is left alone and named in the report."
        alert.addButton(withTitle: "Force Restart")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let report = { (message: String, seconds: Double) in DispatchQueue.main.async { [weak self] in self?.note(message, seconds: seconds) } }
            let sessions = Set(tabs.compactMap(\.session))
            let names = self.tmuxSessionNames()
            itermTabsQueue.async {
                let result = runITermRestart(sessions: sessions, force: true, liveITermRestartSteps(seen: seen, report: report, names: names))
                let lines = result.components(separatedBy: "\n")
                DispatchQueue.main.async { [weak self] in self?.tellSheet("iTerm2 force restart", lines[0], lines: Array(lines.dropFirst())) }
            }
        }
    }

    /// Force Restart iTerm2 Now: the force restart in one click, with no question. A fresh save of the
    /// tabs when iTerm answers, the automatic save when it does not.
    @objc func forceRestartITermNow() {
        note("Force restarting iTerm2", seconds: 20)
        let seen = seenSessions()
        let names = tmuxSessionNames()
        let report = { (message: String, seconds: Double) in DispatchQueue.main.async { [weak self] in self?.note(message, seconds: seconds) } }
        itermTabsQueue.async {
            var record: SavedTabs? = nil
            if runningITermPid() != nil, itermAnswersWithin(3) { record = saveITermTabs(seen: seen).record }
            guard let saved = record ?? forceRestartRecord() else {
                DispatchQueue.main.async { [weak self] in
                    self?.tellSheet("iTerm2 was not restarted", "No save of iTerm2's tabs exists to bring back")
                }
                return
            }
            let sessions = Set(saved.windows.flatMap(\.tabs).compactMap(\.session))
            let result = runITermRestart(sessions: sessions, force: true, liveITermRestartSteps(seen: seen, report: report, names: names))
            let lines = result.components(separatedBy: "\n")
            DispatchQueue.main.async { [weak self] in self?.tellSheet("iTerm2 force restart", lines[0], lines: Array(lines.dropFirst())) }
        }
    }

    /// Answers whether a session's transcript is still on disk. A transcript deleted after the session
    /// ended leaves its record behind, and `claude --resume` then refuses the id.
    private func transcriptChecker() -> (String) -> Bool {
        let projects = xdgDir("CLAUDE_CONFIG_DIR", fallback: ".claude").appendingPathComponent("projects")
        let projectDirs = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        return { id in
            projectDirs.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("\(id).jsonl").path) }
        }
    }

    /// Deletes the cache records of finished sessions whose transcript is gone, and returns how many
    /// sessions that was. Open sessions are never touched: a new one has no transcript until its first prompt.
    @discardableResult
    func pruneMissingTranscripts() -> Int {
        let hasTranscript = transcriptChecker()
        let ids = Set(allRows.filter { $0.past }.compactMap { $0.session.summary.session_id }).filter { !hasTranscript($0) }
        for id in ids {
            for dir in ["live", "scan", "topics"] {
                for ext in ["json", "seen"] {
                    try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(dir).appendingPathComponent("\(id).\(ext)"))
                }
            }
        }
        if !ids.isEmpty { log("pruned \(ids.count) finished sessions with no transcript: \(ids.sorted().joined(separator: ", "))") }
        return ids.count
    }

    @objc func pruneMissingSessionsAction() {
        let count = pruneMissingTranscripts()
        note(count == 0 ? "No finished sessions are missing a transcript" : "Removed \(count) finished session\(count == 1 ? "" : "s") with no transcript", seconds: 4)
    }

    /// Every finished session that can be opened again, newest first: not open again elsewhere, with
    /// a prompt sent, a recorded launch directory and a transcript still on disk. Each id once, at its latest end.
    private func recoverCandidates() -> [RecoverCandidate] {
        let open = Set(allRows.filter { !$0.past }.compactMap { $0.session.summary.session_id })
        let hasTranscript = transcriptChecker()
        var seen = Set<String>()
        return allRows.filter { $0.past }.map(\.session)
            .sorted { ($0.ended?.at ?? $0.active_at ?? $0.updated_at) > ($1.ended?.at ?? $1.active_at ?? $1.updated_at) }
            .compactMap { session in
                let s = session.summary
                guard let id = s.session_id, !open.contains(id), seen.insert(id).inserted, session.transcript != nil, hasTranscript(id),
                      let dir = s.project_dir,
                      let command = resumeCommand(s, mode: session.transcript?.mode) else { return nil }
                return RecoverCandidate(
                    id: id, name: s.session_name ?? s.topic ?? String(id.prefix(8)),
                    folder: ((s.cwd ?? dir) as NSString).abbreviatingWithTildeInPath,
                    state: stateWords(session, past: true).0, endedAt: session.ended?.at ?? session.active_at ?? session.updated_at,
                    involuntary: endedInvoluntarily(session.ended?.reason), command: command,
                    dir: (dir as NSString).expandingTildeInPath, model: s.model_id, effort: s.effort, mode: session.transcript?.mode)
            }
    }

    /// Opens finished sessions again: those the sheet shows and leaves ticked, in new iTerm tabs a
    /// second apart or detached through clo-remote. By default only the ones that crashed or closed
    /// under you; the sessions that ended together most recently are chosen first.
    @objc func resumeClosedSessions() {
        guard let window = window else { return }
        let sheet = RecoverSheet(recoverCandidates(), now: Date().timeIntervalSince1970 * 1000, boot: bootTimeMs(),
                                 detachedAvailable: cloRemoteAnswers())
        sheet.alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self = self else { return }
            self.openAgain(sheet.ticked.map { ($0.name, $0.command, $0.id, $0.dir, $0.model, $0.effort, $0.mode) }, detached: sheet.detached)
        }
    }

    /// Opens sessions again: in new iTerm tabs a second apart, or detached through clo-remote one
    /// after another, reporting those it could not start.
    private func openAgain(_ items: [(name: String, command: String, id: String, dir: String, model: String?, effort: String?, mode: String?)], detached: Bool) {
        guard !items.isEmpty else { return }
        log("recover: resuming \(items.count) \(detached ? "detached" : "in iTerm tabs"): \(items.map(\.id).joined(separator: ", "))")
        note("Resuming \(items.count) session\(items.count == 1 ? "" : "s")\(detached ? " detached" : "")", seconds: 6)
        guard detached else {
            for (i, item) in items.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i)) { runInNewTab(item.command) }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            busyJobs.begin("resume"); defer { busyJobs.end("resume") }
            var failed: [String] = []
            for item in items {
                guard let model = item.model else { failed.append("\(item.name): no model recorded"); continue }
                if let why = startDetached(dir: item.dir, model: model, effort: item.effort, mode: item.mode, resume: item.id) {
                    failed.append("\(item.name): \(why)")
                }
            }
            log("recover: detached, \(items.count - failed.count) started, failed: \(failed)")
            DispatchQueue.main.async {
                self?.note(failed.isEmpty ? "Resumed \(items.count) detached"
                    : "Resumed \(items.count - failed.count) detached; not started: " + failed.joined(separator: "; "), seconds: failed.isEmpty ? 6 : 30)
            }
        }
    }

    /// Where Restart All saves the sessions it ends.
    private var restartRecordPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/CC Sessions/restart-all.json")
    }

    /// Brings back every session the last Restart All ended that is not running again, each the way it
    /// was: those shown in iTerm in new tabs, the detached ones through clo-remote.
    @objc func finishLastRestartAll() {
        guard let window = window else { return }
        let alert = NSAlert()
        guard let data = fm.contents(atPath: restartRecordPath),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = record["sessions"] as? [[String: Any]] else {
            alert.messageText = "No Restart All has been recorded"
            alert.beginSheetModal(for: window)
            return
        }
        var when = "the last Restart All"
        if let saved = (record["savedAt"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }) {
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(saved) ? "HH:mm" : "EEE d MMM HH:mm"
            when = "the Restart All at \(f.string(from: saved))"
        }
        let live = Set(allRows.filter { !$0.past }.compactMap { $0.session.summary.session_id })
        let missing = sessions.filter { ($0["id"] as? String).map { !live.contains($0) } ?? false }
        guard !missing.isEmpty else {
            alert.messageText = "Every session from \(when) is running again"
            alert.informativeText = "\(sessions.count) session\(sessions.count == 1 ? "" : "s") in its record."
            alert.beginSheetModal(for: window)
            return
        }
        typealias Item = (name: String, command: String, id: String, dir: String, model: String?, effort: String?, mode: String?)
        func item(_ r: [String: Any]) -> Item? {
            guard let id = r["id"] as? String, let dir = r["dir"] as? String else { return nil }
            let model = r["model"] as? String, effort = r["effort"] as? String, mode = r["mode"] as? String
            return ((r["name"] as? String) ?? String(id.prefix(8)), resumeCommand(id: id, dir: dir, model: model, effort: effort, mode: mode),
                    id, dir, model, effort?.isEmpty == true ? nil : effort, mode?.isEmpty == true ? nil : mode)
        }
        let tabs = missing.filter { $0["attached"] as? Bool ?? true }.compactMap(item)
        let detached = missing.filter { !($0["attached"] as? Bool ?? true) }.compactMap(item)
        alert.messageText = "Resume \(missing.count) of \(sessions.count) sessions from \(when)?"
        var text = "The rest are running again. "
        text += "\(tabs.count) shown in iTerm return in new tabs, \(detached.count) detached return through clo-remote.\n"
        text += missing.prefix(12).map { "\u{2022} " + (($0["name"] as? String) ?? "session") }.joined(separator: "\n")
        if missing.count > 12 { text += "\n\u{2026} and \(missing.count - 12) more" }
        if !detached.isEmpty && !cloRemoteAnswers() { text += "\n\nclo-remote does not answer now: the detached ones will fail." }
        alert.informativeText = text
        alert.addButton(withTitle: "Resume")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self = self else { return }
            self.openAgain(tabs, detached: false)
            self.openAgain(detached, detached: true)
        }
    }

    /// Ends Claude Code in its own tab and types the resume command there, so
    /// the tab keeps its place. SIGTERM is a clean exit: Claude Code runs its
    /// SessionEnd hooks, and the session is idle, so no turn is cut off. A tab
    /// that closed with it gets the command in a new tab instead.
    private func restartInPlace(_ session: Session) {
        guard restartBlocker(session) == nil, let pid = session.pid, let tty = session.tty,
            let id = session.summary.session_id,
            let command = resumeCommand(session.summary, mode: session.transcript?.mode)
        else { return }
        let sampler = self.sampler
        note("Restarting \(id)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            busyJobs.begin("session restart"); defer { busyJobs.end("session restart") }
            let report = { (message: String) in DispatchQueue.main.async { self?.note(message) } }
            // The pid is only ours to signal while it is still that process on that terminal.
            guard sampler.owns(pid: pid, tty: tty) else { return report("Not restarted: \(id) already ended") }
            // Found before the exit: a pane whose shell outlives Claude Code (a
            // clo-remote launch) is typed into; one that ran Claude Code itself
            // (a clo launch from iTerm) is gone, and the session resumes in a new tab.
            let pane = tmuxPane(forTty: tty, in: tmuxOutput(["list-panes", "-a", "-F", tmuxPaneFormat]) ?? "")
            kill(pid, SIGTERM)
            guard waitForExit(pid, seconds: 15) else { return report("Not restarted: \(id) did not exit") }
            waitForQuietTerminal(tty, seconds: 10)
            if let pane = pane {
                if !typeInTmuxPane(pane.paneNumber, command) { DispatchQueue.main.async { runInNewTab(command) } }
            } else if typeInTerminal(tty: tty, command) != "ok" {
                DispatchQueue.main.async { runInNewTab(command) }
            }
            report("Restarted \(id)")
        }
    }

    // MARK: Sending a message

    /// The bar under the table in Select mode: how many are ticked, quick ways
    /// to tick more, the message and Send.
    private func buildSendBar() {
        let small = NSFont.systemFont(ofSize: 11)
        func link(_ title: String, _ action: Selector, _ tip: String) -> NSButton {
            let button = NSButton(title: "", target: self, action: action)
            button.isBordered = false
            button.attributedTitle = NSAttributedString(string: title, attributes: [.font: small, .foregroundColor: Palette.text])
            button.toolTip = tip
            return button
        }
        pickedLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        pickedLabel.textColor = Palette.dim
        let pickWord = NSTextField(labelWithString: "Tick:")
        pickWord.font = small
        pickWord.textColor = Palette.dim
        let yourTurn = link("at your turn", #selector(pickYourTurn), "Tick every listed session that is waiting for your prompt")
        tagPick.controlSize = .small
        tagPick.font = small
        tagPick.isBordered = false
        tagPick.target = self
        tagPick.action = #selector(pickTagged)
        tagPick.toolTip = "Tick every listed session with one dot or tag"
        let none = link("none", #selector(pickNone), "Untick every session")
        messageField.placeholderString = "Message to each ticked session, from you · ⌥↩ new line · esc to leave"
        messageField.font = NSFont.systemFont(ofSize: 12)
        messageField.usesSingleLineMode = false
        messageField.cell?.wraps = false
        messageField.cell?.isScrollable = true
        messageField.delegate = self
        messageField.toolTip = "Sent by a small Haiku relay session as a message between sessions, under the name "
            + "cc-sessions-relay. A busy session or one at a prompt reads it at its next step; one started with "
            + "bypassed permissions may hold it for you to approve."
        messageField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        messageField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sendButton.target = self
        sendButton.action = #selector(sendToPicked)
        sendButton.bezelStyle = .rounded
        sendButton.controlSize = .small
        let done = link("done", #selector(toggleSelectMode), "Leave Select mode (esc)")
        sendBar.setViews([pickedLabel, pickWord, yourTurn, tagPick, none, messageField, sendButton, done], in: .leading)
        sendBar.orientation = .horizontal
        sendBar.alignment = .centerY
        sendBar.spacing = 10
        sendBar.setCustomSpacing(16, after: pickedLabel)
        sendBar.setCustomSpacing(16, after: none)
        sendBar.isHidden = true
    }

    /// The Select toggle, in the tool's own row of the dots column: Select mode
    /// puts the checkboxes in that column.
    private func selectToggleCell() -> NSView {
        let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleSelectMode))
        box.controlSize = .mini
        box.state = selecting ? .on : .off
        box.toolTip = selecting ? "Leave Select mode (esc)" : "Select sessions to type one message into (⇧⌘S)"
        box.setAccessibilityLabel(selecting ? "Leave Select mode" : "Select sessions to message")
        return CentredCell(box, leading: 0, trailing: 0)
    }

    /// Session ▸ Send Message to Sessions…, ⇧⌘S and the toggle in the tool's row:
    /// swaps the dots for checkboxes and shows the send bar. A selected live row starts ticked.
    @objc func toggleSelectMode() {
        selecting.toggle()
        picked = []
        if selecting, let entry = selected, sendBlocker(entry.session, past: entry.past) == nil,
            let id = entry.session.summary.session_id
        {
            picked.insert(id)
        }
        sendBar.isHidden = !selecting
        fitBottomStrip()
        drawTagPick()
        refreshTable(full: true)
        table.reloadData(forRowIndexes: IndexSet(integer: 0), columnIndexes: IndexSet(table.tableColumns.indices))
        drawPickCount()
        if selecting { window?.makeFirstResponder(messageField) } else { focusTable() }
    }

    /// Esc anywhere in the window leaves Select mode.
    override func cancelOperation(_ sender: Any?) {
        if selecting { toggleSelectMode() } else if !searchField.stringValue.isEmpty { clearSearch() }
    }

    /// Why a session cannot be sent a message, or nil when it can. The message
    /// goes by the session's peer name, which only a live interactive session has.
    private func sendBlocker(_ session: Session, past: Bool) -> String? {
        if past { return "Finished" }
        if session.peer_name == nil { return "It has no peer name to message it by" }
        return nil
    }

    private func pickCell(_ session: Session, past: Bool) -> NSView? {
        guard !past, let id = session.summary.session_id else { return nil }
        let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(togglePick(_:)))
        box.controlSize = .mini
        box.identifier = NSUserInterfaceItemIdentifier(id)
        box.state = picked.contains(id) ? .on : .off
        let blocker = sendBlocker(session, past: past)
        box.isEnabled = blocker == nil
        box.toolTip = blocker ?? "Send the message to this session"
        box.setAccessibilityLabel("Send to \(session.peer_name ?? id)")
        return CentredCell(box, leading: 0, trailing: 0)
    }

    @objc private func togglePick(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if sender.state == .on { picked.insert(id) } else { picked.remove(id) }
        drawPickCount()
    }

    /// The listed live sessions that can be sent a message now.
    private var sendable: [Session] {
        rows.filter { !$0.past && sendBlocker($0.session, past: false) == nil }.map(\.session)
    }

    @objc private func pickYourTurn() {
        let ready = sendable.filter { stateWords($0, past: false).0 == "your turn" }
        picked.formUnion(ready.compactMap(\.summary.session_id))
        pickedChanged()
        if ready.isEmpty { note("No listed session is at your turn") }
    }

    @objc private func pickTagged() {
        let index = tagPick.indexOfSelectedItem
        guard index >= 0, index < tagPickChoices.count, let filter = tagPickChoices[index] else { return }
        let matching = sendable.filter { tagStore.matches(filter, $0.summary.session_id, $0.summary.project_dir) }
        picked.formUnion(matching.compactMap(\.summary.session_id))
        pickedChanged()
        if matching.isEmpty { note("No listed session that can take a message has it") }
    }

    @objc private func pickNone() {
        picked = []
        pickedChanged()
    }

    private func pickedChanged() {
        refreshTable()
        drawPickCount()
    }

    /// The count and whether Send can go.
    private func drawPickCount() {
        pickedLabel.stringValue = picked.isEmpty ? "none ticked" : "\(picked.count) ticked"
        sendButton.isEnabled = !picked.isEmpty
            && !messageField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The same dots and tags as the filter popup, as a pull-down that ticks.
    private func drawTagPick() {
        tagPick.removeAllItems()
        tagPickChoices = []
        let menu = tagPick.menu ?? NSMenu()
        // A pull-down shows its first item as its title.
        menu.addItem(NSMenuItem(title: "tag", action: nil, keyEquivalent: ""))
        tagPickChoices.append(nil)
        for (index, choice) in filterChoices.enumerated() where index > 0 {
            guard let choice, let source = filterPopup.item(at: index) else {
                menu.addItem(.separator())
                tagPickChoices.append(nil)
                continue
            }
            let item = NSMenuItem(title: source.title, action: nil, keyEquivalent: "")
            item.image = source.image
            menu.addItem(item)
            tagPickChoices.append(choice)
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if (notification.object as? NSControl) === searchField { return }
        drawPickCount()
    }

    /// In the message: Return sends, ⌥Return breaks the line, esc leaves Select mode.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control == searchField {
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)):
                clearSearch()
                return true
            case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertNewline(_:)):
                // To the list, on the first match.
                focusTable()
                if !rows.isEmpty, table.selectedRowIndexes.isEmpty { table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false) }
                return true
            default:
                return false
            }
        }
        guard control == messageField else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            sendToPicked()
            return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            textView.insertText("\n", replacementRange: textView.selectedRange())
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            toggleSelectMode()
            return true
        default:
            return false
        }
    }

    /// Sends the message to every ticked session through the relay, then says
    /// which got it and which did not, and why.
    @objc private func sendToPicked() {
        let text = messageField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !picked.isEmpty else { return }
        let live = allRows.filter { !$0.past }.map(\.session)
        var targets: [String] = []
        var skipped: [String] = []
        for id in picked.sorted() {
            guard let session = live.first(where: { $0.summary.session_id == id }) else {
                skipped.append("\(id.prefix(8)) (ended)")
                continue
            }
            if let blocker = sendBlocker(session, past: false) {
                skipped.append("\(id.prefix(8)) (\(blocker.lowercased()))")
            } else if let name = session.peer_name {
                targets.append(name)
            }
        }
        sendButton.isEnabled = false
        note("Sending to \(targets.count)…", seconds: 60)
        DispatchQueue.global(qos: .userInitiated).async { [weak self, skipped] in
            busyJobs.begin("send"); defer { busyJobs.end("send") }
            var skipped = skipped
            var sent: [String] = []
            let outcome = targets.isEmpty ? [:] : relayMessage(text, to: targets)
            for name in targets {
                if case .some(.some(let why)) = outcome[name] { skipped.append("\(name) (\(why))") }
                else { sent.append(name) }
            }
            log("send message: sent to \(sent.count), skipped \(skipped.count): \(skipped)")
            DispatchQueue.main.async {
                guard let self = self else { return }
                var words = sent.isEmpty ? "Sent to none" : "Sent to \(sent.joined(separator: ", "))"
                if !skipped.isEmpty { words += " · skipped \(skipped.joined(separator: ", "))" }
                self.note(words, seconds: skipped.isEmpty ? 6 : 15)
                self.statusLabel.toolTip = words
                self.drawPickCount()
                guard !sent.isEmpty else { return }
                self.messageField.stringValue = ""
                if self.selecting { self.toggleSelectMode() }
            }
        }
    }

    /// A line of feedback for an action that changes nothing on screen.
    /// The guards switched off for a session: the tag the sessions table shows
    /// and the words VoiceOver reads. One line per guard.
    private func bypassTags(_ id: String) -> [(short: String, spoken: String)] {
        var tags: [(short: String, spoken: String)] = []
        // ⚠ is not in the text font: the selector asks for its plain text form, and the
        // word joiner keeps it on its word's line.
        let warn = "\u{2060}⚠\u{FE0E}"
        if sshGuard.bypassed(id) { tags.append(("ssh" + warn, "ssh guard")) }
        if SpawnGuard.bypassed(id) { tags.append(("sbgnt" + warn, "subagent spawn guard")) }
        return tags
    }

    func note(_ message: String, seconds: Double = 2.5) {
        statusLabel.stringValue = message
        let token = UUID()
        noteToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self = self, self.noteToken == token else { return }
            self.statusLabel.stringValue = ""
        }
    }

    /// Everything one cell shows. Two cells with equal contents draw the same,
    /// so a refresh rebuilds only the cells whose contents changed.
    struct CellContent: Equatable {
        var text: NSAttributedString
        var heat: NSColor?
        var percent: Double?
        var past: Bool
        var drop: CGFloat
        var alignment: NSTextAlignment
        /// The percentage is a guess from the transcript, not Claude Code's reading.
        var estimated = false
    }

    private func content(_ key: String, row: Int) -> CellContent {
        let (session, past) = rows[row]
        // The boundary row is taller; its content sits below the line, not
        // centred across it.
        let drop = (isBoundary(row) ? SessionRowView.boundaryPadding / 2 : 0)
            + (startsAgentGroup(row) ? SessionRowView.headingPadding / 2 : 0)
        return content(key, session: session, past: past, drop: drop)
    }

    /// The text a search reads for one session: each column as its cells show it, the context as
    /// its percentage, the tags by name, the whole session id and the whole folder.
    private func searchFields(_ session: Session, past: Bool) -> [String: String] {
        let s = session.summary
        // A finished session's text changes only with the clock, so it is kept for five minutes,
        // and a keystroke reads the kept copies instead of rebuilding hundreds of rows.
        let now = Date()
        if past, let id = s.session_id, let kept = finishedSearchText[id], kept.updated == session.updated_at,
            now.timeIntervalSince(kept.built) < 300 {
            return kept.fields
        }
        let fields = buildSearchFields(session, past: past)
        if past, let id = s.session_id { finishedSearchText[id] = (session.updated_at, now, fields) }
        return fields
    }

    /// Each finished session's search text, as `searchFields` built it.
    private var finishedSearchText: [String: (updated: Double, built: Date, fields: [String: String])] = [:]

    private func buildSearchFields(_ session: Session, past: Bool) -> [String: String] {
        let s = session.summary
        var fields: [String: String] = [:]
        for key in columns.map(\.key) where !["dots", "heat", "context"].contains(key) {
            fields[key] = content(key, session: session, past: past, drop: 0).text.string
        }
        fields["cwd", default: ""] += "\n" + (s.project_dir ?? "") + "\n" + (s.cwd ?? "")
        if let p = s.context ?? s.context_estimate { fields["context"] = "\(Int(p.rounded()))%" }
        let marks = tagStore.marks(s.session_id, s.project_dir)
        fields["tag"] = (marks.tags.map(\.name) + marks.dots.map(\.name)).joined(separator: "\n")
        fields["id"] = s.session_id ?? ""
        return fields
    }

    private func content(_ key: String, session: Session, past: Bool, drop: CGFloat) -> CellContent {
        let s = session.summary
        let seg = session.segments

        // Every cell is a stack: the status line's own drawing on top, the value
        // spelled out underneath.
        let top: NSAttributedString
        var bottom: String
        // A background tint for the columns where the number is a temperature.
        var heat: NSColor? = nil
        var captionColour = Palette.dim
        // Stretches of the caption drawn in their own colour: yellow for the
        // part that needs attention, each tag's colour for its name.
        var highlights: [(range: NSRange, colour: NSColor)] = []
        var captionIndent: CGFloat = 0
        switch key {
        case "topic":
            // The dot leads the topic: the two together say what the session is
            // doing and how alive it is.
            // A working session's dot is drawn by an overlay that breathes;
            // the glyph stays, clear, to hold its place in the line.
            let breathes = !past && isWorking(session)
            let dot = mono(past ? "○  " : liveDotGlyph(tty: session.tty) + "  ", breathes ? .clear : dotColour(session, past: past))
            // The caption lines up with the topic, not with the dot before it.
            captionIndent = ceil(dot.size().width)
            let title = NSMutableAttributedString(attributedString: dot)
            // New for a minute after it changes, as of the last redraw: a session
            // that ended inside that minute never redraws to say it is not.
            let fresh = !past && (s.topic_is_new ?? false)
            // Claude Code's own name for the session leads, because it is the title
            // iTerm shows on the tab: the eye that comes from a tab matches on it.
            // The topic ours derives sits under it, yellow while it is new. A
            // session with no name yet keeps the topic on top.
            let name = s.session_name ?? ""
            if name.isEmpty {
                title.append(prose(s.topic ?? "—", fresh ? Palette.yellow : Palette.text))
                bottom = ""
            } else {
                title.append(prose(name, Palette.text))
                bottom = s.topic ?? ""
                if fresh, !bottom.isEmpty {
                    highlights = [(NSRange(location: 0, length: (bottom as NSString).length), Palette.yellow)]
                }
            }
            // An agent-launched session names its launcher first in the caption.
            if !past, let by = launcher(tty: session.tty) {
                let prefix = by + " launched"
                let shift = ((prefix + (bottom.isEmpty ? "" : " · ")) as NSString).length
                highlights = highlights.map { (NSRange(location: $0.range.location + shift, length: $0.range.length), $0.colour) }
                bottom = prefix + (bottom.isEmpty ? "" : " · " + bottom)
            }
            top = title
        case "dots" where selecting && !past:
            // The checkbox is drawn by pickCell; this only makes a change of tick
            // or of what blocks one redraw the cell.
            let state = (s.session_id.map(picked.contains) ?? false ? "on" : "off") + (sendBlocker(session, past: past) ?? "")
            return CellContent(
                text: NSAttributedString(string: state), heat: nil, percent: nil, past: past, drop: drop, alignment: .left)
        case "dots":
            let line = NSMutableAttributedString()
            for dot in tagStore.marks(s.session_id, s.project_dir).dots { line.append(mono("●", dot.color)) }
            top = line
            bottom = ""
        case "state":
            let (word, colour) = stateWords(session, past: past)
            // The state and the permission mode share the top line; under them,
            // a background agent still out. Your turn and a pending agent are
            // both true at once: the session picks up again when it reports back.
            let line = NSMutableAttributedString(attributedString: prose(word, colour))
            // Not after a bare dash, where it would read as the state itself.
            // Only a mode other than auto, the usual one: the exception is what
            // is worth reading. Not after a bare dash either, where it would read
            // as the state itself.
            if let mode = session.transcript?.mode, mode != "auto", word != "—" {
                line.append(prose(" · \(mode == "default" ? "manual" : mode)", Palette.dim))
            }
            top = line
            bottom = ""
            if !past, let running = session.transcript?.agents?.running, running > 0 {
                // In the status line's orange and with its ✻: the one caption
                // that means the session will carry on by itself.
                bottom = "✻ \(running == 1 ? "1 agent" : "\(running) agents")"
                captionColour = Palette.orange
            }
            // A standing permission is shown where it is used: each guard that
            // is off for this session adds its tag.
            if !past, let id = s.session_id {
                for tag in bypassTags(id) {
                    // Yellow in either case: beside the agent count the caption is
                    // orange, so the warning is coloured on its own range.
                    if !bottom.isEmpty {
                        highlights.append((NSRange(location: (bottom as NSString).length + 1, length: 1), Palette.dim))
                        // No-break space after the dot: it wraps with the next tag, never alone.
                        bottom += " ·\u{00A0}"
                    }
                    highlights.append((NSRange(location: (bottom as NSString).length, length: (tag.short as NSString).length), Palette.yellow))
                    bottom += tag.short
                }
            }
            // Units this session's sub-agents are out on, against their forecasts; yellow once one is over.
            if !past, let id = s.session_id, let units = Durations.sessionCaption(id) {
                if !bottom.isEmpty {
                    highlights.append((NSRange(location: (bottom as NSString).length + 1, length: 1), Palette.dim))
                    bottom += " ·\u{00A0}"
                }
                highlights.append((NSRange(location: (bottom as NSString).length, length: (units.text as NSString).length),
                    units.over ? Palette.yellow : Palette.dim))
                bottom += units.text
            }
        case "tokens":
            top = mono(session.transcript?.tokens.map { tokens($0.total) } ?? "—", Palette.text)
            bottom = s.lines.map { "+\(Int($0.added)) −\(Int($0.removed))" } ?? ""
        case "memory", "cpu":
            if let pid = session.pid, !past, let load = loads[pid] {
                if key == "memory" {
                    top = mono(bytes(load.footprint), Palette.text)
                    bottom = load.processes > 1 ? "+\(load.processes - 1) procs" : ""
                } else {
                    // Now on top, as it is what moves; the lifetime total under it.
                    top = mono(load.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "…", Palette.text)
                    bottom = cpuTime(load.cpuSeconds)
                }
            } else {
                top = mono("—", Palette.dim)
                bottom = ""
            }
        case "sound":
            // Whether this session sounds: the global switch unless overridden.
            if past || s.session_id == nil {
                top = NSAttributedString(string: "")
            } else {
                // One glyph (Nerd Font speakers): faint while it follows the
                // switch, bright when forced on, yellow when muted.
                let speaker = "\u{F057E}", silent = "\u{F0581}"
                switch events.override(for: s.session_id!) {
                case .some(true): top = mono(speaker, Palette.text)
                case .some(false): top = mono(silent, Palette.yellow)
                case .none: top = mono(events.current.enabled ? speaker : silent, Palette.dim)
                }
            }
            bottom = ""
        case "cwd":
            // The dots have their own column beside this one, so every path
            // starts at the same place whether or not its session has any.
            let marks = tagStore.marks(s.session_id, s.project_dir)
            top = prose(s.cwd ?? "—", Palette.text)
            // The name other sessions message this one by; the terminal it runs
            // in is in the tooltip. A finished session has no name, so its
            // caption falls back to the terminal. The tags come first, each in
            // its colour when it has one.
            let name = session.peer_name ?? session.tty.map { $0.replacingOccurrences(of: "/dev/", with: "") } ?? ""
            var parts: [String] = []
            var at = 0
            for tag in marks.tags {
                if tag.hex != nil {
                    highlights.append((NSRange(location: at, length: (tag.name as NSString).length),
                        past ? tag.color.withAlphaComponent(0.6) : tag.color))
                }
                parts.append(tag.name)
                at += (tag.name as NSString).length + 3
            }
            // A background session runs on when its terminal closes.
            if !past, session.peer_attach_id != nil { parts.append("bg") }
            if !name.isEmpty { parts.append(name) }
            bottom = parts.joined(separator: " · ")
        case "git":
            top = mono(gitText(s.git), Palette.text)
            bottom = gitWords(s.git)
        case "model":
            top = drawn(seg.model)
            // The version too: the strip above says only which tier it is.
            bottom = (s.model_full ?? s.model ?? "") + ((s.fast_mode ?? false) ? " fast" : "")
        case "effort":
            top = drawn(seg.effort)
            bottom = s.effort ?? ""
        case "started":
            top = drawn(seg.started)
            let age = s.started_at.map { "\(ago($0)) ago" } ?? ""
            bottom = age
            // A session started before an update keeps running the old version,
            // named first and set against the latest in the row above. Only the
            // parts that differ are yellow: 2.1.270 against 2.1.271 marks the
            // 270, against 2.2.0 the 1.270.
            if !past, let v = s.version, let reference = latest.version ?? newestVersion, versionOrder(v, reference) {
                let mine = v.split(separator: ".").map(String.init)
                let theirs = reference.split(separator: ".").map(String.init)
                let same = zip(mine, theirs).prefix { $0 == $1 }.count
                let kept = "v" + mine.prefix(same).map { $0 + "." }.joined()
                let changed = mine.dropFirst(same).joined(separator: ".")
                bottom = kept + changed + (age.isEmpty ? "" : " · " + age)
                highlights = [(NSRange(location: (kept as NSString).length, length: (changed as NSString).length), Palette.yellow)]
            }
        case "context":
            return CellContent(
                text: NSAttributedString(), heat: nil, percent: s.context ?? s.context_estimate, past: past, drop: drop,
                alignment: .left, estimated: s.context == nil && s.context_estimate != nil)
        case "heat":
            // A stripe beside the cache, not a wash behind it: the colour is a
            // scale to read along, and a tinted cell fights the text in it.
            top = NSAttributedString(string: "")
            bottom = ""
            heat = cacheHeat(s.cache)
        case "cache":
            // The words say everything the glyph line did, and the stripe beside
            // the column already carries the colour.
            top = NSAttributedString(
                string: cacheWords(s.cache),
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: Palette.text,
                ])
            bottom = cacheRecord(s.cache)
        case "age":
            top = mono("\(ago(session.active_at ?? session.updated_at)) ago", Palette.dim)
            // Enough of the id to tell sessions apart; a click copies all of it.
            bottom = s.session_id.map { String($0.prefix(8)) } ?? ""
        default:
            top = NSAttributedString(string: "")
            bottom = ""
        }

        let stack = NSMutableAttributedString(attributedString: past ? faded(top) : top)
        // A long path stays on one line, cut in the middle: wrapped, it pushed
        // the caption out of the cell. The tooltip carries the whole path.
        if key == "cwd", stack.length > 0 {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            stack.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: stack.length))
        }
        // Before the first prompt the status line shouts the model and effort in
        // yellow so the choice can still be checked; the captions join in.
        let pending = s.context == nil && !past && (key == "model" || key == "effort")
        if !bottom.isEmpty {
            // Numbers in a column should line up: tabular figures, and the
            // session id monospaced because it is copied, not read.
            let font: NSFont =
                key == "age"
                ? NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
                : key == "topic"
                    ? NSFont.systemFont(ofSize: 11)
                    : NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            stack.append(
                NSAttributedString(
                    string: "\n" + bottom,
                    attributes: [
                        .font: font,
                        .foregroundColor: pending
                            ? Palette.yellow
                            : past ? Palette.dim.withAlphaComponent(0.8) : captionColour,
                    ]))
            if captionIndent > 0 {
                let style = NSMutableParagraphStyle()
                style.firstLineHeadIndent = captionIndent
                style.headIndent = captionIndent
                style.lineBreakMode = .byTruncatingTail
                stack.addAttribute(
                    .paragraphStyle, value: style,
                    range: NSRange(location: stack.length - (bottom as NSString).length, length: (bottom as NSString).length))
            }
            // The caption starts after the top line and its newline.
            let start = stack.length - (bottom as NSString).length
            for (range, colour) in highlights {
                stack.addAttribute(
                    .foregroundColor, value: colour, range: NSRange(location: start + range.location, length: range.length))
            }
        }

        // Model and effort are shapes rather than sentences; the model ends at
        // the gap and the effort starts there, so the pair reads together.
        let alignment: NSTextAlignment =
            key == "sound"
            ? .center : ["model", "cache", "age", "tokens", "memory", "cpu"].contains(key) ? .right : .left
        if alignment != .left {
            let style = NSMutableParagraphStyle()
            style.alignment = alignment
            stack.addAttribute(
                .paragraphStyle, value: style, range: NSRange(location: 0, length: stack.length))
        }
        return CellContent(text: stack, heat: heat, percent: nil, past: past, drop: drop, alignment: alignment)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let key = tableColumn?.identifier.rawValue else { return nil }
        if row == 0 { return toolCell(key) }
        let row = row - 1
        guard row < rows.count else { return nil }
        let (session, past) = rows[row]
        let s = session.summary
        let c = shownContent(key, row: row)
        let drop = c.drop
        if key == "context" { return progressCell(c.percent, past: past, drop: drop, key: s.session_id, estimated: c.estimated) }
        // In Select mode a live row's dots give way to its checkbox.
        if key == "dots", selecting, !past { return pickCell(session, past: past) }
        if key == "dots" {
            let marks = tagStore.marks(s.session_id, s.project_dir)
            let cell = dotsCell(marks.dots, past: past, drop: drop)
            // The dots carry no words; the tooltip names every tag, and the colours set by hand.
            let words = marks.tags.map(\.name) + marks.dots.filter { dot in !marks.tags.contains { $0.name == dot.name } }.map(\.name)
            cell.toolTip = words.isEmpty ? nil : words.joined(separator: "\n")
            return cell
        }
        let heat = c.heat
        let alignment = c.alignment
        let cell = (table.makeView(withIdentifier: SessionTextCell.identifier(key), owner: nil) as? SessionTextCell)
            ?? SessionTextCell(key: key)
        cell.reset(leading: key == "effort" ? 3 : 4, trailing: key == "model" ? 3 : 4, drop: drop)
        let field = cell.field
        field.attributedStringValue = c.text
        field.alignment = alignment
        if let heat = heat {
            // Inset and rounded, so the stripe never touches the row divider
            // above or below it.
            let stripe = NSView()
            stripe.wantsLayer = true
            // A finished session is a small square rather than the stripe. Its
            // cache lives on the server, not in the process, so while it is warm
            // a resume still reads it: the square keeps the heat colour until
            // then, and turns grey once there is nothing left to save.
            let warm = !past || cacheLeft(s.cache) > 0
            stripe.layer?.backgroundColor = (warm ? heat : Palette.dim.withAlphaComponent(0.6)).cgColor
            stripe.layer?.cornerRadius = past ? 1.5 : 2
            stripe.translatesAutoresizingMaskIntoConstraints = false
            cell.addExtra(stripe)
            NSLayoutConstraint.activate([
                stripe.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                stripe.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            ])
            if past {
                // A square as wide as the stripe, centred where the stripe would be.
                NSLayoutConstraint.activate([
                    stripe.heightAnchor.constraint(equalTo: stripe.widthAnchor),
                    stripe.centerYAnchor.constraint(equalTo: cell.centerYAnchor, constant: drop),
                ])
            } else {
                // As tall as the cache words beside it read: from the top of the
                // first line's figures to the baseline of the second.
                let span = Self.cacheTextSpan
                NSLayoutConstraint.activate([
                    stripe.heightAnchor.constraint(equalToConstant: span.height),
                    stripe.centerYAnchor.constraint(equalTo: cell.centerYAnchor, constant: drop + span.offset),
                ])
            }
        }
        // VoiceOver reads the cell, not the two lines inside it, so each one
        // says what it holds and what clicking it does.
        cell.setAccessibilityLabel(accessibilityText(key: key, session: session, past: past))
        if key == "tokens", let t = session.transcript?.tokens {
            field.toolTip =
                "Tokens this session has sent and received, subagents not included:\n"
                + "input \(tokens(t.input)) · cache write \(tokens(t.cache_write)) · "
                + "cache read \(tokens(t.cache_read)) · output \(tokens(t.output))\n"
                + "Lines added and removed, as Claude Code counts them."
        } else if key == "cache", let causes = s.cache?.last_miss_causes, !causes.isEmpty {
            field.toolTip = "Last went cold: \(causes.joined(separator: ", "))"
        } else if key == "memory", let pid = session.pid, loads[pid] != nil {
            field.toolTip = "Memory of Claude Code (pid \(pid)) and every process under it, compressed pages included"
        } else if key == "cpu", session.pid != nil {
            field.toolTip = "CPU now as a share of one core, for Claude Code and every process under it; "
                + "under it, the CPU time Claude Code's own process has used since it started"
        }
        if key == "sound", !past, let id = s.session_id {
            field.toolTip = [
                "Sound: " + (events.override(for: id).map { $0 ? "on for this session" : "muted for this session" }
                    ?? "follows the speaker switch at the top right"),
                "Click to cycle: follow the switch → on → muted",
            ].joined(separator: "\n")
            cell.onClick = { [weak self] in
                guard let self = self else { return }
                let next: Bool? = {
                    switch self.events.override(for: id) {
                    case .none: return true
                    case .some(true): return false
                    case .some(false): return nil
                    }
                }()
                self.events.setOverride(next, for: id)
                self.refreshTable()
            }
        }
        if key == "age", let id = s.session_id {
            field.toolTip = [id, "Click to copy the session id", past ? "Double-click to resume it" : "Double-click to show its terminal"]
                .joined(separator: "\n")
            cell.onClick = { [weak self, weak cell] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id, forType: .string)
                cell?.flash()
                self?.note("Copied \(id)")
            }
            if !past, let tty = session.tty {
                cell.onDoubleClick = { focusTerminal(tty: tty) }
            } else if past {
                cell.onDoubleClick = { [weak self] in self?.resume(session) }
            }
        } else if key == "cwd", let tty = session.tty, !past {
            // The table's double-click goes to the terminal; a single click only
            // selects, as in every other cell.
            field.toolTip = "\(session.summary.cwd ?? "")\n\(tty.replacingOccurrences(of: "/dev/", with: "")) · double-click to show this terminal in iTerm"
        } else if key == "cwd", past {
            field.toolTip = "\(session.summary.cwd ?? "")\nDouble-click to resume in a new iTerm tab"
        }
        if key == "cwd" {
            // The row's menu, with the copies flashing the cell they came from.
            let menu = NSMenu()
            fillSessionMenu(menu, (session, past), flash: { [weak cell] in cell?.flash() })
            cell.menu = menu
        }
        // On the cell as well as the text: the text is only as tall as its
        // lines, and a hover below them would find no tooltip.
        cell.toolTip = field.toolTip
        if key == "topic", !past, isWorking(session) {
            // Over the clear glyph the text keeps, on the same baseline.
            let dot = breathingDot(dotColour(session, past: false), glyph: liveDotGlyph(tty: session.tty))
            cell.addExtra(dot)
            NSLayoutConstraint.activate([
                dot.leadingAnchor.constraint(equalTo: field.leadingAnchor),
                dot.firstBaselineAnchor.constraint(equalTo: field.firstBaselineAnchor),
            ])
        }
        return cell
    }

    /// The quotas every session shares. Each field keeps its place whether or not
    /// the newest session reported it: the most recent session that did is the
    /// source, and a reading old enough to doubt says how old it is.
    private func drawQuotaBar(_ snapshot: Snapshot) {
        let all = snapshot.live + snapshot.history

        /// A quota only climbs until it resets, so the highest reading is the
        /// current truth however old it is — except near the reset itself, where
        /// a high reading is about to become wrong and the newest one is safer.
        func source(_ pick: (Session) -> Limit?) -> Session? {
            let now = Date().timeIntervalSince1970
            // A reading whose window has ended describes a window that is over: it is never
            // the current one, however high it read.
            let reported = all.filter { session in
                guard pick(session)?.percent != nil else { return false }
                guard let resets = pick(session)?.resets_at else { return true }
                return resets / 1000 > now
            }
            let settled = reported.filter { session in
                guard let resets = pick(session)?.resets_at else { return true }
                return resets / 1000 - now > 300
            }
            let pool = settled.isEmpty ? reported : settled
            return pool.max {
                let (a, b) = (pick($0)?.percent ?? 0, pick($1)?.percent ?? 0)
                return a == b ? $0.updated_at < $1.updated_at : a < b
            }
        }

        for view in quotaBar.arrangedSubviews { quotaBar.removeArrangedSubview(view); view.removeFromSuperview() }

        let five = source { $0.summary.five_hour }
        let seven = source { $0.summary.seven_day }
        var sevenLimit = seven?.summary.seven_day
        var sevenReadAt = seven?.updated_at
        // The account's own reading wins when it is newer than every session's: a
        // reset pressed on claude.ai lowers the quota, and no session says so until
        // it next redraws, while the highest-reading rule above would hold 99%.
        if let account = snapshot.weekly, let at = account.read_at, at > (sevenReadAt ?? 0) {
            sevenLimit = Limit(percent: account.percent, resets_at: account.resets_at)
            sevenReadAt = at
        }
        let hour: Double = 3600
        // An account without a 5-hour limit (Anthropic dropped it for verified Ultra accounts on
        // 2026-10-30) reports none, so the item has nothing to show: it is left out, and the
        // others move left, until a session sends a current reading.
        if five != nil {
            quotaBar.addArrangedSubview(
                quotaItem("5-hour quota", readAt: five?.updated_at, five?.summary.five_hour, window: 5 * hour))
        }
        // An account with no weekly limits at all (an enterprise seat) reports only its monthly
        // spend cap; two dashed rows would say nothing, so that figure takes their place.
        if sevenLimit?.percent == nil, snapshot.fable?.percent == nil,
           let spend = snapshot.usage?.spend, let cap = spend.limit, cap > 0, spend.enabled == true {
            let (start, end) = spendMonthUTC()
            let month = end.timeIntervalSince(start)
            quotaBar.addArrangedSubview(
                quotaItem("Monthly spend", readAt: snapshot.usage?.read_at,
                          Limit(percent: min(100, (spend.used ?? 0) / cap * 100), resets_at: end.timeIntervalSince1970 * 1000),
                          window: month, note: "\(moneyText(spend.used ?? 0)) of \(moneyText(cap))"))
            return
        }
        quotaBar.addArrangedSubview(
            quotaItem("7-day quota", readAt: sevenReadAt, sevenLimit, window: 168 * hour))
        // Fable comes from the account's own reading, not from a session: only a
        // session running Fable reports it, and the quota matters without one.
        let fable = snapshot.fable.map { Limit(percent: $0.percent, resets_at: $0.resets_at) }
        quotaBar.addArrangedSubview(
            quotaItem("Fable quota", readAt: snapshot.fable?.read_at, fable, window: 168 * hour))
    }

    /// One quota: its name, a drawn bar, the share, and when it comes back. The
    /// colours are the status line's own thresholds. Under it, dimmed, the pace
    /// row: how much of the window's time has gone, drawn on the same scale, and
    /// where spending at this rate would end up by the reset. Level bars mean an
    /// even pace; a used bar ahead of its ghost runs out early.
    private func quotaItem(_ title: String, readAt: Double?, _ limit: Limit?, window: Double, note dollars: String? = nil) -> NSView {
        let grid = NSGridView()
        grid.rowSpacing = 4
        grid.columnSpacing = 8
        grid.yPlacement = .center

        func label(_ text: String, _ colour: NSColor, _ font: NSFont) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = font
            field.textColor = colour
            return field
        }
        func bar(_ fraction: Double, _ colour: NSColor) -> BarView {
            let view = BarView()
            view.fraction = fraction
            view.colour = colour
            view.divisions = Int((window / (window < 86400 ? 3600 : 86400)).rounded())
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalToConstant: 96).isActive = true
            view.heightAnchor.constraint(equalToConstant: 12).isActive = true
            return view
        }
        let name = label(title, Palette.dim, NSFont.systemFont(ofSize: 11))
        let small = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let shareFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        guard let limit = limit, let percent = limit.percent, let readAt = readAt else {
            // The same row as a reading, with the bar kept invisible, so the
            // name lines up with its neighbours' names.
            let placeholder = bar(0, .clear)
            placeholder.divisions = 0
            placeholder.alphaValue = 0
            // A blank line where the others say which hour or day it is.
            grid.addRow(with: [NSView(), label(" ", Palette.dim, small)])
            grid.addRow(with: [
                name, placeholder,
                label("—", Palette.dim, NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)),
            ])
            // And one where the pace row goes: every quota is three rows tall,
            // so the names stay on one line whichever way the bar aligns them.
            grid.addRow(with: [NSView(), label(" ", Palette.dim, small)])
            return grid
        }

        let colour = Palette.threshold(percent)
        let share = label(
            "\(Int(percent.rounded()))%", colour, shareFont)
        // A reading only changes when a session redraws, so an old one is still
        // the truth — as long as the bar says how old it is.
        let age = Date().timeIntervalSince1970 - readAt / 1000
        var caption = dollars ?? limitWords(limit)
        if age > 120 {
            caption += caption.isEmpty ? "" : " · "
            caption += "read \(ago(readAt)) ago"
        }
        let note = label(caption, age > 1800 ? Palette.yellow : Palette.dim, small)
        // Which hour of the five, or which day of the seven, the window is in:
        // 2.6 hours to the reset is 2.4 gone, so hour 3.
        let unit: Double = window < 86400 ? 3600 : 86400
        let units = Int((window / unit).rounded())
        var position = " "
        var marked: Int? = nil
        var gonePercent = " "
        if let resets = limit.resets_at {
            let gone = window - (resets / 1000 - Date().timeIntervalSince1970)
            let current = min(units, max(1, Int(gone / unit) + 1))
            position = "\(unit == 3600 ? "hour" : "day") \(current) of \(units)"
            // The share of the whole window gone, over the share column.
            gonePercent = String(format: "%.0f%%", max(0, min(1, gone / window)) * 100)
            // Where this hour or day ends; on the last one that is the bar's end.
            marked = current
        }
        grid.addRow(with: [NSView(), label(position, Palette.dim, small), label(gonePercent, Palette.dim, small), note])
        let used = bar(percent / 100, colour)
        remember(used, title + " used")
        grid.addRow(with: [name, used, share])

        // The pace row needs to know where in the window we are, which only the
        // reset time says.
        guard let resets = limit.resets_at else { return grid }
        let left = resets / 1000 - Date().timeIntervalSince1970
        let elapsed = max(0, min(1, 1 - left / window))
        let ghost = Palette.dim.withAlphaComponent(0.55)
        var projection = ""
        var projectionColour = ghost
        var projected: Double? = nil
        // Too early in the window, a rate is mostly noise: a single prompt a
        // minute after the reset would read as a runaway pace.
        if elapsed >= 0.02 {
            let pace = percent / elapsed
            projection = "\(Int(pace.rounded()))%"
            projected = pace / 100
            if pace >= 100 {
                projectionColour = Palette.red.withAlphaComponent(0.75)
            } else if pace >= 85 {
                projectionColour = Palette.yellow.withAlphaComponent(0.75)
            }
        }
        let paceBar = bar(elapsed, ghost)
        remember(paceBar, title + " pace")
        paceBar.markedTick = marked
        paceBar.projection = projected
        grid.addRow(with: [
            label("pace", ghost, NSFont.systemFont(ofSize: 11)), paceBar,
            label(projection.isEmpty ? " " : projection, projectionColour, shareFont),
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 2).xPlacement = .trailing
        return grid
    }

    // MARK: Sorting

    /// The cache column sorts three ways, in turn on each click of its header:
    /// warm soonest-to-expire first with cold last — the caches about to be
    /// lost, in the order they go — then by time left rising (cold first), then
    /// falling.
    private enum CacheOrder { case rising, falling, soonest }
    private var cacheOrder = CacheOrder.soonest
    private var settingSort = false

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        guard !settingSort else { return }
        let isCache = { (key: String?) in key == "cache" || key == "heat" }
        if let key = tableView.sortDescriptors.first?.key, isCache(key) {
            // AppKit only flips ascending; the third order is ours to add.
            if isCache(old.first?.key) {
                cacheOrder = cacheOrder == .soonest ? .rising : cacheOrder == .rising ? .falling : .soonest
            } else {
                cacheOrder = .soonest
            }
            settingSort = true
            tableView.sortDescriptors = [NSSortDescriptor(key: key, ascending: cacheOrder != .falling)]
            settingSort = false
        } else {
            cacheOrder = .soonest
        }
        tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("cache"))?.title =
            isCache(tableView.sortDescriptors.first?.key) && cacheOrder == .soonest ? "Cache · soonest" : "Cache"
        let keep = keptSelection
        sortRows()
        refreshTable(full: true)
        select(keep)
    }

    /// Each column sorts by its meaning: a model by how capable it is, an effort
    /// by its level, a cache by the time it has left. Live sessions stay above
    /// finished ones whatever the sort.
    private func sortRows() {
        guard let descriptor = table.sortDescriptors.first, let key = descriptor.key else { return }
        let ascending = descriptor.ascending

        func isDetached(_ entry: (session: Session, past: Bool)) -> Bool {
            isDetachedTty(entry.session.tty)
        }
        /// The owner's own sessions, attached then detached, then those another agent launched.
        func group(_ entry: (session: Session, past: Bool)) -> Int {
            launcher(tty: entry.session.tty) != nil ? 2 : isDetached(entry) ? 1 : 0
        }

        func rank(_ entry: (session: Session, past: Bool)) -> (Double, String) {
            let s = entry.session.summary
            switch key {
            // The line drawn on top: the session name when it has one, else the topic.
            case "topic": return (0, ((s.session_name?.isEmpty == false ? s.session_name : s.topic) ?? "~").lowercased())
            // Tagged sessions together, by tag, above the untagged.
            case "cwd": return (0, (s.cwd ?? "~").lowercased())
            case "dots":
                // Preset colours in their order, other colours after them.
                guard let first = tagStore.marks(s.session_id, s.project_dir).dots.first else { return (99, "") }
                return (TagColour.all.firstIndex { $0.hex == first.hex }.map(Double.init) ?? 50, first.hex ?? "")
            case "git": return (0, (s.git?.branch ?? "~").lowercased())
            case "model": return (modelRank(s.model), (s.model ?? "").lowercased())
            case "effort": return (effortRank(s.effort), s.effort ?? "")
            case "started": return (s.started_at ?? 0, "")
            case "context": return (s.context ?? s.context_estimate ?? -1, "")
            // The stripe and the cache column show the same thing, so they sort
            // the same way: by how much cache life is left, cold last.
            case "cache", "heat":
                // Finished sessions have no cache to save: in the default order
                // the one closed last comes first, not the one closed longest ago.
                if cacheOrder == .soonest && entry.past { return (-(entry.session.active_at ?? entry.session.updated_at), "") }
                let left = cacheLeft(s.cache)
                return (cacheOrder == .soonest && left < 0 ? .greatestFiniteMagnitude : left, "")
            case "age": return (entry.session.active_at ?? entry.session.updated_at, "")
            case "state": return (0, stateWords(entry.session, past: entry.past).0)
            case "tokens": return (entry.session.transcript?.tokens?.total ?? -1, "")
            case "memory":
                return (entry.session.pid.flatMap { loads[$0] }.map { Double($0.footprint) } ?? -1, "")
            case "cpu":
                return (entry.session.pid.flatMap { loads[$0]?.cpuPercent } ?? -1, "")
            default: return (0, "")
            }
        }

        rows.sort { a, b in
            if a.past != b.past { return !a.past }
            // Finished sessions stay newest first, whichever column is sorted.
            if a.past { return (a.session.active_at ?? a.session.updated_at) > (b.session.active_at ?? b.session.updated_at) }
            // Within the live sessions, those with a terminal attached come before the detached
            // ones, and sessions another agent launched come last; the sort applies inside each group.
            if !a.past {
                let ga = group(a), gb = group(b)
                if ga != gb { return ga < gb }
            }
            let (an, at) = rank(a)
            let (bn, bt) = rank(b)
            if an != bn { return ascending ? an < bn : an > bn }
            if at != bt { return ascending ? at < bt : at > bt }
            // Ties go to the most recently active: every open session redraws
            // on a timer, so the redraw time would order them by nothing.
            return (a.session.active_at ?? a.session.updated_at) > (b.session.active_at ?? b.session.updated_at)
        }
        daySplits = findDaySplits()
    }

    /// Haiku, Sonnet, Opus, Fable: the tiers in order of capability.
    private func modelRank(_ model: String?) -> Double {
        switch (model ?? "").lowercased() {
        case "haiku": return 1
        case "sonnet": return 2
        case "opus": return 3
        case "fable": return 4
        default: return 0
        }
    }

    private func effortRank(_ effort: String?) -> Double {
        switch (effort ?? "").lowercased() {
        case "low": return 1
        case "medium": return 2
        case "high": return 3
        case "xhigh": return 4
        case "max": return 5
        default: return 0
        }
    }

    /// Seconds of cache life left; a cold cache has none.
    private func cacheLeft(_ cache: CacheState?) -> Double {
        guard let cache = cache, cache.warm, let expires = cache.expires_at else { return -1 }
        // Past its expiry it is cold, as the cell already says, whatever the
        // flag from the last redraw.
        let left = expires / 1000 - Date().timeIntervalSince1970
        return left > 0 ? left : -1
    }

    /// A session's dots down their narrow column from the top line, as many as
    /// fit the row: the heat stripe's neighbour in spirit, a mark to scan down for.
    private func dotsCell(_ dots: [Mark], past: Bool, drop: CGFloat) -> NSView {
        let cell = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        for dot in dots.prefix(4) {
            let view = NSView()
            view.wantsLayer = true
            view.layer?.backgroundColor = (past ? dot.color.withAlphaComponent(0.6) : dot.color).cgColor
            view.layer?.cornerRadius = 3.5
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.widthAnchor.constraint(equalToConstant: 7), view.heightAnchor.constraint(equalToConstant: 7),
            ])
            stack.addArrangedSubview(view)
        }
        cell.addSubview(stack)
        // The first dot on the top line, level with the state dot before the
        // topic: the cell's two lines are centred as a block, so the top line's
        // middle is half a caption line above the cell's. The ● glyph sits a
        // point below its line's middle, measured against the state dot.
        let caption = NSLayoutManager().defaultLineHeight(for: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular))
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
            stack.topAnchor.constraint(equalTo: cell.centerYAnchor, constant: drop - caption / 2 - 3.5 + 1),
        ])
        cell.setAccessibilityLabel(dots.isEmpty ? "No dots" : dots.map { "\($0.name) dot" }.joined(separator: ", "))
        return cell
    }

    /// "▓▓▓░░ 52%": the bar, then the number it stands for.
    private func progressCell(_ percent: Double?, past: Bool, drop: CGFloat, key: String?, estimated: Bool = false) -> NSView {
        let cell = ClickableCell()
        cell.setAccessibilityLabel(
            "Context window \(percent.map { "\(Int($0.rounded())) percent used" } ?? "unknown")\(estimated ? ", estimated" : "")")
        if estimated { cell.toolTip = "Estimated from the last reply: the status line reports the real figure after the next message" }
        let bar = BarView()
        let value = percent ?? 0
        bar.fraction = value / 100
        if let key = key { remember(bar, "context " + key) }
        let colour = Palette.threshold(percent)
        bar.colour = past ? colour.withAlphaComponent(0.72) : estimated ? colour.withAlphaComponent(0.5) : colour
        bar.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: percent == nil ? "—" : "\(estimated ? "~" : "")\(Int(value.rounded()))%")
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.textColor = past ? colour.withAlphaComponent(0.72) : estimated ? colour.withAlphaComponent(0.6) : colour
        label.alignment = .right
        label.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(bar)
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            bar.centerYAnchor.constraint(equalTo: cell.centerYAnchor, constant: drop),
            bar.heightAnchor.constraint(equalToConstant: 12),
            bar.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -6),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            label.widthAnchor.constraint(equalToConstant: 32),
        ])
        return cell
    }

    /// The dot fades with the time since the session last did anything, in
    /// brackets rather than a gradient, so two rows are either the same or
    /// plainly different: under a minute, five, fifteen, then older.
    private func dotColour(_ session: Session, past: Bool) -> NSColor {
        // The faintest step still measures 3.4:1 against the background: below
        // that the dot stops being visible rather than becoming subtle. The
        // hollow ring, not the colour, is what says "ended".
        guard !past else { return Palette.dim }
        let age = Date().timeIntervalSince1970 - (session.active_at ?? session.updated_at) / 1000
        switch age {
        case ..<60: return Palette.yellow
        case ..<300: return Palette.yellow.withAlphaComponent(0.8)
        case ..<900: return Palette.yellow.withAlphaComponent(0.65)
        default: return Palette.yellow.withAlphaComponent(0.5)
        }
    }

    /// What a cell is, in words: the column it belongs to and the value in it.
    private func accessibilityText(key: String, session: Session, past: Bool) -> String {
        let s = session.summary
        let age = "\(ago(session.active_at ?? session.updated_at)) ago"
        switch key {
        case "topic":
            return "\(past ? "Finished" : "Live") session, \(s.topic ?? "no topic")"
                + (s.session_name.map { ", named \($0)" } ?? "")
        case "state":
            var caption = stateCaption(session.transcript)
            if !past, let id = s.session_id {
                for tag in bypassTags(id) {
                    caption += (caption.isEmpty ? "" : ", ") + "\(tag.spoken) bypassed"
                }
            }
            return "State \(stateWords(session, past: past).0)" + (caption.isEmpty ? "" : ", \(caption)")
        case "tokens":
            return "Tokens \(session.transcript?.tokens.map { tokens($0.total) } ?? "unknown")"
                + (s.lines.map { ", \(Int($0.added)) lines added, \(Int($0.removed)) removed" } ?? "")
        case "memory":
            guard let pid = session.pid, let load = loads[pid] else { return "Memory unknown" }
            return "Memory \(bytes(load.footprint))"
        case "cpu":
            guard let pid = session.pid, let load = loads[pid] else { return "CPU unknown" }
            return "CPU " + (load.cpuPercent.map { String(format: "%.0f percent", $0) } ?? "not yet measured")
                + ", \(cpuTime(load.cpuSeconds)) in total"
        case "cwd":
            let m = tagStore.marks(s.session_id, s.project_dir)
            let marks = m.dots.map { "\($0.name.lowercased()) dot" } + m.tags.map { "tag \($0.name)" }
            return "Directory \(s.cwd ?? "unknown")\(session.tty.map { ", terminal \($0)" } ?? "")"
                + (marks.isEmpty ? "" : ", " + marks.joined(separator: ", ")) + ". "
                + "Double-click to show that terminal."
        case "git": return "Branch \(gitText(s.git)), \(gitWords(s.git))"
        case "model": return "Model \(s.model_full ?? s.model ?? "unknown")"
        case "effort": return "Effort \(s.effort ?? "unknown")"
        case "started":
            return "Launched \(s.started_at.map { "\(ago($0)) ago" } ?? "at an unknown time")"
        case "context":
            return "Context window \(s.context.map { "\(Int($0.rounded())) percent used" } ?? "unknown")"
        case "cache": return "Prompt cache, \(cacheWords(s.cache))"
        case "heat": return ""
        case "age": return "Last seen \(age). Click to copy the session id."
        case "sound":
            guard !past, let id = s.session_id else { return "" }
            let state = events.override(for: id).map { $0 ? "on" : "muted" } ?? "following the speaker switch at the top right"
            return "Sound \(state). Click to change."
        default: return ""
        }
    }

    private func mono(_ text: String, _ colour: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: barFont, .foregroundColor: colour])
    }

    private func prose(_ text: String, _ colour: NSColor) -> NSAttributedString {
        NSAttributedString(
            string: text, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: colour])
    }

    /// A segment exactly as the status line draws it, escapes and all.
    private func drawn(_ ansi: String?) -> NSAttributedString {
        guard let ansi = ansi, !ansi.isEmpty else { return mono("—", Palette.dim) }
        return attributed(ansi: ansi, font: barFont)
    }

    /// Finished sessions recede, but stay readable: at 45% the captions fell to
    /// a 1.9:1 contrast ratio, well under the 4.5:1 a small label needs.
    private func faded(_ text: NSAttributedString) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: text)
        out.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: out.length)) { value, range, _ in
            let colour = (value as? NSColor) ?? Palette.text
            out.addAttribute(.foregroundColor, value: colour.withAlphaComponent(0.72), range: range)
        }
        return out
    }

    /// The cache's own temperature: a freshly written cache is hot, it cools as
    /// its life is spent, and a cold one is the coldest of all. The ramp is a
    /// straight blend from a muted red to a muted blue — a hue sweep would pass
    /// through green, which says nothing about heat.
    private func cacheHeat(_ cache: CacheState?) -> NSColor? {
        let hot = (r: 0.60, g: 0.28, b: 0.25)
        let cold = (r: 0.24, g: 0.35, b: 0.56)
        func blend(_ t: Double) -> NSColor {
            NSColor(
                srgbRed: CGFloat(hot.r + (cold.r - hot.r) * t),
                green: CGFloat(hot.g + (cold.g - hot.g) * t),
                blue: CGFloat(hot.b + (cold.b - hot.b) * t), alpha: 0.9)
        }
        guard let cache = cache else { return nil }
        let expired = (cache.expires_at ?? .greatestFiniteMagnitude) / 1000 <= Date().timeIntervalSince1970
        guard cache.warm, !expired else { return blend(1) }
        guard let elapsed = cacheElapsed(cache) else { return nil }
        return blend(min(1, max(0, elapsed / 100)))
    }

    /// When the quota comes back. The share is already on the bar above it.
    private func limitWords(_ limit: Limit?) -> String {
        guard let limit = limit, let percent = limit.percent else { return "" }
        if percent >= 95, let at = limit.resets_at, at / 1000 > Date().timeIntervalSince1970 {
            return "resets \(clock(at))"
        }
        let left = until(limit.resets_at)
        return left.isEmpty ? "" : "resets in \(left)"
    }

    /// The stripe beside the column says warm or cold; the words say what that
    /// costs — time left, or the tokens a rebuild would reprocess.
    private func cacheWords(_ cache: CacheState?) -> String {
        guard let cache = cache else { return "" }
        // A cache still flagged warm whose expiry has passed is cold: the flag is
        // from the last redraw, the clock is now.
        let expired = (cache.expires_at ?? .greatestFiniteMagnitude) / 1000 <= Date().timeIntervalSince1970
        guard cache.warm, !expired else {
            guard let rebuild = cache.rebuild else { return "expired" }
            return "\(tokens(rebuild)) to rebuild"
        }
        guard let expires = cache.expires_at else { return "warm" }
        return "\(until(expires)) left"
    }

    /// What the session is doing, from your side: what needs you is in yellow,
    /// what is in progress is faint. A running tool may be a permission prompt
    /// the transcript cannot see, so it says how long it has been at it.
    private func stateWords(_ session: Session, past: Bool) -> (String, NSColor) {
        guard !past else {
            switch session.ended?.reason {
            // Ctrl+D or /exit.
            case "prompt_input_exit": return ("exited", Palette.dim)
            case "clear": return ("cleared", Palette.dim)
            case "resume": return ("resumed", Palette.dim)
            case "logout": return ("logged out", Palette.dim)
            // A hangup or SIGTERM: the tab closed, iTerm quit, or the machine
            // restarted, with the session still open.
            case "other": return ("closed", Palette.text)
            // No SessionEnd at all: the process was killed outright.
            case "crashed": return ("crashed", Palette.yellow)
            // Ended before SessionEnd was recorded, or for a reason this does
            // not know: no word, as a word would read as a fourth way to end.
            default: return ("—", Palette.dim)
            }
        }
        // Claude Code's own record beats anything read from the transcript: a
        // dialog waiting on you is not written there until it is answered.
        if session.peer_status == "waiting" {
            switch session.peer_waiting_for {
            case "input needed": return ("question", Palette.yellow)
            case "sandbox request": return ("sandbox?", Palette.yellow)
            case "goal proposal": return ("goal?", Palette.yellow)
            case let other?: return (other, Palette.yellow)
            case nil: return ("needs you", Palette.yellow)
            }
        }
        guard let t = session.transcript, let state = t.state else { return ("—", Palette.dim) }
        let since = t.state_at.map { " \(ago($0))" } ?? ""
        switch state {
        case "idle": return ("your turn", Palette.text)
        case "asking": return (t.tool == "ExitPlanMode" ? "plan" : "question", Palette.yellow)
        case "tool":
            // The permission came after the tool call, and nothing has started
            // since: the prompt is still open.
            if let id = session.summary.session_id, let asked = events.permissionAt[id],
                asked >= (t.state_at ?? 0) / 1000,
                (session.pid.flatMap { loads[$0]?.newestChild } ?? 0) < asked
            {
                // The guard logs its ask just before the prompt it causes.
                if let ask = sshGuard.asks[id]?.first, ask.at <= asked, asked - ask.at < 30,
                    !sshGuard.bypassed(id)
                {
                    return ("ssh \(ask.host)?", Palette.yellow)
                }
                return ("approve?", Palette.yellow)
            }
            return ((t.tool ?? "tool") + since, Palette.dim)
        case "thinking": return ("working", Palette.dim)
        case "interrupted": return ("stopped", Palette.text)
        default: return (state, Palette.dim)
        }
    }

    /// The permission mode, then any background subagents still running.
    private func stateCaption(_ t: TranscriptState?) -> String {
        guard let t = t else { return "" }
        var parts: [String] = []
        if let mode = t.mode { parts.append(mode) }
        if let running = t.agents?.running, running > 0 {
            parts.append(running == 1 ? "1 agent" : "\(running) agents")
        }
        return parts.joined(separator: " · ")
    }

    /// How well the cache has served the session: its hit rate and misses.
    private func cacheRecord(_ cache: CacheState?) -> String {
        guard let c = cache, let ratio = c.hit_ratio else { return "" }
        let misses = Int(c.misses ?? 0)
        return "\(Int((ratio * 100).rounded()))% hit · \(misses) \(misses == 1 ? "miss" : "misses")"
    }

    /// The newest Claude Code version any live session runs.
    private var newestVersion: String? {
        allRows.filter { !$0.past }.compactMap { $0.session.summary.version }.max { versionOrder($0, $1) }
    }

    /// True when a is an older version than b: 2.1.9 before 2.1.10.
    private func versionOrder(_ a: String, _ b: String) -> Bool {
        let (x, y) = (a.split(separator: ".").map { Int($0) ?? 0 }, b.split(separator: ".").map { Int($0) ?? 0 })
        for i in 0..<max(x.count, y.count) {
            let (p, q) = (i < x.count ? x[i] : 0, i < y.count ? y[i] : 0)
            if p != q { return p < q }
        }
        return false
    }

    /// The branch symbols spelled out: what ⇡1 ~ * actually stand for.
    private func gitWords(_ git: GitState?) -> String {
        guard let g = git else { return "" }
        var parts: [String] = []
        if let a = g.ahead, a > 0 { parts.append("\(a) ahead") }
        if let b = g.behind, b > 0 { parts.append("\(b) behind") }
        if let c = g.conflicts, c > 0 { parts.append("\(c) conflicted") }
        let changed = (g.staged ?? 0) + (g.unstaged ?? 0)
        if changed > 0 { parts.append("\(changed) changed") }
        if let u = g.untracked, u > 0 { parts.append("\(u) untracked") }
        if let action = g.action, !action.isEmpty { parts.append(action) }
        return parts.isEmpty ? "clean" : parts.joined(separator: " · ")
    }

    /// The share, with how long until it resets when that is known.
    private func limitCell(_ limit: Limit?) -> String {
        guard let limit = limit, limit.percent != nil else { return "—" }
        let reset = until(limit.resets_at)
        return reset.isEmpty ? share(limit.percent) : "\(share(limit.percent)) \(reset)"
    }
}

// MARK: - Application

/// Draws a sheet's picture without showing it.
@MainActor
func drawAlert(_ alert: NSAlert, to path: String) {
    // Dark, as a sheet on the sessions window is. The alert's own background is a blur the capture
    // leaves white, so a plain fill goes under its controls.
    alert.window.appearance = NSAppearance(named: .darkAqua)
    alert.layout()
    guard let content = alert.window.contentView else { return }
    let fill = NSBox(frame: content.bounds)
    fill.boxType = .custom
    fill.borderWidth = 0
    fill.fillColor = NSColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1)
    fill.autoresizingMask = [.width, .height]
    content.addSubview(fill, positioned: .below, relativeTo: nil)
    content.layoutSubtreeIfNeeded()
    if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
        content.cacheDisplay(in: content.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

/// A sheet about the iTerm tabs: a title, a sentence and a scrolling line per tab.
@MainActor
func tabsAlert(_ title: String, _ message: String, lines: [String]) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    guard !lines.isEmpty else { return alert }
    let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 0))
    text.isEditable = false
    text.drawsBackground = false
    text.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
    text.textColor = .labelColor
    text.string = lines.joined(separator: "\n")
    text.isVerticallyResizable = true
    text.textContainer?.widthTracksTextView = true
    if let container = text.textContainer { text.layoutManager?.ensureLayout(for: container) }
    let needed = text.textContainer.flatMap { text.layoutManager?.usedRect(for: $0).height } ?? 0
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: min(max(ceil(needed) + 4, 20), 320)))
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    text.frame.size.height = ceil(needed) + 4
    scroll.documentView = text
    alert.accessoryView = scroll
    return alert
}

/// The title of the question asked before a restore.
func restoreQuestion(_ prepared: PreparedRestore) -> String {
    var when = ""
    if let saved = ISO8601DateFormatter().date(from: prepared.record.savedAt) {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(saved) ? "HH:mm" : "EEE d MMM HH:mm"
        when = " saved at \(f.string(from: saved))"
    }
    return prepared.rebooted ? "The Mac restarted since the tabs\(when). Restore them?" : "Restore the iTerm tabs\(when)?"
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: SessionsWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if selfTest {
            runSelfTest()
            return
        }
        replaceOlderCopies()
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        SelfRelaunch.start(busy: { busyJobs.running }, log: { log($0) })
        controller = SessionsWindow()
        // A copy that relaunched itself after a reinstall comes back behind the owner's work, its
        // window shown only if the old copy's was, and takes no focus.
        if let shown = relaunchedWindowShown {
            log("relaunched after a reinstall (pid \(getpid()))")
            if shown { controller?.window?.orderBack(nil) }
        } else {
            controller?.showWindow(nil)
            controller?.window?.makeKeyAndOrderFront(nil)
            controller?.focusTable()
            // Inside this callback the app has not finished launching, and macOS
            // drops an activation made before it has; ask again on the next turn
            // of the run loop, once the window is up, with the call macOS 14+ honours.
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.async {
                if #available(macOS 14.0, *) {
                    NSApp.activate()
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                }
                self.controller?.window?.makeKeyAndOrderFront(nil)
            }
        }
        AppLifecycle.install(hideFromDock: false, reopen: { [weak self] in
            if let window = self?.controller?.window { AppWindow.show(window) }
        })
        // The first refresh has filled the list by then.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.controller?.pruneMissingTranscripts() }
        // The receiver hears a launch and every stop; no heartbeat, the app is opened and quit by hand.
        Reporter.start(tool: "cc-sessions")
    }

    /// Builds the window over fixture sessions, reports what is wrong with it and exits.
    /// It reads no Claude data, starts no watcher or sender, and writes only under `selfTestRoot`.
    private func runSelfTest() {
        // Session times are milliseconds, as the statusline writes them; `ago` is in seconds.
        let now = Date().timeIntervalSince1970 * 1000
        func session(_ id: String, dir: String, topic: String, ended: Bool, peer: String? = nil, name: String? = nil, tty: String? = nil, ago: Double = 0, estimate: Int? = nil) -> String {
            """
            {"updated_at": \(now - ago * 1000), "active_at": \(now - ago * 1000), "rows": ["fixture", "fixture"],
             \(tty.map { "\"tty\": \"\($0)\"," } ?? "")
             \(peer.map { "\"peer_name\": \"\($0)\"," } ?? "")
             \(ended ? "\"ended\": {\"reason\": \"exited\", \"at\": \(now)}," : "")
             "summary": {"session_id": "\(id)", "model": "Opus", "effort": "high", "context": \(estimate == nil ? "12" : "null"),
                         \(estimate.map { "\"context_estimate\": \($0)," } ?? "")
                         \(name.map { "\"session_name\": \"\($0)\"," } ?? "")
                         "topic": "\(topic)", "cwd": "\(dir)", "project_dir": "\(dir)"},
             "segments": {}}
            """
        }
        let json = """
            {"live": [\(session("fixture-a", dir: "/fixture/one", topic: "first fixture", ended: false, peer: "fixture-one", name: "Named fixture", tty: "/dev/fixture-attached")),
                      \(session("fixture-b", dir: "~/dev/project-c/project-c-with-a-long-folder-name", topic: "second fixture", ended: false, tty: "/dev/fixture-detached", estimate: 41))],
             "history": [\(session("fixture-c", dir: "/fixture/three", topic: "third fixture", ended: true, ago: 10)),
                        \(session("fixture-d", dir: "/fixture/four", topic: "fourth fixture", ended: true, ago: 100))]}
            """
        var problems: [String] = []
        // CC_SESSIONS_WINDOW_DETACHED=1 draws the second fixture as a tmux session with no terminal attached.
        if ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_DETACHED"] == "1" { detachedPaneTtys = ["/dev/fixture-detached"] }
        // CC_SESSIONS_WINDOW_AGENT=1 draws the second fixture as launched by another agent.
        if ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_AGENT"] == "1" { paneLaunchers = ["/dev/fixture-detached": "orchestrator-1f"] }
        // CC_SESSIONS_WINDOW_BG=1 draws the second fixture as a background session.
        // CC_SESSIONS_BENCH=<n> times the list with n finished sessions and a tenth as many live ones.
        if let n = ProcessInfo.processInfo.environment["CC_SESSIONS_BENCH"].flatMap(Int.init) {
            let many = """
                {"live": [\((0..<max(n / 10, 1)).map { session("live-\($0)", dir: "/fixture/live\($0)", topic: "live fixture \($0)", ended: false, peer: "peer-\($0)") }.joined(separator: ","))],
                 "history": [\((0..<n).map { session("past-\($0)", dir: "/fixture/past\($0)", topic: "finished fixture \($0)", ended: true) }.joined(separator: ","))]}
                """
            if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: Data(many.utf8)) {
                let controller = SessionsWindow(fixture: snapshot)
                self.controller = controller
                print(controller.benchReport())
            }
            exit(0)
        }
        // CC_SESSIONS_WINDOW_SPEND=1 gives the fixture an enterprise account: no weekly limits, a spend cap.
        let spendFixture = ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_SPEND"] == "1"
            ? json.replacingOccurrences(of: "\"history\":", with: "\"usage\": {\"read_at\": \(Int(Date().timeIntervalSince1970 * 1000)), \"spend\": {\"used\": 4200, \"limit\": 10000, \"enabled\": true}},\n             \"history\":")
            : json
        let shown = ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_BG"] == "1"
            ? spendFixture.replacingOccurrences(of: "\"tty\": \"/dev/fixture-detached\",", with: "\"tty\": \"/dev/fixture-detached\", \"peer_attach_id\": \"0a1b2c3d\",")
            : spendFixture
        do {
            let fixture = try JSONDecoder().decode(Snapshot.self, from: Data(shown.utf8))
            let controller = SessionsWindow(fixture: fixture)
            self.controller = controller
            problems = controller.selfTestProblems(fixture: fixture)
        } catch {
            problems = ["fixture did not decode: \(error)"]
        }
        // A snapshot run draws the fixture window offscreen at two sizes, in the dark look the app is fixed to, and exits.
        if let base = snapshotBase {
            guard let window = controller?.window else { print("snapshot: \(problems.first ?? "no window")"); exit(1) }
            Task { @MainActor in exit(await MacAppStyle.Snapshot.run(window: window, base: base, looks: [.dark])) }
            return
        }
        problems += UsageWindow.selfTestProblems()
        problems += SpawnBudget.selfTestProblems()
        problems += HealthWindow.selfTestProblems()
        problems += DurationsWindow.selfTestProblems()
        problems += LeaderboardWindow.selfTestProblems()
        problems += HeadlessLedgerCheck.selfTestProblems()
        problems += tmuxLookupProblems()
        // CC_SESSIONS_WINDOW_PNG=<path> saves the list window's picture, to read its top row without opening the app.
        // CC_SESSIONS_WINDOW_BYPASS_ALL=1 draws it with both guards bypassed for all sessions, as the Guards menu leaves it.
        // CC_SESSIONS_WINDOW_SELECTING=1 draws it in Select mode, one session ticked and a message typed.
        if ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_BYPASS_ALL"] == "1", let controller {
            controller.toggleSSHBypassAll()
            controller.toggleSpawnBypassAll()
        }
        // CC_SESSIONS_WINDOW_NOTE=<text> draws it with that message in the bar under the table.
        if let path = ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_PNG"],
            let content = controller?.window?.contentView
        {
            if let message = ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_NOTE"] { controller?.note(message, seconds: 60) }
            // CC_SESSIONS_WINDOW_SEARCH=<query> draws it with that search typed in the tool row.
            if let query = ProcessInfo.processInfo.environment["CC_SESSIONS_WINDOW_SEARCH"] { controller?.typeSearch(query) }
            // Laid out first: without a pass the picture shows controls where the window never draws them.
            content.layoutSubtreeIfNeeded()
            if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        // CC_SESSIONS_RECOVER_PNG=<path> saves the Resume Closed Sessions sheet over made-up sessions.
        if let path = ProcessInfo.processInfo.environment["CC_SESSIONS_RECOVER_PNG"] {
            let now = Date().timeIntervalSince1970 * 1000
            func made(_ id: String, _ name: String, _ folder: String, _ state: String, minutes: Double) -> RecoverCandidate {
                RecoverCandidate(id: id, name: name, folder: folder, state: state, endedAt: now - minutes * 60000,
                                 involuntary: state != "exited", command: "", dir: folder, model: "m", effort: nil, mode: nil)
            }
            let sheet = RecoverSheet([
                made("a", "Fixture build and unit runs", "~/dev/project-a", "closed", minutes: 12),
                made("b", "Status line usage window with a much longer topic that has to be cut short", "~/dev/project-b/with-a-long-folder-name", "closed", minutes: 12.3),
                made("c", "Third fixture", "~/dev/project-c", "crashed", minutes: 12.6),
                made("d", "A session the user exited", "~/dev/project-d", "exited", minutes: 13),
                made("e", "Older crash", "~/dev/project-e", "crashed", minutes: 400),
            ], now: now, boot: now - 86400000 * 2, detachedAvailable: false)
            if let index = ProcessInfo.processInfo.environment["CC_SESSIONS_RECOVER_RANGE"].flatMap(Int.init) { sheet.chooseRange(index) }
            drawAlert(sheet.alert, to: path)
        }
        // CC_SESSIONS_RESTORE_PNG=<path> saves the Restore iTerm Tabs question over made-up tabs.
        if let path = ProcessInfo.processInfo.environment["CC_SESSIONS_RESTORE_PNG"] {
            func made(_ name: String) -> SavedClaude { SavedClaude(id: name, dir: "/fixture", name: name) }
            let plan = RestorePlan(windows: [(true, "H", [
                .resume(made("Fixture build and unit runs"), profile: "H"),
                .resume(made("Status line usage window with a much longer topic that has to be cut short somewhere"), profile: "H"),
                .attach(session: "project-c-3f", profile: "H"), .shell(folder: "/fixture/four", notes: nil, profile: "H"),
                .placeholder(session: "project-e-91", folder: nil, why: "ended; it held no Claude session", profile: "H")])],
                skipped: ["project-f-02: already shown"])
            let prepared = PreparedRestore(record: SavedTabs(savedAt: "2026-01-02T03:04:00Z", windows: []), plan: plan, rebooted: true)
            let preview = restorePreview(plan)
            let alert: NSAlert
            // CC_SESSIONS_RESTORE_RESULT=1 draws the sheet that reports a restore instead.
            if ProcessInfo.processInfo.environment["CC_SESSIONS_RESTORE_RESULT"] == "1" {
                let said = ["resumed as project-a-1c", "opened, but no tmux tab appeared after 45 s, check its tab", "reattached", "new shell", "cannot return, shell opened"]
                alert = tabsAlert("iTerm tabs restored", "Opened 5 of 5 iTerm tabs; some did not come back",
                                  lines: zip(said, plan.actions).map { "\($0): \($1.label)" } + plan.skipped.map { "skipped: \($0)" })
            } else {
                alert = tabsAlert(restoreQuestion(prepared), preview.counts, lines: preview.lines)
                alert.addButton(withTitle: "Restore")
                alert.addButton(withTitle: "Cancel")
            }
            drawAlert(alert, to: path)
        }
        try? fm.removeItem(at: selfTestRoot)
        for problem in problems { print("self-test: \(problem)") }
        print(problems.isEmpty ? "self-test: every check passed" : "self-test: \(problems.count) failed")
        fflush(stdout)
        exit(problems.isEmpty ? 0 : 1)
    }

    /// Closing the list leaves the app running, so the global shortcuts keep working.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// One copy at a time, the newest: a rebuild, a copy started from
    /// elsewhere and one opened from the Applications folder are separate
    /// processes to macOS, and two would play every sound twice and drain the
    /// same event queue. An older copy holds nothing unsaved, so one that does
    /// not quit when asked is made to.
    private func replaceOlderCopies() {
        SingleInstance.replaceOlder(replacing: { pids in
            log("replacing \(pids.count) older cop\(pids.count == 1 ? "y" : "ies"): \(pids)")
        })
    }
}

/// Without a menu the key equivalents do not exist, so ⌘Q and ⌘C do nothing.
/// Held for the app's life: an NSMenu keeps its delegate weakly.
let spawnBudgetMenu = SpawnBudget.Menu()

func buildMenu() {
    let main = NSMenu()

    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(
        withTitle: "About CC Sessions",
        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    appMenu.addItem(NSMenuItem.separator())
    appMenu.addItem(
        withTitle: "Hide CC Sessions", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(NSMenuItem.separator())
    appMenu.addItem(
        withTitle: "Quit CC Sessions", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    main.addItem(appItem)

    let sessionItem = NSMenuItem()
    let sessionMenu = NSMenu(title: "Session")
    sessionMenu.addItem(
        withTitle: "Copy Session ID", action: #selector(SessionsWindow.copySelectedSessionId),
        keyEquivalent: "c")
    let showItem = sessionMenu.addItem(
        withTitle: "Show Terminal", action: #selector(SessionsWindow.showSelectedTerminal),
        keyEquivalent: "\r")
    showItem.keyEquivalentModifierMask = [.command]
    sessionMenu.addItem(
        withTitle: "Resume Selected Sessions", action: #selector(SessionsWindow.resumeSelectedSessions),
        keyEquivalent: "")
    sessionMenu.addItem(.separator())
    sessionMenu.addItem(
        withTitle: "Send Message to Sessions…", action: #selector(SessionsWindow.toggleSelectMode),
        keyEquivalent: "S")
    sessionMenu.addItem(
        withTitle: "Restart Outdated Sessions…", action: #selector(SessionsWindow.restartOutdatedSessions),
        keyEquivalent: "")
    sessionMenu.addItem(
        withTitle: "Restart All Sessions and tmux…", action: #selector(SessionsWindow.restartAllSessions),
        keyEquivalent: "")
    sessionMenu.addItem(
        withTitle: "Finish Last Restart All…", action: #selector(SessionsWindow.finishLastRestartAll),
        keyEquivalent: "")
    sessionMenu.addItem(
        withTitle: "Resume Closed Sessions…", action: #selector(SessionsWindow.resumeClosedSessions),
        keyEquivalent: "")
    sessionMenu.addItem(
        withTitle: "Remove Sessions With No Transcript", action: #selector(SessionsWindow.pruneMissingSessionsAction),
        keyEquivalent: "")
    sessionItem.submenu = sessionMenu
    main.addItem(sessionItem)

    let itermItem = NSMenuItem()
    let itermMenu = NSMenu(title: "iTerm")
    itermMenu.addItem(
        withTitle: "Save iTerm Tabs", action: #selector(SessionsWindow.saveITermTabsAction),
        keyEquivalent: "")
    itermMenu.addItem(
        withTitle: "Restore iTerm Tabs", action: #selector(SessionsWindow.restoreITermTabsAction),
        keyEquivalent: "")
    itermMenu.addItem(
        withTitle: "Restart iTerm2, Keep Tabs…", action: #selector(SessionsWindow.restartITermKeepTabs),
        keyEquivalent: "")
    itermMenu.addItem(
        withTitle: "Force Restart iTerm2 Now", action: #selector(SessionsWindow.forceRestartITermNow),
        keyEquivalent: "")
    itermItem.submenu = itermMenu
    main.addItem(itermItem)

    let toolsItem = NSMenuItem()
    let toolsMenu = NSMenu(title: "Tools")
    toolsMenu.addItem(withTitle: "Repo Tags…", action: #selector(SessionsWindow.openRepoTags), keyEquivalent: "")
    toolsMenu.addItem(withTitle: "Usage…", action: #selector(SessionsWindow.openUsage), keyEquivalent: "")
    toolsMenu.addItem(
        withTitle: "Format Problems…", action: #selector(SessionsWindow.openFormatProblems), keyEquivalent: "")
    toolsMenu.addItem(withTitle: "Leaderboard…", action: #selector(SessionsWindow.openLeaderboard), keyEquivalent: "l")
    toolsMenu.addItem(withTitle: "Agent Durations…", action: #selector(SessionsWindow.openDurations), keyEquivalent: "")
    toolsMenu.addItem(.separator())
    toolsMenu.addItem(
        withTitle: "New Session Shortcut…", action: #selector(SessionsWindow.openShortcutSettings),
        keyEquivalent: "")
    toolsMenu.addItem(
        withTitle: "Show Sessions Shortcuts…", action: #selector(SessionsWindow.openListShortcutSettings),
        keyEquivalent: "")
    toolsItem.submenu = toolsMenu
    main.addItem(toolsItem)

    let guardsItem = NSMenuItem()
    let guardsMenu = NSMenu(title: "Guards")
    guardsMenu.addItem(
        withTitle: "Bypass ssh guard for all sessions", action: #selector(SessionsWindow.toggleSSHBypassAll),
        keyEquivalent: ""
    ).toolTip = "ssh-request-guard stops asking about any host in every session until this is turned off; tunnels still ask"
    guardsMenu.addItem(
        withTitle: "Bypass subagent spawn guard for all sessions", action: #selector(SessionsWindow.toggleSpawnBypassAll),
        keyEquivalent: ""
    ).toolTip = "subagent-guard stops asking past its spawn budget in every session until this is turned off; nesting is still refused"
    let budgetItem = NSMenuItem(title: "Subagent Spawn Budget", action: nil, keyEquivalent: "")
    let budgetMenu = NSMenu(title: "Subagent Spawn Budget")
    budgetMenu.delegate = spawnBudgetMenu
    budgetItem.submenu = budgetMenu
    guardsMenu.addItem(budgetItem)
    guardsItem.submenu = guardsMenu
    main.addItem(guardsItem)

    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    // ⌘C is Copy Session ID, which copies the text instead while the search or the message has the keyboard.
    editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "Find Sessions", action: #selector(SessionsWindow.focusSearch), keyEquivalent: "f")
    editItem.submenu = editMenu
    main.addItem(editItem)

    let windowItem = NSMenuItem()
    let windowMenu = NSMenu(title: "Window")
    windowMenu.addItem(
        withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    windowMenu.addItem(
        withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    windowItem.submenu = windowMenu
    main.addItem(windowItem)

    NSApp.mainMenu = main
    NSApp.windowsMenu = windowMenu
}

// `CC_SESSIONS_SEND_TO=<peer name>[,<peer name>] CC_SESSIONS_SEND_TEXT=<text>
// [CC_SESSIONS_SEND_NAME=cross-mac-relay]`: sends through the relay as the send bar does, prints what each name got, and quits with no window, so
// a change to the relay can be checked against a real session without clicking.
if let names = ProcessInfo.processInfo.environment["CC_SESSIONS_SEND_TO"] {
    let text = ProcessInfo.processInfo.environment["CC_SESSIONS_SEND_TEXT"] ?? "CC Sessions relay check; no reply needed."
    // `cross-mac-relay` is the name a message forwarded from the user's other Mac goes out under;
    // the shared rule reads both names as the user's own words. No other name is accepted.
    let relayName = ProcessInfo.processInfo.environment["CC_SESSIONS_SEND_NAME"] ?? "cc-sessions-relay"
    guard ["cc-sessions-relay", "cross-mac-relay"].contains(relayName) else {
        print("unknown relay name \(relayName)")
        exit(2)
    }
    let outcome = relayMessage(text, to: names.split(separator: ",").map(String.init), as: relayName)
    for (name, why) in outcome.sorted(by: { $0.key < $1.key }) { print("\(name): \(why ?? "delivered")") }
    exit(outcome.values.allSatisfy { $0 == nil } ? 0 : 1)
}

// CC_SESSIONS_RESTART_ITERM=1: force restart of a frozen iTerm from a terminal, with no window.
// Brings back the automatic save of the tabs and prints each step and the outcome.
if ProcessInfo.processInfo.environment["CC_SESSIONS_RESTART_ITERM"] == "1" {
    guard let record = forceRestartRecord() else { print("No automatic save of the iTerm tabs: nothing to bring back"); exit(1) }
    print("Bringing back \(record.windows.flatMap(\.tabs).count) tabs saved at \(record.savedAt)")
    let result = runITermRestart(sessions: Set(record.windows.flatMap(\.tabs).compactMap(\.session)), force: true,
                                 liveITermRestartSteps(seen: [], report: { message, _ in print(message) }))
    print(result)
    exit(0)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(selfTest ? .prohibited : .regular)
app.run()
