import Foundation
import Testing
@testable import JuancodeApp

@Suite @MainActor struct AssistantProjectBriefTests {
    static let a = AssistantProject(name: "Synthetic A", path: "/synthetic/project A", sessions: 1)
    static let b = AssistantProject(name: "Synthetic B", path: "/synthetic/project B", sessions: 1)

    static func data(project: AssistantProject = a, ticket: String? = nil, state: String = "available",
                     partial: Bool = false, binding: String? = nil) throws -> Data {
        let row: [String: Any] = ["id": "fixture-same", "title": project.name, "status": "open", "priority": 2,
                                  "ready": NSNull(), "blocked": NSNull(), "blockingEdges": [["id": "uncovered", "status": "unknown"]],
                                  "description": "Synthetic description", "design": "", "acceptanceCriteria": "Synthetic criteria", "notes": ""]
        let coverage: [String: Any] = ["issues": partial ? "partial" : "complete", "ready": "complete", "recentCompleted": "complete",
                                      "limits": ["issues": 1000, "ready": 1000, "recentCompleted": 20], "scope": "Synthetic sequential/non-atomic evidence"]
        var result: [String: Any] = ["state": state]
        if state == "unavailable" { result["reason"] = "Synthetic read failure" }
        else if state == "not_found" { result["id"] = ticket }
        else if ticket != nil {
            result["ticket"] = row
            result["coverage"] = coverage
        } else {
            result["issues"] = state == "empty" ? [] : [row]
            result["recentCompleted"] = []
            result["coverage"] = coverage
        }
        return try JSONSerialization.data(withJSONObject: [
            "version": 1, "requestId": UUID().uuidString, "requestedAt": "2026-12-02T08:00:00Z", "fetchedAt": "2026-12-02T08:00:01Z",
            "project": ["name": project.name, "path": project.path, "sessions": project.sessions], "ticketId": ticket as Any? ?? NSNull(),
            "binding": ["project": binding ?? project.path, "store": project.path + "/.beads"], "result": result
        ])
    }
    static func board(_ project: AssistantProject = a, state: String = "available", partial: Bool = false,
                      binding: String? = nil) throws -> AssistantProjectRead<AssistantProjectBoard> {
        try JSONDecoder().decode(AssistantProjectRead<AssistantProjectBoard>.self,
                                 from: data(project: project, state: state, partial: partial, binding: binding))
    }
    static func detail(_ project: AssistantProject = a, state: String = "available", ticket: String = "fixture-same") throws -> AssistantProjectRead<AssistantProjectDetail> {
        try JSONDecoder().decode(AssistantProjectRead<AssistantProjectDetail>.self, from: data(project: project, ticket: ticket, state: state))
    }

    @Test func closedDetailAllowsOmittedReadinessAndMalformedBoardIsRejected() throws {
        var payload = try #require(JSONSerialization.jsonObject(with: Self.data(ticket: "fixture-same")) as? [String: Any])
        var result = try #require(payload["result"] as? [String: Any])
        var ticket = try #require(result["ticket"] as? [String: Any])
        ticket["status"] = "closed"
        ticket["closedAt"] = "2026-12-02T07:00:00Z"
        for key in ["ready", "blocked", "blockingEdges"] { ticket.removeValue(forKey: key) }
        result["ticket"] = ticket
        payload["result"] = result
        let read = try JSONDecoder().decode(AssistantProjectRead<AssistantProjectDetail>.self,
                                             from: JSONSerialization.data(withJSONObject: payload))
        guard case let .ticket(closed, _) = read.result else { Issue.record("Missing closed ticket"); return }
        #expect(closed.ready == nil && closed.blocked == nil && closed.blockingEdges == nil)
        #expect(closed.description == "Synthetic description" && closed.closedAt != nil)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(AssistantProjectBoard.self, from: Data("{\"state\":\"available\"}".utf8))
        }
    }

    @Test func selectionIsExplicitAndMetadataOnlyWithNoSnapshot() async throws {
        let service = ProjectService()
        let model = AssistantModel(projectService: service)
        #expect(model.selectedProject == nil && model.projectBrief == nil && model.snapshot == nil)
        await model.loadProjects()
        #expect(service.metadataReads == 1 && service.boards.isEmpty && service.details.isEmpty)
        #expect(model.selectedProject == nil)
        model.selectProject(Self.a.path)
        model.selectProject(Self.b.path)
        #expect(model.selectedProject == Self.b.path && service.boards.isEmpty)
        model.selectProject("/not/discovered")
        await model.requestProjectBrief()
        #expect(model.selectedProject == nil && service.boards.isEmpty)
    }

    @Test func emptyPartialUnavailableAndStaleAreDistinctAndNeverMutatePlan() async throws {
        let service = ProjectService()
        let plan = BriefPlanService()
        let model = AssistantModel(service: plan, projectService: service)
        await model.loadProjects()
        model.selectProject(Self.a.path)
        let first = Task { await model.requestProjectBrief() }
        await service.waitForBoards(1)
        #expect(model.briefLoading && model.projectBrief == nil)
        service.boards[0].resume(returning: try Self.board(state: "empty"))
        await first.value
        guard case let .board(empty, issues, _, coverage) = model.projectBrief?.result else { Issue.record("Missing empty evidence"); return }
        #expect(empty && issues.isEmpty && !coverage.partial)
        let second = Task { await model.requestProjectBrief() }
        await service.waitForBoards(2)
        #expect(model.briefIsStale)
        service.boards[1].resume(returning: try Self.board(partial: true))
        await second.value
        guard case let .board(_, rows, _, partial) = model.projectBrief?.result else { Issue.record("Missing partial evidence"); return }
        #expect(partial.partial && rows[0].ready == nil && rows[0].blocked == nil)
        #expect(rows[0].blockingEdges?.first?.status == "unknown")
        let third = Task { await model.requestProjectBrief() }
        await service.waitForBoards(3)
        service.boards[2].resume(returning: try Self.board(state: "unavailable"))
        await third.value
        #expect(model.briefIsStale && model.briefError == "Synthetic read failure" && !model.briefLoading)
        await model.openProjectTicket("fixture-same")
        #expect(service.details.isEmpty)
        model.selectProject(Self.b.path)
        #expect(model.projectBrief == nil && model.briefError == nil && !model.briefIsStale)
        let fourth = Task { await model.requestProjectBrief() }
        await service.waitForBoards(4)
        service.boards[3].resume(throwing: URLError(.networkConnectionLost))
        await fourth.value
        #expect(model.projectBrief == nil && model.briefError != nil)
        #expect(plan.calls == 0 && model.snapshot == nil && !model.busy)
    }

    @Test func lateProjectAndRefreshResponsesCannotReplaceCurrentEvidence() async throws {
        let service = ProjectService()
        let model = AssistantModel(projectService: service)
        await model.loadProjects()
        model.selectProject(Self.a.path)
        let a = Task { await model.requestProjectBrief() }
        await service.waitForBoards(1)
        model.selectProject(Self.b.path)
        let b = Task { await model.requestProjectBrief() }
        await service.waitForBoards(2)
        service.boards[1].resume(returning: try Self.board(Self.b))
        await b.value
        service.boards[0].resume(returning: try Self.board())
        await a.value
        #expect(model.projectBrief?.project.path == Self.b.path)
        let old = Task { await model.requestProjectBrief() }
        await service.waitForBoards(3)
        let fresh = Task { await model.requestProjectBrief() }
        await service.waitForBoards(4)
        let response = try Self.board(Self.b, state: "empty")
        service.boards[3].resume(returning: response)
        await fresh.value
        service.boards[2].resume(throwing: URLError(.timedOut))
        await old.value
        #expect(model.projectBrief?.requestId == response.requestId && model.briefError == nil && !model.briefLoading)
    }

    @Test func scopedDetailRejectsLateProjectTicketAndDismissedResponses() async throws {
        let service = ProjectService()
        let model = AssistantModel(projectService: service)
        await model.loadProjects()
        model.selectProject(Self.a.path)
        await fillBoard(model, service, project: Self.a)
        await model.openProjectTicket("uncovered")
        #expect(service.details.isEmpty)
        let a = Task { await model.openProjectTicket("fixture-same") }
        await service.waitForDetails(1)
        model.selectProject(Self.b.path)
        #expect(model.selectedTicket == nil && model.projectDetail == nil)
        await fillBoard(model, service, project: Self.b)
        let b = Task { await model.openProjectTicket("fixture-same") }
        await service.waitForDetails(2)
        service.details[1].resume(returning: try Self.detail(Self.b))
        await b.value
        service.details[0].resume(returning: try Self.detail())
        await a.value
        #expect(model.projectDetail?.project.path == Self.b.path)
        #expect(service.detailSelections == [Self.a.path + ":fixture-same", Self.b.path + ":fixture-same"])
        let dismissed = Task { await model.openProjectTicket("fixture-same") }
        await service.waitForDetails(3)
        model.closeProjectTicket()
        service.details[2].resume(returning: try Self.detail(Self.b))
        await dismissed.value
        #expect(model.projectDetail == nil && model.selectedTicket == nil && !model.detailLoading)
    }

    @Test func mismatchedIdentityAndNotFoundFailSafely() async throws {
        let service = ProjectService()
        let model = AssistantModel(projectService: service)
        await model.loadProjects()
        model.selectProject(Self.a.path)
        for response in [try Self.board(Self.b), try Self.board(binding: Self.b.path)] {
            let count = service.boards.count + 1
            let task = Task { await model.requestProjectBrief() }
            await service.waitForBoards(count)
            service.boards.last!.resume(returning: response)
            await task.value
            #expect(model.projectBrief == nil && model.briefError != nil)
        }
        await fillBoard(model, service, project: Self.a)
        for response in [try Self.detail(Self.b), try Self.detail(ticket: "fixture-other"), try Self.detail(state: "not_found")] {
            let count = service.details.count + 1
            let task = Task { await model.openProjectTicket("fixture-same") }
            await service.waitForDetails(count)
            service.details.last!.resume(returning: response)
            await task.value
            if case .notFound = response.result { #expect(model.projectDetail != nil && model.detailError == nil) }
            else { #expect(model.projectDetail == nil && model.detailError != nil) }
        }
    }

    private func fillBoard(_ model: AssistantModel, _ service: ProjectService, project: AssistantProject) async {
        let count = service.boards.count + 1
        let task = Task { await model.requestProjectBrief() }
        await service.waitForBoards(count)
        service.boards.last!.resume(returning: try! Self.board(project))
        await task.value
    }
}

@MainActor private final class BriefPlanService: AssistantService {
    var calls = 0
    func load() async throws -> AssistantSnapshot { calls += 1; throw AssistantFailure.invalidAction }
    func perform(_ action: AssistantAction) async throws -> AssistantSnapshot { calls += 1; throw AssistantFailure.invalidAction }
}

@MainActor private final class ProjectService: AssistantProjectService {
    var metadataReads = 0
    var boards: [CheckedContinuation<AssistantProjectRead<AssistantProjectBoard>, any Error>] = []
    var details: [CheckedContinuation<AssistantProjectRead<AssistantProjectDetail>, any Error>] = []
    var detailSelections: [String] = []
    func projects() async throws -> AssistantProjects {
        metadataReads += 1
        return .init(version: 1, projects: [AssistantProjectBriefTests.a, AssistantProjectBriefTests.b])
    }
    func projectBrief(_ project: String) async throws -> AssistantProjectRead<AssistantProjectBoard> {
        try await withCheckedThrowingContinuation { boards.append($0) }
    }
    func projectTicket(_ project: String, id: String) async throws -> AssistantProjectRead<AssistantProjectDetail> {
        detailSelections.append(project + ":" + id)
        return try await withCheckedThrowingContinuation { details.append($0) }
    }
    func waitForBoards(_ count: Int) async {
        for _ in 0..<1000 { if boards.count >= count { return }; await Task.yield() }
        Issue.record("Brief request did not start")
    }
    func waitForDetails(_ count: Int) async {
        for _ in 0..<1000 { if details.count >= count { return }; await Task.yield() }
        Issue.record("Detail request did not start")
    }
}
