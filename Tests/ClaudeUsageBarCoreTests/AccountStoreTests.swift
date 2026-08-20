import Testing
import Foundation
@testable import ClaudeUsageBarCore

@Suite struct AccountStoreTests {
    /// Fresh temp dir per test.
    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cbtest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func loadMissingReturnsEmpty() throws {
        let store = AccountStore(directory: try tempDir())
        #expect(store.load() == AccountsFile())
    }

    @Test func recoveryLoadRejectsCorruptStateInsteadOfTreatingItAsEmpty() throws {
        let dir = try tempDir()
        try Data("not-json".utf8).write(to: dir.appendingPathComponent("accounts.json"))
        let store = AccountStore(directory: dir)

        #expect(throws: AccountStoreError.invalidData) {
            _ = try store.loadForRecovery()
        }
    }

    @Test func saveThenLoadRoundTrips() throws {
        let dir = try tempDir()
        let store = AccountStore(directory: dir)
        let account = Account(id: UUID(), label: "Priya", accountEmail: nil, isSelf: false,
                              addedAt: Date(timeIntervalSince1970: 42))
        try store.save(AccountsFile(accounts: [account], activeBorrow: nil))
        #expect(store.load().accounts == [account])
    }

    @Test func keychainServiceUsesPrefix() {
        let id = UUID()
        let account = Account(id: id, label: "x", accountEmail: nil, isSelf: false, addedAt: Date())
        #expect(account.keychainService == "Claudeometer-account-\(id.uuidString)")
    }

    @Test func selfAccountAndLookup() {
        let me = Account(id: UUID(), label: "Me", accountEmail: nil, isSelf: true, addedAt: Date())
        let other = Account(id: UUID(), label: "Priya", accountEmail: nil, isSelf: false, addedAt: Date())
        let file = AccountsFile(accounts: [me, other], activeBorrow: nil)
        #expect(file.selfAccount == me)
        #expect(file.account(id: other.id) == other)
        #expect(file.account(id: UUID()) == nil)
    }

    @Test func persistedFileHasNoRawSecret() throws {
        // Guardrail: metadata store must never contain a token; only labels/ids.
        let dir = try tempDir()
        let store = AccountStore(directory: dir)
        let account = Account(id: UUID(), label: "Priya", accountEmail: "p@example.com", isSelf: false, addedAt: Date())
        try store.save(AccountsFile(accounts: [account], activeBorrow: nil))
        let json = try String(contentsOf: dir.appendingPathComponent("accounts.json"), encoding: .utf8)
        #expect(json.contains("Priya"))
        #expect(json.contains("accessToken") == false)
        #expect(json.contains("claudeAiOauth") == false)
    }

    @Test func invalidatingOAuthAccountPreservesOtherClaudeConfigurationAndFieldRestoreKeepsLaterWrites() throws {
        let dir = try tempDir()
        let configURL = dir.appendingPathComponent(".claude.json")
        let original = Data(#"{"oauthAccount":{"accountUuid":"account-a","organizationUuid":"org-a"},"projects":{"/tmp/project":{"allowedTools":["Read"]}},"numStartups":12}"#.utf8)
        try original.write(to: configURL)
        let store = ClaudeConfigFileStore(fileURL: configURL)

        let snapshot = try store.oauthAccountSnapshot()
        try store.invalidateOAuthAccount()

        let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        #expect(updated?["oauthAccount"] == nil)
        #expect(updated?["numStartups"] as? Int == 12)
        let projects = updated?["projects"] as? [String: Any]
        #expect(projects?["/tmp/project"] != nil)

        var concurrentlyUpdated = updated ?? [:]
        concurrentlyUpdated["writtenByRunningSession"] = true
        try JSONSerialization.data(withJSONObject: concurrentlyUpdated).write(to: configURL, options: .atomic)

        try store.restoreOAuthAccount(snapshot)
        let restored = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        let oauthAccount = restored?["oauthAccount"] as? [String: Any]
        #expect(oauthAccount?["accountUuid"] as? String == "account-a")
        #expect(restored?["writtenByRunningSession"] as? Bool == true)
        #expect(restored?["numStartups"] as? Int == 12)
        #expect(FileManager.default.fileExists(atPath: configURL.path + ".lock") == false)
    }

    @Test func oauthAccountMutationWaitsForClaudeConfigLockInsteadOfOverwritingAConcurrentWriter() throws {
        let dir = try tempDir()
        let configURL = dir.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"account-a"},"numStartups":12}"#.utf8)
            .write(to: configURL)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: configURL.path + ".lock"),
            withIntermediateDirectories: false
        )
        let store = ClaudeConfigFileStore(fileURL: configURL, lockRetryCount: 1, lockRetryDelay: 0)

        #expect(throws: ClaudeConfigStoreError.lockUnavailable) {
            try store.invalidateOAuthAccount()
        }

        let unchanged = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        #expect(unchanged?["oauthAccount"] != nil)
        #expect(unchanged?["numStartups"] as? Int == 12)
    }

    @Test func oauthAccountMutationReclaimsAStaleClaudeConfigLock() throws {
        let dir = try tempDir()
        let configURL = dir.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"account-a"},"numStartups":12}"#.utf8)
            .write(to: configURL)
        let lockURL = URL(fileURLWithPath: configURL.path + ".lock", isDirectory: true)
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: false)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -60)],
            ofItemAtPath: lockURL.path
        )
        let store = ClaudeConfigFileStore(
            fileURL: configURL,
            lockRetryCount: 2,
            lockRetryDelay: 0,
            lockStaleInterval: 10
        )

        try store.invalidateOAuthAccount()

        let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        #expect(updated?["oauthAccount"] == nil)
        #expect(updated?["numStartups"] as? Int == 12)
        #expect(FileManager.default.fileExists(atPath: lockURL.path) == false)
    }
}
