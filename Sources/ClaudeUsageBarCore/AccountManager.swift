import Foundation

/// Orchestrates capturing, switching, and reverting accounts by moving credential
/// blobs between the Claude Code Keychain item and per-account vault items.
public struct AccountManager {
    private let credentialStore: CredentialStore
    private let store: AccountStore
    private let claudeConfigStore: any ClaudeConfigStore
    private let claudeCodeService: String
    private let now: () -> Date

    public enum ManagerError: Error, Equatable {
        case noSelfAccount
        case accountNotFound
        case noActiveClaudeCredential
        case rollbackIncomplete
    }

    public init(credentialStore: CredentialStore,
                store: AccountStore,
                claudeConfigStore: any ClaudeConfigStore = ClaudeConfigFileStore(),
                claudeCodeService: String = ClaudeometerConstants.claudeCodeKeychainService,
                now: @escaping () -> Date = Date.init) {
        self.credentialStore = credentialStore
        self.store = store
        self.claudeConfigStore = claudeConfigStore
        self.claudeCodeService = claudeCodeService
        self.now = now
    }

    /// The `acct` attribute needed to update the Claude Code item in place.
    private func claudeCodeAccount() -> String {
        // The "Claude Code" fallback only applies if the live attribute read fails;
        // the real value is confirmed by the human Keychain spike
        // (docs/superpowers/spikes/keychain-roundtrip.md).
        (try? credentialStore.accountAttribute(service: claudeCodeService)) ?? "Claude Code"
    }

    /// Snapshots whatever is currently in the Claude Code item into a new vault
    /// account. Marking `isSelf` clears any previous self flag.
    @discardableResult
    public func captureCurrent(label: String, isSelf: Bool) throws -> Account {
        try recoverPendingTransaction()
        guard let blob = try credentialStore.read(service: claudeCodeService) else {
            throw ManagerError.noActiveClaudeCredential
        }
        var file = try store.loadForRecovery()
        // accountEmail stays nil in M1 (real email arrives with the profile call in
        // M2). Never persist any fragment of the token to disk.
        let account = Account(id: UUID(), label: label, accountEmail: nil, isSelf: isSelf, addedAt: now())
        file.pendingCredentialDeletions.append(account.id)
        try store.save(file)
        do {
            try credentialStore.write(service: account.keychainService, account: account.id.uuidString, blob: blob)
        } catch {
            try? cleanupPendingCredentialDeletions()
            throw error // durable tombstone remains if immediate cleanup also fails
        }
        if isSelf {
            file.accounts = file.accounts.map { var a = $0; a.isSelf = false; return a }
        }
        file.accounts.append(account)
        file.pendingCredentialDeletions.removeAll { $0 == account.id }
        do {
            try store.save(file)
        } catch {
            try? credentialStore.delete(service: account.keychainService)
            try? cleanupPendingCredentialDeletions()
            throw error
        }
        return account
    }

    /// Stores a `blob` received from a lender (e.g. via `BorrowCrypto.open`)
    /// into a new vault item as a switchable, non-self account. Unlike
    /// `captureCurrent`, this never touches the live Claude Code item — the
    /// blob comes from the caller. Returns the `Account` so the caller can
    /// then `switchTo(accountId:duration:)` it.
    @discardableResult
    public func importAccount(label: String, blob: CredentialBlob) throws -> Account {
        try recoverPendingTransaction()
        var file = try store.loadForRecovery()
        // Borrowed accounts are ephemeral — sweep any stale ones (not the active
        // borrow) before importing, so repeated borrows don't pile up duplicates.
        let activeId = file.activeBorrow?.activeAccountId
        let stale = file.accounts.filter { Self.isEphemeralBorrow($0) && $0.id != activeId }.map(\.id)
        file.accounts.removeAll { stale.contains($0.id) }
        for id in stale where !file.pendingCredentialDeletions.contains(id) {
            file.pendingCredentialDeletions.append(id)
        }

        let account = Account(id: UUID(), label: label, accountEmail: nil, isSelf: false, addedAt: now(), isBorrowed: true)
        file.pendingCredentialDeletions.append(account.id)
        try store.save(file)
        do {
            try credentialStore.write(service: account.keychainService, account: account.id.uuidString, blob: blob)
        } catch {
            try? cleanupPendingCredentialDeletions()
            throw error // durable tombstone remains if immediate cleanup also fails
        }
        file.accounts.append(account)
        file.pendingCredentialDeletions.removeAll { $0 == account.id }
        do {
            try store.save(file)
        } catch {
            try? credentialStore.delete(service: account.keychainService)
            try? cleanupPendingCredentialDeletions()
            throw error
        }
        try? cleanupPendingCredentialDeletions()
        return account
    }

    /// True for accounts that should not outlive their borrow: those explicitly
    /// flagged `isBorrowed`, plus legacy "… (borrowed)" imports written before the
    /// flag existed (never the self account).
    private static func isEphemeralBorrow(_ account: Account) -> Bool {
        !account.isSelf && (account.isBorrowed || account.label.hasSuffix("(borrowed)"))
    }

    /// Switches the Claude Code item to `accountId`'s blob for `duration` seconds.
    /// Switching to the self account is equivalent to `revert()`.
    public func switchTo(accountId: UUID, duration: TimeInterval,
                         existingClaudeProcessIDs: Set<Int32> = []) throws {
        try recoverPendingTransaction()
        var file = try store.loadForRecovery()
        guard let target = file.account(id: accountId) else { throw ManagerError.accountNotFound }
        guard let selfAccount = file.selfAccount else { throw ManagerError.noSelfAccount }

        if target.isSelf {
            try revert(existingClaudeProcessIDs: existingClaudeProcessIDs)
            return
        }

        guard let targetBlob = try credentialStore.read(service: target.keychainService) else {
            throw ManagerError.accountNotFound
        }
        let previousLiveBlob = try credentialStore.read(service: claudeCodeService)
        // Keep self's vault copy current before journaling. A crash here changes
        // only a backup, while a crash after the journal is recoverable.
        if file.activeBorrow == nil, let previousLiveBlob {
            try credentialStore.write(service: selfAccount.keychainService,
                                      account: selfAccount.id.uuidString, blob: previousLiveBlob)
        }

        let previousAccountId = file.activeBorrow?.activeAccountId ?? selfAccount.id
        guard file.account(id: previousAccountId) != nil else { throw ManagerError.accountNotFound }
        let oauthAccount = try claudeConfigStore.oauthAccountSnapshot()
        file.pendingTransaction = AccountSwitchTransaction(
            previousAccountId: previousAccountId,
            previousLiveCredentialWasPresent: previousLiveBlob != nil,
            oauthAccount: oauthAccount
        )
        try store.save(file)

        do {
            // Profile first: until the Keychain write, a newly launched Claude
            // process still sees the old credential and resolves its own profile.
            try claudeConfigStore.invalidateOAuthAccount()
            try credentialStore.write(service: claudeCodeService, account: claudeCodeAccount(), blob: targetBlob)
            file.activeBorrow = ActiveBorrow(
                activeAccountId: target.id,
                selfAccountId: selfAccount.id,
                startedAt: now(),
                revertAt: now().addingTimeInterval(BorrowDuration.clamp(duration))
            )
            file.pendingTransaction = nil
            file.profileInvalidationPending = true
            file.profileInvalidationProcessIDs = existingClaudeProcessIDs.sorted()
            try store.save(file)
        } catch {
            do {
                try recoverPendingTransaction()
            } catch {
                throw ManagerError.rollbackIncomplete
            }
            throw error
        }
        try? cleanupPendingCredentialDeletions()
    }

    /// Restores the self account's blob into the Claude Code item and clears the
    /// borrow. No-op when not borrowing.
    public func revert(existingClaudeProcessIDs: Set<Int32> = []) throws {
        try recoverPendingTransaction()
        var file = try store.loadForRecovery()
        guard let borrow = file.activeBorrow else {
            try? cleanupPendingCredentialDeletions()
            return
        }
        guard let selfAccount = file.account(id: borrow.selfAccountId) else { throw ManagerError.noSelfAccount }
        guard let selfBlob = try credentialStore.read(service: selfAccount.keychainService) else {
            throw ManagerError.noActiveClaudeCredential
        }
        let previousLiveBlob = try credentialStore.read(service: claudeCodeService)
        let borrowedAccounts = file.accounts.filter { Self.isEphemeralBorrow($0) }
        let oauthAccount = try claudeConfigStore.oauthAccountSnapshot()

        file.pendingTransaction = AccountSwitchTransaction(
            previousAccountId: borrow.activeAccountId,
            previousLiveCredentialWasPresent: previousLiveBlob != nil,
            oauthAccount: oauthAccount
        )
        try store.save(file)

        file.activeBorrow = nil
        // Borrowed accounts don't outlive their borrow — drop them all (metadata
        // + Keychain items) so the vault doesn't accumulate stale "… (borrowed)"
        // entries. User-saved accounts (captureCurrent) are untouched.
        file.accounts.removeAll { Self.isEphemeralBorrow($0) }
        for id in borrowedAccounts.map(\.id) where !file.pendingCredentialDeletions.contains(id) {
            file.pendingCredentialDeletions.append(id)
        }

        do {
            try claudeConfigStore.invalidateOAuthAccount()
            try credentialStore.write(service: claudeCodeService, account: claudeCodeAccount(), blob: selfBlob)
            file.pendingTransaction = nil
            file.profileInvalidationPending = true
            file.profileInvalidationProcessIDs = existingClaudeProcessIDs.sorted()
            try store.save(file)
        } catch {
            do {
                try recoverPendingTransaction()
            } catch {
                throw ManagerError.rollbackIncomplete
            }
            throw error
        }

        // Cleanup failures remain as durable tombstones and are retried on launch.
        try? cleanupPendingCredentialDeletions()
    }

    /// Repairs an interrupted switch/revert and retries orphan-secret cleanup.
    /// Safe to call repeatedly; durable markers are cleared only after success.
    public func reconcilePendingWork() throws {
        try recoverPendingTransaction()
        var firstError: Error?
        do { try cleanupPendingCredentialDeletions() } catch { firstError = error }
        do { try invalidatePendingProfileCache() } catch {
            if firstError == nil { firstError = error }
        }
        if let firstError { throw firstError }
    }

    /// Called after no Claude processes remain. One final invalidation guarantees
    /// the next process resolves identity from Keychain, then ends periodic work.
    public func finishProfileReconciliation() throws {
        var file = try store.loadForRecovery()
        guard file.profileInvalidationPending else { return }
        try claudeConfigStore.invalidateOAuthAccount()
        file.profileInvalidationPending = false
        file.profileInvalidationProcessIDs = nil
        try store.save(file)
    }

    private func recoverPendingTransaction() throws {
        var file = try store.loadForRecovery()
        guard let transaction = file.pendingTransaction else { return }

        // A normal mutation only ever removes the cached profile; it never writes
        // the target profile. Restoring the previous credential first is therefore
        // consistent whether invalidation failed (old profile remains) or succeeded
        // (the profile is absent), and avoids making rollback depend on invalidation.
        if transaction.previousLiveCredentialWasPresent {
            guard let previous = file.account(id: transaction.previousAccountId),
                  let previousBlob = try credentialStore.read(service: previous.keychainService) else {
                throw ManagerError.noActiveClaudeCredential
            }
            try credentialStore.write(service: claudeCodeService,
                                      account: claudeCodeAccount(), blob: previousBlob)
        } else {
            try credentialStore.delete(service: claudeCodeService)
        }
        try claudeConfigStore.restoreOAuthAccount(transaction.oauthAccount)
        file.pendingTransaction = nil
        try store.save(file)
    }

    private func cleanupPendingCredentialDeletions() throws {
        var file = try store.loadForRecovery()
        var firstError: Error?
        for id in file.pendingCredentialDeletions {
            let service = ClaudeometerConstants.vaultServicePrefix + id.uuidString
            do {
                try credentialStore.delete(service: service)
                file.pendingCredentialDeletions.removeAll { $0 == id }
                try store.save(file)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    private func invalidatePendingProfileCache() throws {
        let file = try store.loadForRecovery()
        guard file.profileInvalidationPending else { return }
        try claudeConfigStore.invalidateOAuthAccount()
    }

    public func snapshot() -> AccountsFile {
        store.load()
    }
}
