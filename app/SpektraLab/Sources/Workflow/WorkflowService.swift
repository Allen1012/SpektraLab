//  WorkflowService.swift — AppServices-facing workflow core without any library, render or export adapter.

import Foundation
import Observation

@MainActor
@Observable
final class WorkflowService {
    let store: WorkflowStore
    @ObservationIgnored let coordinator: WorkflowCoordinator
    private(set) var recovery: [WorkflowRun] = []
    private(set) var lastError: WorkflowError?

    init(url: URL) {
        store = WorkflowStore(url: url)
        coordinator = WorkflowCoordinator(store: store)
    }

    func recoverAfterLaunch() async {
        do { recovery = try await coordinator.recoverAfterLaunch(); lastError = nil }
        catch let error as WorkflowError { lastError = error }
        catch { lastError = .sqlite(error.localizedDescription) }
    }

    func createProject(title: String, kind: WorkflowProjectKind, productKind: WorkflowProductKind? = nil,
                       sourceID: String, photos: [WorkflowPhotoSnapshot]) async throws -> WorkflowProject {
        let project = WorkflowProject(title: title, kind: kind, productKind: productKind, sourceID: sourceID, photoSnapshot: photos)
        let items = photos.map { WorkflowItem(projectID: project.id, photo: $0) }
        return try await store.create(project, items: items)
    }

    func project(_ id: UUID) async throws -> WorkflowProject? { try await store.project(id) }
    func projects() async throws -> [WorkflowProject] { try await store.projects() }
    func audits(projectID: UUID) async throws -> [WorkflowAuditEntry] { try await store.audits(projectID: projectID) }
    func transition(projectID: UUID, expectedVersion: Int, to stage: WorkflowStage, actor: WorkflowActorKind, reason: String) async throws -> WorkflowProject {
        try await store.transition(projectID: projectID, expectedVersion: expectedVersion, to: stage, actor: actor, reason: reason)
    }
    func startTestRun(projectID: UUID, operation: String, input: Data, idempotencyKey: String) async throws -> WorkflowRun {
        let run = try await store.createRun(projectID: projectID, operation: operation, inputSnapshot: input, idempotencyKey: idempotencyKey)
        guard run.status == .notStarted else { return run }
        return try await coordinator.start(runID: run.id)
    }
    func pause(runID: UUID, payload: Data = Data()) async throws { try await coordinator.pause(runID: runID, payload: payload) }
    func resume(runID: UUID) async throws -> WorkflowRun { try await coordinator.resume(runID: runID) }
    func cancel(runID: UUID) async throws { try await coordinator.cancel(runID: runID) }
    func retryAll(runID: UUID) async throws -> WorkflowRun { try await coordinator.retryAll(runID: runID) }
    func retryFailed(runID: UUID) async throws -> WorkflowRun { try await coordinator.retryFailed(runID: runID) }
    func run(_ id: UUID) async throws -> WorkflowRun? { try await store.run(id: id) }
}
