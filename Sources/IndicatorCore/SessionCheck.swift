import Foundation

/// The single result of the session-closure check. Exactly one of four outcomes.
public enum SessionCheckOutcome: Equatable, Sendable {
    case notRunning
    case noSession(runningName: String)
    case sessionOpen(runningName: String, path: String)
    case couldNotCheck(String)

    public var message: String {
        switch self {
        case .notRunning: "Pro Tools not running"
        case .noSession: "running, no session open"
        case .sessionOpen(_, let path): "running, session \(path) open"
        case .couldNotCheck(let reason): "couldn't check: \(reason)"
        }
    }
}

/// Finds the read-only session check tool without depending on a build of another repo.
public struct SessionProbeLocator: Sendable {
    public static let toolName = "ptx-track-group-live-matrix"
    public static let environmentKey = "PT_INDICATOR_SESSION_PROBE"

    public var environment: [String: String]
    public var home: URL
    public var supportDirectory: URL
    public var isExecutable: @Sendable (String) -> Bool
    public var readText: @Sendable (String) -> String?

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        supportDirectory: URL? = nil,
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        readText: @escaping @Sendable (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) {
        self.environment = environment
        self.home = home
        self.supportDirectory = supportDirectory ?? home
            .appendingPathComponent("Library/Application Support/ProToolsIndicator", isDirectory: true)
        self.isExecutable = isExecutable
        self.readText = readText
    }

    public var configFilePath: String { supportDirectory.appendingPathComponent("session-probe-path").path }
    public var installedPath: String { supportDirectory.appendingPathComponent("bin/\(Self.toolName)").path }

    /// Ordered candidates: env override, config file, installed copy, then ptxExtractor builds
    /// (release before debug) under both usual project folders.
    public func candidates() -> [String] {
        var list: [String] = []
        if let value = environment[Self.environmentKey], !value.isEmpty { list.append(value) }
        if let text = readText(configFilePath) {
            let line = text.split(whereSeparator: \.isNewline).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            if !line.isEmpty { list.append((line as NSString).expandingTildeInPath) }
        }
        list.append(installedPath)
        for base in ["Documents/Projects", "Projects"] {
            for config in ["release", "debug"] {
                list.append(home.appendingPathComponent("\(base)/ptxExtractor/Runtime/.build/\(config)/\(Self.toolName)").path)
            }
        }
        return list
    }

    public func locate() -> String? { candidates().first(where: isExecutable) }

    public var missingMessage: String {
        "session check tool \(Self.toolName) not found; install it at \(installedPath), "
            + "or put its path in \(configFilePath), or set \(Self.environmentKey)"
    }
}

public enum SessionCheck {
    /// Runs the whole check. `detectRunning` returns the Pro Tools name, or nil when it is not running.
    /// Not running means verified closed and the tool is never called. Read-only: never quits or closes anything.
    public static func run(
        detectRunning: () -> String?,
        locator: SessionProbeLocator,
        timeout: TimeInterval,
        runProbe: (String, TimeInterval) -> SessionProbeResult = SessionProbe.run
    ) -> SessionCheckOutcome {
        guard let name = detectRunning() else { return .notRunning }
        guard let tool = locator.locate() else { return .couldNotCheck(locator.missingMessage) }
        switch runProbe(tool, timeout) {
        case .sessionOpen(let path): return .sessionOpen(runningName: name, path: path)
        case .noSession: return .noSession(runningName: name)
        case .failed(let reason): return .couldNotCheck(reason)
        case .hostUnreachable(let reason):
            // Pro Tools may have quit while we asked; look again before calling it a failure.
            if detectRunning() == nil { return .notRunning }
            return .couldNotCheck(reason)
        }
    }
}

public extension SessionProbe {
    /// Runs `<tool> current-session-path` with a time limit. Read-only.
    static func run(path: String, timeout: TimeInterval) -> SessionProbeResult {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("pt-indicator-probe-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        } catch {
            return .failed("could not prepare session check: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let stdoutURL = scratch.appendingPathComponent("stdout")
        let stderrURL = scratch.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: stdoutURL.path, contents: nil)
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["current-session-path"]
        process.standardInput = FileHandle.nullDevice
        do {
            process.standardOutput = try FileHandle(forWritingTo: stdoutURL)
            process.standardError = try FileHandle(forWritingTo: stderrURL)
            try process.run()
        } catch {
            return .failed("could not start session check: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let killDeadline = Date().addingTimeInterval(1)
            while process.isRunning && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }

        return interpret(
            exitCode: process.isRunning ? nil : process.terminationStatus,
            stdout: (try? String(contentsOf: stdoutURL, encoding: .utf8)) ?? "",
            stderr: (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? "",
            timedOut: timedOut
        )
    }
}
