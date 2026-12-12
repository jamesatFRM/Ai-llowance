import AppKit
import Combine
import Network
import UsageCore
import ServiceManagement
import UserNotifications

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var refreshMinutes = UserDefaults.standard.integer(forKey: "refreshMinutes")
    func refreshInterval(for kind: ConnectionKind, visible: Bool, lowPower: Bool) -> TimeInterval {
        max(kind.refreshInterval(visible: visible, lowPower: lowPower), [5, 15, 30].contains(refreshMinutes) ? Double(refreshMinutes * 60) : 0)
    }
    func setRefreshMinutes(_ minutes: Int) {
        guard !demo, !readOnly, [0, 5, 15, 30].contains(minutes) else { return }
        refreshMinutes = minutes
        UserDefaults.standard.set(minutes, forKey: "refreshMinutes")
        for account in accounts {
            schedules[account.id]?.adjustHealthyInterval(refreshInterval(for: account.kind, visible: interfaceVisible, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled))
        }
        scheduleHeartbeat()
    }
    @Published var accounts: [Account] = []
    @Published var snapshots: [UUID: Snapshot] = [:]
    @Published var errors: [UUID: String] = [:]
    @Published var refreshing = false
    @Published private(set) var refreshingAccounts: Set<UUID> = []
    private var refreshFailures: [UUID: UsageError] = [:]
    private var networkFailures: Set<UUID> = []
    @Published var signingIn: UUID?
    @Published private(set) var codexSignInURL: URL?
    @Published var removing = false
    @Published var connectingClaude = false
    @Published private(set) var waitingForClaude: [UUID: Date] = [:]
    @Published private(set) var authenticationRequired: Set<UUID> = []
    @Published var claudeSignedIn: [UUID: Bool] = [:]
    @Published var notice: String?
    @Published var paused = false
    @Published var offline = false
    @Published var now = Date()
    @Published private(set) var dashboardVisible = false
    @Published private(set) var dashboardCovered = false
    @Published private(set) var settingsNavigationVersion: UInt64 = 0
    @Published private(set) var menuPreferences = MenuPreferences()
    @Published private(set) var accountNavigationVersion: UInt64 = 0
    @Published var selectedAccountID: UUID? {
        didSet { if selectedAccountID != nil { accountNavigationVersion &+= 1 } }
    }
    @Published private(set) var notificationsEnabled = false
    @Published private(set) var launchAtLogin = false
    @Published private(set) var loginItemNeedsApproval = false
    @Published private(set) var browserProfiles: [BrowserProfile] = []
    @Published private(set) var usageDays: [UUID: [UsageDay]] = [:]
    @Published private(set) var usageHistory: [UUID: [UsageHistoryPoint]] = [:]
    @Published private(set) var resetCycles: [UUID: [ResetCycle]] = [:]
    @Published var executable = CodexAdapter.findExecutable()
    @Published var claudeExecutable = ClaudeConnection.findExecutable()
    @Published var grokExecutable = GrokAdapter.findExecutable()
    @Published var copilotExecutable = CopilotAdapter.findExecutable()
    private var interfaceVisible = false
    private var browserChoices: [String: String] = [:]
    private var rememberedTools: [String: RememberedExecutable] = [:]
    private var alerts = AlertTracker()
    private var pendingAlerts: [UsageAlert] = []
    private var notificationRequestVersion = UUID()
    private var notificationClient: NotificationPermissionClient
    private var notificationTask: Task<Void, Never>?
    private var enableAfterNotificationSettings = false
    @Published private(set) var notificationAccess = NotificationAccess.unknown
    @Published private(set) var notificationPending = false
    @Published private(set) var notificationMessage: String?
    private var cachedAccounts: Set<UUID> = []
    private var restoredLegacyFeeds: Set<UUID> = []
    private var cacheTask: Task<Void, Never>?
    lazy var updater = AppUpdater(enabled: !demo)
    let demo: Bool
    let root: URL
    var existingClaudeConfig = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    private var schedules: [UUID: PollState] = [:]
    private var refreshTask: Task<Void, Never>?
    private var loginTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var diagnosticsTask: Task<[DiagnosticTool], Never>?
    private var heartbeat: DispatchSourceTimer?
    private var pendingManualRefresh = false
    private var pendingAccountRetries: Set<UUID> = []
    private var connectionVersions: [UUID: UUID] = [:]
    private var claudeCompletions: [UUID: URL] = [:]
    private let fetchOverride: (@Sendable (Account, Date) async throws -> Snapshot)?
    private let openExternal: (URL) -> Bool
    private let network = NWPathMonitor()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var sleeping = false
    private var screenLocked = false
    private var lockObservers: [NSObjectProtocol] = []
    private var readOnly = false
    private var shuttingDown = false
    private let costs = CostAdapter()
    private let balances = BalanceAdapter()
    private let keychain = KeychainStore()
    private struct Saved: Codable {
        var accounts: [Account]; var paused: Bool; var menuPreferences: MenuPreferences?
        var notificationsEnabled: Bool?; var browserChoices: [String: String]?
        var rememberedTools: [String: RememberedExecutable]?
    }

    init(demo: Bool = false, demoAccountCount: Int = 4, root: URL = Paths.root, monitor: Bool = true,
         fetch: (@Sendable (Account, Date) async throws -> Snapshot)? = nil,
         requestNotificationAuthorization: (@Sendable () async throws -> Bool)? = nil,
         notificationClient: NotificationPermissionClient = .live,
         openExternal: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.demo = demo; self.root = root; self.fetchOverride = fetch; self.openExternal = openExternal
        self.notificationClient = notificationClient
        if let requestNotificationAuthorization { self.notificationClient.request = requestNotificationAuthorization }
        if demo {
            dashboardVisible = true
            if Bundle.main.object(forInfoDictionaryKey: "AILSetupPreview") as? Bool == true { return }
            let insightsPreview = Bundle.main.object(forInfoDictionaryKey: "AILInsightsPreview") as? Bool == true
            let qualityPreview = Bundle.main.object(forInfoDictionaryKey: "AILQualityPreview") as? Bool == true || insightsPreview
            let comparisonPreview = Bundle.main.object(forInfoDictionaryKey: "AILComparisonPreview") as? Bool == true
            let reliabilityPreview = Bundle.main.object(forInfoDictionaryKey: "AILReliabilityPreview") as? Bool == true
            if comparisonPreview { notificationAccess = .init(authorization: .denied) }
            accounts = [Account(name: "Personal", kind: .claudeCode), Account(name: "Work", kind: .claudeCode),
                        Account(name: "Personal", kind: .codex), Account(name: "Work", kind: .codex)]
            if qualityPreview { accounts[3].kind = .vercelGateway; accounts[3].name = "AI Gateway" }
            let count = min(10, max(1, demoAccountCount))
            if count < accounts.count { accounts = Array(accounts.prefix(count)) }
            if comparisonPreview {
                for index in accounts.indices {
                    accounts[index].dashboardComparison = [UsageComparisonPeriod.week, .month, .year, .off][index % 4]
                    if index == 0 { accounts[index].dashboardChartStyle = .glow }
                }
            }
            if reliabilityPreview {
                accounts[0].menuColorHex = "FF0033"; accounts[0].dashboardColorHex = "00BB88"; accounts[0].graphColorHex = "3399FF"
                accounts[0].dashboardChartStyle = .ring; accounts[0].dashboardComparison = .off
            }
            while accounts.count < count {
                accounts.append(Account(name: "Account \(accounts.count + 1)", kind: accounts.count % 3 == 1 ? .grokSubscription : .codex))
            }
            for (index, account) in accounts.enumerated() {
                let claude = account.kind == .claudeCode
                let remaining = [reliabilityPreview ? 72.8 : 72.0, qualityPreview ? 16.0 : 24.0, reliabilityPreview ? 82.0 : 58.0, 16.0][index % 4]
                var windows = [try! QuotaWindow(id: claude ? "week.all models" : "codex.Secondary", label: "Week · 7d", usedPercent: 100 - remaining,
                    resetsAt: now.addingTimeInterval(Double(index + 2) * 86400), durationMinutes: 10_080)]
                if !qualityPreview || index != 1 { windows.append(try! QuotaWindow(id: claude ? "session" : "codex.Primary", label: "Session · 5h", usedPercent: index == 1 ? 100 : 18,
                    resetsAt: now.addingTimeInterval(7200), durationMinutes: 300)) }
                if reliabilityPreview && index == 2 { windows = windows.filter { $0.durationMinutes == 300 } }
                snapshots[account.id] = Snapshot(observedAt: now, windows: windows, identity: index % 2 == 0 ? "alex@example.com" : "work@example.com", source: "Sample data")
                usageHistory[account.id] = (0...48).map { sample in
                    let progress = Double(sample) / 48
                    let used = (1 - cos(progress * .pi)) / 2
                    var point = UsageHistoryPoint(timestamp: now.addingTimeInterval(Double(sample - 48) * 1800 - (index == 2 ? 480 : 0)),
                        remainingPercent: 100 - (100 - remaining) * used, windowID: windows[0].id, resetsAt: windows[0].resetsAt)
                    point.windowDurationMinutes = windows[0].durationMinutes
                    if insightsPreview, !account.kind.isAPI {
                        let anchor = now.addingTimeInterval(7200)
                        let cycle = floor(anchor.timeIntervalSince(point.timestamp) / 18000)
                        let end = anchor.addingTimeInterval(-cycle * 18000)
                        point.sessionResetsAt = end
                        point.sessionRemainingPercent = max(0, 100 - (18000 - end.timeIntervalSince(point.timestamp)) / 18000 * 80)
                    }
                    return point
                }
                if (qualityPreview || CommandLine.arguments.contains("--history") || Bundle.main.object(forInfoDictionaryKey: "AILHistoryPreview") as? Bool == true) {
                    let older = (2...399).reversed().map { day -> UsageHistoryPoint in
                        let date = now.addingTimeInterval(-Double(day) * 86400)
                        var point = UsageHistoryPoint(timestamp: date, remainingPercent: max(4, 97 - Double((day + index * 2) % 7) * (8 + Double(index))), windowID: windows[0].id, resetsAt: date.addingTimeInterval(Double(day % 7 + 1) * 86400))
                        point.sessionRemainingPercent = 30 + Double((day * 13 + index * 19) % 70)
                        return point
                    }
                    usageHistory[account.id] = older + (usageHistory[account.id] ?? [])
                    usageDays[account.id] = (0...399).reversed().map { day in
                        let date = HistoryTrends.calendar.startOfDay(for: now).addingTimeInterval(-Double(day) * 86400)
                        let wave = 12 + Double(index) * 3 + 5 * sin(Double(day) / 24) + 2 * cos(Double(day) / 8)
                        return UsageDay(day: date, weekly: MeasuredUsage(amount: max(0,wave), seconds: day == 0 ? 3600 : 85000), session: MeasuredUsage(amount: max(0,wave * 2.4), seconds: day == 0 ? 3600 : 82000))
                    }
                    if reliabilityPreview && index == 1 {
                        let missing = HistoryTrends.calendar.startOfDay(for: now).addingTimeInterval(-32 * 86400)
                        usageDays[account.id]?.removeAll { $0.day == missing }
                    }
                }
                if index == 2 {
                    snapshots[account.id]?.observedAt = now.addingTimeInterval(-480)
                    errors[account.id] = UsageError.timeout.localizedDescription
                    refreshFailures[account.id] = .timeout
                    var schedule = PollState(); schedule.failed(UsageError.timeout, at: now); schedules[account.id] = schedule
                }
                if account.kind.isBalance {
                    snapshots[account.id] = Snapshot(observedAt: now, source: "Sample data", balanceUSD: 20.20, balanceLabel: "Team credits")
                    usageHistory[account.id] = (0...48).map { sample in
                        UsageHistoryPoint(timestamp: now.addingTimeInterval(Double(sample - 48) * 1800), balanceUSD: 25 - Decimal(sample) / 10)
                    }
                    usageDays[account.id] = (0...399).reversed().map { day in
                        UsageDay(day: HistoryTrends.calendar.startOfDay(for: now).addingTimeInterval(-Double(day) * 86400), money: .init(amount: 1.2, seconds: 85000))
                    }
                }
            }
            if insightsPreview {
                for account in accounts where !account.kind.isAPI {
                    if let latest = usageHistory[account.id]?.last, let remaining = latest.sessionRemainingPercent,
                       let index = snapshots[account.id]?.windows.firstIndex(where: { $0.durationMinutes == 300 }) {
                        snapshots[account.id]?.windows[index].usedPercent = 100 - remaining
                        snapshots[account.id]?.windows[index].resetsAt = latest.sessionResetsAt
                    }
                    if var days = usageDays[account.id] {
                        for index in days.indices {
                            let weekday = HistoryTrends.calendar.component(.weekday, from: days[index].day)
                            if weekday == 1 || weekday == 7 { days[index].weekly?.amount = 0; days[index].session?.amount = 0 }
                        }
                        days = days.enumerated().filter { $0.offset % 37 != 9 }.map(\.element)
                        usageDays[account.id] = days
                    }
                    resetCycles[account.id] = (0..<12).reversed().map { index in
                        let reset = now.addingTimeInterval(-Double(index * 7 + 3) * 86400)
                        return ResetCycle(resetAt: reset, lastObservedAt: reset.addingTimeInterval(-900), remainingPercent: Double([33,18,45,9,26,41][index % 6]), windowID: "week.all models")
                    }
                }
                for index in accounts.indices { accounts[index].dashboardCollapsed = true }
                menuPreferences.dashboardLayout.hidden = ["overview", "activity"]
                for kind in DashboardInsightKind.allCases {
                    if let account = accounts.first(where: { kind.supports($0.kind) }) {
                        let size: InsightSize = kind == .usageCalendar ? .full : [.unusedAllowance,.limitPressure].contains(kind) ? .compact : .wide
                        menuPreferences.dashboardLayout.insights.append(DashboardInsight(kind: kind, accountID: account.id, size: size))
                    }
                }
            }
            if Bundle.main.object(forInfoDictionaryKey: "AILUnlimitedPreview") as? Bool == true {
                let id = accounts[0].id
                accounts[0].name = "Unlimited plan"; accounts[0].kind = .copilot
                accounts[0].dashboardChartStyle = .ring; accounts[0].dashboardComparison = .off
                snapshots[id] = Snapshot(observedAt: now, source: "Sample data", unlimited: true)
                usageHistory[id] = []; usageDays[id] = []
            }
            menuPreferences.display = .byAccount; menuPreferences.showAccountNames = false
            return
        }
        let url = root.appendingPathComponent("accounts.json")
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let saved = try JSONDecoder().decode(Saved.self, from: Paths.readData(url))
                guard saved.accounts.count <= 1000, Set(saved.accounts.map(\.id)).count == saved.accounts.count,
                      saved.accounts.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.name.utf8.count <= 4096 }) else { throw UsageError.invalidData }
                accounts = saved.accounts; paused = saved.paused
                menuPreferences = saved.menuPreferences ?? MenuPreferences()
                notificationsEnabled = saved.notificationsEnabled ?? false
                browserChoices = saved.browserChoices ?? [:]
                rememberedTools = saved.rememberedTools ?? [:]
            } catch { notice = "Account settings could not be read. The existing file was preserved. Restore accounts.json before adding accounts."; readOnly = true }
        }
        if !readOnly {
            let cache = SnapshotCache(root: root)
            let isolatedAccounts = accounts.filter { !($0.kind == .claudeCode && $0.usesExistingClaude == true) }
            let savedState = cache.loadState(accounts: isolatedAccounts, now: now)
            snapshots = savedState.snapshots
            cachedAccounts = Set(snapshots.keys)
            usageHistory = savedState.history
            usageDays = savedState.usage
            resetCycles = savedState.resetCycles
            if savedState.unreadableRecords > 0 {
                notice = "Some saved history could not be read. A private recovery copy will be kept before saving new readings. Current usage can still refresh; diagnostics can help troubleshoot."
            }
            for account in accounts where account.kind == .claudeCode && account.usesExistingClaude == true {
                authenticationRequired.insert(account.id)
                errors[account.id] = UsageError.claudeDedicatedSignInRequired.localizedDescription
            }
            if let data = try? Paths.readData(root.appendingPathComponent("alerts.json"), limit: 256_000),
               let savedAlerts = try? JSONDecoder().decode(AlertTracker.self, from: data) { alerts = savedAlerts }
            alerts.retain(accounts: accounts)
        }
        rediscoverTools()
        guard monitor else { return }
        screenLocked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            lockObservers.append(DistributedNotificationCenter.default().addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setScreenLocked(locked) }
            })
        }
        network.pathUpdateHandler = { @Sendable [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor in self?.updateConnectivity(offline: offline) }
        }
        network.start(queue: DispatchQueue(label: "Ai-llowance.network", qos: .utility))
        // Dispatch deadlines do not depend on AppKit's default/event-tracking run-loop mode.
        let heartbeat = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Ai-llowance.heartbeat", qos: .utility))
        heartbeat.schedule(deadline: .now() + 1, leeway: .seconds(1))
        heartbeat.setEventHandler { @Sendable [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        self.heartbeat = heartbeat
        heartbeat.resume()
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.sleeping = true; self?.refreshTask?.cancel(); self?.loginTask?.cancel() }
        })
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.sleeping = false; self?.now = Date(); self?.refresh() }
        })
    }
    func setScreenLocked(_ locked: Bool) {
        guard screenLocked != locked else { return }
        screenLocked = locked
        if locked {
            refreshTask?.cancel()
        } else {
            for account in accounts {
                let failure = refreshFailures[account.id]
                if failure == .storage || (!account.kind.isAPI && failure == .authentication) {
                    schedules[account.id]?.nextAttempt = Date()
                }
            }
            refresh()
        }
        scheduleHeartbeat()
    }
    func updateConnectivity(offline: Bool) {
        let recovered = self.offline && !offline
        self.offline = offline
        if recovered {
            // Retry a network timeout immediately; never bypass a provider's Retry-After.
            for account in accounts where refreshFailures[account.id] == .timeout || networkFailures.contains(account.id) {
                schedules[account.id]?.nextAttempt = Date()
            }
        }
        if !offline { refresh() }
    }
    func connectionState(_ account: Account) -> ConnectionPresentation {
        ConnectionPresentation.make(snapshot: snapshots[account.id], kind: account.kind, now: now,
            enabled: account.enabled && !paused, offline: offline, refreshing: refreshingAccounts.contains(account.id),
            reconnect: needsSignIn(account), cached: cachedAccounts.contains(account.id),
            failed: errors[account.id] != nil, networkFailure: networkFailures.contains(account.id), failure: refreshFailures[account.id], retryAt: schedules[account.id]?.nextAttempt)
    }
    func recoveryAction(_ account: Account) -> AccountRecoveryAction {
        let limited: Bool
        if case .rateLimited = refreshFailures[account.id], let next = schedules[account.id]?.nextAttempt, next > now { limited = true }
        else { limited = false }
        return .make(kind: account.kind, enabled: account.enabled,
            signingIn: signingIn == account.id || waitingForClaude[account.id] != nil,
            reconnect: needsSignIn(account),
            sharedSignIn: account.kind == .copilot || account.kind == .grokSubscription || (account.kind == .codex && account.usesExistingCodex),
            failed: errors[account.id] != nil || connectionState(account).saved || snapshots[account.id] == nil,
            blocked: offline || paused || refreshingAccounts.contains(account.id) || limited)
    }
    func diagnosticReport() async throws -> String {
        guard diagnosticsTask == nil, !shuttingDown else { throw CancellationError() }
        let installed: [(ConnectionKind, URL?)] = [(.claudeCode, claudeExecutable), (.codex, executable), (.copilot, copilotExecutable), (.grokSubscription, grokExecutable)]
        let demo = demo
        let task = Task { () -> [DiagnosticTool] in
            var tools: [DiagnosticTool] = []
            // Probe sequentially, only on request. No additional background work.
            for (kind, url) in installed {
                if Task.isCancelled { break }
                let version = if let url, !demo { await ToolVersionProbe.read(executable: url) } else { nil as String? }
                tools.append(DiagnosticTool(provider: kind, installed: url != nil, version: version))
            }
            return tools
        }
        diagnosticsTask = task
        let tools = await task.value
        diagnosticsTask = nil
        guard !shuttingDown, !task.isCancelled, !Task.isCancelled else { throw CancellationError() }
        let date = Date(), os = ProcessInfo.processInfo.operatingSystemVersion
        return try DiagnosticReport(appVersion: AppUpdater.version,
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development",
            macOS: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", preview: AppUpdater.isPreview,
            offline: offline, paused: paused, settingsReadable: !readOnly, automaticUpdates: updater.automaticChecks,
            tools: tools, accounts: accounts.map { account in
                DiagnosticAccount(account: account, snapshot: snapshots[account.id], saved: connectionState(account).saved,
                    failure: refreshFailures[account.id], retryAt: schedules[account.id]?.nextAttempt,
                    historyPoints: usageHistory[account.id]?.count ?? 0, summaryDays: usageDays[account.id]?.count ?? 0, now: date)
            }).text()
    }
    func setDashboardCovered(_ covered: Bool) {
        if dashboardCovered != covered { dashboardCovered = covered }
    }
    func setDashboardVisible(_ visible: Bool) {
        guard dashboardVisible != visible else { return }
        dashboardVisible = visible
    }
    func requestSettings() { settingsNavigationVersion &+= 1 }
    var refreshSummary: String {
        if demo { return "Sample data" }
        if paused { return "Paused" }
        if offline { return "Offline" }
        if signingIn != nil || !waitingForClaude.isEmpty { return "Finish sign-in" }
        if refreshing { return "Updating…" }
        let active = accounts.filter { $0.enabled }
        let attention = active.filter { connectionState($0).needsAction }.count
        if attention > 0 { return attention == 1 ? "1 account needs help" : "\(attention) accounts need help" }
        if active.contains(where: { errors[$0.id] != nil }) { return "Retry scheduled" }
        guard !active.isEmpty else { return "Ready to connect" }
        let readings = active.compactMap { snapshots[$0.id]?.observedAt }
        guard readings.count == active.count, let oldest = readings.min() else { return "Waiting for readings" }
        let age = max(0, Int(now.timeIntervalSince(oldest)))
        return age < 60 ? "Updated just now" : "Updated \(age / 60)m ago"
    }
    var menuEntries: [MenuEntry] {
        let lastKnown = Set(accounts.compactMap { account -> UUID? in
            guard !authenticationRequired.contains(account.id), let snapshot = snapshots[account.id],
                  snapshot.observedAt <= now.addingTimeInterval(60),
                  now.timeIntervalSince(snapshot.observedAt) <= 7 * 86400 else { return nil }
            return paused || offline || cachedAccounts.contains(account.id) || errors[account.id] != nil || snapshot.isStale(at: now, windows: snapshot.applicableWindows(for: account.kind)) ? account.id : nil
        })
        return MenuSummary.entries(accounts: accounts, snapshots: snapshots, unavailable: Set(errors.keys).union(authenticationRequired), preferences: menuPreferences, now: now, lastKnown: lastKnown)
    }
    private func updateMenu(_ change: (inout MenuPreferences) -> Void) {
        let previous = menuPreferences
        var next = previous
        change(&next)
        guard next != previous else { return }
        menuPreferences = next
        do { try persist() } catch { menuPreferences = previous; notice = "Could not save this setting." }
    }
    var orderedDashboardAccounts: [Account] {
        var seen = Set<UUID>()
        let saved = menuPreferences.dashboardAccountOrder.compactMap { id in accounts.first { $0.id == id } }.filter { seen.insert($0.id).inserted }
        return saved + accounts.filter { seen.insert($0.id).inserted }
    }
    func moveDashboardAccount(_ id: UUID, offset: Int) {
        var ids = orderedDashboardAccounts.map(\.id)
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        var tiles = menuPreferences.dashboardLayout.arranged(dashboardTileIDs, includingHidden: true)
        let slots = tiles.indices.filter { tiles[$0].hasPrefix("account:") }
        for (slot, accountID) in zip(slots, ids) { tiles[slot] = DashboardLayoutPreferences.accountTileID(accountID) }
        updateMenu { $0.dashboardAccountOrder = ids; $0.dashboardLayout.order = tiles }
    }
    func resetDashboardAccountOrder() {
        updateMenu { $0.dashboardAccountOrder = []; $0.dashboardLayout.order = [] }
    }
    var orderedMenuAccounts: [Account] {
        MenuSummary.orderedAccounts(accounts.filter { !$0.kind.isAPI || $0.kind.isBalance }, preferences: menuPreferences)
    }
    func moveMenuAccount(_ id: UUID, offset: Int) {
        var ids = orderedMenuAccounts.map(\.id)
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        updateMenu { $0.accountOrder = ids }
    }
    func resetMenuAccountOrder() { updateMenu { $0.accountOrder = [] } }
    func setResetRemindersEnabled(_ value: Bool) { updateMenu { $0.resetRemindersEnabled = value } }
    func setSecondResetReminderEnabled(_ value: Bool) { updateMenu { $0.secondResetReminderEnabled = value } }
    func setSecondResetReminderLeadHours(_ value: Int) { guard (1...168).contains(value) else { return }; updateMenu { $0.secondResetReminderLeadHours = value } }
    func setSecondResetReminderMinimumPercent(_ value: Int) { guard (0...100).contains(value) else { return }; updateMenu { $0.secondResetReminderMinimumPercent = value } }
    func setResetReminderLeadHours(_ value: Int) { guard (1...168).contains(value) else { return }; updateMenu { $0.resetReminderLeadHours = value } }
    func setResetReminderMinimumPercent(_ value: Int) { guard (0...100).contains(value) else { return }; updateMenu { $0.resetReminderMinimumPercent = value } }
    func setDashboardChartFullScale(_ value: Bool) { updateMenu { $0.dashboardChartFullScale = value } }
    func setDashboardChartStyle(_ value: DashboardChartStyle) { updateMenu { $0.dashboardChartStyle = value } }
    private func editDashboardAccount(_ id: UUID, change: (inout Account) -> Void) {
        guard !readOnly, !shuttingDown, let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let old = accounts[index]
        change(&accounts[index])
        do { try persist() }
        catch { accounts[index] = old; notice = "Could not save the dashboard setting." }
    }
    func setAccountChart(_ id: UUID, style: DashboardChartStyle?) { editDashboardAccount(id) { $0.dashboardChartStyle = style } }
    func setAccountComparison(_ id: UUID, period: UsageComparisonPeriod) { editDashboardAccount(id) { $0.dashboardComparison = period } }
    func setAccountCollapsed(_ id: UUID, collapsed: Bool) { editDashboardAccount(id) { $0.dashboardCollapsed = collapsed } }
    var dashboardAllCollapsed: Bool {
        (!accounts.isEmpty || !menuPreferences.dashboardLayout.insights.isEmpty) && accounts.allSatisfy { $0.dashboardCollapsed == true }
            && menuPreferences.collapsedDashboardSummaries.isSuperset(of: ["overview", "activity"])
            && menuPreferences.dashboardLayout.insights.allSatisfy(\.collapsed)
    }
    func setAllDashboardCollapsed(_ collapsed: Bool) {
        guard !readOnly, !shuttingDown else { return }
        let old = accounts, preferences = menuPreferences
        var next = accounts
        for index in next.indices { next[index].dashboardCollapsed = collapsed }
        accounts = next
        menuPreferences.collapsedDashboardSummaries = collapsed ? ["overview", "activity"] : []
        for index in menuPreferences.dashboardLayout.insights.indices { menuPreferences.dashboardLayout.insights[index].collapsed = collapsed }
        do { try persist() }
        catch { accounts = old; menuPreferences = preferences; notice = "Could not save the dashboard layout." }
    }
    func setDashboardSummaryCollapsed(_ name: String, collapsed: Bool) {
        guard ["overview", "activity"].contains(name) else { return }
        updateMenu { if collapsed { $0.collapsedDashboardSummaries.insert(name) } else { $0.collapsedDashboardSummaries.remove(name) } }
    }
    var dashboardTileIDs: [String] {
        orderedDashboardAccounts.map { DashboardLayoutPreferences.accountTileID($0.id) }
            + (accounts.contains { !$0.kind.isAPI } ? (menuPreferences.dashboardChartStyle == .mixed ? ["overview", "activity"] : ["activity"]) : [])
            + menuPreferences.dashboardLayout.insights.map(\.tileID)
    }
    @discardableResult
    func addInsight(_ kind: DashboardInsightKind, accountID: UUID? = nil) -> UUID? {
        guard menuPreferences.dashboardLayout.insights.count < DashboardLayoutPreferences.maximumInsights,
              let account = accounts.first(where: { $0.id == accountID && kind.supports($0.kind) }) ?? accounts.first(where: { kind.supports($0.kind) }) else { return nil }
        let card = DashboardInsight(kind: kind, accountID: account.id)
        updateMenu { $0.dashboardLayout.insights.append(card) }
        return menuPreferences.dashboardLayout.insights.contains { $0.id == card.id } ? card.id : nil
    }
    func updateInsight(_ id: UUID, _ change: (inout DashboardInsight) -> Void) {
        guard menuPreferences.dashboardLayout.insights.contains(where: { $0.id == id }) else { return }
        updateMenu { preferences in
            guard let index = preferences.dashboardLayout.insights.firstIndex(where: { $0.id == id }) else { return }
            change(&preferences.dashboardLayout.insights[index])
            let card = preferences.dashboardLayout.insights[index]
            if !card.kind.charts.contains(card.chart) { preferences.dashboardLayout.insights[index].chart = card.kind.charts[0] }
            if !card.kind.periods.contains(card.period) { preferences.dashboardLayout.insights[index].period = card.kind.defaultPeriod }
        }
    }
    func setInsightAccount(_ id: UUID, accountID: UUID) {
        guard let insight = menuPreferences.dashboardLayout.insights.first(where: { $0.id == id }),
              let account = accounts.first(where: { $0.id == accountID }), insight.kind.supports(account.kind) else { return }
        updateInsight(id) { $0.accountID = accountID }
    }
    func removeInsight(_ id: UUID) {
        let key = "insight:" + id.uuidString
        updateMenu { $0.dashboardLayout.insights.removeAll { $0.id == id }; $0.dashboardLayout.order.removeAll { $0 == key }; $0.dashboardLayout.hidden.remove(key) }
    }
    func setDashboardTileHidden(_ id: String, hidden: Bool) {
        guard dashboardTileIDs.contains(id) else { return }
        updateMenu { if hidden { $0.dashboardLayout.hidden.insert(id) } else { $0.dashboardLayout.hidden.remove(id) } }
    }
    func moveDashboardTile(_ id: String, offset: Int, includingHidden: Bool = false, within scope: [String]? = nil) {
        var ids = menuPreferences.dashboardLayout.arranged(dashboardTileIDs, includingHidden: true)
        let allowed = scope.map(Set.init)
        let movable = ids.filter { (includingHidden || !menuPreferences.dashboardLayout.hidden.contains($0)) && (allowed?.contains($0) ?? true) }
        guard let index = movable.firstIndex(of: id), movable.indices.contains(index + offset),
              let source = ids.firstIndex(of: id), let target = ids.firstIndex(of: movable[index + offset]) else { return }
        ids.swapAt(source, target)
        updateMenu { $0.dashboardLayout.order = ids; $0.dashboardAccountOrder = ids.compactMap { $0.hasPrefix("account:") ? UUID(uuidString: String($0.dropFirst(8))) : nil } }
    }
    func restoreDashboardLayout() {
        guard !readOnly, !shuttingDown else { return }
        let old = accounts, preferences = menuPreferences
        for index in accounts.indices { accounts[index].dashboardCollapsed = false }
        menuPreferences.dashboardLayout = DashboardLayoutPreferences()
        menuPreferences.dashboardAccountOrder = []; menuPreferences.collapsedDashboardSummaries = []
        menuPreferences.dashboardChartStyle = .mixed
        do { try persist() }
        catch { accounts = old; menuPreferences = preferences; notice = "Could not restore the dashboard layout." }
    }
    func setDashboardTransparency(_ value: Double) { guard value.isFinite else { return }; updateMenu { $0.dashboardTransparency = min(1, max(0, value)) } }
    func setDropdownTransparency(_ value: Double) { guard value.isFinite else { return }; updateMenu { $0.dropdownTransparency = min(1, max(0, value)) } }
    func setLiquidGlass(_ enabled: Bool) { updateMenu { $0.liquidGlass = enabled } }
    func setTheme(_ value: AppTheme) { updateMenu { $0.theme = value } }
    func setSessionMenuLabel(_ value: SessionMenuLabel) { updateMenu { $0.sessionMenuLabel = value } }
    func setWeeklyMenuLabel(_ value: WeeklyMenuLabel) { updateMenu { $0.weeklyMenuLabel = value } }
    func setShowSessionInMenuBar(_ value: Bool) { updateMenu { $0.showSessionInMenuBar = value } }
    func setDropdownShowEmails(_ value: Bool) { updateMenu { $0.dropdownShowEmails = value } }
    func setDropdownShowResets(_ value: Bool) { updateMenu { $0.dropdownShowResets = value } }
    func setDropdownShowRecentUsage(_ value: Bool) { updateMenu { $0.dropdownShowRecentUsage = value } }
    func setDropdownShowBars(_ value: Bool) { updateMenu { $0.dropdownShowBars = value } }
    func setDropdownShowHeadings(_ value: Bool) { updateMenu { $0.dropdownShowHeadings = value } }
    func setDropdownRoomyRows(_ value: Bool) { updateMenu { $0.dropdownRoomyRows = value } }
    func setDetailedQuotaLabels(_ value: Bool) { updateMenu { $0.detailedQuotaLabels = value } }
    func setColorByAllowance(_ value: Bool) { updateMenu { $0.colorByAllowance = value } }
    func setCompactMenuBar(_ value: Bool) { updateMenu { $0.compactMenuBar = value } }
    func setShowAccountNames(_ value: Bool) { updateMenu { $0.showAccountNames = value } }
    func setMenuDisplay(_ value: MenuDisplay) { updateMenu { $0.display = value } }
    func setMenuAggregation(_ value: MenuAggregation) { updateMenu { $0.aggregation = value } }
    func setAllMenuAccounts(_ value: Bool) {
        updateMenu {
            if !value && $0.allAccounts { $0.selectedAccountIDs = Set(accounts.filter { !$0.kind.isAPI || $0.kind.isBalance }.map(\.id)) }
            $0.allAccounts = value
        }
    }
    func setMenuAccount(_ account: Account, included: Bool) {
        updateMenu {
            if included { $0.selectedAccountIDs.insert(account.id) }
            else { $0.selectedAccountIDs.remove(account.id) }
        }
    }
    private func persist() throws {
        guard !readOnly else { throw UsageError.storage }
        if !demo {
            do { try Paths.write(Saved(accounts: accounts, paused: paused, menuPreferences: menuPreferences, notificationsEnabled: notificationsEnabled, browserChoices: browserChoices, rememberedTools: rememberedTools), to: root.appendingPathComponent("accounts.json")) }
            catch { throw UsageError.storage }
        }
    }
    @discardableResult
    func add(name: String, kind: ConnectionKind, secret: String, existing: Bool, refreshAfter: Bool = true, scopeID: String? = nil) throws -> Account {
        guard !demo, !readOnly else { throw UsageError.storage }
        guard accounts.count < 1000, name.utf8.count <= 4096, (scopeID?.utf8.count ?? 0) <= 4096,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw UsageError.invalidData }
        if kind == .xai && (scopeID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            throw UsageError.unavailable("Enter the xAI team ID shown in your team settings.")
        }
        if kind == .codex && existing && accounts.contains(where: { $0.usesExistingCodex }) {
            throw UsageError.unavailable("The existing Codex CLI profile is already connected.")
        }
        let account = Account(name: name.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind, usesExistingCodex: kind == .codex && existing, scopeID: scopeID)
        if kind.isAPI { try keychain.save(secret.trimmingCharacters(in: .whitespacesAndNewlines), for: account.id) }
        if kind == .codex && !existing { try Paths.prepare(Paths.profile(account.id, root: root)) }
        accounts.append(account)
        do { try persist() }
        catch { accounts.removeAll { $0.id == account.id }; if kind.isAPI { try? keychain.delete(account.id) }; throw error }
        if refreshAfter { refresh(force: true, accountIDs: [account.id]) }
        return account
    }
    private func automaticName(_ provider: String, kind: ConnectionKind) -> String {
        let names = Set(accounts.filter { $0.kind == kind }.map { $0.name.lowercased() })
        var index = 1
        while names.contains((index == 1 ? provider : "\(provider) \(index)").lowercased()) { index += 1 }
        return index == 1 ? provider : "\(provider) \(index)"
    }
    func connectOpenAI(existing: Bool = false) {
        guard !demo, !readOnly, !removing, !connectingClaude, signingIn == nil, waitingForClaude.isEmpty else { return }
        guard executable != nil else { notice = "Install Codex CLI once, then return to Accounts → Codex. If it is already installed, choose its location under More options."; return }
        do {
            let account = try add(name: automaticName("OpenAI", kind: .codex), kind: .codex, secret: "", existing: existing, refreshAfter: false)
            selectedAccountID = account.id
            if existing { refresh(force: true, accountIDs: [account.id]) } else { signIn(account, openBrowser: accounts.filter { $0.kind == .codex }.count == 1) }
        } catch { notice = safeMessage(error) }
    }
    /// The basic setup always gives subscription accounts their own sign-in.
    /// Reusing a CLI profile is an explicit advanced choice for Codex only.
    func connectSubscription(_ kind: ConnectionKind) {
        switch kind {
        case .claudeCode: connectClaude(existing: false)
        case .codex: connectOpenAI(existing: false)
        case .grokSubscription: connectGrok()
        case .copilot: connectCopilot()
        default: break
        }
    }
    func recommendedAccount(for kind: ConnectionKind) -> Account? {
        AccountRecommendation.best(kind: kind, accounts: accounts, snapshots: snapshots,
            unavailable: Set(errors.keys).union(cachedAccounts).union(authenticationRequired), now: now)
    }
    func useAccount(_ account: Account) {
        guard let current = accounts.first(where: { $0.id == account.id }),
              recommendedAccount(for: current.kind)?.id == current.id,
              AccountRecommendation.best(kind: current.kind, accounts: [current], snapshots: snapshots,
                unavailable: Set(errors.keys).union(cachedAccounts).union(authenticationRequired), now: Date()) != nil else {
            notice = "Refresh this account before opening it."; return
        }
        openAgentHelp(for: current.kind, account: current, setupHelp: false)
    }
    func openAgentHelp(for kind: ConnectionKind, account: Account? = nil, setupHelp: Bool = true) {
        guard !demo, !readOnly, kind == .claudeCode || kind == .codex else { return }
        if let account, !accounts.contains(where: { $0.id == account.id }) { return }
        if kind == .claudeCode && claudeExecutable == nil {
            notice = "Install or locate Claude Code in Advanced settings, then try again."; return
        }
        if kind == .codex && executable == nil {
            notice = "Install or locate Codex CLI in Advanced settings, then try again."; return
        }
        let agent = kind == .claudeCode ? "Claude Code" : "Codex"
        let prompt = """
        I’m setting up Ai-llowance to track my \(agent) subscription. Please guide me one step at a time through connecting the \(agent) sign-in I choose in Ai-llowance Dashboard → Accounts. I want subscription usage tracking, not API billing. Do not ask me to paste passwords, API keys, tokens, or other secrets into chat. Do not sign out, switch accounts, or change CLI configuration without explaining what will change and waiting for my confirmation. If Ai-llowance needs me to approve a browser sign-in or macOS permission, tell me to complete that directly in the app and then return here. Keep the instructions simple and stop when the account is connected.
        """
        if setupHelp {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(prompt, forType: .string)
        }
        if kind == .claudeCode, let claudeExecutable {
            if account?.usesExistingClaude == true {
                notice = UsageError.claudeDedicatedSignInRequired.localizedDescription; return
            }
            var profile = existingClaudeConfig
            if let account, account.usesExistingClaude != true {
                do { profile = try claudeConnection().config(account) }
                catch { notice = safeMessage(error); return }
            }
            let launcher = root.appendingPathComponent("AgentHelp/Claude-\(account?.id.uuidString ?? "default").command")
            let script = """
            #!/bin/zsh -f
            set -eu
            unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_BASE_URL
            unset CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY ANTHROPIC_PROFILE
            unset CLAUDE_SECURESTORAGE_CONFIG_DIR
            export CLAUDE_CONFIG_DIR=\(ShellQuote.argument(profile.path))
            export DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1
            cd "$HOME"
            exec \(ShellQuote.argument(claudeExecutable.path))
            """
            do {
                try Paths.writePrivate(Data(script.utf8), to: launcher, executable: true)
                guard openExternal(launcher) else { throw UsageError.unavailable("Could not open Claude Code in Terminal.") }
                notice = setupHelp ? "Setup prompt copied. Paste it into the Claude Code window that opened." : "Opened Claude Code with this account’s profile."
            } catch { notice = safeMessage(error) }
            return
        }
        guard let executable else { notice = "Install or locate Codex CLI in Advanced settings, then try again."; return }
        let defaultProfile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let profile = account.map { $0.usesExistingCodex ? defaultProfile : Paths.profile($0.id, root: root) } ?? defaultProfile
        let credentialArguments = account?.usesExistingCodex == false
            ? " -c " + ShellQuote.argument("cli_auth_credentials_store=\"keyring\"") : ""
        let launcher = root.appendingPathComponent("AgentHelp/Codex-\(account?.id.uuidString ?? "default").command")
        let script = """
        #!/bin/zsh -f
        set -eu
        unset OPENAI_API_KEY CODEX_API_KEY OPENAI_BASE_URL OPENAI_ORG_ID OPENAI_ORGANIZATION OPENAI_PROJECT_ID
        export CODEX_HOME=\(ShellQuote.argument(profile.path))
        cd "$HOME"
        exec \(ShellQuote.argument(executable.path))\(credentialArguments)
        """
        do {
            try Paths.writePrivate(Data(script.utf8), to: launcher, executable: true)
            guard openExternal(launcher) else { throw UsageError.unavailable("Could not open Codex CLI in Terminal.") }
            notice = setupHelp ? "Setup prompt copied. Paste it into the Codex window that opened." : "Opened Codex with this account’s profile."
        } catch { notice = safeMessage(error) }
    }
    private func claudeConnection() throws -> ClaudeConnection {
        guard let claudeExecutable else { throw UsageError.unavailable("Install Claude Code once, then return to Accounts → Claude. If it is already installed, choose its location under More options.") }
        return ClaudeConnection(root: root, executable: claudeExecutable,
            bundledBridge: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/UsageBridge"), existingConfig: existingClaudeConfig)
    }
    func connectClaude(existing: Bool) {
        guard !shuttingDown, accounts.count < 1000, !demo, !connectingClaude, !readOnly, !removing, signingIn == nil, waitingForClaude.isEmpty else { return }
        connectingClaude = true
        connectionTask = Task {
            defer { connectingClaude = false }
            do {
                let connection = try claudeConnection()
                let account = Account(name: automaticName("Claude", kind: .claudeCode), kind: .claudeCode)
                try Task.checkCancellation()
                try Paths.prepare(connection.config(account))
                claudeSignedIn[account.id] = false
                accounts.append(account)
                selectedAccountID = account.id
                do { try persist() }
                catch { accounts.removeAll { $0.id == account.id }; try? connection.uninstall(account: account); throw error }
                openClaude(account, login: true)
                schedules[account.id] = PollState(); refresh(force: true, accountIDs: [account.id])
            } catch { notice = safeMessage(error) }
        }
    }
    func openClaude(_ account: Account, login: Bool = false, chooseProject: Bool = false, logout: Bool = false) {
        guard !demo, !removing, accounts.contains(where: { $0.id == account.id }) else { return }
        if (login || logout) && (!waitingForClaude.isEmpty || signingIn != nil) {
            notice = "Finish or cancel the current sign-in before switching another account."
            return
        }
        do {
            var account = account
            if account.usesExistingClaude == true {
                guard login, !logout else { throw UsageError.claudeDedicatedSignInRequired }
                guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
                let original = accounts[index]
                account.usesExistingClaude = false
                accounts[index] = account
                do { try persist() }
                catch { accounts[index] = original; throw error }
            }
            let connection = try claudeConnection()
            var project: URL?
            if chooseProject {
                let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
                panel.message = "Choose a folder to use with this Claude account."
                guard panel.runModal() == .OK else { return }
                project = panel.url
            }
            let completion = login ? root.appendingPathComponent("ClaudeConnections/\(account.id.uuidString)/Login-\(UUID().uuidString).result") : nil
            let launcher = try connection.launcher(account: account, login: login, project: project, logout: logout, loginOnly: login, completion: completion)
            guard openExternal(launcher) else { throw UsageError.unavailable("Could not open Terminal. Click Sign in to try again, or allow Terminal to open .command files.") }
            if login || logout {
                connectionVersions[account.id] = UUID()
                authenticationRequired.insert(account.id)
                errors[account.id] = nil; schedules[account.id] = PollState()
                if logout || account.expectedIdentity == nil {
                    snapshots[account.id] = nil
                    clearCachedReading(account, preserveHistory: true)
                } else if snapshots[account.id] != nil {
                    cachedAccounts.insert(account.id)
                }
                claudeSignedIn[account.id] = false
                try? FileManager.default.removeItem(at: Paths.feed(account.id, root: root))
            }
            if let completion {
                claudeCompletions[account.id] = completion
                waitingForClaude[account.id] = Date()
                notice = "Finish Claude’s browser sign-in once. Ai-llowance will read your limits automatically; no chat or open Terminal is needed afterward."
            }
        } catch { notice = safeMessage(error); errors[account.id] = safeMessage(error) }
    }
    func cancelClaudeSignIn(_ account: Account) {
        waitingForClaude[account.id] = nil
        if let url = claudeCompletions.removeValue(forKey: account.id) { try? FileManager.default.removeItem(at: url) }
        errors[account.id] = "Sign-in not completed. Close its Terminal window before trying again."
        authenticationRequired.insert(account.id)
        var schedule = PollState(); schedule.failed(UsageError.authentication, at: Date()); schedules[account.id] = schedule
        notice = nil
    }
    func checkClaudeSignIns(at date: Date = Date()) {
        for (id, started) in waitingForClaude {
            guard let account = accounts.first(where: { $0.id == id }), let url = claudeCompletions[id] else { continue }
            if let data = try? Paths.readData(url, limit: 15), data.count < 16 {
                waitingForClaude[id] = nil; claudeCompletions[id] = nil
                try? FileManager.default.removeItem(at: url)
                if String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                    schedules[id] = PollState(); errors[id] = nil
                    authenticationRequired.remove(id); claudeSignedIn[id] = true
                } else {
                    errors[id] = "Claude sign-in did not finish. Try again; if Keychain is locked, unlock it first."
                    authenticationRequired.insert(id)
                    var schedule = PollState(); schedule.failed(UsageError.authentication, at: date); schedules[id] = schedule
                }
                notice = nil
            } else if date.timeIntervalSince(started) >= 600 { cancelClaudeSignIn(account) }
        }
    }
    func refreshFromToolbar() {
        guard !refreshing, !paused, !offline, !demo, !sleeping, !screenLocked else { return }
        rediscoverTools(force: false)
        for account in accounts where account.enabled && errors[account.id] != nil {
            if case .rateLimited = refreshFailures[account.id] { continue }
            // Keep the rejection count so manual checks cannot postpone sign-in guidance.
            schedules[account.id]?.nextAttempt = Date()
        }
        refresh(force: true)
    }

    func retryConnection(_ account: Account) {
        guard !paused else { notice = "Resume automatic refresh before retrying this account."; return }
        guard !offline else { notice = "You’re offline. This account will retry when the connection returns."; return }
        guard accounts.contains(where: { $0.id == account.id && $0.enabled }) else { return }
        if case .rateLimited = refreshFailures[account.id], let next = schedules[account.id]?.nextAttempt, next > Date() {
            notice = "This provider asked us to wait. Retry available at " + next.formatted(date: .omitted, time: .shortened) + "."
            return
        }
        schedules[account.id] = PollState()
        refresh(force: true, accountIDs: [account.id])
    }
    func needsSignIn(_ account: Account) -> Bool {
        authenticationRequired.contains(account.id) || (account.kind == .claudeCode && claudeSignedIn[account.id] == false)
            || (account.kind == .codex && !account.usesExistingCodex && account.expectedIdentity == nil && snapshots[account.id] == nil && errors[account.id] == nil)
    }
    func duplicateIdentity(_ account: Account) -> String? {
        guard let identity = snapshots[account.id]?.identity?.lowercased(), !identity.isEmpty else { return nil }
        return accounts.first { $0.id != account.id && $0.kind == account.kind && snapshots[$0.id]?.identity?.lowercased() == identity }?.name
    }
    func setAccountAppearance(_ account: Account, name: String, menu: String?, dashboard: String?, graph: String?) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !readOnly, !name.isEmpty, name.utf8.count <= 4096,
              [menu, dashboard, graph].compactMap({ $0 }).allSatisfy({ $0.range(of: "^[0-9A-Fa-f]{6}$", options: .regularExpression) != nil }),
              let index = accounts.firstIndex(where: { $0.id == account.id }) else { return false }
        let old = accounts[index]
        accounts[index].name = name
        accounts[index].menuColorHex = menu; accounts[index].dashboardColorHex = dashboard; accounts[index].graphColorHex = graph
        do { try persist(); return true }
        catch { accounts[index] = old; notice = "Could not save account appearance."; return false }
    }
    func rename(_ account: Account, to name: String) {
        guard name.utf8.count <= 4096, let index = accounts.firstIndex(where: { $0.id == account.id }), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let old = accounts[index].name
        accounts[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do { try persist() } catch { accounts[index].name = old; notice = "Could not save the account name." }
    }
    func replaceKey(_ account: Account, secret: String, scopeID: String? = nil) throws {
        guard !demo, !readOnly, account.kind.isAPI, accounts.contains(where: { $0.id == account.id }) else { throw UsageError.storage }
        guard !refreshingAccounts.contains(account.id), !removing else { throw UsageError.unavailable("Wait for this account’s refresh to finish, then save the key.") }
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty, !secret.contains("\n"), !secret.contains("\r") else { throw UsageError.missingCredential }
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { throw UsageError.storage }
        let previous = accounts[index]
        if let scopeID {
            guard account.kind == .xai, !scopeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, scopeID.utf8.count <= 4096 else { throw UsageError.invalidData }
            accounts[index].scopeID = scopeID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        accounts[index].credentialRevision = UUID()
        // Persist the generation before changing Keychain. A crash or a delayed cache
        // write must never restore readings made with the previous key.
        do { try persist() }
        catch { accounts[index] = previous; throw error }
        do { try keychain.save(secret, for: account.id) }
        catch {
            // Keep the new generation invalidating old disk readings, but don't
            // apply a new team scope when its credential could not be saved.
            accounts[index].scopeID = previous.scopeID
            try? persist()
            throw error
        }
        connectionVersions[account.id] = UUID()
        clearCachedReading(account)
        schedules[account.id] = PollState(); snapshots[account.id] = nil; errors[account.id] = nil
        retryConnection(accounts[index])
    }
    func toggle(_ account: Account) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index].enabled.toggle()
        do { try persist() } catch { accounts[index].enabled.toggle(); notice = "Could not save the account setting." }
        refresh()
    }
    func togglePause() {
        paused.toggle()
        do { try persist() } catch { paused.toggle(); notice = "Could not save the refresh setting." }
        if paused { refreshTask?.cancel() } else { refresh() }
        scheduleHeartbeat()
    }
    func remove(_ account: Account) async {
        guard !demo, !refreshing, !removing, signingIn == nil else { return }
        removing = true
        defer { removing = false }
        do {
            // Verify local settings are writable before changing any provider credentials.
            try persist()
            if account.kind.isAPI { try keychain.delete(account.id) }
            if account.kind == .codex && !account.usesExistingCodex {
                guard let executable else { throw UsageError.unavailable("Locate Codex CLI before removing this account so its stored sign-in can be cleared.") }
                try await CodexAdapter(executable: executable, root: root).logout(account: account)
            }
            if account.kind == .claudeCode { try ClaudeConnection.uninstall(account: account, root: root, existingConfig: existingClaudeConfig) }
            let old = accounts, oldBrowserChoice = browserChoices[account.id.uuidString]
            accounts.removeAll { $0.id == account.id }
            browserChoices[account.id.uuidString] = nil
            do { try persist() } catch { accounts = old; browserChoices[account.id.uuidString] = oldBrowserChoice; throw error }
            snapshots[account.id] = nil; errors[account.id] = nil; schedules[account.id] = nil; claudeSignedIn[account.id] = nil
            clearCachedReading(account)
            if selectedAccountID == account.id { selectedAccountID = nil }
            authenticationRequired.remove(account.id); connectionVersions[account.id] = nil
            waitingForClaude[account.id] = nil; claudeCompletions[account.id] = nil
            if account.kind == .claudeCode { try? FileManager.default.removeItem(at: Paths.feed(account.id, root: root)) }
            if account.kind == .codex && !account.usesExistingCodex { try? FileManager.default.removeItem(at: Paths.profile(account.id, root: root)) }
        } catch { notice = safeMessage(error) }
    }
    func refresh(force: Bool = false, accountIDs: Set<UUID>? = nil) {
        now = Date()
        defer { scheduleHeartbeat() }
        checkClaudeSignIns(at: now)
        guard !shuttingDown, !demo, !paused, !sleeping, !screenLocked, !removing, !offline else { return }
        if refreshing {
            if force {
                if let accountIDs { pendingAccountRetries.formUnion(accountIDs) }
                else { pendingManualRefresh = true }
            }
            return
        }
        let due = accounts.filter {
            $0.enabled && (accountIDs == nil || accountIDs!.contains($0.id)) && signingIn != $0.id && waitingForClaude[$0.id] == nil && (schedules[$0.id] ?? PollState()).shouldRefresh(at: now, manual: force)
        }
        guard !due.isEmpty else { return }
        refreshing = true
        refreshTask = Task {
            defer {
                refreshing = false
                let pending = pendingManualRefresh
                pendingManualRefresh = false
                let retries = pendingAccountRetries
                pendingAccountRetries.removeAll()
                if pending { refresh(force: true) }
                else if !retries.isEmpty { refresh(force: true, accountIDs: retries) }
                deliverAlerts()
                scheduleHeartbeat()
            }
            // Two independent lanes keep one slow provider from blocking every account.
            await withTaskGroup(of: Account.self) { group in
                // Interleave providers so several Claude accounts cannot occupy both lanes first.
                var queues = Dictionary(grouping: due, by: { $0.kind.provider })
                let providers = due.reduce(into: [MenuProvider]()) { order, account in
                    if !order.contains(account.kind.provider) { order.append(account.kind.provider) }
                }
                var ordered: [Account] = []
                while ordered.count < due.count {
                    for provider in providers where queues[provider]?.isEmpty == false {
                        ordered.append(queues[provider]!.removeFirst())
                    }
                }
                var pending = ordered
                var discovering: Set<ConnectionKind> = []
                var inFlight = 0
                // Serialize first-time identity binding within each provider. Otherwise
                // duplicate new connections would be assigned by response timing.
                while !pending.isEmpty || inFlight > 0 {
                    while inFlight < 2, let index = pending.firstIndex(where: {
                        $0.kind.isAPI || $0.expectedIdentity != nil || !discovering.contains($0.kind)
                    }) {
                        let account = pending.remove(at: index)
                        if !account.kind.isAPI && account.expectedIdentity == nil { discovering.insert(account.kind) }
                        inFlight += 1
                        group.addTask { await self.refreshAccount(account); return account }
                    }
                    guard let completed = await group.next() else { break }
                    inFlight -= 1
                    if !completed.kind.isAPI && completed.expectedIdentity == nil { discovering.remove(completed.kind) }
                    if Task.isCancelled { group.cancelAll(); break }
                }
            }
            now = Date()
        }
    }
    private func refreshAccount(_ account: Account) async {
        guard !Task.isCancelled, !shuttingDown else { return }
        // A queued request may predate a key/team correction. Its account copy
        // must not read the new key using the previous team's scope.
        guard accounts.contains(where: { $0.id == account.id && $0.credentialRevision == account.credentialRevision }) else { return }
        refreshingAccounts.insert(account.id)
        defer { refreshingAccounts.remove(account.id); now = Date() }
        if Task.isCancelled || paused || sleeping || screenLocked || offline { return }
        guard accounts.contains(where: { $0.id == account.id && $0.enabled }), signingIn != account.id, waitingForClaude[account.id] == nil else { return }
        let version = connectionVersions[account.id]
        let start = Date()
        var schedule = schedules[account.id] ?? PollState()
        do {
            var snapshot = try await fetchAccount(account, at: start)
            snapshot.freshnessInterval = account.kind.freshnessInterval
            _ = try snapshot.validated()
            try Task.checkCancellation()
            guard accounts.contains(where: { $0.id == account.id && $0.enabled }), connectionVersions[account.id] == version,
                  signingIn != account.id, waitingForClaude[account.id] == nil else { return }
            if !account.kind.isAPI, let index = accounts.firstIndex(where: { $0.id == account.id }) {
                let identity = try CodexIdentity.validate(snapshot, for: accounts[index], accounts: accounts, snapshots: snapshots)
                if accounts[index].expectedIdentity == nil {
                    accounts[index].expectedIdentity = identity
                    do { try persist() }
                    catch { accounts[index].expectedIdentity = nil; throw error }
                }
            }
            processAlert(snapshot, account: accounts.first(where: { $0.id == account.id }) ?? account)
            snapshots[account.id] = snapshot; errors[account.id] = nil; refreshFailures[account.id] = nil; networkFailures.remove(account.id); authenticationRequired.remove(account.id)
            cachedAccounts.remove(account.id)
            if let currentAccount = accounts.first(where: { $0.id == account.id }) { saveCachedReading(snapshot, account: currentAccount) }
            schedule.succeeded(at: Date(), interval: refreshInterval(for: account.kind, visible: interfaceVisible, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled))
            if account.kind == .claudeCode {
                claudeSignedIn[account.id] = true
                // Once direct usage works, restore the user's old status line. No bridge is needed.
                do {
                    if !restoredLegacyFeeds.contains(account.id) {
                        try claudeConnection().uninstall(account: account)
                        restoredLegacyFeeds.insert(account.id)
                    }
                }
                catch { notice = "Usage is connected, but the previous status-line setting could not be restored automatically." }
            }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, connectionVersions[account.id] == version,
                  accounts.contains(where: { $0.id == account.id && $0.enabled }) else { return }
            let retrySession = account.expectedIdentity != nil && !account.kind.isAPI
            schedule.failed(error, at: Date(), retrySession: retrySession)
            let confirmedAuthFailure = error as? UsageError == .authentication && (!retrySession || schedule.sessionRejections == 3)
            if confirmedAuthFailure || [.missingCredential, .forbidden].contains(error as? UsageError) {
                authenticationRequired.insert(account.id)
            }
            if let identityError = error as? UsageError {
                switch identityError {
                case .accountChanged, .duplicateAccount, .claudeDedicatedSignInRequired:
                    snapshots[account.id] = nil
                    clearCachedReading(account, preserveHistory: true)
                    authenticationRequired.insert(account.id)
                default: break
                }
            }
            if error is URLError { networkFailures.insert(account.id) } else { networkFailures.remove(account.id) }
            refreshFailures[account.id] = error as? UsageError ?? .unavailable("Refresh failed")
            errors[account.id] = schedule.sessionRejections == 1 || schedule.sessionRejections == 2
                ? "Rechecking the saved sign-in automatically." : safeMessage(error)
            if account.kind == .claudeCode && confirmedAuthFailure {
                claudeSignedIn[account.id] = false
            }
        }
        schedules[account.id] = schedule
    }
    private func fetchAccount(_ account: Account, at date: Date) async throws -> Snapshot {
        if let fetchOverride { return try await fetchOverride(account, date) }
        let adapter: any UsageAdapter
        switch account.kind {
        case .openAIAPI, .claudeAPI: adapter = costs
        case .openRouter, .vercelGateway, .xai: adapter = balances
        case .grokSubscription:
            guard let grokExecutable else { throw UsageError.unavailable("Install Grok CLI and run grok login, then choose Check again in Settings.") }
            adapter = GrokAdapter(executable: grokExecutable)
        case .copilot:
            guard let copilotExecutable else { throw UsageError.unavailable("Install Copilot CLI, then choose Check again in Settings.") }
            adapter = CopilotAdapter(executable: copilotExecutable)
        case .claudeCode:
            guard let claudeExecutable else { throw UsageError.unavailable("Install or locate Claude Code in Advanced connections to read usage.") }
            adapter = ClaudeUsageAdapter(executable: claudeExecutable, root: root)
        case .codex:
            guard let executable else { throw UsageError.unavailable("Install or locate Codex CLI in Advanced connections to read usage.") }
            adapter = CodexAdapter(executable: executable, root: root)
        }
        return try await adapter.fetch(account: account, now: date)
    }
    func signIn(_ account: Account, openBrowser: Bool = true) {
        guard signingIn == nil, waitingForClaude.isEmpty, !connectingClaude, !removing, let executable, !demo, !readOnly,
              accounts.contains(where: { $0.id == account.id }) else {
            notice = "Wait for refresh to finish and make sure Codex CLI is installed."; return
        }
        connectionVersions[account.id] = UUID()
        codexSignInURL = nil
        signingIn = account.id
        errors[account.id] = nil
        snapshots[account.id] = nil
        clearCachedReading(account, preserveHistory: true)
        loginTask = Task { [self] in
            do {
                try await CodexAdapter(executable: executable, root: root).login(account: account) { [weak self] url in
                    try await MainActor.run {
                        try Task.checkCancellation()
                        guard let self else { throw CancellationError() }
                        self.codexSignInURL = url
                        if openBrowser && !self.openLink(url, for: account) {
                            self.notice = "Browser did not open. Copy the sign-in link into the browser profile for this account."
                        }
                    }
                }
                schedules[account.id] = PollState(); errors[account.id] = nil; authenticationRequired.remove(account.id)
            } catch {
                errors[account.id] = error is CancellationError ? "Sign-in cancelled. Click Sign in to try again." : safeMessage(error)
                authenticationRequired.insert(account.id)
                var schedule = PollState(); schedule.failed(UsageError.authentication, at: Date()); schedules[account.id] = schedule
            }
            codexSignInURL = nil
            signingIn = nil
            if !authenticationRequired.contains(account.id) { refresh(force: true, accountIDs: [account.id]) }
        }
    }
    func copyCodexSignInLink() {
        guard signingIn != nil, let url = codexSignInURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }
    func openCodexSignInLink() {
        guard !demo, !shuttingDown, let id = signingIn, let url = codexSignInURL,
              let account = accounts.first(where: { $0.id == id }) else { return }
        if !openLink(url, for: account) {
            notice = "Could not open your browser. Copy the sign-in link and open it in the browser you use for this account."
        }
    }
    func cancelSignIn() { loginTask?.cancel() }
    func shutdown() async {
        shuttingDown = true
        heartbeat?.cancel(); heartbeat = nil; network.cancel()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers = []
        for observer in lockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        lockObservers = []
        refreshTask?.cancel(); loginTask?.cancel(); connectionTask?.cancel()
        diagnosticsTask?.cancel()
        notificationTask?.cancel()
        await refreshTask?.value
        await loginTask?.value
        await connectionTask?.value
        await diagnosticsTask?.value
        await cacheTask?.value
    }
    func chooseExecutable() { chooseTool(.codex) }
    func chooseClaudeExecutable() { chooseTool(.claudeCode) }
    func chooseGrokExecutable() { chooseTool(.grokSubscription) }
    func chooseCopilotExecutable() { chooseTool(.copilot) }
    private func chooseTool(_ kind: ConnectionKind) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = "Choose the installed \(kind.provider.title) CLI."
        let remember = NSButton(checkboxWithTitle: "Remember this location until the file changes", target: nil, action: nil)
        panel.accessoryView = remember
        guard panel.runModal() == .OK, let url = panel.url,
              let record = RememberedExecutable(url: url) else { return }
        if kind == .codex { executable = url }
        else if kind == .claudeCode { claudeExecutable = url }
        else if kind == .grokSubscription { grokExecutable = url }
        else { copilotExecutable = url }
        rememberedTools[kind.rawValue] = remember.state == .on ? record : nil
        do { try persist() } catch { notice = "Could not remember the CLI location." }
        let affected = Set(accounts.filter { $0.kind == kind }.map(\.id))
        for id in affected { schedules[id] = PollState() }
        refresh(force: true, accountIDs: affected)
    }
    private var lastToolScan = -Double.infinity
    func rediscoverTools(force: Bool = true) {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard !demo, force || uptime - lastToolScan >= 2 else { return }
        lastToolScan = uptime
        func detected(_ kind: ConnectionKind, current: URL?, discover: () -> URL?) -> URL? {
            if let record = rememberedTools[kind.rawValue] {
                if let valid = record.validatedURL { return valid }
                if notice == nil { notice = "A remembered CLI file changed. Choose its location again, or use the detected installation." }
                return discover()
            }
            return current.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil } ?? discover()
        }
        executable = detected(.codex, current: executable, discover: CodexAdapter.findExecutable)
        claudeExecutable = detected(.claudeCode, current: claudeExecutable, discover: ClaudeConnection.findExecutable)
        grokExecutable = detected(.grokSubscription, current: grokExecutable, discover: GrokAdapter.findExecutable)
        copilotExecutable = detected(.copilot, current: copilotExecutable, discover: CopilotAdapter.findExecutable)
        browserProfiles = BrowserProfile.discover()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        loginItemNeedsApproval = SMAppService.mainApp.status == .requiresApproval
    }
    func setInterfaceVisible(_ value: Bool) {
        let becameVisible = value && !interfaceVisible
        let changed = value != interfaceVisible
        interfaceVisible = value
        if changed {
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            for account in accounts {
                schedules[account.id]?.adjustHealthyInterval(refreshInterval(for: account.kind, visible: value, lowPower: lowPower))
            }
        }
        // Opening UI is not a manual refresh; retain the chosen cadence and backoff.
        if becameVisible { rediscoverTools(force: false); refresh() }
        scheduleHeartbeat()
    }
    private func scheduleHeartbeat() {
        guard !shuttingDown, let heartbeat else { return }
        let delay = heartbeatDelay(at: Date())
        heartbeat.schedule(deadline: .now() + delay, leeway: .seconds(delay > 60 ? 10 : 1))
    }
    // Expire displayed readings on time without increasing provider polling.
    // Past deadlines are ignored, so a paused/stale account never creates a busy loop.
    func heartbeatDelay(at date: Date) -> TimeInterval {
        var delay: TimeInterval = interfaceVisible ? 60 : 900
        for account in accounts where account.enabled {
            guard let snapshot = snapshots[account.id] else { continue }
            var boundaries = snapshot.applicableWindows(for: account.kind).compactMap(\.resetsAt)
            boundaries.append(snapshot.observedAt.addingTimeInterval((snapshot.freshnessInterval ?? 900) + 1))
            if snapshot.costUSD != nil, let periodStart = snapshot.periodStart {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(secondsFromGMT: 0)!
                if let nextMonth = calendar.date(byAdding: .month, value: 1, to: periodStart) { boundaries.append(nextMonth) }
            }
            for boundary in boundaries where boundary > date { delay = min(delay, boundary.timeIntervalSince(date)) }
        }
        if !waitingForClaude.isEmpty { delay = min(delay, 15) }
        if !paused && !offline && !sleeping && !screenLocked && !refreshing {
            for account in accounts where account.enabled && signingIn != account.id && waitingForClaude[account.id] == nil {
                delay = min(delay, max(1, (schedules[account.id]?.nextAttempt ?? date).timeIntervalSince(date)))
            }
        }
        return max(1, delay)
    }
    func connectGrok() {
        guard !demo, !readOnly, !removing else { return }
        rediscoverTools()
        guard grokExecutable != nil else { notice = "Install Grok CLI, then click Check again."; return }
        if let existing = accounts.first(where: { $0.kind == .grokSubscription }) {
            selectedAccountID = existing.id; retryConnection(existing); return
        }
        do {
            let account = try add(name: "Grok", kind: .grokSubscription, secret: "", existing: true)
            selectedAccountID = account.id
        } catch { notice = safeMessage(error) }
    }
    func openGrokSignIn() {
        guard !demo, let grokExecutable else { return }
        let file = root.appendingPathComponent("Grok/Sign in.command")
        let script = "#!/bin/zsh\nexport PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin\nunset XAI_API_KEY GROK_API_KEY GROK_HOME\n" + ShellQuote.argument(grokExecutable.path) + " login\nprintf '%s\n' 'Return to Ai-llowance and click Check sign-in.'\n"
        do { try Paths.writePrivate(Data(script.utf8), to: file, executable: true); _ = openExternal(file) }
        catch { notice = safeMessage(error) }
    }
    func connectCopilot() {
        guard !demo, !readOnly, !removing else { return }
        rediscoverTools()
        guard copilotExecutable != nil else { notice = "Install Copilot CLI, then click Check again."; return }
        if let existing = accounts.first(where: { $0.kind == .copilot }) {
            selectedAccountID = existing.id; retryConnection(existing); return
        }
        do {
            let account = try add(name: "Copilot", kind: .copilot, secret: "", existing: true)
            selectedAccountID = account.id
        } catch { notice = safeMessage(error) }
    }
    func openCopilotSignIn() {
        guard !demo, let copilotExecutable else { return }
        let file = root.appendingPathComponent("Copilot/Sign in.command")
        let script = "#!/bin/zsh\nexport PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin\nunset GH_TOKEN GITHUB_TOKEN COPILOT_GITHUB_TOKEN\n" + ShellQuote.argument(copilotExecutable.path) + " login\nprintf '%s\n' 'Return to Ai-llowance and click Check sign-in.'\n"
        do { try Paths.writePrivate(Data(script.utf8), to: file, executable: true); _ = openExternal(file) }
        catch { notice = safeMessage(error) }
    }
    func history(for account: Account) -> [UsageHistoryPoint] { usageHistory[account.id] ?? [] }
    func isCached(_ account: Account) -> Bool { cachedAccounts.contains(account.id) }
    private func saveCachedReading(_ snapshot: Snapshot, account: Account) {
        guard !demo, !readOnly else { return }
        var points = usageHistory[account.id] ?? []
        var point = UsageHistoryPoint(timestamp: snapshot.observedAt, remainingPercent: snapshot.displayWindow(for: account.kind)?.remainingPercent, balanceUSD: snapshot.balanceUSD, costUSD: snapshot.costUSD, windowID: snapshot.displayWindow(for: account.kind)?.id, resetsAt: snapshot.displayWindow(for: account.kind)?.resetsAt)
        let interval = refreshInterval(for: account.kind, visible: interfaceVisible, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        point.windowDurationMinutes = snapshot.displayWindow(for: account.kind)?.durationMinutes
        point.sessionRemainingPercent = snapshot.sessionWindow(for: account.kind)?.remainingPercent
        point.sessionResetsAt = snapshot.sessionWindow(for: account.kind)?.resetsAt
        point.continuityInterval = min(4500, max(1800, interval * 1.25))
        let status = AllowanceStatus.evaluate(snapshot: snapshot, kind: account.kind, now: now)
        if ![.unavailable, .stale, .restricted].contains(status.state),
           SnapshotCache.shouldAppend(point, after: points.last) {
            resetCycles[account.id] = ResetCycles.append(resetCycles[account.id] ?? [], previous: points.last, current: point, kind: account.kind)
            usageDays[account.id] = ConsumptionHistory.append(usageDays[account.id] ?? [], previous: points.last, current: point, kind: account.kind)
            if points.last?.timestamp == point.timestamp { points[points.count - 1] = point }
            else if points.last.map({ point.timestamp > $0.timestamp }) ?? true { points.append(point) }
        }
        usageHistory[account.id] = SnapshotCache.compact(points, now: snapshot.observedAt)
        let previous = cacheTask, root = root
        cacheTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            do { _ = try SnapshotCache(root: root).save(snapshot, for: account, interval: interval) }
            catch {
                await self?.reportHistorySaveFailure()
            }
        }
    }
    private func reportHistorySaveFailure() {
        // Preserve the live reading and never expose paths, provider output, or credentials.
        if notice == nil {
            notice = "A usage reading could not be saved on this Mac. Check available disk space and folder permissions. Live usage is still available, but this reading may be missing after restart."
        }
    }
    private func clearCachedReading(_ account: Account, preserveHistory: Bool = false) {
        cachedAccounts.remove(account.id)
        if !preserveHistory { usageHistory[account.id] = nil; usageDays[account.id] = nil; resetCycles[account.id] = nil }
        alerts.remove(account.id)
        pendingAlerts.removeAll { $0.accountID == account.id }
        guard !demo, !readOnly else { return }
        let previous = cacheTask, root = root, state = alerts
        cacheTask = Task.detached(priority: .utility) {
            await previous?.value
            if preserveHistory { try? SnapshotCache(root: root).invalidateSnapshot(account) }
            else { try? SnapshotCache(root: root).remove(account) }
            try? Paths.write(state, to: root.appendingPathComponent("alerts.json"))
        }
    }
    private func processAlert(_ snapshot: Snapshot, account: Account) {
        if let alert = alerts.observe(account: account, snapshot: snapshot, now: Date()), notificationsEnabled {
            pendingAlerts.append(alert)
        }
        if notificationsEnabled, menuPreferences.resetRemindersEnabled,
           let reminder = alerts.observeResetReminder(account: account, snapshot: snapshot, now: Date(),
                leadHours: menuPreferences.resetReminderLeadHours, minimumRemaining: menuPreferences.resetReminderMinimumPercent) {
            pendingAlerts.append(reminder)
        }
        if notificationsEnabled, menuPreferences.resetRemindersEnabled, menuPreferences.secondResetReminderEnabled,
           let reminder = alerts.observeResetReminder(account: account, snapshot: snapshot, now: Date(),
                leadHours: menuPreferences.secondResetReminderLeadHours, minimumRemaining: menuPreferences.secondResetReminderMinimumPercent, rule: 1) {
            pendingAlerts.append(reminder)
        }
    }
    private func deliverAlerts() {
        guard !demo, !readOnly else { return }
        let state = alerts, root = root, previous = cacheTask
        cacheTask = Task.detached(priority: .utility) {
            await previous?.value
            let file = root.appendingPathComponent("alerts.json")
            if let data = try? JSONEncoder().encode(state), (try? Paths.readData(file)) != data { try? Paths.writePrivate(data, to: file) }
        }
        let alerts = pendingAlerts; pendingAlerts = []
        guard notificationsEnabled, !alerts.isEmpty, !paused, !sleeping, !screenLocked, !offline else { return }
        let content = UNMutableNotificationContent()
        content.title = alerts.count == 1 ? alerts[0].title : "\(alerts.count) allowance updates"
        content.body = alerts.prefix(3).map { alert in
            let name = accounts.first(where: { $0.id == alert.accountID })?.name ?? "Account"
            return name + " · " + alert.message
        }.joined(separator: "\n")
        content.userInfo = ["accountID": alerts[0].accountID.uuidString]
        let request = UNNotificationRequest(identifier: "allowance-update", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
    func setLaunchAtLogin(_ enabled: Bool) {
        guard !demo else { return }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginItemNeedsApproval = SMAppService.mainApp.status == .requiresApproval
            if loginItemNeedsApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { notice = "macOS could not change launch at login. Open System Settings → General → Login Items." }
    }
    private func saveNotificationPreference(_ enabled: Bool) {
        let previous = notificationsEnabled
        notificationsEnabled = enabled
        do { try persist() }
        catch { notificationsEnabled = previous; notificationMessage = "Could not save the notification setting." }
    }
    func refreshNotificationAccess() {
        guard !demo, !shuttingDown, notificationTask == nil else { return }
        let version = notificationRequestVersion
        notificationTask = Task {
            let access = await notificationClient.read()
            guard version == notificationRequestVersion, !shuttingDown, !Task.isCancelled else { return }
            notificationAccess = access
            if access.canDeliver { notificationMessage = nil }
            if access.canDeliver && enableAfterNotificationSettings {
                enableAfterNotificationSettings = false
                notificationMessage = nil
                saveNotificationPreference(true)
            }
            notificationTask = nil
        }
    }
    func setNotificationsEnabled(_ enabled: Bool) {
        guard !demo, !readOnly, !shuttingDown else { return }
        notificationTask?.cancel(); notificationTask = nil
        notificationRequestVersion = UUID()
        let version = notificationRequestVersion
        notificationMessage = nil
        if notice?.hasPrefix("Could not enable notifications.") == true || notice?.hasPrefix("Allow notifications for Ai-llowance") == true { notice = nil }
        if !enabled {
            notificationPending = false; enableAfterNotificationSettings = false
            pendingAlerts = []; saveNotificationPreference(false)
            return
        }
        notificationPending = true
        notificationTask = Task {
            let initial = await notificationClient.read()
            guard version == notificationRequestVersion, !shuttingDown, !Task.isCancelled else { return }
            var access = initial
            var failureMessage: String?
            var accepted = initial.canDeliver
            if initial.authorization != .denied && !accepted {
                do {
                    accepted = try await notificationClient.request()
                    access = await notificationClient.read()
                    if access.authorization == .unknown && accepted { access = NotificationAccess(authorization: .allowed) }
                } catch {
                    // macOS may already have granted access despite an interrupted reply.
                    access = await notificationClient.read()
                    accepted = access.canDeliver
                    if !accepted && access.authorization != .denied { failureMessage = "macOS couldn’t check notification access. Try again or open Notifications Settings." }
                }
            }
            guard version == notificationRequestVersion, !shuttingDown, !Task.isCancelled else { return }
            notificationAccess = access
            notificationMessage = failureMessage
            notificationPending = false; notificationTask = nil
            if access.canDeliver || accepted && access.authorization != .denied {
                enableAfterNotificationSettings = false
                notificationMessage = nil; saveNotificationPreference(true)
            } else {
                enableAfterNotificationSettings = access.authorization == .denied
                if access.authorization == .notDetermined && notificationMessage == nil { notificationMessage = "Notification permission wasn’t granted. Try again when you’re ready." }
            }
        }
    }
    func openNotificationSettings() {
        guard !demo else { return }
        if !openExternal(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!) {
            notificationMessage = "Open System Settings → Notifications → Ai-llowance."
        }
    }
    func sendTestNotification() {
        guard !demo, notificationsEnabled, notificationAccess.canDeliver, notificationTask == nil else { return }
        notificationMessage = nil
        notificationTask = Task {
            do {
                try await notificationClient.test()
                guard !shuttingDown, !Task.isCancelled else { return }
                notificationMessage = "Test sent. Check Notification Center; Focus may silence banners."
            } catch {
                guard !shuttingDown, !Task.isCancelled else { return }
                notificationAccess = await notificationClient.read()
                notificationMessage = "The test couldn’t be sent. Check Notifications Settings and try again."
            }
            notificationTask = nil
        }
    }
    func browserProfileID(_ account: Account) -> String? { browserChoices[account.id.uuidString] }
    func setBrowserProfile(_ account: Account, id: String?) {
        guard id == nil || browserProfiles.contains(where: { $0.id == id }) else { return }
        let old = browserChoices[account.id.uuidString]
        browserChoices[account.id.uuidString] = id
        do { try persist() } catch { browserChoices[account.id.uuidString] = old; notice = "Could not save the browser choice." }
    }
    @discardableResult private func openLink(_ url: URL, for account: Account) -> Bool {
        if let profile = browserProfileID(account) {
            guard browserProfiles.contains(where: { $0.id == profile }),
                  let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
                notice = "The chosen Chrome profile is unavailable. Choose a browser profile again for this account."
                return false
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = ["--profile-directory=\(profile)", url.absoluteString]
            NSWorkspace.shared.openApplication(at: chrome, configuration: configuration) { [weak self] _, error in
                if error != nil { Task { @MainActor in self?.notice = "Chrome could not open the selected profile. Check the browser choice for this account." } }
            }
            return true
        }
        return openExternal(url)
    }
    func openUsage(_ account: Account) { _ = openLink(account.kind.dashboard, for: account) }
    func safeMessage(_ error: Error) -> String {
        if let known = error as? UsageError { return known.localizedDescription }
        if error is DecodingError { return UsageError.invalidData.localizedDescription }
        return "Could not refresh. Check the connection and try again. Last known data is preserved."
    }
}
