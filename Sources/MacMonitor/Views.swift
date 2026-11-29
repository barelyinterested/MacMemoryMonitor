import AppKit
import SwiftUI

extension MemorySnapshot.Health {
    var color: Color {
        switch self { case .healthy: .green; case .strained: .orange; case .critical: .red }
    }
    var title: String {
        switch self { case .healthy: "Running smoothly"; case .strained: "Under strain"; case .critical: "Out of memory — lagging" }
    }
}

struct PopoverView: View {
    @EnvironmentObject var m: Monitor
    @State private var screen: Screen = {
        switch CommandLine.arguments.first(where: { $0.hasPrefix("--screen=") })?.dropFirst(9) {
        case "history": .history
        case "disk": .disk
        case "settings": .settings
        case "tips": .tips
        default: .main
        }
    }()
    @State private var showAll = false

    private let shortList = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !m.onboarded && !Demo.on && !CommandLine.arguments.contains(where: { $0.hasPrefix("--screen=") }) {
                OnboardingView()
            } else if let pending = m.pendingAction {
                PermissionPromptView(pending: pending, remaining: m.pendingCount)
            } else if screen == .settings {
                SettingsView(close: { screen = .main })
            } else if screen == .history {
                HistoryView(close: { screen = .main })
            } else if screen == .tips {
                VStack(alignment: .leading, spacing: 10) {
                    ScreenHeader(title: "Tips", close: { screen = .main })
                    permissionBannerView
                    ScrollView {
                        VStack(spacing: 8) { ForEach(m.tips) { TipCard(tip: $0) } }
                    }
                    .frame(maxHeight: 430)
                }
            } else if screen == .disk {
                DiskView(close: { screen = .main })
            } else {
                HeaderView(go: { screen = $0 })
                permissionBannerView
                if let first = m.tips.first {
                    TipCard(tip: first)
                    if m.tips.count > 1 {
                        Button { screen = .tips } label: {
                            Label("\(m.tips.count - 1) more tip\(m.tips.count == 2 ? "" : "s")", systemImage: "chevron.right")
                                .labelStyle(TrailingIcon())
                        }
                        .buttonStyle(.link).font(.caption)
                    }
                }
                list
            }
        }
        .padding(16)
        .frame(width: 380)
        .background(Demo.on ? Color(nsColor: .windowBackgroundColor) : .clear)
    }

    @ViewBuilder private var permissionBannerView: some View {
        if let msg = m.permissionBanner {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text(msg).font(.caption).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Settings") { m.permissionBanner = nil; screen = .settings }
                    .buttonStyle(.link).font(.caption)
                Button { m.permissionBanner = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).font(.caption2).foregroundStyle(.secondary)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
        }
    }

    @ViewBuilder private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Using the most memory").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            let rows = showAll ? m.rows : Array(m.rows.filter { $0.kind != .system }.prefix(shortList))
            if showAll {
                ScrollView { LazyVStack(spacing: 1) { ForEach(rows) { GroupRow(group: $0) } } }.frame(height: 300)
            } else {
                VStack(spacing: 1) { ForEach(rows) { GroupRow(group: $0) } }
            }
            if m.rows.count > shortList {
                Button(showAll ? "Show less" : "Show all \(m.rows.count)") {
                    withAnimation(.easeOut(duration: 0.15)) { showAll.toggle() }
                }
                .buttonStyle(.link).font(.caption)
            }
            Text("Hover a row to quit, restart or pause it.").font(.caption2).foregroundStyle(.tertiary)
        }
    }
}

// MARK: - Header

struct HeaderView: View {
    @EnvironmentObject var m: Monitor
    let go: (Screen) -> Void

    var body: some View {
        let s = m.mem
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text("\(s.pressurePercent)%")
                    .font(.system(size: 34, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(s.health.color)
                    .help("Memory pressure: how hard macOS is working to find free memory")
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.health.title).font(.headline)
                    Text(subtitle(s)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 10) {
                    IconButton(icon: "clock.arrow.circlepath", label: "History") { go(.history) }
                    IconButton(icon: "internaldrive", label: "Disk") { go(.disk) }
                    IconButton(icon: "gearshape", label: "Settings") { go(.settings) }
                }
                .font(.title3)
            }
            MemoryBar(s: s).frame(height: 8)
                .help("Apps \(fmtBytes(s.app)) · System \(fmtBytes(s.wired)) · Compressed \(fmtBytes(s.compressed)) of \(fmtBytes(s.total))")
        }
    }

    private func subtitle(_ s: MemorySnapshot) -> String {
        var parts = ["\(fmtBytes(s.used)) of \(fmtBytes(s.total)) used"]
        if Double(s.swapUsed) > Config.tipSwapUsed { parts.append("\(fmtBytes(s.swapUsed)) on disk") }
        if s.cpuUsage > 70 { parts.append("CPU \(Int(s.cpuUsage))%") }
        return parts.joined(separator: " · ")
    }
}

struct MemoryBar: View {
    let s: MemorySnapshot
    var body: some View {
        GeometryReader { geo in
            let total = max(Double(s.total), 1)
            let used = min(1, Double(s.used) / total)
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(s.health.color.gradient).frame(width: geo.size.width * used)
            }
        }
    }
}

// MARK: - Tips

struct TipCard: View {
    let tip: Tip
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: tip.icon).foregroundStyle(.orange).frame(width: 16).padding(.top, 1)
            Text(tip.text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let title = tip.actionTitle, let action = tip.action {
                if tip.confirm { ConfirmButton(title: title, action: action) }
                else { Button(title, action: action).controlSize(.small) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.09)))
    }
}

// MARK: - Rows

struct GroupRow: View {
    @EnvironmentObject var m: Monitor
    let group: ProcGroup
    var indent = false
    @State private var expanded = false
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 8) {
                GroupIcon(group: group).frame(width: 22, height: 22).help(helpText)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(group.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        if canConfigurePermission, let policy = m.permissionPolicy(for: group) {
                            Image(systemName: policy == .never ? "hand.raised.fill" : "checkmark.shield.fill")
                                .font(.caption2)
                                .foregroundStyle(policy == .never ? .orange : .green)
                                .help(policy == .never
                                      ? "Protected (Never) — change in Settings → Permissions"
                                      : "Always allowed — change in Settings → Permissions")
                        }
                    }
                    Text(group.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if group.kind == .claudeAll {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                // On hover the buttons take the memory number's place, so the name never gets squeezed.
                ZStack(alignment: .trailing) {
                    Text(fmtBytes(group.memory))
                        .font(.callout.monospacedDigit().weight(.semibold))
                        .foregroundStyle(memColor)
                        .opacity(hovering && hasActions ? 0 : 1)
                    if hovering { actions }
                }
                .frame(minWidth: 92, alignment: .trailing)
            }
            .padding(.vertical, 5).padding(.horizontal, 6)
            .padding(.leading, indent ? 22 : 0)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.primary.opacity(0.06) : .clear))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture { if group.kind == .claudeAll { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } }
            .contextMenu { rowContextMenu }

            if group.kind == .claudeAll && expanded {
                ForEach(group.children) { GroupRow(group: $0, indent: true) }
            }
        }
    }

    private var memColor: Color {
        let m = Double(group.memory)
        return m >= Config.rowAlarmMemory ? .red : m >= Config.rowWarnMemory ? .orange : .primary
    }

    private var helpText: String {
        switch group.kind {
        case .claudeSession: return group.cwd ?? group.name
        case .script: return "PID \(group.rootPid)"
        case .app: return Config.explanations[group.bundleID ?? ""] ?? group.bundlePath ?? group.name
        default: return ""
        }
    }

    private var hasActions: Bool {
        switch group.kind {
        case .app: return m.canQuit(group)
        case .claudeSession, .script: return true
        default: return false
        }
    }

    private var canConfigurePermission: Bool {
        switch group.kind {
        case .app: return m.canQuit(group) && !PermissionTarget.from(group: group).isProtected
        case .claudeSession: return true
        case .script: return !group.id.hasPrefix("vm") && !PermissionTarget.from(group: group).isProtected
        default: return false
        }
    }

    @ViewBuilder private var rowContextMenu: some View {
        if canConfigurePermission {
            let current = m.permissionPolicy(for: group)
            if group.kind == .app && m.canQuit(group) {
                Button("Force Quit…") { m.forceQuit(group) }
                Divider()
            }
            Button(current == .never ? "✓ Never allow (protected)" : "Never allow (protect)") {
                m.setPermission(.never, for: group)
            }
            Button(current == .always ? "✓ Always allow" : "Always allow") {
                m.setPermission(.always, for: group)
            }
            if current != nil {
                Button("Ask each time") { m.setPermission(nil, for: group) }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 10) {
            switch group.kind {
            case .app where m.canQuit(group):
                let marked = m.expendable.contains(group.bundleID ?? "-")
                IconButton(icon: marked ? "bolt.fill" : "bolt", label: marked ? "Auto-quit on" : "Auto-quit",
                           tint: marked ? .yellow : .secondary) { m.toggleExpendable(group) }
                IconButton(icon: "arrow.clockwise", label: "Relaunch") { m.relaunch(group) }
                IconButton(icon: "xmark.circle.fill", label: "Quit") { m.quit(group) }
                    .contextMenu { Button("Force Quit…") { m.forceQuit(group) } }
            case .claudeSession:
                Button("Pause") { m.endSession(group) }
                    .controlSize(.small).buttonStyle(.bordered)
                    .help("Stops this session to free its memory. The conversation stays saved — reopen it from the Claude sidebar to pick up where you left off.")
            case .script where group.id.hasPrefix("vm"):
                IconButton(icon: "info.circle", label: "Can't stop") {}
                    .help("A virtual machine started by an app. Quit or idle that app's feature to free it — stopping it directly can break the app.")
            case .script:
                Button("Stop") { m.killScript(group) }
                    .controlSize(.small).buttonStyle(.bordered)
            default:
                EmptyView()
            }
        }
    }
}

struct GroupIcon: View {
    let group: ProcGroup
    var body: some View {
        switch group.kind {
        case .app:
            if let p = group.bundlePath { Image(nsImage: IconCache.icon(p)).resizable() }
        case .claudeAll:
            Image(systemName: "sparkles").foregroundStyle(.orange).font(.title3)
        case .claudeSession:
            Image(systemName: "terminal").foregroundStyle(.secondary)
        case .script:
            Image(systemName: "gearshape.2").foregroundStyle(.secondary)
        case .system:
            Image(systemName: "apple.logo").foregroundStyle(.secondary).font(.title3)
        }
    }
}

@MainActor
enum IconCache {
    private static var cache: [String: NSImage] = [:]
    static func icon(_ path: String) -> NSImage {
        if let i = cache[path] { return i }
        let i = NSWorkspace.shared.icon(forFile: path)
        i.size = NSSize(width: 44, height: 44)
        cache[path] = i
        return i
    }
}

/// Inline permission confirmation card (OK / Always / Never / Cancel) inside the popover.
/// Rendered inline instead of a modal `NSAlert` so it never steals focus from other apps and
/// doesn't conflict with the popover's `outsideClick` dismissal monitor.
struct PermissionPromptView: View {
    @EnvironmentObject var m: Monitor
    let pending: PendingAction
    let remaining: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: pending.action.icon)
                    .font(.title2)
                    .foregroundStyle(pending.action == .forceQuit ? .red : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pending.summary).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(pending.target.subtitle)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if remaining > 1 {
                    Text("1 of \(remaining)").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let detail = pending.detail {
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 8) {
                Button("Cancel") { m.cancelPending() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Never") { m.confirmPendingNever() }
                    .help("Save a Never rule for this target — blocks manual and automatic actions until removed in Settings.")
                if !pending.action.alwaysRequiresConfirmation {
                    Button("Always") { m.confirmPendingAlways() }
                        .help("Save an Always rule for this target and run now.")
                }
                // Intentionally no `.defaultAction` shortcut so pressing Return can't accidentally confirm a quit/kill.
                Button("OK") { m.confirmPendingOnce() }
                    .buttonStyle(.borderedProminent)
                    .tint(pending.action == .forceQuit ? .red : nil)
            }
            .controlSize(.small)
        }
        .padding(4)
    }
}

/// Destructive actions need a second click within 3 seconds — no modal dialogs stealing focus.
struct ConfirmButton: View {
    let title: String
    let action: () -> Void
    @State private var armed = false

    var body: some View {
        Button(armed ? "Sure?" : title) {
            if armed { armed = false; action() } else {
                armed = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { armed = false }
            }
        }
        .controlSize(.small)
        .tint(armed ? .red : nil)
        .buttonStyle(.bordered)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var m: Monitor
    let close: () -> Void

    @AppStorage("stepAwayMinutes") private var stepAwayMinutes = 15.0
    @AppStorage("claudeRestartAboveGB") private var restartAboveGB = 1.5
    @AppStorage("alertEveryMinutes") private var alertEveryMinutes = 15.0
    @AppStorage("lagSensitivity") private var lagSensitivity = 1
    @AppStorage("updateSpeed") private var updateSpeed = 1
    @AppStorage("hideBelowMB") private var hideBelowMB = 15.0
    @AppStorage("unusedAppHours") private var unusedAppHours = 3.0
    @State private var showAdvanced = false
    @State private var showTips = false
    @State private var disabledTips = Prefs.disabledTips

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScreenHeader(title: "Settings", close: close)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    section("Automatic help") {
                        setting("Pause unused Claude sessions", "Fail-closed: only pauses project folders set to Always in Permissions. Sessions running something are never paused.",
                                isOn: $m.autoPauseEnabled) {
                            HStack(spacing: 6) {
                                Picker("", selection: $m.smartPause) {
                                    Text("After").tag(false)
                                    Text("Only when memory is tight").tag(true)
                                }
                                .labelsHidden().frame(width: m.smartPause ? 210 : 80)
                                if !m.smartPause {
                                    Picker("", selection: $m.autoPauseMinutes) {
                                        ForEach(Config.autoPauseChoices, id: \.self) { Text("\($0) min").tag($0) }
                                    }
                                    .labelsHidden().frame(width: 100)
                                }
                            }
                            Stepper("Always keep my \(m.keepRecentSessions) newest", value: $m.keepRecentSessions, in: 0...5)
                            Toggle("Include sessions in a terminal (it tells you how to resume in that tab)", isOn: $m.pauseTerminalSessions)
                                .toggleStyle(.checkbox)
                        }
                        setting("Restart Claude when I step away", "Fail-closed: requires Claude to be set to Always in Permissions. Sessions stay in the sidebar.",
                                isOn: $m.nightlyClaudeRestart) {
                            HStack(spacing: 6) {
                                Text("After")
                                Picker("", selection: $stepAwayMinutes) { ForEach([10.0, 15, 30, 60], id: \.self) { Text("\(Int($0)) min").tag($0) } }
                                    .labelsHidden().frame(width: 100)
                                Text("away, once it's over")
                                Picker("", selection: $restartAboveGB) { ForEach([1.0, 1.5, 2, 3], id: \.self) { Text(String(format: "%g GB", $0)).tag($0) } }
                                    .labelsHidden().frame(width: 100)
                            }
                        }
                        setting("Free memory automatically", "When memory is critical, quits your ⚡ apps (must be Always in Permissions), biggest first.",
                                isOn: $m.guardEnabled) {
                            if m.expendable.isEmpty {
                                Text("No ⚡ apps yet — hover an app in the list and click ⚡.").foregroundStyle(.secondary)
                            } else {
                                FlowChips(items: m.expendable.sorted().map { ($0, appName($0)) }) { id in m.expendable.remove(id) }
                            }
                        }
                        setting("Warn me when memory runs out", nil, isOn: $m.alertsEnabled) {
                            HStack(spacing: 6) {
                                Text("At most every")
                                Picker("", selection: $alertEveryMinutes) { ForEach([15.0, 30, 60, 120], id: \.self) { Text("\(Int($0)) min").tag($0) } }
                                    .labelsHidden().frame(width: 100)
                            }
                        }
                    }

                    section("Permissions") {
                        Text("Automatic actions only act on targets set to Always. Manual actions ask OK / Always / Never unless a rule is saved.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if m.permissionRules.isEmpty {
                            Text("No saved rules yet. Click Quit, Pause, or Stop on a row — or right-click a row — to set Always or Never.")
                                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(m.permissionRules) { rule in
                                    HStack(spacing: 8) {
                                        permissionIcon(rule).frame(width: 18, height: 18)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(rule.displayName).font(.callout).lineLimit(1).truncationMode(.middle)
                                            Text(rule.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer(minLength: 4)
                                        Picker("", selection: Binding(
                                            get: { rule.policy },
                                            set: { m.setPermissionPolicy($0, forKey: rule.key) }
                                        )) {
                                            Text("Always").tag(PermissionPolicy.always)
                                            Text("Never").tag(PermissionPolicy.never)
                                        }
                                        .labelsHidden().controlSize(.small).frame(width: 82)
                                        Button { m.removePermission(key: rule.key) } label: {
                                            Image(systemName: "xmark.circle.fill")
                                        }
                                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove rule (ask each time)")
                                    }
                                }
                                HStack {
                                    Spacer()
                                    ConfirmButton(title: "Clear all rules") { m.clearPermissions() }
                                }
                            }
                        }
                    }

                    section("General") {
                        setting("Open at login", nil, isOn: Binding(get: { m.launchAtLogin }, set: { m.launchAtLogin = $0 })) { EmptyView() }
                        row("Menu bar shows") {
                            Picker("", selection: $m.menuBarStyle) {
                                Text("Pressure %").tag("percent")
                                Text("Memory free").tag("free")
                                Text("Lag (disk reads)").tag("lag")
                                Text("Dot only").tag("dot")
                            }
                            .labelsHidden().frame(width: 150)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            row("Check for updates") {
                                Picker("", selection: $m.updateCheckDays) {
                                    Text("Never").tag(0)
                                    Text("Daily").tag(1)
                                    Text("Weekly").tag(7)
                                }
                                .labelsHidden().frame(width: 100)
                                Button("Now") { m.checkForUpdates(manual: true) }
                            }
                            Text(m.updateStatus ?? (m.updateCheckDays == 0 ? "Never = the app never goes online on its own." : "Only asks GitHub for the latest version number."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    section("More") {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        VStack(alignment: .leading, spacing: 12) {
                            choice("Lag sensitivity", "How quickly the icon turns orange or red.", $lagSensitivity, ["Relaxed", "Normal", "Sensitive"])
                            choice("Update speed", "How often apps are re-measured while the panel is closed.", $updateSpeed, ["Battery saver", "Normal", "Fast"])
                            row("Hide items smaller than") {
                                Picker("", selection: $hideBelowMB) { ForEach([15.0, 50, 100, 250], id: \.self) { Text("\(Int($0)) MB").tag($0) } }
                                    .labelsHidden().frame(width: 100)
                            }
                            row("Suggest quitting apps unused for") {
                                Picker("", selection: $unusedAppHours) {
                                    Text("Never").tag(0.0)
                                    ForEach([1.0, 3, 6], id: \.self) { Text("\(Int($0)) h").tag($0) }
                                }
                                .labelsHidden().frame(width: 100)
                            }
                        }
                        .padding(.top, 8)
                    } label: { Text("Advanced").font(.callout) }

                    DisclosureGroup(isExpanded: $showTips) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Prefs.tipKinds, id: \.id) { kind in
                                Toggle(kind.name, isOn: Binding(
                                    get: { !disabledTips.contains(kind.id) },
                                    set: { on in
                                        if on { disabledTips.remove(kind.id) } else { disabledTips.insert(kind.id) }
                                        UserDefaults.standard.set(Array(disabledTips), forKey: "disabledTips")
                                        m.settingsChanged()
                                    }))
                                .toggleStyle(.checkbox)
                            }
                        }
                        .padding(.top, 8)
                    } label: { Text("Tips to show").font(.callout) }
                    }

                    if !m.actionLog.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Recent actions").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(m.actionLog, id: \.self) { Text($0).font(.caption.monospaced()).foregroundStyle(.secondary) }
                        }
                    }
                }
                .padding(.trailing, 6)
            }
            .frame(maxHeight: 470)
            Divider()
            HStack {
                Button("Copy diagnostics") { m.copyDiagnostics() }
                    .help("Copies a short report (no personal names) to paste into a bug report on GitHub")
                ConfirmButton(title: "Reset to defaults") {
                    m.resetSettings(); disabledTips = []
                    stepAwayMinutes = 15; restartAboveGB = 1.5; alertEveryMinutes = 15
                    lagSensitivity = 1; updateSpeed = 1; hideBelowMB = 15; unusedAppHours = 3
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.help("Quit Mac Memory Monitor")
            }
            .controlSize(.small)
        }
        .onChange(of: hideBelowMB) { m.settingsChanged() }
        .onChange(of: lagSensitivity) { m.settingsChanged() }
        .onChange(of: unusedAppHours) { m.settingsChanged() }
    }

    private func appName(_ id: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    @ViewBuilder private func permissionIcon(_ rule: PermissionRule) -> some View {
        switch rule.kind {
        case .app:
            if let path = rule.bundlePath {
                Image(nsImage: IconCache.icon(path)).resizable()
            } else {
                Image(systemName: "app").foregroundStyle(.secondary)
            }
        case .claudeProject:
            Image(systemName: "terminal").foregroundStyle(.secondary)
        case .script:
            Image(systemName: "gearshape.2").foregroundStyle(.secondary)
        }
    }

    /// A titled group drawn as a rounded card, like System Settings.
    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 12) { content() }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
        }
    }

    private func row<C: View>(_ title: String, @ViewBuilder _ control: () -> C) -> some View {
        HStack { Text(title).font(.callout); Spacer(); control() }.controlSize(.small)
    }

    private func choice(_ title: String, _ detail: String, _ value: Binding<Int>, _ names: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout)
            Picker("", selection: value) { ForEach(names.indices, id: \.self) { Text(names[$0]).tag($0) } }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// A switch, plus its extra options shown underneath only while it's on.
    private func setting<Extra: View>(_ title: String, _ detail: String?, isOn: Binding<Bool>,
                                      @ViewBuilder extra: () -> Extra) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer()
                Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            if isOn.wrappedValue {
                VStack(alignment: .leading, spacing: 6) { extra() }
                    .font(.caption).controlSize(.small)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
            }
        }
    }
}

/// Removable app chips for the ⚡ list.
struct FlowChips: View {
    let items: [(String, String)]
    let remove: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(items, id: \.0) { id, name in
                HStack(spacing: 4) {
                    Image(systemName: "bolt.fill").foregroundStyle(.yellow)
                    Text(name)
                    Button { remove(id) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove \(name)")
                }
            }
        }
    }
}

enum Screen { case main, history, disk, settings, tips }

struct TrailingIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.title; configuration.icon.imageScale(.small) }
    }
}

struct ScreenHeader: View {
    let title: String; let close: () -> Void
    var body: some View {
        HStack {
            Button(action: close) { Label("Back", systemImage: "chevron.left") }.buttonStyle(.borderless)
            Spacer(); Text(title).font(.headline); Spacer()
            Color.clear.frame(width: 50, height: 1)
        }
    }
}

// MARK: - History

struct HistoryView: View {
    @EnvironmentObject var m: Monitor
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScreenHeader(title: "Last 24 hours", close: close)
            let pts = m.history.points
            if pts.count < 2 {
                Text("Collecting — the graph fills in over the next hour.").font(.callout).foregroundStyle(.secondary)
            } else {
                HistoryChart(points: pts).frame(height: 110)
                HStack {
                    Text(pts.first!.t, style: .time); Spacer(); Text("now")
                }.font(.caption2).foregroundStyle(.secondary)
            }
            Text("What happened (last 7 days)").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            let events = Array(m.history.events.reversed())
            if events.isEmpty {
                Text("Nothing notable yet. Lag, big jumps and actions show up here.").font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(events.enumerated()), id: \.element.id) { i, e in
                            if i == 0 || !Calendar.current.isDate(e.t, inSameDayAs: events[i - 1].t) {
                                Text(dayTitle(e.t)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.top, i == 0 ? 0 : 6)
                            }
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: icon(e.kind)).foregroundStyle(color(e.kind)).frame(width: 14)
                                Text(e.t, style: .time).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
                                Text(e.text).font(.caption).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .frame(maxHeight: 330)
            }
        }
    }
    private func dayTitle(_ d: Date) -> String {
        let c = Calendar.current
        if c.isDateInToday(d) { return "Today" }
        if c.isDateInYesterday(d) { return "Yesterday" }
        return d.formatted(.dateTime.weekday(.wide).month().day())
    }
    private func icon(_ k: String) -> String { ["lag": "tortoise.fill", "ok": "checkmark.circle", "jump": "arrow.up.right", "action": "hand.tap"][k] ?? "circle" }
    private func color(_ k: String) -> Color { ["lag": .red, "ok": .green, "jump": .orange][k] ?? .secondary }
}

struct HistoryChart: View {
    let points: [HistoryPoint]
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let t0 = points.first!.t.timeIntervalSince1970, span = max(points.last!.t.timeIntervalSince1970 - t0, 1)
            let xy = points.map { CGPoint(x: w * CGFloat(($0.t.timeIntervalSince1970 - t0) / span), y: h * (1 - CGFloat($0.pressure) / 100)) }
            ZStack(alignment: .topLeading) {
                ForEach(Array(points.enumerated()), id: \.offset) { i, p in
                    if p.swapIn > Config.thrashingSwapReadRate {
                        Rectangle().fill(Color.red.opacity(0.18)).frame(width: max(2, w / CGFloat(points.count)), height: h).offset(x: xy[i].x)
                    }
                }
                Path { path in path.move(to: CGPoint(x: 0, y: h)); xy.forEach { path.addLine(to: $0) }; path.addLine(to: CGPoint(x: w, y: h)) }
                    .fill(Color.accentColor.opacity(0.15))
                Path { path in path.move(to: xy[0]); xy.dropFirst().forEach { path.addLine(to: $0) } }
                    .stroke(Color.accentColor, lineWidth: 1.5)
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.4)))
        .help("Memory pressure. Red bands = lag (reading lots back from disk).")
    }
}

// MARK: - Disk

struct DiskView: View {
    let close: () -> Void
    @State private var items: [DiskItem]?
    @State private var trashed: Set<String> = []
    @State private var freed: UInt64 = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScreenHeader(title: "Free up disk space", close: close)
            Text("Swap lives on disk, so a nearly full disk makes lag worse. Downloads, Movies, Desktop and DerivedData can be moved to Trash; Simulator devices and Library/Caches are shown read-only.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let items {
                if items.isEmpty { Text("Nothing big found. 👍").font(.callout) }
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(items.filter { !trashed.contains($0.id) }) { item in
                            HStack {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 20, height: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.displayName).font(.callout).lineLimit(1).truncationMode(.middle)
                                    Text(item.url.deletingLastPathComponent().path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(fmtBytes(item.size)).font(.callout.monospacedDigit())
                                IconButton(icon: "magnifyingglass", label: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                                if item.canTrash {
                                    ConfirmButton(title: "Trash") {
                                        DiskScanner.trash(item) { ok in if ok { trashed.insert(item.id); freed += item.size } }
                                    }
                                } else {
                                    Text("View only").font(.caption2).foregroundStyle(.tertiary)
                                        .help("Shown for size only — manage via Finder or xcrun simctl.")
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(maxHeight: 320)
                if freed > 0 { Text("\(fmtBytes(freed)) moved to the Trash — empty it to get the space back.").font(.caption).foregroundStyle(.green) }
            } else {
                HStack { ProgressView().controlSize(.small); Text("Looking for big files…").font(.callout).foregroundStyle(.secondary) }
            }
        }
        .task {
            guard items == nil else { return }
            items = Demo.on ? Demo.diskItems : await Task.detached(priority: .utility) { DiskScanner.scan() }.value
        }
    }
}

// MARK: - First run

struct OnboardingView: View {
    @EnvironmentObject var m: Monitor
    @State private var step = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch step {
            case 0:
                Text("Welcome to Mac Memory Monitor").font(.title3.weight(.semibold))
                Text("It shows how close your Mac is to running out of memory, which is what makes it lag, and helps you fix it.").font(.callout)
                legend(.green, "Plenty of memory")
                legend(.orange, "Under strain — closing something will help")
                legend(.red, "Out of memory — this is the lag you feel")
            case 1:
                Text("Let it help automatically?").font(.title3.weight(.semibold))
                Toggle("Pause unused Claude Code sessions after 15 min (only project folders set to Always in Permissions)", isOn: $m.autoPauseEnabled)
                Toggle("Warn me when memory runs out", isOn: $m.alertsEnabled)
                Text("You can mark apps that are OK to quit automatically later by hovering them and clicking ⚡.").font(.caption).foregroundStyle(.secondary)
            default:
                Text("Start it automatically?").font(.title3.weight(.semibold))
                Toggle("Open at login", isOn: Binding(get: { m.launchAtLogin }, set: { m.launchAtLogin = $0 }))
                Text("Press ⌥⌘M anywhere to open this panel. Everything stays on your Mac; the app never goes online unless you turn on update checks.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if step > 0 { Button("Back") { step -= 1 } }
                Spacer()
                Button(step < 2 ? "Next" : "Done") { if step < 2 { step += 1 } else { m.onboarded = true } }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .toggleStyle(.checkbox)
    }

    private func legend(_ c: Color, _ t: String) -> some View {
        HStack(spacing: 8) { Circle().fill(c).frame(width: 10, height: 10); Text(t).font(.callout) }
    }
}

/// A symbol that shows its name in a floating pill while you point at it. The pill floats over the content,
/// so nothing moves and the panel never changes size.
struct IconButton: View {
    let icon: String; let label: String
    var tint: Color = .secondary
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).padding(2).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(hover ? Color.primary : tint)
        .overlay(alignment: .trailing) {
            if hover {
                Text(label)
                    .font(.caption.weight(.medium)).fixedSize()
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Color(nsColor: .windowBackgroundColor)))
                    .overlay(Capsule().stroke(Color.primary.opacity(0.15)))
                    .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                    .alignmentGuide(.trailing) { d in d[.leading] - 4 }   // sits just left of the symbol
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .zIndex(hover ? 1 : 0)
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
    }
}
