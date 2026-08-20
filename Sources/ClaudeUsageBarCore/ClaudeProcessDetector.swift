import Foundation
import os

/// Detects whether the `claude` CLI is currently running, so the UI can warn that
/// a switch takes effect only on the next launch.
public struct ClaudeProcessDetector {
    public struct Entry: Equatable, Sendable {
        public let processID: Int32
        public let command: String

        public init(processID: Int32, command: String) {
            self.processID = processID
            self.command = command
        }
    }

    private let processLister: () -> [Entry]

    public init() {
        self.processLister = ClaudeProcessDetector.pgrepEntries
    }

    /// Compatibility/test initializer for callers that only care about names.
    public init(lister: @escaping () -> [String]) {
        self.processLister = {
            lister().enumerated().map { Entry(processID: -Int32($0.offset + 1), command: $0.element) }
        }
    }

    public init(processLister: @escaping () -> [Entry]) {
        self.processLister = processLister
    }

    public func isClaudeRunning() -> Bool {
        processLister().contains { Self.isClaudeCommand($0.command) }
    }

    public func runningClaudeProcessIDs() -> Set<Int32> {
        Set(processLister().compactMap { entry in
            entry.processID > 0 && Self.isClaudeCommand(entry.command) ? entry.processID : nil
        })
    }

    /// Lists process command names via `pgrep -l claude`.
    public static func pgrepLister() -> [String] {
        pgrepEntries().map(\.command)
    }

    public static func pgrepEntries() -> [Entry] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-l", "claude"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            Logger(subsystem: "Claudeometer", category: "ClaudeProcessDetector")
                .error("pgrep launch failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
        // Drain the pipe before waiting for exit: if the child writes more than the
        // pipe buffer (~64KB) and nothing reads it, both process.waitUntilExit() and
        // the child's write() would block forever. readDataToEndOfFile() blocks until
        // EOF, which happens when the process exits, so this ordering is safe.
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return parsePgrepOutput(text)
    }

    public static func parsePgrepOutput(_ text: String) -> [Entry] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard fields.count == 2, let processID = Int32(fields[0]) else { return nil }
            return Entry(processID: processID, command: String(fields[1]))
        }
    }

    private static func isClaudeCommand(_ name: String) -> Bool {
        name == "claude" || name.hasSuffix("/claude")
    }
}
