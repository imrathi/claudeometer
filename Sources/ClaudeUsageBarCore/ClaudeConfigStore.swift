import Foundation

/// Controls Claude Code's non-secret machine configuration. Account switching
/// invalidates `oauthAccount` so the next Claude process resolves identity from
/// the credential that was just installed in Keychain instead of reusing the
/// previous account's cached organization.
public protocol ClaudeConfigStore: Sendable {
    func oauthAccountSnapshot() throws -> OAuthAccountSnapshot
    func invalidateOAuthAccount() throws
    func restoreOAuthAccount(_ snapshot: OAuthAccountSnapshot) throws
}

public struct OAuthAccountSnapshot: Codable, Equatable, Sendable {
    public let json: Data?

    public init(json: Data?) {
        self.json = json
    }
}

public enum ClaudeConfigStoreError: Error, Equatable {
    case invalidRootObject
    case lockUnavailable
}

public struct ClaudeConfigFileStore: ClaudeConfigStore {
    private let fileURL: URL
    private let lockRetryCount: Int
    private let lockRetryDelay: TimeInterval
    private let lockStaleInterval: TimeInterval

    public init(fileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude.json"),
                lockRetryCount: Int = 60,
                lockRetryDelay: TimeInterval = 0.05,
                lockStaleInterval: TimeInterval = 10) {
        self.fileURL = fileURL
        self.lockRetryCount = max(1, lockRetryCount)
        self.lockRetryDelay = max(0, lockRetryDelay)
        self.lockStaleInterval = max(2, lockStaleInterval)
    }

    public func oauthAccountSnapshot() throws -> OAuthAccountSnapshot {
        guard let root = try readRoot() else { return OAuthAccountSnapshot(json: nil) }
        guard let oauthAccount = root["oauthAccount"] else { return OAuthAccountSnapshot(json: nil) }
        return OAuthAccountSnapshot(json: try JSONSerialization.data(withJSONObject: oauthAccount))
    }

    public func invalidateOAuthAccount() throws {
        try mutateRoot { root in
            root.removeValue(forKey: "oauthAccount") != nil
        }
    }

    public func restoreOAuthAccount(_ snapshot: OAuthAccountSnapshot) throws {
        let oauthAccount = try snapshot.json.map { try JSONSerialization.jsonObject(with: $0) }
        try mutateRoot(createIfMissing: oauthAccount != nil) { root in
            if let oauthAccount {
                root["oauthAccount"] = oauthAccount
                return true
            }
            return root.removeValue(forKey: "oauthAccount") != nil
        }
    }

    private func readRoot() throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeConfigStoreError.invalidRootObject
        }
        return root
    }

    /// Claude Code uses proper-lockfile's `<config>.lock` directory while updating
    /// this document. Taking that same lock closes the read/replace race without
    /// stopping a running Claude process or dropping its unrelated config writes.
    private func mutateRoot(createIfMissing: Bool = false,
                            _ mutation: (inout [String: Any]) throws -> Bool) throws {
        try withConfigLock {
            let original: Data?
            if FileManager.default.fileExists(atPath: fileURL.path) {
                original = try Data(contentsOf: fileURL)
            } else {
                guard createIfMissing else { return }
                original = nil
            }

            var root: [String: Any]
            if let original {
                guard let decoded = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                    throw ClaudeConfigStoreError.invalidRootObject
                }
                root = decoded
            } else {
                root = [:]
            }
            guard try mutation(&root) else { return }

            let updated = try JSONSerialization.data(
                withJSONObject: root,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try updated.write(to: fileURL, options: .atomic)
        }
    }

    private func withConfigLock<T>(_ operation: () throws -> T) throws -> T {
        let lockURL = URL(fileURLWithPath: fileURL.path + ".lock", isDirectory: true)
        let fileManager = FileManager.default

        for attempt in 0..<lockRetryCount {
            do {
                // Directory creation is atomic and matches proper-lockfile, which
                // is what Claude Code uses for this exact path.
                try fileManager.createDirectory(at: lockURL, withIntermediateDirectories: false)
            } catch {
                guard fileManager.fileExists(atPath: lockURL.path) else { throw error }
                if try lockIsStale(lockURL, fileManager: fileManager) {
                    do {
                        try fileManager.removeItem(at: lockURL)
                    } catch {
                        // A live owner may have updated or removed the directory
                        // after our stat. Never treat that race as permission to
                        // write without first acquiring the directory ourselves.
                        if fileManager.fileExists(atPath: lockURL.path) { throw error }
                    }
                    continue
                }
                guard attempt + 1 < lockRetryCount else {
                    throw ClaudeConfigStoreError.lockUnavailable
                }
                if lockRetryDelay > 0 {
                    Thread.sleep(forTimeInterval: lockRetryDelay)
                }
                continue
            }

            let heartbeat = ConfigLockHeartbeat(
                lockURL: lockURL,
                interval: min(5, lockStaleInterval / 2)
            )
            do {
                let result = try operation()
                heartbeat.stop()
                try fileManager.removeItem(at: lockURL)
                return result
            } catch {
                heartbeat.stop()
                // Do not strand our lock when parsing or writing fails. If lock
                // cleanup itself fails, the original failure remains actionable
                // and a later switch will safely refuse to overwrite the file.
                try? fileManager.removeItem(at: lockURL)
                throw error
            }
        }

        throw ClaudeConfigStoreError.lockUnavailable
    }

    private func lockIsStale(_ lockURL: URL, fileManager: FileManager) throws -> Bool {
        do {
            let attributes = try fileManager.attributesOfItem(atPath: lockURL.path)
            guard let modifiedAt = attributes[.modificationDate] as? Date else { return false }
            return Date().timeIntervalSince(modifiedAt) > lockStaleInterval
        } catch {
            if !fileManager.fileExists(atPath: lockURL.path) { return false }
            throw error
        }
    }
}

/// Keeps our proper-lockfile-compatible directory fresh if an unexpectedly large
/// config document makes a synchronous mutation approach Claude's stale timeout.
private final class ConfigLockHeartbeat: @unchecked Sendable {
    private let lockURL: URL
    private let queue = DispatchQueue(label: "Claudeometer.ClaudeConfigLockHeartbeat")
    private let timer: DispatchSourceTimer
    private let stateLock = NSLock()
    private var active = true

    init(lockURL: URL, interval: TimeInterval) {
        self.lockURL = lockURL
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.touch() }
        timer.resume()
    }

    func stop() {
        stateLock.lock()
        guard active else {
            stateLock.unlock()
            return
        }
        active = false
        stateLock.unlock()
        timer.cancel()
        // Drain any handler that already observed `active == true` before the
        // caller removes the lock directory; it must never touch a later owner's
        // newly-created lock at the same path.
        queue.sync {}
    }

    private func touch() {
        stateLock.lock()
        let shouldTouch = active
        stateLock.unlock()
        guard shouldTouch else { return }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: lockURL.path
        )
    }
}
