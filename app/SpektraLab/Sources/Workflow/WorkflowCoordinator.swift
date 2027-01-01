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
        guard run.status == .running else { throw WorkflowError.invalidRunTransition(from: run.status, to: .paused) }
        let completed = Set(try await store.items(projectID: run.projectID).filter { $0.state == .completed }.map(\.id))
        let prior = try await store.latestCheckpoint(runID: runID)
        try await store.save(.init(runID: runID, sequence: (prior?.sequence ?? 0) + 1, completedItemIDs: completed, payload: payload))
        _ = try await store.setRun(runID, to: .paused, reason: L(shown: "paused"))
        activeProjects.remove(run.projectID)
    }

    func resume(runID: UUID) async throws -> WorkflowRun { try await start(runID: runID) }

    func cancel(runID: UUID) async throws {
        guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }
        _ = try await store.setRun(runID, to: .cancelled, reason: L(shown: "cancelled"))
        activeProjects.remove(run.projectID)
    }

    func complete(runID: UUID, itemID: UUID, expectedVersion: Int) async throws {
        guard let run = try await store.run(id: runID), run.status == .running else { throw WorkflowError.invalidRunTransition(from: (try await store.run(id: runID))?.status ?? .notStarted, to: .completed) }
        let all = try await store.items(projectID: run.projectID)
        guard var item = all.first(where: { $0.id == itemID }) else { throw WorkflowError.notFound(itemID.uuidString) }
        guard run.itemVersions[itemID] == expectedVersion else { throw WorkflowError.versionConflict(expected: run.itemVersions[itemID] ?? -1, actual: expectedVersion) }
        item.state = .completed; item.failure = nil
        let updated = try await store.updateItem(item, expectedVersion: expectedVersion, reason: L(shown: "item completed"))
        try await store.syncRunItemVersion(runID: runID, itemID: updated.id, version: updated.version)
    }

    func fail(runID: UUID, itemID: UUID, expectedVersion: Int, kind: WorkflowFailureKind) async throws {
        guard let run = try await store.run(id: runID), run.status == .running else { throw WorkflowError.notFound(runID.uuidString) }
        let all = try await store.items(projectID: run.projectID)
        guard var item = all.first(where: { $0.id == itemID }) else { throw WorkflowError.notFound(itemID.uuidString) }
        guard run.itemVersions[itemID] == expectedVersion else { throw WorkflowError.versionConflict(expected: run.itemVersions[itemID] ?? -1, actual: expectedVersion) }
        item.state = .failed; item.failure = kind; item.retryCount += 1
        let updated = try await store.updateItem(item, expectedVersion: expectedVersion, reason: L(shown: "item failed: \(kind.rawValue)"))
        try await store.syncRunItemVersion(runID: runID, itemID: updated.id, version: updated.version)
        _ = try await store.setRun(runID, to: .failed, failure: kind, reason: L(shown: "item failed"))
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
        guard run.status == .failed else { throw WorkflowError.invalidRunTransition(from: run.status, to: .running) }
        let items = try await store.items(projectID: run.projectID)
        if failedOnly {
            for item in items where item.state == .failed {
                var next = item; next.state = .pending; next.failure = nil
                let updated = try await store.updateItem(next, expectedVersion: item.version, reason: L(shown: "retry failed item"))
                try await store.syncRunItemVersion(runID: run.id, itemID: updated.id, version: updated.version)
            }
        }
        let resumed = try await store.setRun(run.id, to: .running, retry: true, reason: failedOnly ? L(shown: "retry failed items") : L(shown: "retry all"))
        activeProjects.insert(resumed.projectID)
        return resumed
    }

    func status(runID: UUID) async throws -> WorkflowRun { guard let run = try await store.run(id: runID) else { throw WorkflowError.notFound(runID.uuidString) }; return run }
}
