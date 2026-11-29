import Foundation

enum PermissionPolicy: String, Codable, CaseIterable {
    case always
    case never

    var title: String {
        switch self {
        case .always: "Always"
        case .never: "Never"
        }
    }
}

enum PermissionKind: String, Codable {
    case app
    case claudeProject
    case script
}

/// Stable identity for an actionable target (app, Claude project folder, or background script).
///
/// Keying rules intentionally avoid ephemeral PIDs and mutable display names:
/// - Apps key by `bundleID` (fallback: canonical `bundlePath`). If an app changes bundle ID
///   (e.g. Teams v1 → v2), it produces a new key and fails closed (prompts again) rather than
///   inheriting permissions by display name.
/// - Claude sessions key by canonical project folder (`claude-cwd:`) because session PIDs change
///   every run and users typically want per-repo protection independent of `Claude.app` itself.
/// - Interpreted scripts key by executable + script (`script:<exec>|<script>`) so allowing one
///   `node`/`python` script doesn't silently authorize stopping every process using that runtime.
/// - System services, VMs, PID <= 1, and this app itself are marked `isProtected` and hard-denied
///   before any persisted rule is consulted.
struct PermissionTarget: Equatable {
    let key: String
    let kind: PermissionKind
    let displayName: String
    let subtitle: String
    let bundleID: String?
    let bundlePath: String?
    let isProtected: Bool

    static func from(group g: ProcGroup, selfBundleID: String? = Bundle.main.bundleIdentifier) -> PermissionTarget {
        switch g.kind {
        case .system:
            return PermissionTarget(key: "protected:system", kind: .script, displayName: g.name,
                                    subtitle: "System process", bundleID: nil, bundlePath: nil, isProtected: true)
        case .claudeAll:
            // Synthetic aggregate row — permissions apply per project session, never to the parent row.
            return PermissionTarget(key: "protected:claude-all", kind: .claudeProject, displayName: g.name,
                                    subtitle: "All Claude sessions", bundleID: nil, bundlePath: nil, isProtected: true)
        case .app:
            if let id = g.bundleID, !id.isEmpty {
                let isSelf = (selfBundleID != nil && id == selfBundleID)
                return PermissionTarget(key: "app:\(id)", kind: .app, displayName: g.name,
                                        subtitle: id, bundleID: id, bundlePath: g.bundlePath, isProtected: isSelf)
            }
            // Unsigned or helper bundles without a CFBundleIdentifier fall back to their canonical .app path.
            if let path = g.bundlePath, !path.isEmpty {
                let norm = (path as NSString).standardizingPath
                return PermissionTarget(key: "path:\(norm)", kind: .app, displayName: g.name,
                                        subtitle: norm, bundleID: nil, bundlePath: norm, isProtected: false)
            }
            // Refuse to fall back to displayName: an app with neither bundle ID nor path cannot be safely identified.
            return PermissionTarget(key: "protected:app-unknown", kind: .app, displayName: g.name,
                                    subtitle: "Unidentified app", bundleID: nil, bundlePath: nil, isProtected: true)
        case .claudeSession:
            // Session PIDs are ephemeral and separate from Claude.app; keying by project directory lets a user
            // protect specific repos (Never) while allowing auto-pause on scratch folders (Always).
            let rawCwd = g.cwd ?? ""
            let norm = rawCwd.isEmpty ? "" : (rawCwd as NSString).standardizingPath
            if !norm.isEmpty {
                let folder = (norm as NSString).lastPathComponent
                let shortPath = norm.replacingOccurrences(of: NSHomeDirectory(), with: "~")
                return PermissionTarget(key: "claude-cwd:\(norm)", kind: .claudeProject,
                                        displayName: "Claude · \(folder)", subtitle: shortPath,
                                        bundleID: nil, bundlePath: nil, isProtected: false)
            }
            return PermissionTarget(key: "claude-cwd:unknown", kind: .claudeProject,
                                    displayName: "Claude · \(g.name)", subtitle: "Unknown folder",
                                    bundleID: nil, bundlePath: nil, isProtected: false)
        case .script:
            // Virtualization VMs are owned by host apps (stopping them directly can corrupt/break the host).
            if g.id.hasPrefix("vm") || g.rootPid <= 1 || g.rootPid == getpid() {
                return PermissionTarget(key: "protected:\(g.id)", kind: .script, displayName: g.name,
                                        subtitle: "Protected process", bundleID: nil, bundlePath: nil, isProtected: true)
            }
            if let exec = g.execPath, !exec.isEmpty {
                let normExec = (exec as NSString).standardizingPath
                if let script = g.scriptIdentity, !script.isEmpty {
                    // Scope interpreter rules to the specific script so "Always" for one Node/Python job
                    // does not grant permission to kill unrelated scripts running under the same binary.
                    return PermissionTarget(key: "script:\(normExec)|\(script)", kind: .script,
                                            displayName: g.name, subtitle: "\(normExec) · \(script)",
                                            bundleID: nil, bundlePath: nil, isProtected: false)
                }
                return PermissionTarget(key: "exec:\(normExec)", kind: .script,
                                        displayName: g.name, subtitle: normExec,
                                        bundleID: nil, bundlePath: nil, isProtected: false)
            }
            return PermissionTarget(key: "script-name:\(g.name)", kind: .script,
                                    displayName: g.name, subtitle: g.name,
                                    bundleID: nil, bundlePath: nil, isProtected: false)
        }
    }

    static func from(hog h: Hog, selfBundleID: String? = Bundle.main.bundleIdentifier) -> PermissionTarget {
        if h.pid <= 1 || h.pid == getpid() {
            return PermissionTarget(key: "protected:pid-\(h.pid)", kind: .script, displayName: h.name,
                                    subtitle: "Protected process", bundleID: nil, bundlePath: nil, isProtected: true)
        }
        if let id = h.bundleID, !id.isEmpty {
            let isSelf = (selfBundleID != nil && id == selfBundleID)
            return PermissionTarget(key: "app:\(id)", kind: .app, displayName: h.name,
                                    subtitle: id, bundleID: id, bundlePath: h.bundlePath, isProtected: isSelf)
        }
        if let path = h.bundlePath, !path.isEmpty {
            let norm = (path as NSString).standardizingPath
            return PermissionTarget(key: "path:\(norm)", kind: .app, displayName: h.name,
                                    subtitle: norm, bundleID: nil, bundlePath: norm, isProtected: false)
        }
        if !h.execPath.isEmpty {
            let normExec = (h.execPath as NSString).standardizingPath
            if !h.scriptIdentity.isEmpty {
                return PermissionTarget(key: "script:\(normExec)|\(h.scriptIdentity)", kind: .script,
                                        displayName: h.name, subtitle: "\(normExec) · \(h.scriptIdentity)",
                                        bundleID: nil, bundlePath: nil, isProtected: false)
            }
            return PermissionTarget(key: "exec:\(normExec)", kind: .script,
                                    displayName: h.name, subtitle: normExec,
                                    bundleID: nil, bundlePath: nil, isProtected: false)
        }
        return PermissionTarget(key: "script-name:\(h.name)", kind: .script,
                                displayName: h.name, subtitle: h.name,
                                bundleID: nil, bundlePath: nil, isProtected: false)
    }
}

struct PermissionRule: Codable, Identifiable, Equatable {
    var id: String { key }
    let key: String
    var policy: PermissionPolicy
    let kind: PermissionKind
    var displayName: String
    var subtitle: String
    var bundleID: String?
    var bundlePath: String?
    var updatedAt: Date
}

enum ActionKind: String {
    case quit
    case forceQuit
    case relaunch
    case pauseSession
    case stopProcess

    var title: String {
        switch self {
        case .quit: "Quit"
        case .forceQuit: "Force Quit"
        case .relaunch: "Relaunch"
        case .pauseSession: "Pause"
        case .stopProcess: "Stop"
        }
    }

    var icon: String {
        switch self {
        case .quit: "xmark.circle.fill"
        case .forceQuit: "exclamationmark.octagon.fill"
        case .relaunch: "arrow.clockwise"
        case .pauseSession: "pause.circle.fill"
        case .stopProcess: "stop.circle.fill"
        }
    }

    /// Force Quit immediately kills without saving; an `Always` rule for polite Quit must never skip confirmation.
    var alwaysRequiresConfirmation: Bool { self == .forceQuit }
}

enum ActionSource {
    case manual
    case automatic
}

enum GateDecision: Equatable {
    case allow
    case ask
    case deny(String)
}

struct PendingAction: Identifiable {
    let id = UUID()
    let target: PermissionTarget
    /// Per-instance identifier (e.g. `ProcGroup.id`) used to deduplicate identical clicks without
    /// dropping distinct sessions that share the same `PermissionTarget.key` (e.g. two sessions in one folder).
    let dedupKey: String
    let action: ActionKind
    let summary: String
    let detail: String?
    let execute: @MainActor () -> Void
}

/// Persisted allow/deny permission rules (`Always` / `Never`).
/// Stored in `Application Support/MacMemoryMonitor/permissions.json` rather than `UserDefaults`
/// so rules are human-readable, atomically written, and preserved when the user clicks "Reset to defaults".
final class PermissionStore {
    private struct Saved: Codable {
        var version: Int = 1
        var rules: [PermissionRule]
    }

    private let file: URL
    private let persist: Bool
    private var rulesByKey: [String: PermissionRule] = [:]

    static var defaultFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacMemoryMonitor")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("permissions.json")
    }

    init(fileURL: URL? = nil, persist: Bool = true) {
        self.file = fileURL ?? Self.defaultFileURL
        self.persist = persist
        if persist, let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode(Saved.self, from: data) {
            for r in decoded.rules { rulesByKey[r.key] = r }
        }
    }

    func policy(for target: PermissionTarget) -> PermissionPolicy? {
        if target.isProtected { return .never }
        return rulesByKey[target.key]?.policy
    }

    func policy(forKey key: String) -> PermissionPolicy? {
        rulesByKey[key]?.policy
    }

    func allRules() -> [PermissionRule] {
        rulesByKey.values.sorted {
            if $0.policy != $1.policy { return $0.policy == .never }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// Evaluates whether an action should proceed, prompt the user, or be blocked.
    ///
    /// Decision matrix:
    /// - `isProtected` or `.never`: always `.deny` (hard-deny layer cannot be overridden by rules).
    /// - `.always`: `.allow` for normal actions, EXCEPT `Force Quit` (`alwaysRequiresConfirmation`),
    ///   which still asks manually and is denied automatically — saving "Always" for polite Quit
    ///   must never silently authorize an immediate data-losing kill.
    /// - Undecided (`nil`): **fail-closed** for `.automatic` (returns `.deny` instead of popping a
    ///   focus-stealing modal while the user is typing in another app); returns `.ask` for `.manual`
    ///   so the popover can prompt OK / Always / Never.
    func decision(for target: PermissionTarget, action: ActionKind, source: ActionSource) -> GateDecision {
        if target.isProtected {
            return .deny("\(target.displayName) is protected and can't be stopped.")
        }
        switch rulesByKey[target.key]?.policy {
        case .never:
            return .deny("\(target.displayName) is set to Never in Settings → Permissions.")
        case .always:
            if action.alwaysRequiresConfirmation {
                return source == .automatic
                    ? .deny("Force Quit is never allowed automatically.")
                    : .ask
            }
            return .allow
        case nil:
            switch source {
            case .automatic:
                return .deny("\(target.displayName) has no Always rule (automatic actions are fail-closed).")
            case .manual:
                return .ask
            }
        }
    }

    @discardableResult
    func set(_ policy: PermissionPolicy, for target: PermissionTarget, now: Date = Date()) -> Bool {
        guard !target.isProtected else { return false }
        rulesByKey[target.key] = PermissionRule(
            key: target.key,
            policy: policy,
            kind: target.kind,
            displayName: target.displayName,
            subtitle: target.subtitle,
            bundleID: target.bundleID,
            bundlePath: target.bundlePath,
            updatedAt: now
        )
        save()
        return true
    }

    func setPolicy(_ policy: PermissionPolicy, forKey key: String, now: Date = Date()) {
        guard var rule = rulesByKey[key] else { return }
        rule.policy = policy
        rule.updatedAt = now
        rulesByKey[key] = rule
        save()
    }

    func remove(key: String) {
        guard rulesByKey.removeValue(forKey: key) != nil else { return }
        save()
    }

    func clearAll() {
        rulesByKey.removeAll()
        save()
    }

    private func save() {
        guard persist else { return }
        let dir = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(Saved(version: 1, rules: allRules())) {
            try? data.write(to: file, options: .atomic)
        }
    }
}
