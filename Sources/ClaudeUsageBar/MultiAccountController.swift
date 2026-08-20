import AppKit
import ClaudeUsageBarCore
import os

/// `@MainActor` bridge between `ClaudeUsageBarCore`'s `AccountManager` and the
/// menu-bar UI. It caches account state, schedules revert/recovery timers, and
/// builds `NSMenuItem`s from that cache.
@MainActor
final class MultiAccountController {
    private let manager: AccountManager
    private let detector = ClaudeProcessDetector()
    private let logger = Logger(subsystem: "Claudeometer", category: "MultiAccountController")
    private var revertTimer: Timer?
    private var recoveryTimer: Timer?
    /// Exit-only monitors for the exact Claude processes that existed when the
    /// credential changed. Cancelling these sources only stops observation; it
    /// never sends a signal to the observed process.
    private var profileExitSources: [Int32: any DispatchSourceProcess] = [:]
    private var observedExitedProfileProcessIDs: Set<Int32> = []
    private let profileExitQueue = DispatchQueue(
        label: "Claudeometer.ClaudeProfileExit",
        qos: .userInitiated
    )
    /// One-shot timer firing 10 minutes before `revertTimer`, so the borrower
    /// gets an early warning instead of only finding out when the badge
    /// disappears. Invalidated everywhere `revertTimer` is (see
    /// `scheduleRevert`/`switchBack`).
    private var endingSoonTimer: Timer?

    /// Cached copy of `manager.snapshot()`. Refreshed only on `reload()` (called
    /// from `start()` and after every mutation) so the 12fps status-image redraw
    /// never has to hit disk.
    private var state: AccountsFile = AccountsFile()

    /// Called whenever accounts or borrow state change, so the UI can re-render.
    var onChange: (() -> Void)?

    /// Fires ~10 minutes before an active borrow auto-reverts, with the
    /// borrowed account's label. `AppDelegate` posts a local notification.
    var onBorrowEndingSoon: ((String) -> Void)?

    /// Fires when a borrow ends via the AUTO-revert path (the revert timer
    /// firing) — never for a user-initiated "Switch back to Me". `AppDelegate`
    /// posts a local notification.
    var onBorrowEnded: ((String) -> Void)?

    /// Outcome of attempting to switch to an account, so the caller can surface
    /// real failures instead of silently no-oping.
    enum SwitchOutcome {
        case switched(claudeRunning: Bool)
        case failed(String)
    }

    init() {
        let base = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
            .appendingPathComponent("Claudeometer", isDirectory: true)
        self.manager = AccountManager(credentialStore: SecurityCLICredentialStore(),
                                      store: AccountStore(directory: base))
    }

    /// First-run self-capture and auto-revert scheduling.
    func start() {
        guard reconcileOrScheduleRetry() else {
            reload()
            scheduleRevert()
            onChange?()
            return
        }
        if manager.snapshot().selfAccount == nil {
            // Capture whatever Claude Code is currently logged in as, as "Me".
            // Best-effort: the user may not have run `claude /login` yet, so this
            // is allowed to fail silently here — no alert on launch.
            _ = try? manager.captureCurrent(label: "Me", isSelf: true)
        }
        reload()
        scheduleRevert()
        onChange?()
    }

    /// Refreshes the cached snapshot from disk. Call after any mutation, before
    /// notifying `onChange`.
    private func reload() {
        state = manager.snapshot()
    }

    /// The menu-bar badge string, or nil when running on the self account. Reads
    /// the cached snapshot (no disk I/O) but still computes the live remaining
    /// time on every call so the countdown keeps ticking.
    var badge: (text: String, isBorrowing: Bool)? {
        guard let borrow = state.activeBorrow,
              let active = state.account(id: borrow.activeAccountId) else { return nil }
        let secs = Int(borrow.remaining(now: Date()))
        let text = "\u{2194} \(active.label) \(secs / 3600):" + String(format: "%02d", (secs % 3600) / 60)
        return (text, true)
    }

    /// True while a borrowed account is active locally. When this is false but
    /// the relay still lists one of our borrows as live, the borrow ended
    /// without the relay being told — `BorrowController.poll` uses this to
    /// revoke the stale borrow so the board's "borrowing from…" tag clears.
    var isBorrowing: Bool { state.activeBorrow != nil }

    /// The Keychain service holding the user's OWN credential — the self vault
    /// item while borrowing, else the live Claude Code item.
    func ownUsageService(claudeCodeService: String) -> String {
        state.ownUsageKeychainService(claudeCodeService: claudeCodeService)
    }

    /// Label + remaining time of the active borrow, for the popover banner.
    var activeBorrowStatus: (label: String, remaining: TimeInterval)? {
        guard let borrow = state.activeBorrow,
              let active = state.account(id: borrow.activeAccountId) else { return nil }
        return (active.label, max(0, borrow.remaining(now: Date())))
    }

    /// Builds the account section for the `•••` menu, from the cached snapshot.
    func accountMenuItems(target: AnyObject) -> [NSMenuItem] {
        let file = state
        var items: [NSMenuItem] = []

        let header = NSMenuItem(title: "Accounts", action: nil, keyEquivalent: "")
        header.isEnabled = false
        items.append(header)

        for account in file.accounts {
            // Borrowed accounts are ephemeral one-time credentials — never list them
            // as manually switchable. The active borrow surfaces via the menu-bar
            // badge and the "Switch back to Me" item below.
            if !account.isSelf && (account.isBorrowed || account.label.hasSuffix("(borrowed)")) { continue }
            let active = file.activeBorrow?.activeAccountId == account.id
                || (file.activeBorrow == nil && account.isSelf)
            let item = NSMenuItem(title: account.label, action: #selector(AppDelegate.accountMenuTapped(_:)),
                                  keyEquivalent: "")
            item.target = target
            item.state = active ? .on : .off
            item.representedObject = account.id.uuidString
            if !account.isSelf { item.submenu = durationSubmenu(for: account.id, target: target) }
            items.append(item)
        }

        let add = NSMenuItem(title: "Save current login as account…",
                             action: #selector(AppDelegate.saveCurrentAccountTapped), keyEquivalent: "")
        add.target = target
        items.append(add)

        if file.activeBorrow != nil, let me = file.selfAccount {
            let back = NSMenuItem(title: "Switch back to \(me.label)",
                                  action: #selector(AppDelegate.switchBackTapped), keyEquivalent: "")
            back.target = target
            items.append(back)
        }
        return items
    }

    private func durationSubmenu(for accountId: UUID, target: AnyObject) -> NSMenu {
        let menu = NSMenu()
        for seconds in BorrowDuration.presets {
            let mins = Int(seconds / 60)
            let title = mins % 60 == 0 ? "Use for \(mins / 60)h" : "Use for \(mins)m"
            let item = NSMenuItem(title: title, action: #selector(AppDelegate.useAccountTapped(_:)),
                                  keyEquivalent: "")
            item.target = target
            item.representedObject = "\(accountId.uuidString)|\(Int(seconds))"
            menu.addItem(item)
        }
        return menu
    }

    // MARK: actions invoked by AppDelegate

    /// True when `id` is the self ("Me") account, per the cached snapshot. Lets
    /// the UI detect the self row explicitly instead of using badge-presence as
    /// a proxy.
    func isSelfAccount(id: UUID) -> Bool {
        state.selfAccount?.id == id
    }

    /// Attempts to snapshot the current Claude Code login as a new named account.
    /// Returns nil on success, or a user-facing error message on failure.
    func saveCurrentAccount(label: String) -> String? {
        do {
            _ = try manager.captureCurrent(label: label, isSelf: false)
            _ = reconcileOrScheduleRetry()
            reload()
            onChange?()
            return nil
        } catch {
            return "No active Claude Code login found. Use the Login item to sign in first."
        }
    }

    /// Attempts to switch to `id` for `seconds`. Reports the real outcome instead
    /// of swallowing failures.
    func useAccount(id: UUID, seconds: TimeInterval) -> SwitchOutcome {
        if state.selfAccount == nil {
            // No self account captured yet (e.g. first switch attempt before any
            // successful `claude /login`). Try once more, lazily, so a self
            // account can still be established later in the session.
            _ = try? manager.captureCurrent(label: "Me", isSelf: true)
            reload()
        }
        do {
            let existingClaudeProcessIDs = detector.runningClaudeProcessIDs()
            armProfileProcessExitObservers(existingClaudeProcessIDs)
            try manager.switchTo(
                accountId: id,
                duration: seconds,
                existingClaudeProcessIDs: existingClaudeProcessIDs
            )
            _ = reconcileOrScheduleRetry()
            reload()
            scheduleRevert()
            onChange?()
            return .switched(claudeRunning: detector.isClaudeRunning())
        } catch {
            _ = reconcileOrScheduleRetry()
            return .failed(Self.friendlyMessage(for: error))
        }
    }

    /// Switches to a credential blob received via the M3 borrow handshake:
    /// imports it as a new vault account, then switches to it for `seconds`,
    /// arming the same auto-revert timer and menu-bar badge `useAccount`
    /// uses. This is the single path all borrowed-credential switching goes
    /// through — `BorrowController` holds no credential-switching logic of its
    /// own. Returns nil on success, or a user-facing error message on failure.
    func switchToBorrowed(label: String, blob: CredentialBlob, seconds: TimeInterval) -> String? {
        if state.selfAccount == nil {
            // Mirrors `useAccount`: no self account captured yet (e.g. before any
            // successful `claude /login`). Try once more, lazily.
            _ = try? manager.captureCurrent(label: "Me", isSelf: true)
            reload()
        }
        do {
            let account = try manager.importAccount(label: label, blob: blob)
            let existingClaudeProcessIDs = detector.runningClaudeProcessIDs()
            armProfileProcessExitObservers(existingClaudeProcessIDs)
            try manager.switchTo(
                accountId: account.id,
                duration: seconds,
                existingClaudeProcessIDs: existingClaudeProcessIDs
            )
            _ = reconcileOrScheduleRetry()
            reload()
            scheduleRevert()
            onChange?()
            return nil
        } catch {
            _ = reconcileOrScheduleRetry()
            return Self.friendlyMessage(for: error)
        }
    }

    /// Reverts an active borrow back to the self account. `notify` should only
    /// be `true` from the AUTO-revert path (the revert timer firing) — a
    /// manual "Switch back to Me" tap is user-initiated and shouldn't post a
    /// "borrow ended" notification. The borrowed label is captured BEFORE
    /// `manager.revert()` runs, since `state` no longer has it afterward.
    @discardableResult
    func switchBack(notify: Bool = false) -> String? {
        let borrowedLabel = state.activeBorrow.flatMap { state.account(id: $0.activeAccountId)?.label }
        do {
            let existingClaudeProcessIDs = detector.runningClaudeProcessIDs()
            armProfileProcessExitObservers(existingClaudeProcessIDs)
            try manager.revert(existingClaudeProcessIDs: existingClaudeProcessIDs)
            _ = reconcileOrScheduleRetry()
        } catch {
            logger.error("account revert failed: \(String(describing: error), privacy: .public)")
            _ = reconcileOrScheduleRetry()
            reload()
            scheduleRevert(minimumDelay: 60)
            onChange?()
            return Self.friendlyMessage(for: error)
        }
        revertTimer?.invalidate()
        revertTimer = nil
        endingSoonTimer?.invalidate()
        endingSoonTimer = nil
        reload()
        onChange?()
        if notify, let borrowedLabel {
            onBorrowEnded?(borrowedLabel)
        }
        return nil
    }

    func isClaudeRunning() -> Bool { detector.isClaudeRunning() }

    private func scheduleRevert(minimumDelay: TimeInterval = 1) {
        revertTimer?.invalidate()
        endingSoonTimer?.invalidate()
        guard let borrow = state.activeBorrow, let active = state.account(id: borrow.activeAccountId) else { return }
        let delay = max(minimumDelay, borrow.remaining(now: Date()))
        let label = active.label
        revertTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                // AUTO-revert path — notify the borrower their access just ended.
                _ = self?.switchBack(notify: true)
            }
        }
        if delay > 600 {
            endingSoonTimer = Timer.scheduledTimer(withTimeInterval: delay - 600, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    self?.onBorrowEndingSoon?(label)
                }
            }
        }
    }

    /// Maps `AccountManager.ManagerError` to a friendlier, user-facing message;
    /// falls back to `localizedDescription` for anything else.
    private static func friendlyMessage(for error: Error) -> String {
        switch error {
        case AccountManager.ManagerError.noSelfAccount:
            return "No account captured yet. Use the Login item to sign in first, then try again."
        case AccountManager.ManagerError.accountNotFound:
            return "That account no longer exists. It may have been removed."
        case AccountManager.ManagerError.noActiveClaudeCredential:
            return "No active Claude Code login found. Use the Login item to sign in first."
        case AccountManager.ManagerError.rollbackIncomplete:
            return "The account switch could not be completed or safely rolled back. Claudeometer will keep retrying recovery; do not remove saved accounts yet."
        default:
            return error.localizedDescription
        }
    }

    private func reconcileOrScheduleRetry() -> Bool {
        do {
            try manager.reconcilePendingWork()
            var pending = manager.snapshot()
            if pending.profileInvalidationPending {
                let runningProcessIDs = detector.runningClaudeProcessIDs()
                let relevantProcessIDs: Set<Int32>
                if let recordedProcessIDs = pending.profileInvalidationProcessIDs {
                    relevantProcessIDs = Set(recordedProcessIDs)
                        .intersection(runningProcessIDs)
                        .subtracting(observedExitedProfileProcessIDs)
                } else {
                    // Backward-compatible recovery for state written before exact
                    // process IDs were persisted.
                    relevantProcessIDs = runningProcessIDs.subtracting(observedExitedProfileProcessIDs)
                }

                if relevantProcessIDs.isEmpty {
                    try manager.finishProfileReconciliation()
                    pending = manager.snapshot()
                    cancelProfileExitSources()
                } else {
                    watchForProfileProcessExits(relevantProcessIDs)
                }
            }
            let shouldKeepReconciling = pending.pendingTransaction != nil
                || !pending.pendingCredentialDeletions.isEmpty
                || pending.profileInvalidationPending
            if shouldKeepReconciling {
                scheduleRecoveryTimer()
            } else {
                recoveryTimer?.invalidate()
                recoveryTimer = nil
                cancelProfileExitSources()
            }
            return true
        } catch {
            logger.error("pending account recovery failed: \(String(describing: error), privacy: .public)")
            scheduleRecoveryTimer()
            return false
        }
    }

    private func scheduleRecoveryTimer() {
        guard recoveryTimer == nil else { return }
        // Exit dispatch sources are the immediate path; this short timer is only
        // a fallback for missed process events and transient Keychain/config locks.
        recoveryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let recovered = self.reconcileOrScheduleRetry()
                self.reload()
                if recovered { self.scheduleRevert() }
                self.onChange?()
            }
        }
    }

    private func watchForProfileProcessExits(_ processIDs: Set<Int32>) {
        let noLongerRelevant = Set(profileExitSources.keys).subtracting(processIDs)
        for processID in noLongerRelevant {
            profileExitSources[processID]?.cancel()
            profileExitSources[processID] = nil
        }
        armProfileProcessExitObservers(processIDs)
    }

    private func armProfileProcessExitObservers(_ processIDs: Set<Int32>) {
        for processID in processIDs where profileExitSources[processID] == nil {
            let source = DispatchSource.makeProcessSource(
                identifier: pid_t(processID),
                eventMask: .exit,
                queue: profileExitQueue
            )
            source.setEventHandler { [weak self] in
                // Run the safety-critical invalidation before waiting for the UI
                // thread. This observer is armed before Keychain mutation, and
                // taking Claude's shared config lock preserves concurrent writes.
                do {
                    try ClaudeConfigFileStore().invalidateOAuthAccount()
                } catch {
                    Logger(subsystem: "Claudeometer", category: "MultiAccountController")
                        .error("exit-triggered profile invalidation failed: \(String(describing: error), privacy: .public)")
                }
                Task { @MainActor in self?.profileProcessDidExit(processID) }
            }
            profileExitSources[processID] = source
            source.resume()
        }
    }

    private func profileProcessDidExit(_ processID: Int32) {
        profileExitSources[processID]?.cancel()
        profileExitSources[processID] = nil
        observedExitedProfileProcessIDs.insert(processID)

        // The final old session has exited. Invalidate immediately even if a new
        // Claude process is already starting; that new PID must not keep the old
        // account's cached profile alive.
        if profileExitSources.isEmpty, manager.snapshot().profileInvalidationPending {
            do {
                try manager.finishProfileReconciliation()
            } catch {
                logger.error("final profile invalidation failed: \(String(describing: error), privacy: .public)")
            }
        }
        _ = reconcileOrScheduleRetry()
        reload()
        onChange?()
    }

    private func cancelProfileExitSources() {
        for source in profileExitSources.values { source.cancel() }
        profileExitSources.removeAll()
        observedExitedProfileProcessIDs.removeAll()
    }
}
