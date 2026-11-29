import AppKit
import Combine
import ServiceManagement
import UserNotifications

struct Tip: Identifiable {
    let id: String
    let icon: String
    let text: String
    var actionTitle: String? = nil
    var confirm = false
    var action: (() -> Void)? = nil
}

@MainActor
final class Monitor: ObservableObject {
    @Published private(set) var mem = MemorySnapshot()
    @Published private(set) var recent: [Double] = []
    @Published private(set) var rows: [ProcGroup] = []
    @Published private(set) var tips: [Tip] = []
    @Published private(set) var actionLog: [String] = []
    @Published private(set) var updateAvailable: (String, URL)?
    @Published var updateStatus: String?
    @Published private(set) var permissionRules: [PermissionRule] = []
    @Published private(set) var pendingAction: PendingAction?
    @Published private(set) var pendingCount = 0
    @Published var permissionBanner: String?
    let permissions: PermissionStore
    private var pendingQueue: [PendingAction] = []
    /// Also pause Claude Code sessions running in a terminal (they print how to resume in their tab).
    @Published var pauseTerminalSessions: Bool { didSet { UserDefaults.standard.set(pauseTerminalSessions, forKey: "pauseTerminalSessions") } }
    @Published var smartPause: Bool { didSet { UserDefaults.standard.set(smartPause, forKey: "smartPause") } }
    @Published var keepRecentSessions: Int { didSet { UserDefaults.standard.set(keepRecentSessions, forKey: "keepRecentSessions") } }
    @Published var nightlyClaudeRestart: Bool { didSet { UserDefaults.standard.set(nightlyClaudeRestart, forKey: "nightlyClaudeRestart") } }
    /// Days between automatic update checks: 0 = never (the app then never goes online), 1 = daily, 7 = weekly.
    @Published var updateCheckDays: Int { didSet { UserDefaults.standard.set(updateCheckDays, forKey: "updateCheckDays") } }
    @Published var menuBarStyle: String { didSet { UserDefaults.standard.set(menuBarStyle, forKey: "menuBarStyle") } }
    @Published var onboarded: Bool { didSet { UserDefaults.standard.set(onboarded, forKey: "onboarded") } }
    let history = History()
    private var lastFront: [String: Date] = [:]
    private var lastNightlyRestart = Date.distantPast
    private lazy var mcpAudit = MCPAudit.read()

    @Published var guardEnabled: Bool { didSet { UserDefaults.standard.set(guardEnabled, forKey: "guardEnabled") } }
    @Published var expendable: Set<String> { didSet { UserDefaults.standard.set(Array(expendable), forKey: "expendable") } }
    @Published var alertsEnabled: Bool { didSet { UserDefaults.standard.set(alertsEnabled, forKey: "alertsEnabled") } }
    @Published var autoPauseEnabled: Bool { didSet { UserDefaults.standard.set(autoPauseEnabled, forKey: "autoPauseEnabled") } }
    @Published var autoPauseMinutes: Int { didSet { UserDefaults.standard.set(autoPauseMinutes, forKey: "autoPauseMinutes") } }

    var visible = false {
        didSet {
            if visible && !oldValue { scanNow() }
            if !visible && oldValue {
                // Closing the popover cancels unconfirmed prompts so a stale confirmation never lingers
                // across sessions and gets accidentally confirmed later.
                pendingQueue.removeAll()
                syncPending()
                permissionBanner = nil
            }
        }
    }

    private let sampler = SystemSampler()
    private let scanner = ProcessScanner()
    private let queue = DispatchQueue(label: "mac-monitor.scan", qos: .utility)
    private var timer: Timer?
    private var tick = 0
    private var scanning = false
    private var lastScan = ScanResult()
    private var lastScanRaw = ScanResult()
    private var criticalSince: Date?
    private var lastGuardAction = Date.distantPast
    private var lastAlert = Date.distantPast
    private var autoFreeAttempted: [String: Date] = [:]
    private var sessionLastBusy: [PidKey: Date] = [:]
    private var pausing: Set<PidKey> = []
    private let launched = Date()

    init(permissions: PermissionStore? = nil) {
        self.permissions = permissions ?? PermissionStore(persist: !Demo.on)
        let d = UserDefaults.standard
        guardEnabled = d.bool(forKey: "guardEnabled")
        expendable = Set(d.stringArray(forKey: "expendable") ?? [])
        alertsEnabled = d.object(forKey: "alertsEnabled") as? Bool ?? true
        autoPauseEnabled = d.object(forKey: "autoPauseEnabled") as? Bool ?? Config.autoPauseOnByDefault
        autoPauseMinutes = d.object(forKey: "autoPauseMinutes") as? Int ?? Config.autoPauseDefaultMinutes
        smartPause = d.bool(forKey: "smartPause")
        pauseTerminalSessions = d.bool(forKey: "pauseTerminalSessions")
        keepRecentSessions = d.object(forKey: "keepRecentSessions") as? Int ?? 1
        nightlyClaudeRestart = d.bool(forKey: "nightlyClaudeRestart")
        updateCheckDays = d.object(forKey: "updateCheckDays") as? Int ?? (d.bool(forKey: "weeklyUpdateCheck") ? 7 : 0)
        menuBarStyle = d.string(forKey: "menuBarStyle") ?? "percent"
        onboarded = d.bool(forKey: "onboarded")
        permissionRules = self.permissions.allRules()
        // Strict fail-closed reconciliation: an app may only remain in `expendable` (⚡) if it has
        // an explicit `Always` rule in `permissions.json`, so the UI never displays ⚡ as active
        // for an app that `autoFree()` would silently deny (e.g. after upgrading from Phase 1).
        expendable = expendable.filter { self.permissions.policy(forKey: "app:\($0)") == .always }
    }

    func start() {
        if canNotify { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        sampleMemory()
        scanNow()
        let ws = NSWorkspace.shared
        if let id = ws.frontmostApplication?.bundleIdentifier { lastFront[id] = Date() }
        ws.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor in if let id { self?.lastFront[id] = Date() } }
        }
        checkForUpdatesIfDue()
        timer = Timer.scheduledTimer(withTimeInterval: Config.sampleInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onTick() }
        }
    }

    private func onTick() {
        sampleMemory()
        tick += 1
        if tick % 1800 == 0 { checkForUpdatesIfDue() }   // hourly look at whether a check is due
        // Scan processes often while you're looking, rarely while you're not — the monitor must stay cheap.
        let every = visible ? Config.scanEverySamplesVisible : (mem.health == .healthy ? Config.scanEverySamplesHealthy : Config.scanEverySamplesStrained)
        if tick % every == 0 { scanNow() }
        evaluate()
    }

    private func sampleMemory() {
        mem = Demo.on ? Demo.snapshot : sampler.sample()
        history.record(mem, rows: rows)
        recent.append(Double(mem.pressurePercent))
        if recent.count > Config.historyLength { recent.removeFirst(recent.count - Config.historyLength) }
    }

    func scanNow() {
        guard !scanning else { return }
        scanning = true
        let scanner = self.scanner
        queue.async { [weak self] in
            let r = scanner.scan()
            DispatchQueue.main.async {
                self?.scanning = false
                self?.apply(r)
            }
        }
    }

    // MARK: - Turning raw groups into rows + advice

    private func apply(_ raw: ScanResult, allowAutoActions: Bool = true) {
        lastScanRaw = raw
        let r = Demo.on ? Demo.scan() : raw
        lastScan = r
        let now = Date()
        var sessions: [ProcGroup] = []
        var others: [ProcGroup] = []
        var system: ProcGroup?

        for var g in r.groups {
            switch g.kind {
            case .claudeSession:
                let key = PidKey(pid: g.rootPid, startSec: g.rootStartSec)
                if g.cpu > Config.sessionBusyCPU || g.runningTask != nil { sessionLastBusy[key] = now }
                let idle = idleTime(g, now: now)
                let folder = g.name
                if let title = g.sessionTitle { g.name = title }
                var state: String
                if let task = g.runningTask { state = "running \(task)" }
                else if idle < 120 { state = "active now" }
                else { state = "last used \(fmtDuration(idle)) ago" }
                if pausing.contains(key) { state = "pausing…" }
                g.detail = g.sessionTitle != nil ? "\(folder) · \(state)" : state
                if !g.fromDesktop { g.detail = "terminal · " + g.detail }
                sessions.append(g)
            case .system:
                g.detail = "Can't be quit — shown for context"
                system = g
            case .app:
                g.detail = "\(g.processCount) process\(g.processCount == 1 ? "" : "es")" + cpuText(g.cpu)
                if let id = g.bundleID, let seen = lastFront[id], now.timeIntervalSince(seen) > 3600 {
                    g.detail += " · unused \(fmtDuration(now.timeIntervalSince(seen)))"
                }
                others.append(g)
            case .script:
                var d = g.id.hasPrefix("vm") ? "virtual machine started by an app" : "background process"
                if g.processCount > 1 { d = "\(g.processCount) processes" }
                if let s = g.started { d += " · running \(fmtDuration(now.timeIntervalSince(s)))" }
                g.detail = d + cpuText(g.cpu)
                others.append(g)
            case .claudeAll: break
            }
        }
        let live = Set(sessions.map { PidKey(pid: $0.rootPid, startSec: $0.rootStartSec) })
        sessionLastBusy = sessionLastBusy.filter { live.contains($0.key) }
        pausing = pausing.intersection(live)

        if !sessions.isEmpty {
            sessions.sort { $0.memory > $1.memory }
            var all = ProcGroup(id: "claude-all", kind: .claudeAll, name: "Claude Code")
            all.memory = sessions.reduce(0) { $0 + $1.memory }
            all.cpu = sessions.reduce(0) { $0 + $1.cpu }
            all.pids = sessions.flatMap(\.pids)
            for s in sessions { all.pidStarts.merge(s.pidStarts) { _, new in new } }
            all.children = sessions
            all.detail = "\(sessions.count) session\(sessions.count == 1 ? "" : "s") · \(roomText(sessions))"
            others.append(all)
        }
        others.sort { $0.memory > $1.memory }
        others = others.filter { Double($0.memory) >= Config.minRowMemory || $0.kind == .claudeAll }
        if let system { others.append(system) }
        rows = others
        // Run automatic actions only after `rows` is updated, never on scan #1 (`hasCPUSample == false`,
        // where every process reports 0% CPU because no delta exists yet), and never from `settingsChanged()`.
        if allowAutoActions && r.hasCPUSample && !Demo.on {
            autoPause(sessions, now: now)
            nightlyRestart(sessions, now: now)
        }
        history.recordApps(others)
        tips = buildTips(sessions: sessions)
    }

    private func cpuText(_ cpu: Double) -> String { cpu >= Config.showCPUAbove ? " · \(Int(cpu))% CPU" : "" }

    /// How many more sessions fit before the Mac starts swapping.
    func roomForSessions(_ sessions: [ProcGroup]) -> Int {
        let avg = sessions.isEmpty ? Config.typicalSessionCost : Double(sessions.reduce(0) { $0 + $1.memory }) / Double(sessions.count)
        let headroom = Double(mem.total) * 0.92 - Double(mem.used) - (mem.health == .healthy ? 0 : Double(mem.total))
        return max(0, Int(headroom / max(avg, 1)))
    }
    private func roomText(_ sessions: [ProcGroup]) -> String {
        let n = roomForSessions(sessions)
        return n == 0 ? "no room for more" : "room for ~\(n) more"
    }

    private func buildTips(sessions: [ProcGroup]) -> [Tip] {
        var t: [Tip] = []
        let apps = rows.filter { $0.kind == .app }
        let now = Date()

        if Double(mem.swapUsed) > Config.tipSwapUsed {
            let text = mem.health == .healthy
                ? "\(fmtBytes(mem.swapUsed)) is parked on disk (swap). Harmless while nothing reads it back, but your memory is full — the next app you open will lag."
                : "\(fmtBytes(mem.swapUsed)) has spilled to disk and macOS is reading it back — that's the lag. Close or pause the biggest items below."
            t.append(Tip(id: "swap", icon: "exclamationmark.triangle.fill", text: text))
        }
        if lastScan.claudeBinaries > 0 && sessions.isEmpty {
            t.append(Tip(id: "layout", icon: "questionmark.circle",
                         text: "Claude Code is running, but its sessions weren't recognised — a Claude update may have changed how they start. Please report it on GitHub.",
                         actionTitle: "Report", action: { NSWorkspace.shared.open(URL(string: "https://github.com/\(Updates.repo)/issues")!) }))
        }
        for leak in history.leaks().prefix(2) {
            let g = rows.first { $0.id == leak.id }
            var tip = Tip(id: "leak\(leak.id)", icon: "chart.line.uptrend.xyaxis",
                          text: "\(leak.name) grew by \(fmtBytes(leak.growth)) over \(String(format: "%.0f", leak.hours)) hours and keeps climbing. Restarting it gives that back.")
            if let g, canQuit(g), permissionPolicy(for: g) != .never {
                tip.actionTitle = "Restart"
                tip.action = { [weak self] in self?.relaunch(g) }
            }
            t.append(tip)
        }
        if sessions.count >= Config.tipClaudeSessions {
            let total = sessions.reduce(0) { $0 + $1.memory }
            var tip = Tip(id: "claude", icon: "sparkles",
                          text: "\(sessions.count) Claude Code sessions are open (\(fmtBytes(total))), \(roomText(sessions)). Pausing one keeps its conversation — reopen it from the Claude sidebar.")
            let idle = idleSessions(olderThan: 3600).filter { permissionPolicy(for: $0) != .never }
            if !idle.isEmpty {
                tip.actionTitle = "Pause \(idle.count) unused 1h+"
                tip.action = { [weak self] in idle.forEach { self?.endSession($0) } }
            }
            t.append(tip)
        }
        let byFolder = Dictionary(grouping: sessions.filter { $0.cwd != nil }, by: { $0.cwd! })
        if let dup = byFolder.first(where: { $0.value.count > 1 }) {
            t.append(Tip(id: "dup", icon: "square.on.square",
                         text: "\(dup.value.count) sessions are open in \((dup.key as NSString).lastPathComponent). Finish one and pause the others to save ~\(fmtBytes(dup.value.dropFirst().reduce(0) { $0 + $1.memory }))."))
        }
        if let huge = sessions.first(where: { Double($0.memory) > Config.hugeSessionMemory || $0.transcriptBytes > Config.hugeTranscript }) {
            t.append(Tip(id: "huge", icon: "text.alignleft",
                         text: "“\(huge.name)” has a very long conversation (\(fmtBytes(huge.memory)) in memory). Run /compact in it, or start a fresh session when that task is done."))
        }
        let audit = mcpAudit
        if !sessions.isEmpty, audit.globalLocalServers.count >= 3 {
            let cost = Double(audit.globalLocalServers.count * sessions.count) * Config.mcpServerCost
            t.append(Tip(id: "mcp", icon: "puzzlepiece.extension",
                         text: "\(audit.globalLocalServers.count) MCP servers (\(audit.globalLocalServers.prefix(4).joined(separator: ", "))…) start in every Claude session — about \(fmtBytes(UInt64(cost))) right now. Add the ones you rarely use to just the projects that need them (claude mcp add -s local)."))
        }
        if let chrome = apps.first(where: { $0.bundleID == "com.google.Chrome" }), Double(chrome.memory) > Config.tipChromeMemory {
            t.append(Tip(id: "chrome", icon: "globe",
                         text: "Chrome is using \(fmtBytes(chrome.memory)). Memory Saver unloads tabs you aren't looking at; Shift+Esc in Chrome shows which tab is heaviest.",
                         actionTitle: "Open setting", action: {
                             let p = Process()
                             p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                             p.arguments = ["-a", "Google Chrome", "chrome://settings/performance"]
                             try? p.run()
                         }))
        }
        let unused = Config.unusedAppHours <= 0 ? [] : apps.filter {
            guard let id = $0.bundleID, Double($0.memory) >= Config.unusedAppMinMemory, canQuit($0),
                  permissionPolicy(for: $0) != .never else { return false }
            return now.timeIntervalSince(lastFront[id] ?? launched) >= Config.unusedAppHours * 3600
        }
        if !unused.isEmpty {
            t.append(Tip(id: "unused", icon: "moon.zzz",
                         text: "\(unused.map(\.name).joined(separator: ", ")) \(unused.count == 1 ? "hasn't" : "haven't") been used in \(Int(Config.unusedAppHours))+ hours (\(fmtBytes(unused.reduce(0) { $0 + $1.memory }))).",
                         actionTitle: "Quit \(unused.count == 1 ? "it" : "them")",
                         action: { [weak self] in unused.forEach { self?.quit($0) } }))
        } else {
            let webApps = apps.filter { Config.webAppBundleIDs.contains($0.bundleID ?? "") }
            if webApps.count >= 2 {
                t.append(Tip(id: "electron", icon: "square.stack.3d.up",
                             text: "\(webApps.map(\.name).joined(separator: ", ")) each run a full browser engine (\(fmtBytes(webApps.reduce(0) { $0 + $1.memory })) together). Quit the ones you aren't using."))
            }
        }
        // Route GUI app CPU hogs through polite NSRunningApplication.terminate() so macOS can show
        // unsaved-document Save prompts, instead of hitting a GUI app with raw SIGTERM → SIGKILL.
        // Look up in `lastScan.groups` (pre-minRowMemory filter) so low-memory GUI apps don't fall back to SIGKILL.
        let allApps = lastScan.groups.filter { $0.kind == .app }
        for h in lastScan.hogs.prefix(2) {
            if let app = allApps.first(where: {
                (h.bundlePath != nil && $0.bundlePath == h.bundlePath) ||
                (h.bundleID != nil && $0.bundleID == h.bundleID)
            }), canQuit(app) {
                t.append(Tip(id: "hog\(h.pid)", icon: "flame.fill", text: "\(app.name) is using \(Int(h.cpu))% CPU.",
                             actionTitle: permissionPolicy(for: app) == .never ? nil : "Quit app",
                             action: { [weak self] in self?.quit(app) }))
            } else {
                let hogTarget = PermissionTarget.from(hog: h)
                let blocked = permissions.policy(for: hogTarget) == .never
                t.append(Tip(id: "hog\(h.pid)", icon: "flame.fill", text: "\(h.name) is using \(Int(h.cpu))% CPU.",
                             actionTitle: blocked ? nil : "Stop it",
                             action: { [weak self] in self?.stopHog(h) }))
            }
        }
        if lastScan.spotlightCPU > Config.tipSpotlightCPU {
            t.append(Tip(id: "spotlight", icon: "magnifyingglass",
                         text: "Spotlight is indexing (\(Int(lastScan.spotlightCPU))% CPU). It settles on its own."))
        }
        let up = uptime()
        if up > Config.restartReminderDays * 86_400 && Double(mem.swapUsed) > Config.restartReminderSwap {
            t.append(Tip(id: "restart", icon: "arrow.clockwise",
                         text: "Your Mac has been on for \(Int(up / 86_400)) days with \(fmtBytes(mem.swapUsed)) in swap. A restart clears it all."))
        }
        if mem.diskFree > 0 && Double(mem.diskFree) < Config.tipLowDisk {
            t.append(Tip(id: "disk", icon: "internaldrive",
                         text: "Only \(fmtBytes(mem.diskFree)) of disk free. Swap lives on disk, so a full disk makes lag worse. The Disk screen shows what's big."))
        }
        if let u = updateAvailable {
            t.append(Tip(id: "update", icon: "arrow.down.circle", text: "Mac Memory Monitor \(u.0) is available.",
                         actionTitle: "Download", action: { NSWorkspace.shared.open(u.1) }))
        }
        let off = Prefs.disabledTips
        return t.filter { tip in !off.contains(where: { tip.id.hasPrefix($0) }) }
    }

    /// Real "last used" time, floored at `max(launched, started)`.
    /// Without this floor, an older JSONL transcript `mtime` would override `launched` and `started`,
    /// causing auto-pause to immediately kill existing sessions on first launch or freshly reopened
    /// conversations (`--resume <old-id>`) before the user sends a message.
    static func computeIdleTime(now: Date, launched: Date, started: Date?, lastBusy: Date?, lastActivity: Date?) -> TimeInterval {
        let baseline = max(launched, started ?? launched)
        var last = max(baseline, lastBusy ?? baseline)
        if let a = lastActivity { last = max(last, a) }
        return max(0, now.timeIntervalSince(last))
    }

    private func idleTime(_ g: ProcGroup, now: Date) -> TimeInterval {
        let key = PidKey(pid: g.rootPid, startSec: g.rootStartSec)
        return Self.computeIdleTime(now: now, launched: launched, started: g.started,
                                    lastBusy: sessionLastBusy[key], lastActivity: g.lastActivity)
    }

    /// Timer mode: pause sessions unused for N minutes. Smart mode: only when memory is tight, oldest first.
    /// Both keep your most recently used sessions, never touch a session that is running something,
    /// and never touch terminal sessions unless opted in.
    private func autoPause(_ sessions: [ProcGroup], now: Date) {
        var limit = TimeInterval(autoPauseMinutes * 60)
        var candidates = sessions
        var keep = keepRecentSessions
        var testOverride = false
        #if DEBUG
        // Compiled out of release builds so undocumented CLI args cannot bypass autoPauseEnabled,
        // keepRecentSessions, or pauseTerminalSessions in production.
        if let arg = CommandLine.arguments.first(where: { $0.hasPrefix("--test-autopause=") }) {
            let parts = arg.dropFirst("--test-autopause=".count).split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let secs = Double(parts[0]) else { return }
            limit = secs; keep = 0; testOverride = true
            candidates = sessions.filter { ($0.cwd ?? "").contains(String(parts[1])) }
        }
        #endif
        if !testOverride {
            // Require `onboarded` so auto-pause can never act before the user finishes first-run setup.
            guard onboarded, autoPauseEnabled, !Demo.on else { return }
            if smartPause {
                guard mem.health != .healthy else { return }
                limit = min(limit, 5 * 60)
            }
        }
        let recent = Set(candidates.sorted { idleTime($0, now: now) < idleTime($1, now: now) }.prefix(keep).map(\.rootPid))
        var idle = candidates.filter {
            let key = PidKey(pid: $0.rootPid, startSec: $0.rootStartSec)
            let allowed = testOverride || permissions.decision(for: .from(group: $0), action: .pauseSession, source: .automatic) == .allow
            return allowed && canAutoPause($0, testOverride: testOverride) && $0.runningTask == nil && $0.cpu < Config.sessionBusyCPU
                && !pausing.contains(key) && !recent.contains($0.rootPid) && idleTime($0, now: now) >= limit
        }
        .sorted { idleTime($0, now: now) > idleTime($1, now: now) }
        if smartPause && !testOverride { idle = Array(idle.prefix(1)) }
        guard !idle.isEmpty else { return }
        for g in idle {
            pausing.insert(PidKey(pid: g.rootPid, startSec: g.rootStartSec))
            executeTerminate(targets: g.verifiedTargets,
                             label: "Claude session “\(g.name)” (unused \(fmtDuration(idleTime(g, now: now))))",
                             rootFirst: (g.rootPid, g.rootStartSec), verb: "Auto-paused")
            if !g.fromDesktop, let tty = g.tty { tellTerminal(tty, rootPid: g.rootPid, startSec: g.rootStartSec) }
        }
        let freed = idle.reduce(0) { $0 + $1.memory }
        notify(title: "Paused \(idle.count) unused Claude session\(idle.count == 1 ? "" : "s") · freed \(fmtBytes(freed))",
               body: "\(idle.map(\.name).joined(separator: ", ")). Conversations are saved; reopen them from the Claude sidebar.")
    }

    /// Desktop sessions can always be reopened from the sidebar. Terminal ones only if you opted in, and only when
    /// we know their terminal, so we can tell you there how to resume.
    private func canAutoPause(_ g: ProcGroup, testOverride: Bool = false) -> Bool {
        g.fromDesktop || ((pauseTerminalSessions || testOverride) && g.tty != nil)
    }

    private func idleSessions(olderThan secs: TimeInterval) -> [ProcGroup] {
        let now = Date()
        return (rows.first { $0.kind == .claudeAll }?.children ?? []).filter {
            canAutoPause($0) && $0.runningTask == nil && $0.cpu < Config.sessionBusyCPU && idleTime($0, now: now) >= secs
        }
    }

    /// Pause every allowed session unused for 10+ minutes (from the notification button), keeping your newest one.
    /// Fail-closed: only acts on sessions whose project folder is set to Always.
    func pauseUnusedNow() {
        let now = Date()
        let sessions = rows.first { $0.kind == .claudeAll }?.children ?? []
        let newest = sessions.min { idleTime($0, now: now) < idleTime($1, now: now) }?.rootPid
        for g in idleSessions(olderThan: 600) where g.rootPid != newest {
            guard permissions.decision(for: .from(group: g), action: .pauseSession, source: .automatic) == .allow else { continue }
            executeEndSession(g)
        }
    }

    /// Restart the Claude app while you're away from the Mac, once it has grown big and no session is doing anything.
    /// Fail-closed: requires Claude.app to be explicitly set to Always in Permissions.
    private func nightlyRestart(_ sessions: [ProcGroup], now: Date) {
        guard onboarded, nightlyClaudeRestart, !Demo.on,
              // If Claude binaries are running but none were recognised as sessions (e.g. after a Claude layout change),
              // `sessions.allSatisfy(...)` would be vacuously true — bail out rather than restarting over active work.
              lastScan.claudeBinaries == 0 || !sessions.isEmpty,
              userIdleSeconds() >= Config.stepAwayMinutes * 60,
              now.timeIntervalSince(lastNightlyRestart) > Config.claudeRestartCooldown,
              let app = rows.first(where: { $0.bundleID == "com.anthropic.claudefordesktop" }),
              permissions.decision(for: .from(group: app), action: .relaunch, source: .automatic) == .allow,
              Double(app.memory) > Config.claudeRestartAbove,
              sessions.allSatisfy({ $0.runningTask == nil && $0.cpu < Config.sessionBusyCPU && idleTime($0, now: now) > 600 })
        else { return }
        guard executeRelaunch(app) else { return }
        lastNightlyRestart = now
        let text = "Restarted Claude while you were away (it was using \(fmtBytes(app.memory))). Your sessions are saved in the sidebar."
        history.add(text, kind: "action")
        notify(title: "Freed memory while you were away", body: text)
    }

    /// Seconds since the last keyboard, mouse or trackpad input.
    private func userIdleSeconds() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private func uptime() -> TimeInterval {
        var tv = timeval(); var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 else { return 0 }
        return Date().timeIntervalSince1970 - TimeInterval(tv.tv_sec)
    }

    func checkForUpdatesIfDue() {
        guard updateCheckDays > 0, !Demo.on else { return }
        let last = UserDefaults.standard.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
        if Date().timeIntervalSince(last) > Double(updateCheckDays) * 86_400 - 600 { checkForUpdates(manual: false) }
    }

    func checkForUpdates(manual: Bool) {
        Updates.check { [weak self] latest, url in
            guard let self else { return }
            if let latest, let url, Updates.isNewer(latest, than: Updates.current) {
                self.updateAvailable = (latest, url)
                self.tips = self.buildTips(sessions: self.rows.first { $0.kind == .claudeAll }?.children ?? [])
            } else if manual {
                self.updateStatus = latest == nil ? "Couldn't reach GitHub." : "You're up to date (\(Updates.current))."
            }
            if manual, self.updateAvailable != nil { self.updateStatus = "Version \(self.updateAvailable!.0) is available — see the tip." }
            UserDefaults.standard.set(Date(), forKey: "lastUpdateCheck")
        }
    }

    // MARK: - Alerts + automatic guard

    private func evaluate() {
        let critical = mem.health == .critical
        let now = Date()
        if critical {
            if criticalSince == nil { criticalSince = now; scanNow() }
        } else {
            criticalSince = nil
        }
        guard let since = criticalSince, now.timeIntervalSince(since) >= Config.criticalFor else { return }

        if guardEnabled, now.timeIntervalSince(lastGuardAction) > Config.autoFreeCooldown, autoFree() {
            lastGuardAction = now
            return
        }
        if alertsEnabled, now.timeIntervalSince(lastAlert) > Config.alertCooldown {
            lastAlert = now
            let top = rows.filter { $0.kind != .system }.prefix(2)
                .map { "\($0.name) (\(fmtBytes($0.memory)))" }.joined(separator: ", ")
            notify(title: "Your Mac is out of memory",
                   body: "This is what makes it lag. Biggest: \(top).", actions: true)
        }
    }

    /// Quits the biggest app you've marked as OK to auto-quit (⚡) and permitted as Always. Never touches anything else.
    /// Tracks recently-attempted apps for 5 minutes so an app that blocks quit with an unsaved-document
    /// dialog doesn't wedge auto-free into retrying the same app forever instead of moving to the next one.
    @discardableResult
    private func autoFree() -> Bool {
        guard !Demo.on else { return false }
        let now = Date()
        autoFreeAttempted = autoFreeAttempted.filter { now.timeIntervalSince($0.value) < 300 }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard let victim = rows
            .filter({
                guard $0.kind == .app, let id = $0.bundleID, expendable.contains(id), id != front else { return false }
                guard autoFreeAttempted[id] == nil else { return false }
                return permissions.decision(for: .from(group: $0), action: .quit, source: .automatic) == .allow
            })
            .max(by: { $0.memory < $1.memory }) else { return false }
        if let id = victim.bundleID { autoFreeAttempted[id] = now }
        executeQuit(victim, logAction: false)
        log("Auto-quit \(victim.name) to free \(fmtBytes(victim.memory))")
        notify(title: "Freed \(fmtBytes(victim.memory))", body: "Memory was critical, so Mac Monitor quit \(victim.name) (you marked it OK to auto-quit).")
        return true
    }

    /// Notifications only work from inside the .app bundle (a bare binary would crash).
    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil }

    private func notify(title: String, body: String, actions: Bool = false) {
        guard canNotify, !Demo.on else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        if actions { c.categoryIdentifier = "memory" }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// Buttons shown on the "out of memory" notification.
    static func registerNotificationActions() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let pause = UNNotificationAction(identifier: "pause", title: "Pause unused Claude sessions")
        let quit = UNNotificationAction(identifier: "free", title: "Quit my ⚡ apps")
        let open = UNNotificationAction(identifier: "open", title: "Open monitor", options: [.foreground])
        UNUserNotificationCenter.current().setNotificationCategories(
            [UNNotificationCategory(identifier: "memory", actions: [pause, quit, open], intentIdentifiers: [])])
    }

    func handleNotificationAction(_ id: String) {
        guard !Demo.on else { return }
        switch id {
        case "pause": pauseUnusedNow()
        case "free":
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            for g in rows where g.kind == .app && expendable.contains(g.bundleID ?? "-") && g.bundleID != front {
                guard permissions.decision(for: .from(group: g), action: .quit, source: .automatic) == .allow else { continue }
                executeQuit(g)
            }
        default: break
        }
    }

    private func log(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        actionLog.insert("\(f.string(from: Date()))  \(s)", at: 0)
        history.add(s, kind: "action")
        if actionLog.count > 5 { actionLog.removeLast() }
    }

    // MARK: - Permissions + Actions
    //
    // Every manual and automatic process-ending path must flow through `PermissionStore` before
    // reaching the `private` `execute*` helpers below. `expendable` (⚡) is kept reconciled with
    // `permissions`: setting an app to `Never` or removing its rule clears ⚡ so the two lists
    // can never disagree.

    func permissionPolicy(for g: ProcGroup) -> PermissionPolicy? {
        permissions.policy(for: .from(group: g))
    }

    func setPermission(_ policy: PermissionPolicy?, for g: ProcGroup) {
        let target = PermissionTarget.from(group: g)
        if let policy {
            guard permissions.set(policy, for: target) else { return }
            if policy == .never, let id = target.bundleID { expendable.remove(id) }
        } else {
            permissions.remove(key: target.key)
            if let id = target.bundleID { expendable.remove(id) }
        }
        refreshPermissions()
    }

    func setPermissionPolicy(_ policy: PermissionPolicy, forKey key: String) {
        let bundleID = permissionRules.first(where: { $0.key == key })?.bundleID
        permissions.setPolicy(policy, forKey: key)
        if policy == .never, let id = bundleID { expendable.remove(id) }
        refreshPermissions()
    }

    func removePermission(key: String) {
        let bundleID = permissionRules.first(where: { $0.key == key })?.bundleID
        permissions.remove(key: key)
        if let id = bundleID { expendable.remove(id) }
        refreshPermissions()
    }

    func clearPermissions() {
        permissions.clearAll()
        expendable.removeAll()
        refreshPermissions()
    }

    private func refreshPermissions() {
        permissionRules = permissions.allRules()
        tips = buildTips(sessions: rows.first { $0.kind == .claudeAll }?.children ?? [])
    }

    /// Central choke point for all manual actions. Queues (rather than replacing) undecided prompts
    /// so batch tips (e.g. "Quit 3 unused apps" or "Pause 2 sessions in the same folder") ask cleanly
    /// without stacking modals or dropping distinct sessions that share a project-folder key.
    private func requestAction(_ action: ActionKind, target: PermissionTarget, dedupKey: String,
                               summary: String, detail: String? = nil,
                               execute: @escaping @MainActor () -> Void) {
        permissionBanner = nil
        switch permissions.decision(for: target, action: action, source: .manual) {
        case .allow:
            execute()
        case .deny(let reason):
            permissionBanner = reason
        case .ask:
            guard !pendingQueue.contains(where: { $0.dedupKey == dedupKey && $0.action == action }) else { return }
            pendingQueue.append(PendingAction(target: target, dedupKey: dedupKey, action: action,
                                              summary: summary, detail: detail, execute: execute))
            syncPending()
        }
    }

    func confirmPendingOnce() {
        guard !pendingQueue.isEmpty else { return }
        let item = pendingQueue.removeFirst()
        syncPending()
        item.execute()
    }

    func confirmPendingAlways() {
        guard !pendingQueue.isEmpty else { return }
        let item = pendingQueue.removeFirst()
        var alsoExecute: [PendingAction] = []
        if !item.action.alwaysRequiresConfirmation {
            permissions.set(.always, for: item.target)
            // Any remaining queued non-ForceQuit actions for the same target (e.g. a 2nd Claude session
            // in the same folder from a batch Pause tip) are now permitted and run without re-prompting.
            alsoExecute = pendingQueue.filter { $0.target.key == item.target.key && !$0.action.alwaysRequiresConfirmation }
            pendingQueue.removeAll { $0.target.key == item.target.key && !$0.action.alwaysRequiresConfirmation }
            refreshPermissions()
        }
        syncPending()
        item.execute()
        alsoExecute.forEach { $0.execute() }
    }

    func confirmPendingNever() {
        guard !pendingQueue.isEmpty else { return }
        let item = pendingQueue.removeFirst()
        permissions.set(.never, for: item.target)
        if let id = item.target.bundleID { expendable.remove(id) }
        // Drop any other queued prompts for the same target.
        pendingQueue.removeAll { $0.target.key == item.target.key }
        syncPending()
        refreshPermissions()
        permissionBanner = "\(item.target.displayName) set to Never. You can change this in Settings → Permissions."
    }

    func cancelPending() {
        guard !pendingQueue.isEmpty else { return }
        pendingQueue.removeFirst()
        syncPending()
    }

    private func syncPending() {
        pendingAction = pendingQueue.first
        pendingCount = pendingQueue.count
    }

    private func runningApps(_ g: ProcGroup) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            guard let url = $0.bundleURL?.path else { return false }
            return url == g.bundlePath || (g.bundleID != nil && $0.bundleIdentifier == g.bundleID)
        }
    }

    func canQuit(_ g: ProcGroup) -> Bool { g.kind == .app && !runningApps(g).isEmpty }

    func quit(_ g: ProcGroup) {
        requestAction(.quit, target: .from(group: g), dedupKey: g.id,
                      summary: "Quit \(g.name)?",
                      detail: "Asks \(g.name) to quit politely so it can prompt about unsaved work.") { [weak self] in
            self?.executeQuit(g)
        }
    }

    func forceQuit(_ g: ProcGroup) {
        requestAction(.forceQuit, target: .from(group: g), dedupKey: g.id,
                      summary: "Force Quit \(g.name)?",
                      detail: "Immediately stops \(g.name) without saving unsaved work. Always requires confirmation.") { [weak self] in
            self?.executeForceQuit(g)
        }
    }

    /// Quit + reopen. Long-running Electron/Chrome apps leak; a fresh start often hands back hundreds of MB.
    func relaunch(_ g: ProcGroup) {
        requestAction(.relaunch, target: .from(group: g), dedupKey: g.id,
                      summary: "Relaunch \(g.name)?",
                      detail: "Polite quit followed by reopen to reclaim \(fmtBytes(g.memory)).") { [weak self] in
            _ = self?.executeRelaunch(g)
        }
    }

    func endSession(_ g: ProcGroup) {
        requestAction(.pauseSession, target: .from(group: g), dedupKey: g.id,
                      summary: "Pause Claude session “\(g.name)”?",
                      detail: "Conversation stays saved. Always/Never applies to sessions in this project folder.") { [weak self] in
            self?.executeEndSession(g)
        }
    }

    func killScript(_ g: ProcGroup) {
        requestAction(.stopProcess, target: .from(group: g), dedupKey: g.id,
                      summary: "Stop \(g.name)?",
                      detail: "Sends SIGTERM, then SIGKILL after 3s if it doesn't exit.") { [weak self] in
            self?.executeKillScript(g)
        }
    }

    func stopHog(_ h: Hog) {
        let target = PermissionTarget.from(hog: h)
        requestAction(.stopProcess, target: target, dedupKey: "hog:\(h.pid):\(h.startSec)",
                      summary: "Stop \(h.name)?",
                      detail: "Using \(Int(h.cpu))% CPU. Sends SIGTERM, then SIGKILL after 3s if it doesn't exit.") { [weak self] in
            self?.executeTerminate(targets: [(h.pid, h.startSec)], label: h.name)
        }
    }

    private func executeQuit(_ g: ProcGroup, logAction: Bool = true) {
        guard !Demo.on else { return }
        runningApps(g).forEach { $0.terminate() }
        if logAction { log("Quit \(g.name) (\(fmtBytes(g.memory)))") }
        rescanSoon()
    }

    private func executeForceQuit(_ g: ProcGroup) {
        guard !Demo.on else { return }
        runningApps(g).forEach { $0.forceTerminate() }
        log("Force-quit \(g.name)")
        rescanSoon()
    }

    @discardableResult
    private func executeRelaunch(_ g: ProcGroup) -> Bool {
        guard !Demo.on, let path = g.bundlePath else { return false }
        let apps = runningApps(g)
        guard !apps.isEmpty else { return false }
        apps.forEach { $0.terminate() }
        log("Relaunching \(g.name) (was \(fmtBytes(g.memory)))")
        Task { @MainActor in
            for _ in 0..<40 where !apps.allSatisfy(\.isTerminated) {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: cfg)
            self.rescanSoon()
        }
        return true
    }

    private func executeEndSession(_ g: ProcGroup) {
        guard !Demo.on else { return }
        executeTerminate(targets: g.verifiedTargets, label: "Claude session “\(g.name)”",
                         rootFirst: (g.rootPid, g.rootStartSec), verb: "Paused")
        if !g.fromDesktop, let tty = g.tty { tellTerminal(tty, rootPid: g.rootPid, startSec: g.rootStartSec) }
    }

    /// Once a terminal session has stopped, print in its tab why, and how to pick it back up.
    /// Waits up to 6s (longer than `terminate()`'s 4.5s SIGTERM→SIGKILL sequence), confirms the exact
    /// process exited before writing, and uses Swift's `write(contentsOf:)` instead of the deprecated
    /// ObjC `write(_:)` which throws an uncaught NSException if the PTY closed or was revoked.
    private func tellTerminal(_ tty: String, rootPid: pid_t, startSec: UInt64) {
        Task { @MainActor in
            for _ in 0..<24 where processMatches(pid: rootPid, startSec: startSec) {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !processMatches(pid: rootPid, startSec: startSec) else { return }
            let msg = "\r\n\u{23F8}  Paused by Mac Memory Monitor to free memory. Your conversation is saved.\r\n   Resume it with:  claude --continue   (or  claude --resume  to pick one)\r\n"
            if let h = FileHandle(forWritingAtPath: "/dev/\(tty)") {
                try? h.write(contentsOf: Data(msg.utf8))
                try? h.close()
            }
        }
    }

    private func executeKillScript(_ g: ProcGroup) {
        guard !Demo.on else { return }
        executeTerminate(targets: g.verifiedTargets, label: g.name, rootFirst: (g.rootPid, g.rootStartSec))
    }

    /// SIGTERM (polite: lets the process save/clean up), then SIGKILL whatever ignored it.
    /// Scans can be up to 30s old and this sequence sleeps 4.5s total; without re-verifying
    /// `(pid, startSec, uid)` before every signal, a PID that exited and got recycled by the OS
    /// would cause SIGTERM/SIGKILL to hit an unrelated user process.
    private func executeTerminate(targets: [(pid_t, UInt64)], label: String, rootFirst: (pid_t, UInt64)? = nil, verb: String = "Stopped") {
        guard !Demo.on else { return }
        let me = getpid()
        let filtered = targets.filter { $0.0 > 1 && $0.0 != me && $0.1 > 0 }
        if let r = rootFirst, r.0 > 1, r.0 != me, processMatches(pid: r.0, startSec: r.1) {
            kill(r.0, SIGTERM)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            for (pid, startSec) in filtered where processMatches(pid: pid, startSec: startSec) {
                kill(pid, SIGTERM)
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            for (pid, startSec) in filtered where processMatches(pid: pid, startSec: startSec) {
                kill(pid, SIGKILL)
            }
            self.rescanSoon()
        }
        log("\(verb) \(label)")
        rescanSoon()
    }

    /// Re-read settings that other parts of the app cache, and refresh the panel without firing auto-actions on stale data.
    func settingsChanged() {
        objectWillChange.send()
        apply(lastScanRaw, allowAutoActions: false)
    }

    /// A plain-text report for bug reports. Leaves out anything personal: no session titles, folders or script names.
    func diagnostics() -> String {
        let p = ProcessInfo.processInfo
        var model = [CChar](repeating: 0, count: 64); var n = 64
        sysctlbyname("hw.model", &model, &n, nil, 0)
        let s = mem
        var lines = [
            "Mac Memory Monitor \(Updates.current)",
            "macOS \(p.operatingSystemVersionString) · \(String(cString: model)) · \(fmtBytes(s.total)) RAM · \(p.processorCount) cores",
            "Health: \(s.health) · pressure \(s.pressurePercent)% (level \(s.pressureLevel))",
            "Apps \(fmtBytes(s.app)) · wired \(fmtBytes(s.wired)) · compressed \(fmtBytes(s.compressed)) · swap \(fmtBytes(s.swapUsed)) · swap reads \(fmtRate(s.swapInRate)) · CPU \(Int(s.cpuUsage))% · disk free \(fmtBytes(s.diskFree))",
            "",
            "Top items:",
        ]
        for g in rows.prefix(12) {
            let name: String
            switch g.kind {
            case .app, .system: name = g.name
            case .claudeAll: name = "Claude Code (\(g.children.count) sessions, \(g.children.filter(\.fromDesktop).count) from the app, \(g.children.filter { $0.runningTask != nil }.count) busy)"
            case .script: name = g.id.hasPrefix("vm") ? "virtual machine" : "background process"
            case .claudeSession: name = "Claude session"
            }
            lines.append("  \(fmtBytes(g.memory).padding(toLength: 9, withPad: " ", startingAt: 0)) \(g.processCount)× \(name)")
        }
        lines += ["", "Settings: auto-pause \(autoPauseEnabled ? (smartPause ? "smart" : "\(autoPauseMinutes)m") : "off"), keep \(keepRecentSessions), step-away restart \(nightlyClaudeRestart), auto-free \(guardEnabled) (\(expendable.count) ⚡), lag \(Prefs.lagSensitivity), speed \(Prefs.updateSpeed), updates every \(updateCheckDays)d"]
        return lines.joined(separator: "\n")
    }

    func copyDiagnostics() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnostics(), forType: .string)
        updateStatus = "Diagnostics copied — paste them into your GitHub issue."
    }

    func resetSettings() {
        Prefs.allKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        guardEnabled = false; alertsEnabled = true
        autoPauseEnabled = Config.autoPauseOnByDefault; autoPauseMinutes = Config.autoPauseDefaultMinutes
        smartPause = false; keepRecentSessions = 1; nightlyClaudeRestart = false
        updateCheckDays = 0; menuBarStyle = "percent"; pauseTerminalSessions = false
        settingsChanged()
    }

    func toggleExpendable(_ g: ProcGroup) {
        guard let id = g.bundleID else { return }
        let target = PermissionTarget.from(group: g)
        if expendable.contains(id) {
            expendable.remove(id)
        } else {
            if permissions.policy(for: target) == .never {
                permissionBanner = "\(g.name) is set to Never in Settings → Permissions."
                return
            }
            permissions.set(.always, for: target)
            expendable.insert(id)
            refreshPermissions()
        }
    }

    private func rescanSoon() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self.scanNow()
        }
    }

    // MARK: - Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch { log("Launch at login failed: \(error.localizedDescription)") }
            objectWillChange.send()
        }
    }
}
