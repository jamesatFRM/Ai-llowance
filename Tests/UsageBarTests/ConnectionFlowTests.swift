import Foundation
import Testing
import UsageCore
@testable import UsageBar

private func fixtureRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnectionFlow-\(UUID().uuidString)")
    try Paths.prepare(root)
    return root
}
private func cli(_ root: URL, _ body: String) throws -> URL {
    let url = root.appendingPathComponent("fake-cli")
    try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url
}
@MainActor private func settle(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
        guard Date() < deadline else { throw UsageError.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }
}
private actor FetchGate {
    var continuation: CheckedContinuation<Snapshot, any Error>?
    var entered = false
    func fetch() async throws -> Snapshot {
        entered = true
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func finish(_ value: Snapshot) { continuation?.resume(returning: value); continuation = nil }
}
private actor CancelledRefreshProbe {
    var started = false
    var cancelled = false
    func fetch() async throws -> Snapshot {
        started = true
        do { try await Task.sleep(for: .seconds(30)) }
        catch { cancelled = error is CancellationError; throw error }
        Issue.record("Cancelled read must not finish")
        throw UsageError.server
    }
}
private actor QueuedSetupGate {
    var waiting: [UUID: CheckedContinuation<Snapshot, Never>] = [:]
    var targetRequests: [Account] = []
    func hold(_ account: Account) async -> Snapshot {
        await withCheckedContinuation { waiting[account.id] = $0 }
    }
    var heldCount: Int { waiting.count }
    func record(_ account: Account) { targetRequests.append(account) }
    func finish() {
        for continuation in waiting.values { continuation.resume(returning: Snapshot(observedAt: Date(), source: "Fixture", balanceUSD: 10)) }
        waiting.removeAll()
    }
}

@Test @MainActor func newClaudeConnectionDoesNotReuseDesktopOrGlobalSignIn() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    var opened = false
    let store = AppStore(root: root, monitor: false, openExternal: { _ in opened = true; return true })
    store.existingClaudeConfig = root.appendingPathComponent("existing")
    store.claudeExecutable = try cli(root, "printf 'not-json'; exit 1")
    store.connectSubscription(.claudeCode)
    try await settle { !store.connectingClaude }
    #expect(opened)
    let account = try #require(store.accounts.first)
    #expect(account.usesExistingClaude == false)
    #expect(store.waitingForClaude[account.id] != nil)
    store.cancelClaudeSignIn(account)
}

@Test @MainActor func failedTerminalLaunchLeavesAnObviousRetryAndNoWaitingState() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, openExternal: { _ in false })
    store.paused = true
    store.claudeExecutable = try cli(root, "exit 0")
    store.connectClaude(existing: false)
    try await settle { !store.connectingClaude }
    let account = try #require(store.accounts.first)
    #expect(store.waitingForClaude.isEmpty)
    #expect(store.needsSignIn(account))
    #expect(store.errors[account.id]?.contains("Could not open Terminal") == true)
}

@Test @MainActor func completingClaudeLoginImmediatelyClearsAuthenticationBackoff() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, fetch: { account, date in
        Snapshot(observedAt: date, identity: "fixture@example.com", source: "Isolated test")
    }, openExternal: { _ in true })
    store.claudeExecutable = try cli(root, "exit 0")
    let account = try store.add(name: "Claude", kind: .claudeCode, secret: "", existing: false, refreshAfter: false)
    store.openClaude(account, login: true)
    #expect(store.waitingForClaude[account.id] != nil)
    let folder = root.appendingPathComponent("ClaudeConnections/\(account.id.uuidString)")
    let script = try String(contentsOf: folder.appendingPathComponent("Connect Claude.command"), encoding: .utf8)
    #expect(script.contains("trap usagebar_finished EXIT"))
    let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-f", folder.appendingPathComponent("Connect Claude.command").path]
    process.standardOutput = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    store.refresh()
    try await settle { !store.refreshing }
    #expect(store.waitingForClaude.isEmpty)
    #expect(store.snapshots[account.id]?.identity == "fixture@example.com")
    #expect(!store.needsSignIn(account))
}

@Test @MainActor func reconnectDiscardsAnOlderRefreshResult() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let gate = FetchGate()
    let store = AppStore(root: root, monitor: false, fetch: { _, _ in try await gate.fetch() }, openExternal: { _ in true })
    store.claudeExecutable = try cli(root, "exit 0")
    let account = try store.add(name: "Claude", kind: .claudeCode, secret: "", existing: false, refreshAfter: false)
    store.refresh()
    while !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
    store.openClaude(account, login: true)
    await gate.finish(Snapshot(observedAt: Date(), identity: "old@example.com", source: "Old request"))
    try await settle { !store.refreshing }
    #expect(store.snapshots[account.id] == nil)
    #expect(store.waitingForClaude[account.id] != nil)
    #expect(store.claudeSignedIn[account.id] == false)
    store.cancelClaudeSignIn(account)
}

@Test @MainActor func failedAccountDoesNotBlockOtherAccountsAndRetryKeepsRateLimitBackoff() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let failed = Account(name: "Failed", kind: .codex)
    let healthy = Account(name: "Healthy", kind: .codex)
    let store = AppStore(root: root, monitor: false, fetch: { account, date in
        if account.id == failed.id { throw UsageError.rateLimited(900) }
        return Snapshot(observedAt: date, identity: "healthy@example.com", source: "Fixture")
    })
    store.accounts = [failed, healthy]
    store.refresh()
    try await settle { !store.refreshing }
    #expect(store.errors[failed.id] != nil)
    #expect(store.snapshots[healthy.id]?.identity == "healthy@example.com")
    #expect(!store.authenticationRequired.contains(failed.id))
    store.retryConnection(failed)
    #expect(!store.refreshing)
}

@Test @MainActor func expiredCodexLoginShowsRecoveryEvenWhenLastReadingExists() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let account = Account(name: "Codex", kind: .codex)
    let store = AppStore(root: root, monitor: false, fetch: { _, _ in throw UsageError.authentication })
    store.accounts = [account]
    store.snapshots[account.id] = Snapshot(observedAt: Date(), source: "Previous reading")
    store.refresh(); try await settle { !store.refreshing }
    #expect(store.snapshots[account.id] != nil)
    #expect(store.needsSignIn(account))
}

@Test @MainActor func abandonedClaudeLoginTimesOutAndCanBeRetried() throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, openExternal: { _ in true })
    store.claudeExecutable = try cli(root, "exit 0")
    let account = try store.add(name: "Claude", kind: .claudeCode, secret: "", existing: false, refreshAfter: false)
    store.openClaude(account, login: true)
    store.checkClaudeSignIns(at: Date().addingTimeInterval(601))
    #expect(store.waitingForClaude.isEmpty)
    #expect(store.needsSignIn(account))
    #expect(store.errors[account.id]?.contains("not completed") == true)
    store.openClaude(account, login: true)
    #expect(store.waitingForClaude[account.id] != nil)
    store.cancelClaudeSignIn(account)
}

@Test @MainActor func duplicateLabelsAreAvoidedAndDuplicateEmailsAreVisible() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, openExternal: { _ in true })
    store.paused = true; store.claudeExecutable = try cli(root, "exit 0")
    let previous = try store.add(name: "Claude 2", kind: .claudeCode, secret: "", existing: false, refreshAfter: false)
    store.connectClaude(existing: false); try await settle { !store.connectingClaude }
    let next = try #require(store.accounts.last)
    #expect(next.name != previous.name)
    store.snapshots[previous.id] = Snapshot(observedAt: Date(), identity: "Same@example.com", source: "Fixture")
    store.snapshots[next.id] = Snapshot(observedAt: Date(), identity: "same@example.com", source: "Fixture")
    #expect(store.duplicateIdentity(next) == previous.name)
    store.cancelClaudeSignIn(next)
}

@Test @MainActor func existingClaudeAPILoginIsNotReplacedBySubscriptionSetup() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, openExternal: { _ in true })
    store.paused = true
    store.existingClaudeConfig = root.appendingPathComponent("existing")
    try Paths.prepare(store.existingClaudeConfig)
    let existing = store.existingClaudeConfig.appendingPathComponent("settings.json")
    let original = Data(#"{"custom":"unchanged"}"#.utf8); try original.write(to: existing)
    store.claudeExecutable = try cli(root, "printf '%s' '{\"loggedIn\":true,\"authMethod\":\"api_key\"}'")
    store.connectClaude(existing: true)
    try await settle { !store.connectingClaude }
    let account = try #require(store.accounts.first)
    #expect(account.usesExistingClaude == false)
    #expect(try Data(contentsOf: existing) == original)
    #expect(store.waitingForClaude[account.id] != nil)
    store.connectClaude(existing: true)
    #expect(store.accounts.count == 1) // Repeated clicks while signing in cannot create duplicates.
    store.cancelClaudeSignIn(account)
}

@Test @MainActor func cancellingCodexLoginPreservesRetryInsteadOfOverwritingItWithARefreshError() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, fetch: { _, _ in throw UsageError.authentication }, openExternal: { _ in Issue.record("Copy-only sign-in must not open the default browser"); return true })
    store.executable = try cli(root, """
    while IFS= read -r line; do
      case "$line" in
        *'"method":"initialize"'*) printf '%s\\n' '{"id":1,"result":{}}' ;;
        *'account/login/start'*) printf '%s\\n' '{"id":2,"result":{"authUrl":"https://auth.openai.com/fixture","loginId":"one"}}' ;;
      esac
    done
    """)
    let account = try store.add(name: "OpenAI", kind: .codex, secret: "", existing: false, refreshAfter: false)
    store.signIn(account, openBrowser: false)
    try await settle { store.codexSignInURL != nil }
    #expect(store.codexSignInURL?.host == "auth.openai.com")
    #expect(!String(decoding: try Paths.readData(root.appendingPathComponent("accounts.json")), as: UTF8.self).contains("authUrl"))
    store.cancelSignIn()
    try await settle { store.signingIn == nil && !store.refreshing }
    #expect(store.errors[account.id]?.contains("cancelled") == true)
    #expect(store.needsSignIn(account))
    #expect(store.codexSignInURL == nil)
}

@Test @MainActor func basicCodexSetupKeepsEachSignInSeparateAndCanContinueInBrowser() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    var opened: [URL] = []
    let store = AppStore(root: root, monitor: false, openExternal: { opened.append($0); return true })
    store.paused = true
    store.executable = try cli(root, """
    while IFS= read -r line; do
      case "$line" in
        *'"method":"initialize"'*) printf '%s\\n' '{"id":1,"result":{}}' ;;
        *'account/login/start'*) printf '%s\\n' '{"id":2,"result":{"authUrl":"https://auth.openai.com/fixture","loginId":"one"}}' ;;
      esac
    done
    """)
    store.openCodexSignInLink()
    #expect(opened.isEmpty)
    store.connectSubscription(.codex)
    try await settle { store.codexSignInURL != nil }
    let first = try #require(store.accounts.first)
    #expect(!first.usesExistingCodex)
    #expect(FileManager.default.fileExists(atPath: Paths.profile(first.id, root: root).path))
    #expect(opened.count == 1)
    store.connectSubscription(.codex)
    #expect(store.accounts.count == 1)
    store.cancelSignIn(); try await settle { store.signingIn == nil }

    store.connectSubscription(.codex)
    try await settle { store.codexSignInURL != nil }
    let second = try #require(store.accounts.last)
    #expect(second.id != first.id && !second.usesExistingCodex)
    #expect(opened.count == 1) // A second account waits for an explicit browser choice.
    store.openCodexSignInLink()
    #expect(opened.count == 2 && opened.last?.host == "auth.openai.com")
    store.cancelSignIn(); try await settle { store.signingIn == nil }
    store.openCodexSignInLink()
    #expect(opened.count == 2 && store.codexSignInURL == nil)
    await store.shutdown()
}

@Test @MainActor func failedContinueInBrowserKeepsThePendingLinkForRecovery() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, openExternal: { _ in false })
    store.paused = true
    store.executable = try cli(root, """
    while IFS= read -r line; do
      case "$line" in
        *'"method":"initialize"'*) printf '%s\\n' '{"id":1,"result":{}}' ;;
        *'account/login/start'*) printf '%s\\n' '{"id":2,"result":{"authUrl":"https://auth.openai.com/fixture","loginId":"one"}}' ;;
      esac
    done
    """)
    let account = try store.add(name: "Codex", kind: .codex, secret: "", existing: false, refreshAfter: false)
    store.signIn(account, openBrowser: false)
    try await settle { store.codexSignInURL != nil }
    store.openCodexSignInLink()
    #expect(store.notice?.contains("Copy the sign-in link") == true)
    #expect(store.signingIn == account.id && store.codexSignInURL != nil)
    store.cancelSignIn(); try await settle { store.signingIn == nil }
    await store.shutdown()
}

@Test @MainActor func incompleteAPISetupFailsBeforeSavingCredentialsOrAddingAnAccount() throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false)
    #expect(throws: UsageError.invalidData) {
        try store.add(name: "API", kind: .xai, secret: "fixture", existing: false, scopeID: String(repeating: "x", count: 4097))
    }
    #expect(throws: (any Error).self) { try store.add(name: "API", kind: .xai, secret: "fixture", existing: false) }
    #expect(throws: UsageError.missingCredential) { try store.add(name: "API", kind: .vercelGateway, secret: "  ", existing: false) }
    #expect(store.accounts.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("accounts.json").path))
}

@Test @MainActor func invalidKeyRetryKeepsTheSameAccountScopeAndVerifiedReading() throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let account = Account(name: "API", kind: .xai, scopeID: "original-team")
    let store = AppStore(root: root, monitor: false)
    store.accounts = [account]
    let reading = Snapshot(observedAt: Date(), source: "Fixture", balanceUSD: 12)
    store.snapshots[account.id] = reading
    for key in ["   ", "first\nsecond", "first\rsecond"] {
        #expect(throws: UsageError.missingCredential) { try store.replaceKey(account, secret: key, scopeID: "new-team") }
        #expect(store.accounts == [account])
        #expect(store.snapshots[account.id] == reading)
    }
}

@Test @MainActor func failedKeyRetryPersistenceRollsBackScopeAndKeepsTheSameAccount() throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let account = Account(name: "API", kind: .xai, scopeID: "original-team")
    let store = AppStore(root: root, monitor: false)
    store.accounts = [account]
    // Make settings unwritable before Keychain can be touched.
    try FileManager.default.createDirectory(at: root.appendingPathComponent("accounts.json"), withIntermediateDirectories: false)
    #expect(throws: UsageError.storage) { try store.replaceKey(account, secret: "fixture", scopeID: "corrected-team") }
    #expect(store.accounts == [account])
    #expect(!store.refreshing)
}

@Test @MainActor func correctingAnAPIAccountDiscardsQueuedRequestsForItsPreviousTeam() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let gate = QueuedSetupGate()
    let first = Account(name: "First", kind: .xai, scopeID: "first-team"), second = Account(name: "Second", kind: .xai, scopeID: "second-team")
    let target = Account(name: "Target", kind: .xai, scopeID: "previous-team")
    let store = AppStore(root: root, monitor: false, fetch: { account, date in
        if account.id != target.id { return await gate.hold(account) }
        await gate.record(account)
        return Snapshot(observedAt: date, source: "Fixture", balanceUSD: 20)
    })
    store.accounts = [first, second, target]
    store.refresh()
    let deadline = Date().addingTimeInterval(5)
    while await gate.heldCount != 2 {
        guard Date() < deadline else { throw UsageError.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }
    var corrected = target
    corrected.scopeID = "corrected-team"; corrected.credentialRevision = UUID()
    store.accounts[2] = corrected
    store.retryConnection(corrected)
    await gate.finish()
    try await settle { !store.refreshing && store.snapshots[target.id] != nil }
    let requests = await gate.targetRequests
    #expect(requests.count == 1)
    #expect(requests.first?.scopeID == "corrected-team")
    #expect(store.snapshots[target.id]?.balanceUSD == 20)
    await store.shutdown()
}

@Test @MainActor func corruptSettingsArePreservedAndAddingAccountsFailsClosed() throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("accounts.json")
    let original = Data("broken settings".utf8); try original.write(to: url)
    let store = AppStore(root: root, monitor: false, openExternal: { _ in Issue.record("Must not open login"); return false })
    #expect(throws: UsageError.storage) { try store.add(name: "Test", kind: .codex, secret: "", existing: false) }
    store.connectClaude(existing: false)
    store.connectOpenAI()
    #expect(try Data(contentsOf: url) == original)
    #expect(store.accounts.isEmpty)
}

@Test @MainActor func offlineAndPausedStatesDoNotStartReads() throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, fetch: { _, _ in
        Issue.record("Paused/offline accounts must not read providers")
        throw UsageError.server
    })
    store.accounts = [Account(name: "Test", kind: .codex)]
    store.offline = true; store.refresh(force: true)
    #expect(!store.refreshing)
    store.offline = false; store.paused = true; store.refresh(force: true)
    #expect(!store.refreshing)
}

@Test @MainActor func duplicateAccountIDsAndOversizedSettingsFailClosed() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let account = Account(name: "Duplicate", kind: .codex)
    struct Settings: Encodable { let accounts: [Account]; let paused = false }
    let file = root.appendingPathComponent("accounts.json")
    let duplicate = try JSONEncoder().encode(Settings(accounts: [account, account]))
    for original in [duplicate, Data(repeating: 32, count: 2_000_001)] {
        try original.write(to: file)
        let store = AppStore(root: root, monitor: false)
        #expect(store.accounts.isEmpty)
        #expect(store.notice != nil)
        #expect(throws: UsageError.storage) { try store.add(name: "New", kind: .codex, secret: "", existing: false) }
        await store.remove(account)
        #expect(try Data(contentsOf: file) == original)
    }
}

@Test @MainActor func shareDemoDoesNotLoadOrWriteRealSettingsOrReadProviders() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("accounts.json")
    let original = Data("invalid private settings".utf8); try original.write(to: file)
    let store = AppStore(demo: true, root: root, fetch: { _, _ in
        Issue.record("Demo must never read a real provider")
        throw UsageError.server
    })
    #expect(store.accounts.count == 4)
    #expect(store.snapshots.values.allSatisfy { $0.identity?.hasSuffix("@example.com") == true })
    store.refresh(force: true); store.setShowAccountNames(true)
    #expect(!store.refreshing)
    #expect(try Data(contentsOf: file) == original)
    await store.shutdown()
}

@Test @MainActor func shutdownCancelsPendingRefreshAndPreventsRestart() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let probe = CancelledRefreshProbe()
    let store = AppStore(root: root, monitor: false, fetch: { _, _ in try await probe.fetch() })
    store.accounts = [Account(name: "Test", kind: .codex)]
    store.refresh()
    #expect(store.refreshing)
    let deadline = Date().addingTimeInterval(10)
    while !(await probe.started) {
        guard Date() < deadline else { throw UsageError.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }
    // Observe in-flight cancellation directly; parallel fixtures share the main actor.
    await store.shutdown()
    #expect(await probe.cancelled)
    #expect(!store.refreshing)
    #expect(store.snapshots.isEmpty)
    store.refresh(force: true)
    #expect(!store.refreshing)
}

@Test @MainActor func shutdownCancelsOwnedLoginAndClaudeConnectionChecks() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(root: root, monitor: false, openExternal: { _ in Issue.record("Cancelled login must not open a browser"); return false })
    let executable = try cli(root, "exec /bin/sleep 60")
    store.executable = executable; store.claudeExecutable = executable
    let account = try store.add(name: "OpenAI", kind: .codex, secret: "", existing: false, refreshAfter: false)
    store.signIn(account)
    try await Task.sleep(for: .milliseconds(100))
    await store.shutdown()
    #expect(store.signingIn == nil)
    let claude = AppStore(root: root.appendingPathComponent("separate"), monitor: false, openExternal: { _ in true })
    claude.claudeExecutable = executable; claude.existingClaudeConfig = root.appendingPathComponent("existing")
    claude.connectClaude(existing: true)
    try await Task.sleep(for: .milliseconds(100))
    await claude.shutdown()
    #expect(!claude.connectingClaude)
    #expect(claude.accounts.count == 1)
    #expect(claude.accounts.first?.usesExistingClaude == false)
}


@Test @MainActor func backgroundMonitoringStartsDueWorkWithoutActorIsolationCrash() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    // A real utility timer must enter MainActor safely, then stay quiet after success.
    let store = AppStore(root: root, monitor: true, fetch: { _, date in
        Snapshot(observedAt: date, identity: "fixture@example.com", source: "Fixture")
    })
    let account = Account(name: "Fixture", kind: .codex)
    store.accounts = [account]
    let deadline = Date().addingTimeInterval(10)
    while (store.snapshots[account.id] == nil || store.refreshing) && Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
    #expect(store.snapshots[account.id]?.identity == "fixture@example.com")
    #expect(!store.refreshing)
    await store.shutdown()
}

@Test @MainActor func sharedClaudeReconnectPreservesIdentityAndUsesDedicatedProfile() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    var opened: URL?
    let store = AppStore(root: root, monitor: false, openExternal: { opened = $0; return true })
    store.paused = true
    store.claudeExecutable = try cli(root, "exit 0")
    var account = Account(name: "Personal", kind: .claudeCode, usesExistingClaude: true)
    account.expectedIdentity = "personal@example.com"
    account.graphColorHex = "abcdef"
    store.accounts = [account]
    store.openClaude(account, login: true)
    let migrated = try #require(store.accounts.first)
    #expect(migrated.id == account.id)
    #expect(migrated.expectedIdentity == account.expectedIdentity)
    #expect(migrated.graphColorHex == account.graphColorHex)
    #expect(migrated.usesExistingClaude == false)
    let script = try String(contentsOf: try #require(opened), encoding: .utf8)
    #expect(script.contains(ShellQuote.argument(Paths.claudeProfile(account.id, root: root).path)))
    #expect(!script.contains("auth logout" + "\n"))
    store.cancelClaudeSignIn(migrated)
    await store.shutdown()
    let reloaded = AppStore(root: root, monitor: false)
    #expect(reloaded.accounts.first == migrated)
    await reloaded.shutdown()
}

@Test @MainActor func connectingASecondClaudeKeepsItsPromptAndProtectsTheFirstAccount() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    var launches: [URL] = []
    let store = AppStore(root: root, monitor: false, fetch: { _, date in
        Snapshot(observedAt: date, identity: "first@example.com", source: "Fixture")
    }, openExternal: { launches.append($0); return true })
    store.claudeExecutable = try cli(root, "exit 0")
    let first = try store.add(name: "First", kind: .claudeCode, secret: "", existing: false, refreshAfter: false)
    store.connectSubscription(.claudeCode)
    try await settle { !store.connectingClaude }
    let second = try #require(store.accounts.last)
    #expect(first.id != second.id)
    store.retryConnection(first)
    try await settle { !store.refreshing }
    #expect(store.notice?.contains("Finish Claude") == true)
    store.openClaude(first, login: true)
    store.openClaude(first, logout: true)
    #expect(launches.count == 1)
    #expect(Set(store.waitingForClaude.keys) == [second.id])
    #expect(store.snapshots[first.id]?.identity == "first@example.com")
    store.cancelClaudeSignIn(second)
    store.openClaude(first, login: true)
    #expect(launches.count == 2)
    #expect(Set(store.waitingForClaude.keys) == [first.id])
    await store.shutdown()
}

@Test @MainActor func unlockingResumesOnlyDueOrCredentialBlockedAccounts() async throws {
    let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let cli = Account(name: "CLI", kind: .grokSubscription)
    let api = Account(name: "API", kind: .vercelGateway)
    actor Reader {
        var counts: [UUID:Int] = [:]
        func fetch(_ account: Account, at date: Date) throws -> Snapshot {
            counts[account.id, default: 0] += 1
            if account.kind == .vercelGateway { throw UsageError.rateLimited(3600) }
            if counts[account.id] == 1 { throw UsageError.authentication }
            return Snapshot(observedAt: date, identity: "one@example.com", source: "Fixture")
        }
    }
    var pinned = cli; pinned.expectedIdentity = "one@example.com"
    let reader = Reader()
    let store = AppStore(root: root, monitor: false, fetch: { a, d in try await reader.fetch(a, at: d) })
    store.accounts = [pinned,api]
    store.refresh(); try await settle { !store.refreshing }
    store.setScreenLocked(true); store.refresh(force: true)
    #expect(!store.refreshing)
    store.setScreenLocked(false); try await settle { !store.refreshing }
    #expect(store.snapshots[cli.id]?.identity == pinned.expectedIdentity)
    #expect(await reader.counts[api.id] == 1)
    #expect(!store.needsSignIn(pinned))
    await store.shutdown()
}
