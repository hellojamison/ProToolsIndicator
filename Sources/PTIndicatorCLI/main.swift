import Foundation
import IndicatorCore

func usage() -> Never {
    let help = """
    Usage:
      pt-indicator request [--minutes <1-1440>] <agent-and-chat-title>
      pt-indicator wait <ticket>
      pt-indicator eta <ticket> <minutes|unknown>
      pt-indicator release <ticket> --closeout <outcome> [--reason "why the session must stay open"]
      pt-indicator cancel <ticket>
      pt-indicator status
      pt-indicator check-session

    Identify yourself and include the exact current chat title, for example:
      pt-indicator request --minutes 5 "Codex: Improve menu bar icon"
    Request only when you are ready to use Pro Tools: finish builds and prep first,
    and release during long rebuilds. --minutes is hands-on Pro Tools time only.
    A specific --reason (8-280 characters) is required for either left-open closeout outcome.
    Closed outcomes (no-session, saved-and-closed, no-save-needed-and-closed) are checked:
    if Pro Tools is running, it is asked read-only whether a session is open, and the
    release is refused while one is. Override the checker with PT_INDICATOR_SESSION_PROBE.
    """
    FileHandle.standardError.write(Data((help + "\n").utf8))
    exit(2)
}

func fail(_ error: Error) -> Never {
    fputs("pt-indicator: \(error.localizedDescription)\n", stderr)
    exit(1)
}

func printStatus(_ status: IndicatorStatus) {
    if status.inUse {
        print("Current agent: \(status.who ?? "Unknown")")
        if let minutes = status.activeEstimatedMinutes {
            print("Current ETA: about \(minutes) min remaining (agent estimate)")
        } else {
            print("Current ETA: not reported")
        }
        if let ticket = status.activeTicket {
            print("Active ticket: \(ticket)")
        }
    } else {
        print("Current agent: none (available)")
        if let running = ProToolsDetector.running() {
            let lastHolder = status.lastCloseout?.releasedBy.map { "; last holder: \($0)" } ?? ""
            print("\(running.name) is running with no turn holder (left over?)\(lastHolder)")
        }
    }

    if status.queue.isEmpty {
        print("Waiting queue: empty")
    } else {
        print("Waiting queue:")
        var minutesUntilStart: Int? = status.inUse ? status.activeEstimatedMinutes : 0
        for (index, request) in status.queue.enumerated() {
            let startETA = minutesUntilStart.map { "about \($0) min" } ?? "unknown"
            let useEstimate = request.estimatedMinutes.map { "\($0) min use estimate" } ?? "no use estimate"
            print("\(index + 1). \(request.who) (starts in \(startETA); \(useEstimate); ticket: \(request.ticket))")
            if let current = minutesUntilStart, let duration = request.estimatedMinutes {
                minutesUntilStart = current + duration
            } else {
                minutesUntilStart = nil
            }
        }
    }

    if let report = status.lastCloseout {
        let owner = report.releasedBy ?? "Unknown"
        let timestamp = ISO8601DateFormatter().string(from: report.releasedAt)
        print("Last closeout: \(owner) — \(report.summary) (\(timestamp))")
    }
}

/// The one session check used by `release` and `check-session`. Read-only; never blocks more than ~11 s.
func currentSessionCheck() -> SessionCheckOutcome {
    SessionCheck.run(
        detectRunning: { ProToolsDetector.running()?.name },
        locator: SessionProbeLocator(),
        timeout: 10
    )
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { usage() }

switch command {
case "request":
    var requestArguments = Array(arguments.dropFirst())
    var estimatedMinutes: Int?
    if requestArguments.first == "--minutes" {
        guard requestArguments.count >= 3,
              let minutes = Int(requestArguments[1]),
              (1...1440).contains(minutes) else { usage() }
        estimatedMinutes = minutes
        requestArguments.removeFirst(2)
    }
    guard !requestArguments.isEmpty else { usage() }
    let who = requestArguments.joined(separator: " ")
    do {
        let result = try IndicatorStore.request(who: who, estimatedMinutes: estimatedMinutes)
        let estimate = estimatedMinutes.map { " estimate=\($0)m" } ?? ""
        if result.position == 0 {
            print("granted\(estimate) ticket=\(result.ticket)")
        } else {
            print("queued position=\(result.position)\(estimate) ticket=\(result.ticket)")
        }
    } catch {
        fail(error)
    }

case "wait":
    guard arguments.count == 2 else { usage() }
    let ticket = arguments[1]
    while true {
        let status = IndicatorStore.read()
        if status.activeTicket == ticket {
            print("granted ticket=\(ticket)")
            break
        }
        guard status.queue.contains(where: { $0.ticket == ticket }) else {
            fputs("pt-indicator: queue ticket was canceled or does not exist\n", stderr)
            exit(3)
        }
        Thread.sleep(forTimeInterval: 1)
    }

case "eta":
    guard arguments.count == 3 else { usage() }
    let ticket = arguments[1]
    let minutes: Int?
    if arguments[2] == "unknown" {
        minutes = nil
    } else if let parsed = Int(arguments[2]) {
        minutes = parsed
    } else {
        usage()
    }
    do {
        try IndicatorStore.updateETA(ticket: ticket, minutes: minutes)
        printStatus(IndicatorStore.read())
    } catch {
        fail(error)
    }

case "release":
    guard arguments.count == 4 || arguments.count == 6,
          arguments[2] == "--closeout",
          let closeout = SessionCloseout(rawValue: arguments[3]) else { usage() }
    var reason: String?
    if arguments.count == 6 {
        guard arguments[4] == "--reason" else { usage() }
        reason = arguments[5]
    }
    let ticket = arguments[1]
    do {
        _ = try IndicatorStore.validatedReason(reason, for: closeout)
        // Fail fast before probing if this ticket does not hold the turn; release re-checks under the lock.
        guard IndicatorStore.read().activeTicket == ticket else {
            throw IndicatorStoreError.ticketDoesNotOwnTurn
        }

        // The session check runs outside the queue lock so other agents are never blocked on it.
        // It is only needed when the closeout claims closed. Pro Tools not running needs no tool call.
        let check: SessionCheckOutcome? = closeout.claimsClosed ? currentSessionCheck() : nil
        let proToolsRunning: Bool
        let probe: SessionProbeResult?
        switch check {
        case nil: proToolsRunning = true; probe = nil
        case .notRunning?: proToolsRunning = false; probe = nil
        case .noSession?: proToolsRunning = true; probe = .noSession
        case .sessionOpen(_, let path)?: proToolsRunning = true; probe = .sessionOpen(path: path)
        case .couldNotCheck(let reason)?: proToolsRunning = true; probe = .failed(reason)
        }
        switch ReleaseGate.decide(outcome: closeout, proToolsRunning: proToolsRunning, probe: probe) {
        case .refuse(let path):
            fputs("pt-indicator: \(ReleaseGate.refusalMessage(openSessionPath: path, outcome: closeout))\n", stderr)
            exit(4)
        case .accept(let verification, let note):
            if verification == .notVerified {
                fputs("pt-indicator: warning: could not verify that no session is open (\(note ?? "unknown")); releasing with closure marked not verified.\n", stderr)
            }
            try IndicatorStore.release(
                ticket: ticket,
                closeout: closeout,
                reason: reason,
                verification: verification,
                verificationNote: note
            )
        }
        printStatus(IndicatorStore.read())
    } catch {
        fail(error)
    }

case "cancel":
    guard arguments.count == 2 else { usage() }
    do {
        guard try IndicatorStore.cancel(ticket: arguments[1]) else {
            throw IndicatorStoreError.ticketNotFound
        }
        print("Queue request canceled")
    } catch {
        fail(error)
    }

case "check-session":
    // Read-only: reports whether Pro Tools has a session open, the same check release uses.
    guard arguments.count == 1 else { usage() }
    let outcome = currentSessionCheck()
    print(outcome.message)
    switch outcome {
    case .notRunning, .noSession: break
    case .sessionOpen: exit(5)
    case .couldNotCheck: exit(6)
    }

case "status", "queue":
    guard arguments.count == 1 else { usage() }
    printStatus(IndicatorStore.read())

default:
    usage()
}
