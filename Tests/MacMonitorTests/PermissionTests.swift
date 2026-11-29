import Foundation
import Testing
@testable import MacMonitor

struct PermissionTests {
    private func tempStoreURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("macmonitor-perm-tests-\(UUID().uuidString)")
            .appendingPathComponent("\(name).json")
    }

    @Test func targetKeysHandleAppsBundleIDChangesAndScripts() {
        let chrome = ProcGroup(id: "/Applications/Google Chrome.app", kind: .app, name: "Google Chrome",
                               bundlePath: "/Applications/Google Chrome.app", bundleID: "com.google.Chrome")
        let t1 = PermissionTarget.from(group: chrome)
        #expect(t1.key == "app:com.google.Chrome")
        #expect(!t1.isProtected)

        // App that changed bundle ID (e.g. Teams v1 -> v2) must produce a different key (fail closed).
        let teamsV1 = ProcGroup(id: "/Applications/Teams.app", kind: .app, name: "Microsoft Teams",
                                bundlePath: "/Applications/Teams.app", bundleID: "com.microsoft.teams")
        let teamsV2 = ProcGroup(id: "/Applications/Teams.app", kind: .app, name: "Microsoft Teams",
                                bundlePath: "/Applications/Teams.app", bundleID: "com.microsoft.teams2")
        #expect(PermissionTarget.from(group: teamsV1).key != PermissionTarget.from(group: teamsV2).key)

        // App without bundle ID falls back to bundle path.
        let unsigned = ProcGroup(id: "/Users/test/Downloads/Tool.app", kind: .app, name: "Tool",
                                 bundlePath: "/Users/test/Downloads/Tool.app", bundleID: nil)
        #expect(PermissionTarget.from(group: unsigned).key == "path:/Users/test/Downloads/Tool.app")

        // Claude session keys by project folder, distinct from Claude Desktop app.
        let session = ProcGroup(id: "s42", kind: .claudeSession, name: "shop-app", rootPid: 42, cwd: "/Users/test/dev/shop-app")
        let claudeApp = ProcGroup(id: "/Applications/Claude.app", kind: .app, name: "Claude",
                                  bundlePath: "/Applications/Claude.app", bundleID: "com.anthropic.claudefordesktop")
        #expect(PermissionTarget.from(group: session).key == "claude-cwd:/Users/test/dev/shop-app")
        #expect(PermissionTarget.from(group: session).key != PermissionTarget.from(group: claudeApp).key)

        // Two different Node scripts must not share the same permission key.
        let botA = ProcGroup(id: "p10", kind: .script, name: "node · bots/a.mjs", rootPid: 10,
                             execPath: "/opt/homebrew/bin/node", scriptIdentity: "bots/a.mjs")
        let botB = ProcGroup(id: "p11", kind: .script, name: "node · bots/b.mjs", rootPid: 11,
                             execPath: "/opt/homebrew/bin/node", scriptIdentity: "bots/b.mjs")
        #expect(PermissionTarget.from(group: botA).key != PermissionTarget.from(group: botB).key)
    }

    @Test func protectedTargetsAreAlwaysHardDenied() {
        let store = PermissionStore(fileURL: tempStoreURL("protected"), persist: false)
        let system = PermissionTarget.from(group: ProcGroup(id: "system", kind: .system, name: "macOS"))
        let vm = PermissionTarget.from(group: ProcGroup(id: "vm99", kind: .script, name: "VM", rootPid: 99))
        let selfApp = PermissionTarget.from(
            group: ProcGroup(id: "/Applications/Mac Memory Monitor.app", kind: .app, name: "Mac Memory Monitor",
                             bundlePath: "/Applications/Mac Memory Monitor.app", bundleID: "com.ryanhelou.macmonitor"),
            selfBundleID: "com.ryanhelou.macmonitor"
        )
        let pidOneHog = PermissionTarget.from(hog: Hog(pid: 1, startSec: 1, name: "launchd", cpu: 90))

        for target in [system, vm, selfApp, pidOneHog] {
            #expect(target.isProtected)
            #expect(!store.set(.always, for: target))
            #expect(store.policy(for: target) == .never)
            if case .deny = store.decision(for: target, action: .quit, source: .manual) {} else {
                Issue.record("Expected protected target \(target.key) to be denied")
            }
            if case .deny = store.decision(for: target, action: .quit, source: .automatic) {} else {
                Issue.record("Expected protected target \(target.key) to be denied automatically")
            }
        }
    }

    @Test func automaticActionsAreFailClosedAndForceQuitAlwaysConfirms() {
        let store = PermissionStore(fileURL: tempStoreURL("decisions"), persist: false)
        let app = PermissionTarget.from(group: ProcGroup(id: "/Applications/Slack.app", kind: .app, name: "Slack",
                                                         bundlePath: "/Applications/Slack.app", bundleID: "com.tinyspeck.slackmacgap"))

        // Undecided: automatic -> deny (fail-closed), manual -> ask.
        if case .deny = store.decision(for: app, action: .quit, source: .automatic) {} else {
            Issue.record("Undecided target must fail closed for automatic actions")
        }
        #expect(store.decision(for: app, action: .quit, source: .manual) == .ask)

        // Always: polite quit allowed automatically and manually, Force Quit STILL asks manually & denies automatically.
        #expect(store.set(.always, for: app))
        #expect(store.decision(for: app, action: .quit, source: .automatic) == .allow)
        #expect(store.decision(for: app, action: .quit, source: .manual) == .allow)
        #expect(store.decision(for: app, action: .forceQuit, source: .manual) == .ask)
        if case .deny = store.decision(for: app, action: .forceQuit, source: .automatic) {} else {
            Issue.record("Force Quit must never be allowed automatically")
        }

        // Never: denied for both manual and automatic.
        #expect(store.set(.never, for: app))
        if case .deny = store.decision(for: app, action: .quit, source: .manual) {} else {
            Issue.record("Never target must be denied manually")
        }
        if case .deny = store.decision(for: app, action: .quit, source: .automatic) {} else {
            Issue.record("Never target must be denied automatically")
        }
    }

    @Test func permissionStorePersistsAtomicallyAcrossReloads() {
        let url = tempStoreURL("persist")
        let target = PermissionTarget.from(group: ProcGroup(id: "/Applications/Spotify.app", kind: .app, name: "Spotify",
                                                            bundlePath: "/Applications/Spotify.app", bundleID: "com.spotify.client"))
        let store1 = PermissionStore(fileURL: url, persist: true)
        store1.set(.never, for: target)

        let store2 = PermissionStore(fileURL: url, persist: true)
        #expect(store2.policy(for: target) == .never)
        #expect(store2.allRules().count == 1)

        store2.setPolicy(.always, forKey: target.key)
        let store3 = PermissionStore(fileURL: url, persist: true)
        #expect(store3.policy(for: target) == .always)

        store3.remove(key: target.key)
        let store4 = PermissionStore(fileURL: url, persist: true)
        #expect(store4.policy(for: target) == nil)
        #expect(store4.allRules().isEmpty)
    }

    @Test @MainActor func monitorGatesManualActionsAndReconcilesExpendable() {
        let prevExpendable = UserDefaults.standard.object(forKey: "expendable")
        defer {
            if let prevExpendable { UserDefaults.standard.set(prevExpendable, forKey: "expendable") }
            else { UserDefaults.standard.removeObject(forKey: "expendable") }
        }
        let store = PermissionStore(fileURL: tempStoreURL("monitor"), persist: false)
        let m = Monitor(permissions: store)
        let slack = ProcGroup(id: "/Applications/Slack.app", kind: .app, name: "Slack",
                              bundlePath: "/Applications/Slack.app", bundleID: "com.tinyspeck.slackmacgap")

        // Undecided manual quit -> queues pending confirmation instead of executing immediately.
        m.quit(slack)
        #expect(m.pendingAction != nil)
        #expect(m.pendingAction?.action == .quit)

        // Choosing Never persists Never, clears pendingAction, sets banner, and blocks ⚡.
        m.confirmPendingNever()
        #expect(m.pendingAction == nil)
        #expect(m.permissionPolicy(for: slack) == .never)
        #expect(m.permissionBanner != nil)

        m.toggleExpendable(slack)
        #expect(!m.expendable.contains("com.tinyspeck.slackmacgap"))

        // Switching to Ask then toggling ⚡ on promotes to Always and adds to expendable.
        m.setPermission(nil, for: slack)
        m.toggleExpendable(slack)
        #expect(m.expendable.contains("com.tinyspeck.slackmacgap"))
        #expect(m.permissionPolicy(for: slack) == .always)

        // Switching back to Never in Settings removes it from expendable.
        m.setPermissionPolicy(.never, forKey: "app:com.tinyspeck.slackmacgap")
        #expect(!m.expendable.contains("com.tinyspeck.slackmacgap"))

        // Cleanup expendable key from UserDefaults so tests don't leave user prefs dirty.
        m.clearPermissions()
    }

    /// Proves two Claude sessions in the same project folder are both queued during a batch pause
    /// (not dropped by target-key deduplication) and that clicking Always drains both without re-prompting.
    @Test @MainActor func batchSessionsInSameFolderAreNotDroppedAndAlwaysDrainsAll() {
        let store = PermissionStore(fileURL: tempStoreURL("batch"), persist: false)
        let m = Monitor(permissions: store)
        let s1 = ProcGroup(id: "s101", kind: .claudeSession, name: "Session 1", rootPid: 101, cwd: "/Users/test/dev/shop-app")
        let s2 = ProcGroup(id: "s102", kind: .claudeSession, name: "Session 2", rootPid: 102, cwd: "/Users/test/dev/shop-app")

        m.endSession(s1)
        m.endSession(s2)
        #expect(m.pendingCount == 2)

        // Clicking Always saves Always for the folder and drains both queued sessions cleanly.
        m.confirmPendingAlways()
        #expect(m.pendingCount == 0)
        #expect(m.pendingAction == nil)
        #expect(m.permissionPolicy(for: s1) == .always)
    }

    /// Proves Monitor.init() prunes stale `expendable` (⚡) entries that lack an explicit `Always` rule
    /// in `permissions.json`, keeping the ⚡ UI strictly fail-closed on upgrade.
    @Test @MainActor func monitorInitPrunesExpendableWithoutAlwaysRule() {
        let prevExpendable = UserDefaults.standard.object(forKey: "expendable")
        defer {
            if let prevExpendable { UserDefaults.standard.set(prevExpendable, forKey: "expendable") }
            else { UserDefaults.standard.removeObject(forKey: "expendable") }
        }
        UserDefaults.standard.set(["com.spotify.client", "com.tinyspeck.slackmacgap"], forKey: "expendable")

        let store = PermissionStore(fileURL: tempStoreURL("upgrade"), persist: false)
        let slack = PermissionTarget.from(group: ProcGroup(id: "/Applications/Slack.app", kind: .app, name: "Slack",
                                                           bundlePath: "/Applications/Slack.app", bundleID: "com.tinyspeck.slackmacgap"))
        store.set(.always, for: slack)

        let m = Monitor(permissions: store)
        #expect(m.expendable.contains("com.tinyspeck.slackmacgap"))
        #expect(!m.expendable.contains("com.spotify.client"))
    }
}
