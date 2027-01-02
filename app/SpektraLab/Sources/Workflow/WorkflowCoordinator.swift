//  WorkflowCoordinator.swift — serial, recoverable lifecycle coordinator for workflow test steps.
//
//  It owns no photo APIs. Later adapters may supply approved step executors, while this core keeps
//  project mutual exclusion, item-version validation, checkpoints and explicit recovery semantics.

import Foundation

actor WorkflowCoordinator {
    let store: WorkflowStore
    private var activeProjects = Set<UUID>()

    init(store: WorkflowStore) { self.store = store }

    func recoverAfterLaunch() async throws -> [WorkflowRun] {
        let recovered = try await store.recoverInterruptedRuns()
        activeProjects.subtract(recovered.map(\.projectID))
        return recovered
    }

    func start(runID: UUID) async throws -> WorkflowRun {
        guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }
        guard !activeProjects.contains(run.projectID) else { throw WorkflowError.projectBusy(run.projectID) }
        let started = try await store.setRun(runID, to: .running, reason: L(shown: "started"))
        activeProjects.insert(started.projectID)
        return started
    }

    func pause(runID: UUID, payload: Data = Data()) async throws {
        guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }
        try await store.saveCheckpointAndPause(runID: runID, payload: payload)
        activeProjects.remove(run.projectID)
    }

    func resume(runID: UUID) async throws -> WorkflowRun { try await start(runID: runID) }

    func cancel(runID: UUID) async throws {
        guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }
        try await store.cancelRunAndItems(runID: runID, reason: L(shown: "cancelled"))
        activeProjects.remove(run.projectID)
    }

    func complete(runID: UUID, itemID: UUID, expectedVersion: Int) async throws {
        guard let run = try await store.run(id: runID), run.status == .running else { throw WorkflowError.invalidRunTransition(from: (try await store.run(id: runID))?.status ?? .notStarted, to: .completed) }
        let all = try await store.items(projectID: run.projectID)
        guard let item = all.first(where: { $0.id == itemID }) else { throw WorkflowError.notFound(itemID.uuidString) }
        guard run.itemVersions[itemID] == expectedVersion else { throw WorkflowError.versionConflict(expected: run.itemVersions[itemID] ?? -1, actual: expectedVersion) }
        guard item.version == expectedVersion else { throw WorkflowError.versionConflict(expected: expectedVersion, actual: item.version) }
        _ = try await store.completeItem(runID: runID, itemID: itemID, expectedVersion: expectedVersion, reason: L(shown: "item completed"))
    }

    /// Finishes a run after all frozen items are complete, then releases the project for another run.
    func finish(runID: UUID) async throws -> WorkflowRun {
        let finished = try await store.completeRun(runID: runID, reason: L(shown: "run completed"))
        activeProjects.remove(finished.projectID)
        return finished
    }

    func fail(runID: UUID, itemID: UUID, expectedVersion: Int, kind: WorkflowFailureKind) async throws {
        guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }
        try await store.failItemAndRun(runID: runID, itemID: itemID, expectedVersion: expectedVersion, kind: kind, reason: L(shown: "item failed: \(kind.rawValue)"))
        activeProjects.remove(run.projectID)
    }

    func failRun(runID: UUID, kind: WorkflowFailureKind, reason: String) async throws {
        guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }
        _ = try await store.setRun(runID, to: .failed, failure: kind, reason: reason)
        activeProjects.remove(run.projectID)
    }

    func retryAll(runID: UUID) async throws -> WorkflowRun {
        guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }
        return try await retry(run, failedOnly: false)
    }

    func retryFailed(runID: UUID) async throws -> WorkflowRun {
        guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }
        return try await retry(run, failedOnly: true)
    }

    private func retry(_ run: WorkflowRun, failedOnly: Bool) async throws -> WorkflowRun {
        if failedOnly {
            guard run.status == .failed else { throw WorkflowError.invalidRunTransition(from: run.status, to: .running) }
        } else {
            guard [.failed, .cancelled, .interrupted].contains(run.status) else {
                throw WorkflowError.invalidRunTransition(from: run.status, to: .running)
            }
        }
        let resumed = try await store.retryRun(runID: run.id, failedOnly: failedOnly, reason: failedOnly ? L(shown: "retry failed items") : L(shown: "retry all"))
        activeProjects.insert(resumed.projectID)
        return resumed
    }

    func status(runID: UUID) async throws -> WorkflowRun { guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }; return run }

    func release(projectID: UUID) { activeProjects.remove(projectID) }
}
