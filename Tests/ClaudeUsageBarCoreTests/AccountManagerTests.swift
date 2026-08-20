import Testing
import Foundation
@testable import ClaudeUsageBarCore

/// In-memory CredentialStore for deterministic tests.
final class FakeCredentialStore: CredentialStore, @unchecked Sendable {
    var items: [String: CredentialBlob] = [:]
    var acctAttribute: String? = "Claude Code"
    var deleteFailures: Set<String> = []
    var failingWriteNumbers: Set<Int> = []
    var writeCount = 0
    var onWrite: (() -> Void)?

    func read(service: String) throws -> CredentialBlob? { items[service] }
    func write(service: String, account: String, blob: CredentialBlob) throws {
        writeCount += 1
        if failingWriteNumbers.contains(writeCount) { throw FakeConfigError.credentialWriteFailed }
        items[service] = blob
        onWrite?()
    }
    func delete(service: String) throws {
        if deleteFailures.contains(service) { throw FakeConfigError.credentialDeleteFailed }
        items[service] = nil
    }
    func accountAttribute(service: String) throws -> String? { acctAttribute }
}

private enum FakeConfigError: Error, Equatable {
    case cannotInvalidate
    case credentialWriteFailed
    case credentialDeleteFailed
}

private final class FailingClaudeConfigStore: ClaudeConfigStore, @unchecked Sendable {
    func oauthAccountSnapshot() throws -> OAuthAccountSnapshot { OAuthAccountSnapshot(json: Data("{}".utf8)) }
    func invalidateOAuthAccount() throws { throw FakeConfigError.cannotInvalidate }
    func restoreOAuthAccount(_ snapshot: OAuthAccountSnapshot) throws {}
}

private final class EventLog: @unchecked Sendable {
    var values: [String] = []
}

private final class RecordingClaudeConfigStore: ClaudeConfigStore, @unchecked Sendable {
    let events: EventLog
    init(events: EventLog) { self.events = events }
    func oauthAccountSnapshot() throws -> OAuthAccountSnapshot { OAuthAccountSnapshot(json: nil) }
    func invalidateOAuthAccount() throws { events.values.append("profile") }
    func restoreOAuthAccount(_ snapshot: OAuthAccountSnapshot) throws {}
}

@Suite struct AccountManagerTests {
    let ccService = ClaudeometerConstants.claudeCodeKeychainService

    func makeManager(_ fake: FakeCredentialStore, dir: URL, now: @escaping () -> Date = { Date(timeIntervalSince1970: 1000) }) -> AccountManager {
        AccountManager(
            credentialStore: fake,
            store: AccountStore(directory: dir),
            claudeConfigStore: ClaudeConfigFileStore(fileURL: dir.appendingPathComponent(".claude.json")),
            now: now
        )
    }

    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cbmgr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func blob(_ s: String) -> CredentialBlob { CredentialBlob(raw: Data(s.utf8)) }

    @Test func captureSelfStoresBlobAndMarksSelf() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())

        let account = try mgr.captureCurrent(label: "Me", isSelf: true)

        #expect(account.isSelf == true)
        #expect(fake.items[account.keychainService] == blob("MY-CREDS"))
        #expect(mgr.snapshot().selfAccount?.id == account.id)
    }

    @Test func captureWithNoActiveCredentialThrows() throws {
        let mgr = makeManager(FakeCredentialStore(), dir: try tempDir())
        #expect(throws: AccountManager.ManagerError.noActiveClaudeCredential) {
            try mgr.captureCurrent(label: "Me", isSelf: true)
        }
    }

    @Test func onlyOneSelfAccount() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("A")
        let mgr = makeManager(fake, dir: try tempDir())
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("B")
        _ = try mgr.captureCurrent(label: "NewMe", isSelf: true)
        #expect(mgr.snapshot().accounts.filter { $0.isSelf }.count == 1)
    }

    @Test func switchWritesTargetBlobAndRecordsBorrow() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        let me = try mgr.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("PRIYA-CREDS")
        let priya = try mgr.captureCurrent(label: "Priya", isSelf: false)
        // restore my creds as the active item before switching
        fake.items[ccService] = blob("MY-CREDS")

        try mgr.switchTo(accountId: priya.id, duration: 7200)

        #expect(fake.items[ccService] == blob("PRIYA-CREDS"))         // active is Priya
        #expect(fake.items[me.keychainService] == blob("MY-CREDS"))   // self backed up
        let borrow = mgr.snapshot().activeBorrow
        #expect(borrow?.activeAccountId == priya.id)
        #expect(borrow?.selfAccountId == me.id)
        #expect(borrow?.revertAt == Date(timeIntervalSince1970: 1000 + 7200))
    }

    @Test func switchInvalidatesCachedOAuthAccount() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let dir = try tempDir()
        let configURL = dir.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"old-account"},"numStartups":9}"#.utf8).write(to: configURL)
        let mgr = makeManager(fake, dir: dir)
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("OTHER-CREDS")
        let other = try mgr.captureCurrent(label: "Other", isSelf: false)
        fake.items[ccService] = blob("MY-CREDS")

        try mgr.switchTo(accountId: other.id, duration: 3600)

        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        #expect(config?["oauthAccount"] == nil)
        #expect(config?["numStartups"] as? Int == 9)
    }

    @Test func switchRestoresCredentialWhenProfileInvalidationFails() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let dir = try tempDir()
        let bootstrap = makeManager(fake, dir: dir)
        _ = try bootstrap.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("OTHER-CREDS")
        let other = try bootstrap.captureCurrent(label: "Other", isSelf: false)
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = AccountManager(
            credentialStore: fake,
            store: AccountStore(directory: dir),
            claudeConfigStore: FailingClaudeConfigStore()
        )

        #expect(throws: FakeConfigError.cannotInvalidate) {
            try mgr.switchTo(accountId: other.id, duration: 3600)
        }

        #expect(fake.items[ccService] == blob("MY-CREDS"))
        #expect(mgr.snapshot().activeBorrow == nil)
    }

    @Test func switchInvalidatesProfileBeforeInstallingTargetCredential() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let dir = try tempDir()
        let bootstrap = makeManager(fake, dir: dir)
        _ = try bootstrap.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("OTHER-CREDS")
        let other = try bootstrap.captureCurrent(label: "Other", isSelf: false)
        fake.items[ccService] = nil
        let events = EventLog()
        fake.onWrite = { events.values.append("credential") }
        let manager = AccountManager(
            credentialStore: fake,
            store: AccountStore(directory: dir),
            claudeConfigStore: RecordingClaudeConfigStore(events: events)
        )

        try manager.switchTo(accountId: other.id, duration: 3600)

        #expect(events.values == ["profile", "credential"])
    }

    @Test func incompleteRollbackStaysJournaledForLaunchRecovery() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let dir = try tempDir()
        let bootstrap = makeManager(fake, dir: dir)
        _ = try bootstrap.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("OTHER-CREDS")
        let other = try bootstrap.captureCurrent(label: "Other", isSelf: false)
        fake.items[ccService] = blob("MY-CREDS")
        fake.writeCount = 0
        fake.failingWriteNumbers = [2, 3] // target install, then rollback restore
        let events = EventLog()
        let manager = AccountManager(
            credentialStore: fake,
            store: AccountStore(directory: dir),
            claudeConfigStore: RecordingClaudeConfigStore(events: events)
        )

        #expect(throws: AccountManager.ManagerError.rollbackIncomplete) {
            try manager.switchTo(accountId: other.id, duration: 3600)
        }

        #expect(manager.snapshot().pendingTransaction != nil)
    }

    @Test func reconcilePendingSwitchRestoresPreviousCredentialAndProfile() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let dir = try tempDir()
        let configURL = dir.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"self-account"},"other":1}"#.utf8).write(to: configURL)
        let manager = makeManager(fake, dir: dir)
        let me = try manager.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("OTHER-CREDS")
        _ = try manager.captureCurrent(label: "Other", isSelf: false)
        let configStore = ClaudeConfigFileStore(fileURL: configURL)
        let profile = try configStore.oauthAccountSnapshot()
        try configStore.invalidateOAuthAccount()
        var file = manager.snapshot()
        file.pendingTransaction = AccountSwitchTransaction(
            previousAccountId: me.id,
            previousLiveCredentialWasPresent: true,
            oauthAccount: profile
        )
        try AccountStore(directory: dir).save(file)

        try manager.reconcilePendingWork()

        #expect(fake.items[ccService] == blob("MY-CREDS"))
        #expect(manager.snapshot().pendingTransaction == nil)
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        let oauth = config?["oauthAccount"] as? [String: Any]
        #expect(oauth?["accountUuid"] as? String == "self-account")
    }

    @Test func reconcileRestoresAnOriginallyMissingLiveCredentialAsMissing() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let dir = try tempDir()
        let manager = makeManager(fake, dir: dir)
        let me = try manager.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("TRANSITIONAL-CREDS")
        var file = manager.snapshot()
        file.pendingTransaction = AccountSwitchTransaction(
            previousAccountId: me.id,
            previousLiveCredentialWasPresent: false,
            oauthAccount: OAuthAccountSnapshot(json: nil)
        )
        try AccountStore(directory: dir).save(file)

        try manager.reconcilePendingWork()

        #expect(fake.items[ccService] == nil)
        #expect(manager.snapshot().pendingTransaction == nil)
    }

    @Test func successfulSwitchKeepsProfileReconciliationPendingUntilFinished() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let dir = try tempDir()
        let manager = makeManager(fake, dir: dir)
        _ = try manager.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("OTHER-CREDS")
        let other = try manager.captureCurrent(label: "Other", isSelf: false)
        fake.items[ccService] = blob("MY-CREDS")

        try manager.switchTo(accountId: other.id, duration: 3600, existingClaudeProcessIDs: [101, 202])
        #expect(manager.snapshot().profileInvalidationPending == true)
        #expect(manager.snapshot().profileInvalidationProcessIDs == [101, 202])

        try manager.finishProfileReconciliation()
        #expect(manager.snapshot().profileInvalidationPending == false)
        #expect(manager.snapshot().profileInvalidationProcessIDs == nil)
    }

    @Test func revertRestoresSelf() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("PRIYA-CREDS")
        let priya = try mgr.captureCurrent(label: "Priya", isSelf: false)
        fake.items[ccService] = blob("MY-CREDS")
        try mgr.switchTo(accountId: priya.id, duration: 7200)

        try mgr.revert()

        #expect(fake.items[ccService] == blob("MY-CREDS"))
        #expect(mgr.snapshot().activeBorrow == nil)
    }

    @Test func switchingWhileBorrowingKeepsSelfBackupIntact() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        let me = try mgr.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("A-CREDS"); let a = try mgr.captureCurrent(label: "A", isSelf: false)
        fake.items[ccService] = blob("B-CREDS"); let b = try mgr.captureCurrent(label: "B", isSelf: false)
        fake.items[ccService] = blob("MY-CREDS")

        try mgr.switchTo(accountId: a.id, duration: 3600)   // now borrowing A (self backed up)
        try mgr.switchTo(accountId: b.id, duration: 3600)   // switch to B while borrowing

        #expect(fake.items[ccService] == blob("B-CREDS"))
        #expect(fake.items[me.keychainService] == blob("MY-CREDS")) // self NOT clobbered by A's blob
        #expect(mgr.snapshot().activeBorrow?.activeAccountId == b.id)
    }

    @Test func switchingToSelfReverts() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        let me = try mgr.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("PRIYA-CREDS"); let priya = try mgr.captureCurrent(label: "Priya", isSelf: false)
        fake.items[ccService] = blob("MY-CREDS")
        try mgr.switchTo(accountId: priya.id, duration: 3600)

        try mgr.switchTo(accountId: me.id, duration: 3600)

        #expect(fake.items[ccService] == blob("MY-CREDS"))
        #expect(mgr.snapshot().activeBorrow == nil)
    }

    @Test func switchToUnknownAccountThrows() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)
        #expect(throws: AccountManager.ManagerError.accountNotFound) {
            try mgr.switchTo(accountId: UUID(), duration: 3600)
        }
    }

    @Test func importAccountStoresBlobAsNonSelfAccount() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)

        let imported = try mgr.importAccount(label: "Bob", blob: blob("BOB-CREDS"))

        #expect(imported.isSelf == false)
        #expect(imported.accountEmail == nil)
        #expect(fake.items[imported.keychainService] == blob("BOB-CREDS"))
        #expect(mgr.snapshot().accounts.contains(imported))
        // importAccount never touches the live Claude Code item.
        #expect(fake.items[ccService] == blob("MY-CREDS"))
    }

    @Test func importAccountThenSwitchToWritesBlobIntoClaudeCodeItem() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        let me = try mgr.captureCurrent(label: "Me", isSelf: true)

        let imported = try mgr.importAccount(label: "Bob", blob: blob("BOB-CREDS"))
        try mgr.switchTo(accountId: imported.id, duration: 3600)

        #expect(fake.items[ccService] == blob("BOB-CREDS"))          // active is Bob
        #expect(fake.items[me.keychainService] == blob("MY-CREDS"))  // self backed up
        let borrow = mgr.snapshot().activeBorrow
        #expect(borrow?.activeAccountId == imported.id)
        #expect(borrow?.selfAccountId == me.id)
    }

    @Test func revertRemovesBorrowedAccount() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)
        let borrowed = try mgr.importAccount(label: "krish (borrowed)", blob: blob("KRISH-CREDS"))
        try mgr.switchTo(accountId: borrowed.id, duration: 3600)

        try mgr.revert()

        #expect(mgr.snapshot().accounts.contains { $0.id == borrowed.id } == false)  // metadata gone
        #expect(fake.items[borrowed.keychainService] == nil)                          // keychain item gone
        #expect(mgr.snapshot().accounts.filter { $0.isSelf }.count == 1)              // self remains
    }

    @Test func failedBorrowedSecretCleanupIsPersistedAndRetried() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let dir = try tempDir()
        let mgr = makeManager(fake, dir: dir)
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)
        let borrowed = try mgr.importAccount(label: "Borrowed", blob: blob("BORROWED-CREDS"))
        try mgr.switchTo(accountId: borrowed.id, duration: 3600)
        fake.deleteFailures.insert(borrowed.keychainService)

        try mgr.revert()

        #expect(mgr.snapshot().pendingCredentialDeletions == [borrowed.id])
        #expect(fake.items[borrowed.keychainService] == blob("BORROWED-CREDS"))

        fake.deleteFailures.remove(borrowed.keychainService)
        try mgr.reconcilePendingWork()
        #expect(mgr.snapshot().pendingCredentialDeletions.isEmpty)
        #expect(fake.items[borrowed.keychainService] == nil)
    }

    @Test func importSweepsStaleBorrowedAccounts() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)

        let first = try mgr.importAccount(label: "krish (borrowed)", blob: blob("K1"))
        let second = try mgr.importAccount(label: "krish (borrowed)", blob: blob("K2"))

        let borrowed = mgr.snapshot().accounts.filter { $0.isBorrowed }
        #expect(borrowed.count == 1)                       // no accumulation of stale borrows
        #expect(borrowed.first?.id == second.id)
        #expect(fake.items[first.keychainService] == nil)  // stale keychain item swept
    }

    @Test func revertKeepsUserSavedAccounts() throws {
        let fake = FakeCredentialStore()
        fake.items[ccService] = blob("MY-CREDS")
        let mgr = makeManager(fake, dir: try tempDir())
        _ = try mgr.captureCurrent(label: "Me", isSelf: true)
        fake.items[ccService] = blob("PRIYA-CREDS")
        let priya = try mgr.captureCurrent(label: "Priya", isSelf: false)   // user-saved, not borrowed
        fake.items[ccService] = blob("MY-CREDS")
        let borrowed = try mgr.importAccount(label: "krish (borrowed)", blob: blob("KRISH"))
        try mgr.switchTo(accountId: borrowed.id, duration: 3600)

        try mgr.revert()

        #expect(mgr.snapshot().accounts.contains { $0.id == priya.id })                 // user-saved kept
        #expect(mgr.snapshot().accounts.contains { $0.id == borrowed.id } == false)     // borrowed removed
    }
}
