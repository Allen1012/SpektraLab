//  WorkflowService.swift — AppServices-facing workflow core without any library, render or export adapter.

import Foundation
import Observation

@MainActor
@Observable
final class WorkflowService {
    let store: WorkflowStore
    @ObservationIgnored private let coordinator: WorkflowCoordinator
    @ObservationIgnored private var recoveryTask: Task<[WorkflowRun], Error>?
    private(set) var recovery: [WorkflowRun] = []
    private(set) var lastError: WorkflowError?

    init(url: URL, cleanupDirectory: URL? = nil) {
        let store = WorkflowStore(url: url, cleanupDirectory: cleanupDirectory)
        let coordinator = WorkflowCoordinator(store: store)
        self.store = store
        self.coordinator = coordinator
        // Start recovery immediately, but every public operation also awaits this same task.
        recoveryTask = Task { try await coordinator.recoverAfterLaunch() }
    }

    private func ensureRecovered() async throws {
        guard let task = recoveryTask else { return }
        do {
            recovery = try await task.value
            lastError = nil
            recoveryTask = nil
        } catch let error as WorkflowError {
            lastError = error
            throw error
        } catch {
            let mapped = WorkflowError.sqlite(error.localizedDescription)
            lastError = mapped
            throw mapped
        }
    }

    func recoverAfterLaunch() async {
        do { try await ensureRecovered() }
        catch { /* lastError is set by ensureRecovered; callers inspect it. */ }
    }

    func createProject(title: String, kind: WorkflowProjectKind, productKind: WorkflowProductKind? = nil,
                       sourceID: String, photos: [WorkflowPhotoSnapshot]) async throws -> WorkflowProject {
        try await ensureRecovered()
        let project = WorkflowProject(title: title, kind: kind, productKind: productKind, sourceID: sourceID, photoSnapshot: photos)
        let items = photos.map { WorkflowItem(projectID: project.id, photo: $0) }
        return try await store.create(project, items: items)
    }

    func project(_ id: UUID) async throws -> WorkflowProject? {
        try await ensureRecovered()
        return try await store.project(id)
    }

    func items(projectID: UUID) async throws -> [WorkflowItem] {
        try await ensureRecovered()
        return try await store.items(projectID: projectID)
    }

    func projects() async throws -> [WorkflowProject] {
        try await ensureRecovered()
        return try await store.projects()
    }

    func audits(projectID: UUID) async throws -> [WorkflowAuditEntry] {
        try await ensureRecovered()
        return try await store.audits(projectID: projectID)
    }

    func transition(projectID: UUID, expectedVersion: Int, to stage: WorkflowStage,
                    actor: WorkflowActorKind, reason: String) async throws -> WorkflowProject {
        try await ensureRecovered()
        return try await store.transition(projectID: projectID, expectedVersion: expectedVersion,
                                          to: stage, actor: actor, reason: reason)
    }

    func advance(projectID: UUID, expectedVersion: Int, steps: [WorkflowStageAdvance],
                 confirmedPhotoReferences: [String]? = nil) async throws -> WorkflowProject {
        try await ensureRecovered()
        return try await store.advance(projectID: projectID, expectedVersion: expectedVersion,
                                       steps: steps, confirmedPhotoReferences: confirmedPhotoReferences)
    }

    func latestRun(projectID: UUID, operation: String) async throws -> WorkflowRun? {
        try await ensureRecovered()
        return try await store.latestRun(projectID: projectID, operation: operation)
    }

    func beginApprovedRun(projectID: UUID, expectedProjectVersion: Int, steps: [WorkflowStageAdvance],
                          operation: String, input: Data, idempotencyKey: String,
                          itemIDs: Set<UUID>? = nil) async throws -> (WorkflowProject, WorkflowRun) {
        try await ensureRecovered()
        return try await store.beginApprovedRun(projectID: projectID, expectedProjectVersion: expectedProjectVersion,
                                                steps: steps, operation: operation,
                                                inputSnapshot: input, idempotencyKey: idempotencyKey,
                                                itemIDs: itemIDs)
    }

    func finalizeCombination(runID: UUID, expectedProjectVersion: Int) async throws -> WorkflowProject {
        try await ensureRecovered()
        let project = try await store.finalizeCombination(runID: runID, expectedProjectVersion: expectedProjectVersion)
        await coordinator.release(projectID: project.id)
        return project
    }

    func startTestRun(projectID: UUID, operation: String, input: Data,
                      idempotencyKey: String) async throws -> WorkflowRun {
        try await ensureRecovered()
        let run = try await store.createRun(projectID: projectID, operation: operation,
                                            inputSnapshot: input, idempotencyKey: idempotencyKey)
        switch run.status {
        case .notStarted:
            return try await coordinator.start(runID: run.id)
        case .failed, .cancelled, .interrupted:
            return try await coordinator.retryAll(runID: run.id)
        case .running:
            throw WorkflowError.projectBusy(run.projectID)
        case .awaitingApproval, .paused, .completed:
            throw WorkflowError.invalidRunTransition(from: run.status, to: .running)
        }
    }

    func pause(runID: UUID, payload: Data = Data()) async throws {
        try await ensureRecovered()
        try await coordinator.pause(runID: runID, payload: payload)
    }

    func resume(runID: UUID) async throws -> WorkflowRun {
        try await ensureRecovered()
        return try await coordinator.resume(runID: runID)
    }

    func cancel(runID: UUID) async throws {
        try await ensureRecovered()
        try await coordinator.cancel(runID: runID)
    }

    func complete(runID: UUID, itemID: UUID, expectedVersion: Int) async throws {
        try await ensureRecovered()
        try await coordinator.complete(runID: runID, itemID: itemID, expectedVersion: expectedVersion)
    }

    func finish(runID: UUID) async throws -> WorkflowRun {
        try await ensureRecovered()
        return try await coordinator.finish(runID: runID)
    }

    func fail(runID: UUID, kind: WorkflowFailureKind, reason: String) async throws {
        try await ensureRecovered()
        try await coordinator.failRun(runID: runID, kind: kind, reason: reason)
    }

    func save(_ manifest: DeliveryManifest) async throws {
        try await ensureRecovered()
        try await store.save(manifest)
    }

    func finalizeDelivery(_ manifest: DeliveryManifest, expectedProjectVersion: Int) async throws -> WorkflowProject {
        try await ensureRecovered()
        let result = try await store.finalizeDelivery(manifest, expectedProjectVersion: expectedProjectVersion,
                                                      reason: L(shown: "delivery manifest saved"))
        await coordinator.release(projectID: result.0.id)
        return result.0
    }

    func manifests(projectID: UUID) async throws -> [DeliveryManifest] {
        try await ensureRecovered()
        return try await store.manifests(projectID: projectID)
    }

    func combinationScopes() async throws -> [WorkflowCombinationScope] {
        try await ensureRecovered()
        return try await store.combinationScopes()
    }

    func setCombinationScope(presetID: UUID, projectKind: WorkflowProjectKind,
                             productKind: WorkflowProductKind?) async throws {
        try await ensureRecovered()
        try await store.setCombinationScope(.init(presetID: presetID, projectKind: projectKind,
                                                  productKind: productKind), actor: .user)
    }

    func combinationScope(presetID: UUID) async throws -> WorkflowCombinationScope? {
        try await ensureRecovered()
        return try await store.combinationScope(presetID: presetID)
    }

    func analyzeCulling(projectID: UUID) async throws -> [WorkflowCullingRecord] {
        try await ensureRecovered()
        guard let project = try await store.project(projectID) else { throw WorkflowError.notFound(projectID.uuidString) }
        let items = try await store.items(projectID: projectID)
        let records: [WorkflowCullingRecord]
        switch project.kind {
        case .event:
            records = try WorkflowEventCullingRules.analyze(project: project, items: items)
        case .product:
            records = try WorkflowProductCullingRules.analyze(project: project, items: items)
        }
        return try await store.replaceCulling(projectID: projectID, records: records)
    }

    func analyzeEventCulling(projectID: UUID,
                             policy: WorkflowEventCullingPolicy = .init()) async throws -> [WorkflowCullingRecord] {
        try await ensureRecovered()
        guard let project = try await store.project(projectID) else { throw WorkflowError.notFound(projectID.uuidString) }
        let records = try WorkflowEventCullingRules.analyze(project: project,
                                                            items: try await store.items(projectID: projectID),
                                                            policy: policy)
        return try await store.replaceCulling(projectID: projectID, records: records)
    }

    func cullingRecords(projectID: UUID) async throws -> [WorkflowCullingRecord] {
        try await ensureRecovered()
        return try await store.cullingRecords(projectID: projectID)
    }

    func decideCulling(recordID: UUID, expectedVersion: Int,
                       decision: WorkflowCullingDecision) async throws -> WorkflowCullingRecord {
        try await ensureRecovered()
        return try await store.decideCulling(recordID: recordID, expectedVersion: expectedVersion,
                                             decision: decision, actor: .user)
    }

    func acceptCullingSuggestions(projectID: UUID) async throws -> [WorkflowCullingRecord] {
        try await ensureRecovered()
        return try await store.acceptCullingSuggestions(projectID: projectID)
    }

    func clearCullingDecision(recordID: UUID, expectedVersion: Int) async throws -> WorkflowCullingRecord {
        try await ensureRecovered()
        return try await store.clearCullingDecision(recordID: recordID, expectedVersion: expectedVersion)
    }

    func retryAll(runID: UUID) async throws -> WorkflowRun {
        try await ensureRecovered()
        return try await coordinator.retryAll(runID: runID)
    }

    func retryFailed(runID: UUID) async throws -> WorkflowRun {
        try await ensureRecovered()
        return try await coordinator.retryFailed(runID: runID)
    }

    func run(_ id: UUID) async throws -> WorkflowRun? {
        try await ensureRecovered()
        return try await store.run(id: id)
    }
}
