import Foundation
import Testing
@testable import MacMonitor

/// Regression tests for the Phase 1 safety and correctness fixes.
struct SafetyTests {
    private let mb: UInt64 = 1_048_576
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func proc(_ pid: pid_t, parent: pid_t, _ path: String, mb m: UInt64 = 10, uid: uid_t = 501,
                      cpu: Double = 0, startedAfter secs: TimeInterval = 0) -> RawProc {
        RawProc(pid: pid, ppid: parent, uid: uid, name: (path as NSString).lastPathComponent, path: path,
                footprint: m * mb, cpu: cpu, start: t0.addingTimeInterval(secs))
    }

    /// Proves auto-pause starts disabled so the app never kills sessions on first launch before opt-in.
    @Test func autoPauseIsOffByDefault() {
        #expect(!Config.autoPauseOnByDefault)
    }

    /// Proves an older JSONL transcript `mtime` cannot make a session look idle before app launch
    /// or before the session started (e.g. right after reopening an old conversation with `--resume`),
    /// while normal idle duration still accrues once the app has observed the session running.
    @Test @MainActor func idleTimeNeverPredatesLaunchOrSessionStart() {
        let launched = t0
        let nowFirstScan = t0.addingTimeInterval(1)
        let oldTranscript = t0.addingTimeInterval(-3600)

        let idleOnLaunch = Monitor.computeIdleTime(
            now: nowFirstScan, launched: launched, started: t0.addingTimeInterval(-7200),
            lastBusy: nil, lastActivity: oldTranscript
        )
        #expect(abs(idleOnLaunch - 1) < 0.01)

        let later = t0.addingTimeInterval(3600)
        let idleJustReopened = Monitor.computeIdleTime(
            now: later.addingTimeInterval(5), launched: launched, started: later,
            lastBusy: nil, lastActivity: oldTranscript
        )
        #expect(abs(idleJustReopened - 5) < 0.01)

        let now2h = t0.addingTimeInterval(7200)
        let idleNormal = Monitor.computeIdleTime(
            now: now2h, launched: launched, started: t0.addingTimeInterval(3600),
            lastBusy: nil, lastActivity: now2h.addingTimeInterval(-1200)
        )
        #expect(abs(idleNormal - 1200) < 0.01)
    }

    /// Proves a nested `claude → zsh → claude` subtree collapses into one session instead of
    /// non-deterministically creating a phantom 0-PID / 0-byte `.claudeSession` row.
    @Test func nestedClaudeViaShellCreatesNoPhantomSession() {
        let s = ProcessScanner()
        s.cwdProvider = { _ in "/Users/test/repo" }
        s.sessionInfoProvider = { _ in SessionInfo() }
        let procs = [
            proc(10, parent: 1, "/Applications/Claude.app/Contents/Helpers/disclaimer"),
            proc(12, parent: 10, "/Users/test/Library/Application Support/Claude/claude-code/2.1/claude", mb: 200),
            proc(13, parent: 12, "/bin/zsh", mb: 5, startedAfter: 120),
            proc(14, parent: 13, "/Users/test/Library/Application Support/Claude/claude-code/2.1/claude", mb: 100, startedAfter: 121),
        ]
        let groups = s.group(Dictionary(uniqueKeysWithValues: procs.map { ($0.pid, $0) })).groups
        let sessions = groups.filter { $0.kind == .claudeSession }
        #expect(sessions.count == 1)
        #expect(sessions.first?.processCount == 3)
        #expect(sessions.first?.memory == 305 * mb)
    }

    /// Proves `.app` bundles launched from outside `/Applications/` (e.g. `~/Downloads`) are still
    /// classified as `.app` so they receive graceful Apple-Event quits instead of `.script` SIGKILLs.
    @Test func appOutsideApplicationsFolderIsGroupedAsApp() {
        let s = ProcessScanner()
        let procs = [
            proc(100, parent: 1, "/Users/test/Downloads/MyTool.app/Contents/MacOS/MyTool", mb: 120),
            proc(101, parent: 100, "/Users/test/Downloads/MyTool.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper", mb: 80),
        ]
        let groups = s.group(Dictionary(uniqueKeysWithValues: procs.map { ($0.pid, $0) })).groups
        let app = groups.first { $0.kind == .app }
        #expect(app?.name == "MyTool")
        #expect(app?.memory == 200 * mb)
        #expect(!groups.contains { $0.kind == .script })
    }

    /// Proves missing bundle IDs stay cached as `nil` rather than returning `""` on the second lookup.
    @Test func bundleIDCacheReturnsNilRepeatedlyForMissingBundle() {
        let s = ProcessScanner()
        let missing = "/nonexistent/Fake.app"
        #expect(s.bundleID(missing) == nil)
        #expect(s.bundleID(missing) == nil)
    }

    /// Proves a high-CPU GUI app process carries its owning `.app` bundle path on `Hog`, allowing
    /// the CPU-hog tip to quit it politely instead of sending raw SIGTERM → SIGKILL.
    @Test func cpuHogBelongingToAppCarriesBundlePath() {
        let s = ProcessScanner()
        let procs = [
            proc(200, parent: 1, "/Applications/Xcode.app/Contents/MacOS/Xcode", mb: 500, cpu: 85),
        ]
        let result = s.group(Dictionary(uniqueKeysWithValues: procs.map { ($0.pid, $0) }))
        #expect(result.hogs.count == 1)
        #expect(result.hogs.first?.bundlePath == "/Applications/Xcode.app")
        #expect(result.hogs.first?.name == "Xcode")
    }

    /// Proves JSONL line parsing ignores `"customTitle":"..."` inside assistant message text so
    /// conversation content cannot spoof the displayed session title.
    @Test func claudeTitleParserIgnoresMessageContentSpoofing() {
        let jsonl = """
        {"type":"custom-title","customTitle":"Real Title"}
        {"type":"assistant","message":{"content":"Here is code: \\"customTitle\\":\\"Spoofed Title\\""}}
        """
        let title = ClaudeSessionLookup.parseTitle(fromTail: Data(jsonl.utf8), dropFirstPartialLine: false)
        #expect(title == "Real Title")
    }

    /// Proves `--resume` / `--session-id` argument extraction rejects path traversal (`../`) and
    /// short/malformed strings while still accepting genuine UUID session IDs.
    @Test func claudeSessionIDRejectsPathTraversal() {
        #expect(ClaudeSessionLookup.extractSessionID(["claude", "--resume=../../../../../../../../etc/passwd123456"]) == nil)
        #expect(ClaudeSessionLookup.extractSessionID(["claude", "--resume", "too-short"]) == nil)
        let valid = "12345678-1234-1234-1234-1234567890ab"
        #expect(ClaudeSessionLookup.extractSessionID(["claude", "--resume=\(valid)"]) == valid)
    }

    /// Proves update-check release URLs are pinned to HTTPS on this GitHub repo (blocking `file://`,
    /// plaintext `http://`, and arbitrary third-party hosts before `NSWorkspace.shared.open`).
    @Test func releaseURLValidation() {
        #expect(Updates.isValidReleaseURL(URL(string: "https://github.com/ryan-helou/MacMemoryMonitor/releases/tag/v1.5.0")!))
        #expect(!Updates.isValidReleaseURL(URL(string: "file:///Applications/Calculator.app")!))
        #expect(!Updates.isValidReleaseURL(URL(string: "http://github.com/ryan-helou/MacMemoryMonitor/releases")!))
        #expect(!Updates.isValidReleaseURL(URL(string: "https://evil.example/ryan-helou/MacMemoryMonitor/releases")!))
    }

    /// Proves `CoreSimulator/Devices` and `Library/Caches` are kept read-only (never trashable)
    /// while remaining visible for disk-size reporting.
    @Test func diskReadOnlyFoldersExcludedFromTrash() {
        #expect(!Config.diskTrashableFolders.contains("Library/Developer/CoreSimulator/Devices"))
        #expect(!Config.diskTrashableFolders.contains("Library/Caches"))
        #expect(Config.diskReadOnlyFolders.contains("Library/Developer/CoreSimulator/Devices"))
        #expect(Config.diskReadOnlyFolders.contains("Library/Caches"))
    }

    /// Proves `processMatches` refuses PID <= 1, zero start timestamps, and mismatched start times
    /// so `terminate()` cannot signal a recycled PID belonging to a different process.
    @Test func processMatchesRejectsInvalidAndMismatchedStartTime() {
        #expect(!processMatches(pid: 1, startSec: 1))
        #expect(!processMatches(pid: getpid(), startSec: 0))
        #expect(!processMatches(pid: getpid(), startSec: 12345))
    }
}
