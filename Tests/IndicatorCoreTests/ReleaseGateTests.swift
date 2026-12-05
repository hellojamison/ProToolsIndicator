import Foundation
import IndicatorCore
import Testing

@Suite struct ReleaseGateTests {
    static let closed: [SessionCloseout] = [.noSession, .savedAndClosed, .noSaveNeededAndClosed]
    static let leftOpen: [SessionCloseout] = [.leftOpenNeedsSave, .leftOpenNoSaveNeeded]

    @Test(arguments: closed)
    func closedClaimWithOpenSessionIsRefused(outcome: SessionCloseout) {
        let decision = ReleaseGate.decide(outcome: outcome, proToolsRunning: true, probe: .sessionOpen(path: "/tmp/A.ptx"))
        #expect(decision == .refuse(openSessionPath: "/tmp/A.ptx"))
    }

    @Test(arguments: closed)
    func closedClaimWithoutProToolsIsAccepted(outcome: SessionCloseout) {
        let decision = ReleaseGate.decide(outcome: outcome, proToolsRunning: false, probe: .sessionOpen(path: "/ignored"))
        #expect(decision == .accept(verification: .proToolsNotRunning, note: nil))
    }

    @Test(arguments: closed)
    func closedClaimWithNoSessionIsVerified(outcome: SessionCloseout) {
        let decision = ReleaseGate.decide(outcome: outcome, proToolsRunning: true, probe: .noSession)
        #expect(decision == .accept(verification: .noSessionOpen, note: nil))
    }

    @Test(arguments: closed)
    func probeFailureIsAcceptedButNotVerified(outcome: SessionCloseout) {
        let decision = ReleaseGate.decide(outcome: outcome, proToolsRunning: true, probe: .failed("session check timed out"))
        #expect(decision == .accept(verification: .notVerified, note: "session check timed out"))
        let missing = ReleaseGate.decide(outcome: outcome, proToolsRunning: true, probe: nil)
        #expect(missing == .accept(verification: .notVerified, note: "session check was not run"))
    }

    @Test(arguments: leftOpen)
    func leftOpenOutcomesAreNeverChecked(outcome: SessionCloseout) {
        for running in [true, false] {
            for probe: SessionProbeResult? in [nil, .noSession, .sessionOpen(path: "/x.ptx"), .failed("x")] {
                #expect(ReleaseGate.decide(outcome: outcome, proToolsRunning: running, probe: probe)
                    == .accept(verification: nil, note: nil))
            }
        }
    }

    @Test func interpretsOpenSession() {
        let result = SessionProbe.interpret(exitCode: 0, stdout: #"{"session_path":"\/Users\/a\/S.ptx"}"#, stderr: "", timedOut: false)
        #expect(result == .sessionOpen(path: "/Users/a/S.ptx"))
    }

    @Test func interpretsNoSessionUsageExit() {
        let result = SessionProbe.interpret(exitCode: 1, stdout: "", stderr: "Usage:\n  ptx-track-group-live-matrix create-protected-copy-certification-session NAME\n", timedOut: false)
        #expect(result == .noSession)
    }

    @Test func interpretsExplicitNoSessionMessage() {
        let result = SessionProbe.interpret(exitCode: 1, stdout: "", stderr: "current-session-path: Pro Tools reports no open session.\n", timedOut: false)
        #expect(result == .noSession)
        // Same words with another exit code are not trusted.
        #expect(SessionProbe.interpret(exitCode: 2, stdout: "", stderr: "Pro Tools reports no open session.", timedOut: false)
            != .noSession)
    }

    @Test func interpretsOtherFailuresAsUnverified() {
        #expect(SessionProbe.interpret(exitCode: 1, stdout: "", stderr: "connectionFailed\n", timedOut: false)
            == .failed("session check failed (exit 1: connectionFailed)"))
        #expect(SessionProbe.interpret(exitCode: nil, stdout: "", stderr: "", timedOut: true)
            == .failed("session check timed out"))
        #expect(SessionProbe.interpret(exitCode: 0, stdout: "garbage", stderr: "", timedOut: false)
            == .failed("session check returned unexpected output"))
    }

    @Test func unverifiedClosureShowsInSummary() {
        let report = SessionCloseoutReport(
            releasedBy: "Codex: X",
            outcome: .noSaveNeededAndClosed,
            verification: .notVerified,
            verificationNote: "session check timed out"
        )
        #expect(report.summary == "Session did not need saving; closed. Closure not verified. (session check timed out)")
    }

    @Test func oldStatusFilesStillDecode() throws {
        let json = #"{"releasedBy":"A","outcome":"no-session","releasedAt":0}"#
        let report = try JSONDecoder().decode(SessionCloseoutReport.self, from: Data(json.utf8))
        #expect(report.verification == nil)
    }
}

@Suite struct SessionCheckTests {
    static func locator(found: Bool) -> SessionProbeLocator {
        SessionProbeLocator(
            environment: [:],
            home: URL(fileURLWithPath: "/h"),
            supportDirectory: URL(fileURLWithPath: "/s"),
            isExecutable: { _ in found },
            readText: { _ in nil }
        )
    }

    @Test func notRunningNeverCallsTheTool() {
        var called = false
        let outcome = SessionCheck.run(detectRunning: { nil }, locator: Self.locator(found: false), timeout: 1,
                                       runProbe: { _, _ in called = true; return .noSession })
        #expect(outcome == .notRunning)
        #expect(outcome.message == "Pro Tools not running")
        #expect(!called)
    }

    @Test func runningNoSession() {
        let outcome = SessionCheck.run(detectRunning: { "Pro Tools" }, locator: Self.locator(found: true), timeout: 1,
                                       runProbe: { _, _ in .noSession })
        #expect(outcome.message == "running, no session open")
    }

    @Test func runningWithSession() {
        let outcome = SessionCheck.run(detectRunning: { "Pro Tools" }, locator: Self.locator(found: true), timeout: 1,
                                       runProbe: { _, _ in .sessionOpen(path: "/x/A.ptx") })
        #expect(outcome.message == "running, session /x/A.ptx open")
    }

    @Test func hostUnreachableAfterQuitMeansNotRunning() {
        var calls = 0
        let outcome = SessionCheck.run(detectRunning: { calls += 1; return calls == 1 ? "Pro Tools" : nil },
                                       locator: Self.locator(found: true), timeout: 1,
                                       runProbe: { _, _ in .hostUnreachable("x") })
        #expect(outcome == .notRunning)
    }

    @Test func hostUnreachableWhileRunningCouldNotCheck() {
        let outcome = SessionCheck.run(detectRunning: { "Pro Tools" }, locator: Self.locator(found: true), timeout: 1,
                                       runProbe: { _, _ in .hostUnreachable("Pro Tools did not answer (hostUnreachable)") })
        #expect(outcome.message == "couldn't check: Pro Tools did not answer (hostUnreachable)")
    }

    @Test func interpretsHostUnreachableStderr() {
        let result = SessionProbe.interpret(exitCode: 1, stdout: "", stderr: "hostUnreachable(\"The operation couldn't be completed. (GRPCCore.RPCError error 1.)\")\n", timedOut: false)
        #expect(result == .hostUnreachable("Pro Tools did not answer (hostUnreachable)"))
    }

    @Test func missingToolIsReportedClearly() {
        let outcome = SessionCheck.run(detectRunning: { "Pro Tools" }, locator: Self.locator(found: false), timeout: 1,
                                       runProbe: { _, _ in Issue.record("must not run"); return .noSession })
        guard case .couldNotCheck(let reason) = outcome else { Issue.record("expected couldNotCheck"); return }
        #expect(reason.contains("not found"))
        #expect(reason.contains("PT_INDICATOR_SESSION_PROBE"))
    }

    @Test func locatorOrderEnvConfigInstalledFallbacks() {
        let locator = SessionProbeLocator(
            environment: ["PT_INDICATOR_SESSION_PROBE": "/env/tool"],
            home: URL(fileURLWithPath: "/h"),
            supportDirectory: URL(fileURLWithPath: "/s"),
            isExecutable: { $0 == "/h/Projects/ptxExtractor/Runtime/.build/debug/ptx-track-group-live-matrix" },
            readText: { _ in "/cfg/tool\n" }
        )
        let list = locator.candidates()
        #expect(Array(list.prefix(3)) == ["/env/tool", "/cfg/tool", "/s/bin/ptx-track-group-live-matrix"])
        #expect(locator.locate() == "/h/Projects/ptxExtractor/Runtime/.build/debug/ptx-track-group-live-matrix")
    }
}
