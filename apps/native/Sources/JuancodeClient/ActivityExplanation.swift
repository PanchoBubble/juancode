import Foundation
import JuancodeCore

/// Why the daemon classifies a session as it does (`GET …/activity`, juancoded only).
public struct ActivityExplanation: Decodable, Sendable {
    public struct Evidence: Decodable, Sendable {
        public var source: String
        public var rule: String
        public var reason: String
    }
    public struct Program: Decodable, Sendable {
        public var records: [ProgramStatusRecord]
    }

    public var activity: String
    public var evidence: Evidence
    public var ageMs: Int
    public var programStatus: Program

    public var text: String {
        let age = Duration.milliseconds(ageMs).formatted(.units(allowed: [.days, .hours, .minutes, .seconds],
                                                                 width: .abbreviated, maximumUnitCount: 2))
        let program = programStatus.records.isEmpty
            ? "No current explicit report."
            : programStatus.records.prefix(5).map { String($0.summary.prefix(200)) }.joined(separator: "\n")
        return """
        Activity: \(activity)
        Source: \(evidence.source) (\(evidence.rule))
        \(evidence.reason)
        Evidence is \(age) old.

        Program-reported (never changes activity):
        \(program)
        """
    }
}
