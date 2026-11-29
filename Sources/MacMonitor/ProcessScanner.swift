import Foundation
import Darwin

enum GroupKind: Hashable {
    case app             // a regular app (Chrome, Spotify, Teams…) incl. all its helper processes
    case claudeSession   // one Claude Code session incl. its MCP servers and anything it spawned
    case claudeAll       // synthetic parent row holding every session
    case script          // a background process/script not belonging to an app
    case system          // macOS itself — shown, never acted on
}

/// Composite process identity (`pid` + kernel start timestamp).
/// Keying per-process caches by `PidKey` rather than bare `pid_t` prevents stale args, cwd,
/// CPU deltas, or Claude-session classifications from leaking onto an unrelated process if
/// the OS recycles a PID between 16–30s background scans.
struct PidKey: Hashable {
    let pid: pid_t
    let startSec: UInt64
}

struct ProcGroup: Identifiable {
    let id: String
    var kind: GroupKind
    var name: String
    var detail: String = ""
    var memory: UInt64 = 0
    var cpu: Double = 0
    var pids: [pid_t] = []
    var pidStarts: [pid_t: UInt64] = [:]
    var rootPid: pid_t = 0
    var bundlePath: String?
    var bundleID: String?
    var execPath: String?
    var scriptIdentity: String?
    var started: Date?
    var cwd: String?
    var children: [ProcGroup] = []
    var fromDesktop = false        // session started by the Claude desktop app (resumable from its sidebar)
    var runningTask: String?
    var sessionTitle: String?      // the title shown in the Claude sidebar
    var lastActivity: Date?        // last message in or out
    var transcriptBytes: UInt64 = 0
    var tty: String?               // terminal device (e.g. "ttys003") for sessions run in a terminal
    var processCount: Int { pids.count }

    var verifiedTargets: [(pid_t, UInt64)] {
        pids.compactMap { pid in pidStarts[pid].map { (pid, $0) } }
    }
    var rootStartSec: UInt64 { pidStarts[rootPid] ?? 0 }
}

struct Hog {
    let pid: pid_t
    let startSec: UInt64
    let name: String
    let cpu: Double
    var bundlePath: String? = nil
    var bundleID: String? = nil
    var execPath: String = ""
    var scriptIdentity: String = ""
}

struct ScanResult {
    var groups: [ProcGroup] = []
    var hogs: [Hog] = []
    var spotlightCPU: Double = 0
    var claudeBinaries = 0      // processes that look like Claude Code, recognised or not
    var hasCPUSample = false
}

struct RawProc {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let name: String
    let path: String
    let footprint: UInt64
    let cpu: Double
    let start: Date
    var tty: UInt32 = UInt32.max   // controlling terminal device, if any
    var startSec: UInt64 { UInt64(max(0, Int64(start.timeIntervalSince1970))) }
    var key: PidKey { PidKey(pid: pid, startSec: startSec) }
}

#if DEBUG
/// Test-only override for recognising a Claude Code session (the Claude app kills stray processes at the real paths).
/// Compiled out of release builds so environment variables cannot hijack Claude session detection in production.
private let markerOverride = ProcessInfo.processInfo.environment["MACMON_SESSION_MARKER"]
#else
private let markerOverride: String? = nil
#endif
private let shellNames = Config.shellNames
private let terminalApps = Config.terminalApps
private let interpreters = Config.interpreters

/// Walks every process, measures its real memory cost (physical footprint, which includes
/// what has been compressed — plain RSS hides most of it on a swapping Mac) and folds
/// helpers into the thing a person would recognise: an app, a Claude Code session, a script.
/// Not thread-safe: call from one serial queue.
final class ProcessScanner {
    private var prevCPU: [PidKey: UInt64] = [:]
    private var prevTime: UInt64 = 0
    private var argsCache: [PidKey: String] = [:]
    private var cwdCache: [PidKey: String] = [:]
    private var bundleIDCache: [String: String?] = [:]
    private let sessionLookup = ClaudeSessionLookup()
    private let timebase: mach_timebase_info_data_t
    private let myPid = getpid()

    // Where per-process details come from. Real lookups by default; tests swap in fakes.
    var cwdProvider: (pid_t) -> String = { pidCwd($0) }
    var argsProvider: (pid_t) -> [String] = { processArgs($0) }
    var ttyNameProvider: (UInt32) -> String? = { devname(dev_t(bitPattern: $0), S_IFCHR).map { String(cString: $0) } }
    lazy var sessionInfoProvider: (PidKey) -> SessionInfo = { [unowned self] key in
        self.sessionLookup.info(key: key, cwd: self.cwdCache[key] ?? "") { processArgs(key.pid) }
    }

    init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        timebase = tb
    }

    private func ticksToNs(_ t: UInt64) -> UInt64 {
        t &* UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    func scan() -> ScanResult {
        let now = mach_absolute_time()
        let dtNs = prevTime == 0 ? 0 : ticksToNs(now - prevTime)
        prevTime = now

        var procs: [pid_t: RawProc] = [:]
        var newCPU: [PidKey: UInt64] = [:]
        for pid in listPids() where pid > 0 {
            var bsd = proc_bsdinfo()
            let r = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size))
            guard r == Int32(MemoryLayout<proc_bsdinfo>.size) else { continue }
            let path = pidPath(pid)
            let start = Date(timeIntervalSince1970: TimeInterval(bsd.pbi_start_tvsec))
            let key = PidKey(pid: pid, startSec: bsd.pbi_start_tvsec)
            var footprint: UInt64 = 0
            var cpu = 0.0
            if let ru = rusage(pid) {
                footprint = ru.ri_phys_footprint
                let ns = ticksToNs(ru.ri_user_time &+ ru.ri_system_time)
                newCPU[key] = ns
                if dtNs > 0, let prev = prevCPU[key], ns >= prev {
                    cpu = Double(ns - prev) / Double(dtNs) * 100
                }
            }
            let name = path.isEmpty ? cString(bsd.pbi_name) : (path as NSString).lastPathComponent
            procs[pid] = RawProc(pid: pid, ppid: pid_t(bsd.pbi_ppid), uid: bsd.pbi_uid, name: name, path: path,
                                 footprint: footprint, cpu: cpu, start: start, tty: bsd.e_tdev)
        }
        prevCPU = newCPU
        let liveKeys = Set(procs.values.map(\.key))
        argsCache = argsCache.filter { liveKeys.contains($0.key) }
        cwdCache = cwdCache.filter { liveKeys.contains($0.key) }
        vmOwnerCache = vmOwnerCache.filter { liveKeys.contains($0.key) }
        var result = group(procs)
        result.hasCPUSample = dtNs > 0
        return result
    }

    /// Turns a set of processes into the groups shown in the list. Split out from `scan()` so tests
    /// can feed in made-up processes.
    func group(_ procs: [pid_t: RawProc]) -> ScanResult {
        var children: [pid_t: [pid_t]] = [:]
        for p in procs.values { children[p.ppid, default: []].append(p.pid) }

        var assigned: [pid_t: String] = [:]   // pid -> group id
        var groups: [String: ProcGroup] = [:]

        func add(_ p: RawProc, to id: String) {
            assigned[p.pid] = id
            groups[id]!.memory += p.footprint
            groups[id]!.cpu += p.cpu
            groups[id]!.pids.append(p.pid)
            groups[id]!.pidStarts[p.pid] = p.startSec
        }
        func addSubtree(_ pid: pid_t, to id: String) {
            var stack = [pid]
            while let cur = stack.popLast() {
                guard let p = procs[cur], assigned[cur] == nil else { continue }
                add(p, to: id)
                stack.append(contentsOf: children[cur] ?? [])
            }
        }

        // 1. Claude Code sessions (+ every MCP server / tool they spawned).
        // Walk full ancestor chain (not just immediate ppid) and iterate sorted by PID: without this,
        // a nested `claude → zsh → claude` visited in hash-randomized dictionary order could create
        // a phantom 0-PID / 0-byte `.claudeSession` row after the outer session already claimed the subtree.
        let isClaudeCode: (RawProc) -> Bool = { [unowned self] in self.looksLikeClaudeCode($0) }
        func hasClaudeAncestor(_ p: RawProc) -> Bool {
            var cur = p
            var seen: Set<pid_t> = [cur.pid]
            while let parent = procs[cur.ppid], seen.insert(parent.pid).inserted {
                if isClaudeCode(parent) { return true }
                cur = parent
            }
            return false
        }
        for p in procs.values.sorted(by: { $0.pid < $1.pid }) where isClaudeCode(p) && p.pid != myPid {
            if assigned[p.pid] != nil || hasClaudeAncestor(p) { continue } // nested → belongs to parent session
            let id = "s\(p.pid)"
            let cwd = cwdCache[p.key] ?? cwdProvider(p.pid)
            cwdCache[p.key] = cwd
            let folder = cwd.isEmpty ? "Session \(p.pid)" : (cwd as NSString).lastPathComponent
            groups[id] = ProcGroup(id: id, kind: .claudeSession, name: folder, rootPid: p.pid, started: p.start, cwd: cwd)
            addSubtree(p.pid, to: id)
            // Desktop sessions run as Claude.app → disclaimer → claude; terminal ones have a shell as parent.
            groups[id]!.fromDesktop = (procs[p.ppid]?.path.contains("/Claude.app/") ?? false)
            if p.tty != UInt32.max, p.tty != 0, let dev = ttyNameProvider(p.tty) {
                groups[id]!.tty = dev
            }
            // MCP servers start with the session; anything started later is real work (a command, a Monitor, a build).
            let late = groups[id]!.pids.compactMap { procs[$0] }
                .filter { $0.pid != p.pid && $0.start.timeIntervalSince(p.start) > Config.sessionTaskGrace }
            if let task = late.max(by: { $0.start < $1.start }) { groups[id]!.runningTask = task.name }
            let info = sessionInfoProvider(p.key)
            groups[id]!.sessionTitle = info.title
            groups[id]!.lastActivity = info.lastActivity
            groups[id]!.transcriptBytes = info.transcriptBytes
        }

        // 2. Apps (everything inside one .app bundle) and macOS itself.
        groups["system"] = ProcGroup(id: "system", kind: .system, name: "macOS & system services")
        for p in procs.values where assigned[p.pid] == nil && p.pid != myPid {
            // Virtual machines live under /System but are started by apps (e.g. Claude's sandbox VM) and can hold GBs.
            if p.name.hasPrefix("com.apple.Virtualization.VirtualMachine") && p.uid >= 500 {
                let id = "vm\(p.pid)"
                let owner = vmOwner(p)
                groups[id] = ProcGroup(id: id, kind: .script, name: "Virtual machine" + (owner.isEmpty ? "" : " · \(owner)"),
                                       rootPid: p.pid, started: p.start)
                add(p, to: id)
                continue
            }
            if isSystem(p) { add(p, to: "system"); continue }
            // Match any non-system .app bundle, not just `/Applications/`: apps run from ~/Downloads,
            // Homebrew Caskroom, or Xcode DerivedData would otherwise fall into `.script` and be
            // killed with SIGTERM→SIGKILL instead of graceful NSRunningApplication.terminate().
            if let bundle = outerBundle(p.path) {
                if groups[bundle] == nil {
                    let display = ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
                    groups[bundle] = ProcGroup(id: bundle, kind: .app, name: display, bundlePath: bundle,
                                               bundleID: bundleID(bundle))
                }
                add(p, to: bundle)
            }
        }

        // 3. Loose processes: attach to the app that launched them (not terminals), else stand alone.
        let loose = procs.values.filter { assigned[$0.pid] == nil && $0.pid != myPid }
        for p in loose.sorted(by: { $0.pid < $1.pid }) where assigned[p.pid] == nil {
            if shellNames.contains(p.name) { add(p, to: "system"); continue }
            // climb to the top-most loose, non-shell ancestor
            var root = p
            while let parent = procs[root.ppid], assigned[parent.pid] == nil,
                  !shellNames.contains(parent.name), !isSystem(parent), parent.pid != 1 {
                root = parent
            }
            if let parent = procs[root.ppid], let gid = assigned[parent.pid],
               let g = groups[gid], g.kind == .app || g.kind == .claudeSession,
               !terminalApps.contains((g.bundlePath as NSString?)?.lastPathComponent ?? "") {
                addSubtree(root.pid, to: gid)
                continue
            }
            let id = "p\(root.pid)"
            let script = interpreters.contains(root.name) ? (argsCache[root.key] ?? scriptArg(root.pid)) : ""
            if interpreters.contains(root.name) { argsCache[root.key] = script }
            groups[id] = ProcGroup(id: id, kind: .script, name: describe(root), rootPid: root.pid,
                                   execPath: root.path.isEmpty ? nil : root.path,
                                   scriptIdentity: script.isEmpty ? nil : script, started: root.start)
            addSubtree(root.pid, to: id)
        }

        let liveKeys = Set(procs.values.map(\.key))
        sessionLookup.forget(except: liveKeys)
        nodeIsClaude = nodeIsClaude.filter { liveKeys.contains($0.key) }
        vmOwnerCache = vmOwnerCache.filter { liveKeys.contains($0.key) }
        var result = ScanResult()
        result.groups = groups.values.filter { $0.memory > 0 || $0.kind == .claudeSession }
        result.hogs = procs.values
            .filter { $0.cpu > Config.tipCPUHog && $0.pid != myPid && !isSystem($0) }
            .sorted { $0.cpu > $1.cpu }
            .prefix(3)
            .map { p in
                let owner = assigned[p.pid].flatMap { groups[$0] }
                let appOwner = owner?.kind == .app ? owner : nil
                let script = interpreters.contains(p.name) ? (argsCache[p.key] ?? scriptArg(p.pid)) : ""
                if interpreters.contains(p.name) { argsCache[p.key] = script }
                return Hog(pid: p.pid, startSec: p.startSec, name: appOwner?.name ?? describe(p), cpu: p.cpu,
                           bundlePath: appOwner?.bundlePath, bundleID: appOwner?.bundleID,
                           execPath: p.path, scriptIdentity: script)
            }
        result.claudeBinaries = procs.values.filter { looksLikeClaudeCode($0) }.count
        result.spotlightCPU = procs.values
            .filter { $0.name.hasPrefix("mds") || $0.name.hasPrefix("mdworker") || $0.name == "corespotlightd" }
            .reduce(0) { $0 + $1.cpu }
        return result
    }

    // MARK: helpers

    private var nodeIsClaude: [PidKey: Bool] = [:]

    /// Every way Claude Code runs: bundled with the desktop app (…/claude-code/…/claude), the native installer
    /// (~/.local/share/claude/versions/<version>), Homebrew, or npm (node …/@anthropic-ai/claude-code/cli.js).
    func looksLikeClaudeCode(_ p: RawProc) -> Bool {
        if let m = markerOverride { return p.path.contains(m) && p.name == "claude" }
        if p.name == "claude" && p.path.contains("claude") { return true }
        if p.path.contains("/.local/share/claude/versions/") { return true }
        if p.name == "node" {
            if let known = nodeIsClaude[p.key] { return known }
            let yes = argsProvider(p.pid).dropFirst().contains { $0.contains("claude-code/cli") }
            nodeIsClaude[p.key] = yes
            return yes
        }
        return false
    }

    private func isSystem(_ p: RawProc) -> Bool {
        if p.uid < 500 { return true }
        if p.path.isEmpty { return true }
        if p.path.contains("/Applications/") && !p.path.hasPrefix("/System/Library/") { return false }
        for prefix in ["/System/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/", "/private/", "/Library/Developer/CommandLineTools/"]
        where p.path.hasPrefix(prefix) {
            // /usr/local and homebrew-style user tools are not "macOS"
            if prefix == "/usr/" && (p.path.hasPrefix("/usr/local/")) { return false }
            return true
        }
        return false
    }

    private func describe(_ p: RawProc) -> String {
        guard interpreters.contains(p.name) else { return p.name }
        let script = argsCache[p.key] ?? scriptArg(p.pid)
        argsCache[p.key] = script
        return script.isEmpty ? p.name : "\(p.name) · \(script)"
    }

    private func scriptArg(_ pid: pid_t) -> String {
        let args = argsProvider(pid)
        guard args.count > 1 else { return "" }
        for a in args.dropFirst() where !a.hasPrefix("-") {
            let comps = (a as NSString).pathComponents.filter { $0 != "/" }
            if comps.count >= 2 { return comps.suffix(2).joined(separator: "/") }
            return a
        }
        return ""
    }

    private var vmOwnerCache: [PidKey: String] = [:]
    /// Best guess at which app a VM belongs to, from the disk images it has open.
    /// `-n -P` disables reverse DNS / port-name lookups (`-Fn` alone only selects field output), and the 2s
    /// timeout ensures a stalled network/FUSE mount cannot hang `lsof` and wedge the serial scan queue forever.
    private func vmOwner(_ proc: RawProc) -> String {
        if let c = vmOwnerCache[proc.key] { return c }
        var owner = ""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-n", "-P", "-w", "-Fn", "-p", "\(proc.pid)"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil {
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: killer)
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            killer.cancel()
            if out.contains("/Claude.app/") || out.contains("Application Support/Claude") { owner = "Claude sandbox" }
            else if out.contains("Docker") { owner = "Docker" }
            else if out.contains("UTM") { owner = "UTM" }
        }
        vmOwnerCache[proc.key] = owner
        return owner
    }

    /// Cached as `[String: String?]` (optional value) so bundles with no CFBundleIdentifier keep
    /// returning `nil` on subsequent scans rather than returning `""` and colliding in sets.
    func bundleID(_ bundle: String) -> String? {
        if let cached = bundleIDCache[bundle] { return cached }
        let id = Bundle(path: bundle)?.bundleIdentifier
        bundleIDCache[bundle] = id
        return id
    }
}

/// Verifies that `pid` is still the exact same process (matching kernel start timestamp and owned
/// by the current user). Used right before every `kill()` so a recycled PID cannot be signaled by mistake.
func processMatches(pid: pid_t, startSec: UInt64, expectedUid: uid_t = getuid()) -> Bool {
    guard pid > 1, startSec > 0 else { return false }
    var bsd = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return false }
    return bsd.pbi_uid == expectedUid && bsd.pbi_start_tvsec == startSec
}

// MARK: - libproc wrappers

func outerBundle(_ path: String) -> String? {
    guard let r = path.range(of: ".app/") else { return nil }
    return String(path[..<r.lowerBound]) + ".app"
}

private func listPids() -> [pid_t] {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(n) + 128)
    let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return Array(pids.prefix(Int(max(0, got))))
}

private func pidPath(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    return n > 0 ? String(cString: buf) : ""
}

private func rusage(_ pid: pid_t) -> rusage_info_v4? {
    var ru = rusage_info_v4()
    let r = withUnsafeMutablePointer(to: &ru) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    return r == 0 ? ru : nil
}

func pidCwd(_ pid: pid_t) -> String {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return "" }
    return cString(info.pvi_cdir.vip_path)
}

private func cString<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
        String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}

/// argv via KERN_PROCARGS2 (only works for our own user's processes, which is all we need).
func processArgs(_ pid: pid_t) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
    let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
    var i = 4
    while i < size && buf[i] != 0 { i += 1 }   // exec path
    while i < size && buf[i] == 0 { i += 1 }   // padding
    var args: [String] = []
    while args.count < Int(argc) && i < size {
        let start = i
        while i < size && buf[i] != 0 { i += 1 }
        args.append(String(decoding: buf[start..<i], as: UTF8.self))
        i += 1
    }
    return args
}
