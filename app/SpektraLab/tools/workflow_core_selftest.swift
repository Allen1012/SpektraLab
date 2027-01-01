// workflow_core_selftest.swift — isolated persistence and lifecycle proof for the workflow core.

import Foundation
import SQLite3

struct WorkflowCheck { var passed = 0; var failed = 0
    mutating func expect(_ value: Bool, _ message: String) { if value { passed += 1 } else { failed += 1; print("  FAILED: \(message)") } }
    mutating func failure(_ message: String, _ error: Error) { failed += 1; print("  FAILED: \(message): \(error)") }
}

@main struct WorkflowCoreSelfTest {
    static func main() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-core-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("workflow.sqlite")
        let store = WorkflowStore(url: url)
        var check = WorkflowCheck()
        let photos = [WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a"), WorkflowPhotoSnapshot(reference: "source/b", sourceFingerprint: "sha-b")]
        let project = WorkflowProject(title: "Event", kind: .event, sourceID: "catalog", photoSnapshot: photos)
        let items = photos.map { WorkflowItem(projectID: project.id, photo: $0) }
        do {
            _ = try await store.create(project, items: items)
            check.expect(try await store.project(project.id)?.title == "Event", "project is readable after creation")
            check.expect(try await store.items(projectID: project.id).count == 2, "project snapshot creates independent workflow items")
            let food = WorkflowProject(title: "Food", kind: .product, productKind: .food, sourceID: "x", photoSnapshot: [])
            let standard = WorkflowProject(title: "Product", kind: .product, productKind: .standardProduct, sourceID: "x", photoSnapshot: [])
            let still = WorkflowProject(title: "Still", kind: .product, productKind: .creativeStillLife, sourceID: "x", photoSnapshot: [])
            check.expect(project.productKind == nil && food.productKind == .food && standard.productKind == .standardProduct && still.productKind == .creativeStillLife,
                         "activity and all three product subtype models encode independently")
        } catch { check.failure("create/read", error) }
        do {
            var stage = project
            stage = try await store.transition(projectID: project.id, expectedVersion: stage.version, to: .imported, actor: .system, reason: "imported")
            stage = try await store.transition(projectID: project.id, expectedVersion: stage.version, to: .cullingReady, actor: .system, reason: "ready")
            stage = try await store.transition(projectID: project.id, expectedVersion: stage.version, to: .cullingReview, actor: .system, reason: "review")
            do { _ = try await store.transition(projectID: project.id, expectedVersion: stage.version, to: .selectionConfirmed, actor: .agent, reason: "skip"); check.expect(false, "agent cannot cross human gate") }
            catch WorkflowError.humanConfirmationRequired { check.expect(true, "agent cannot cross human gate") }
            catch { check.failure("human gate", error) }
            stage = try await store.transition(projectID: project.id, expectedVersion: stage.version, to: .selectionConfirmed, actor: .user, reason: "approved")
            check.expect(stage.stage == .selectionConfirmed, "legal ordered stage transition succeeds")
            check.expect((try await store.audits(projectID: project.id)).count == 5, "state changes and audit rows commit together")
            do { _ = try await store.transition(projectID: project.id, expectedVersion: 0, to: .styleReview, actor: .user, reason: "bad"); check.expect(false, "stale version refused") }
            catch WorkflowError.versionConflict { check.expect(true, "stale version refused") }
            catch { check.failure("version conflict", error) }
        } catch { check.failure("transitions", error) }
        do {
            let run = try await store.createRun(projectID: project.id, operation: "test", inputSnapshot: Data("input".utf8), idempotencyKey: "once")
            let duplicate = try await store.createRun(projectID: project.id, operation: "test", inputSnapshot: Data("input".utf8), idempotencyKey: "once")
            check.expect(run.id == duplicate.id, "same idempotency key, operation and input returns the original run")
            do { _ = try await store.createRun(projectID: project.id, operation: "other", inputSnapshot: Data("input".utf8), idempotencyKey: "once"); check.expect(false, "same key with another operation is refused") }
            catch WorkflowError.idempotencyConflict { check.expect(true, "same key with another operation is refused") }
            catch { check.failure("idempotency operation", error) }
            do { _ = try await store.createRun(projectID: project.id, operation: "test", inputSnapshot: Data("other".utf8), idempotencyKey: "once"); check.expect(false, "same key with another input is refused") }
            catch WorkflowError.idempotencyConflict { check.expect(true, "same key with another input is refused") }
            catch { check.failure("idempotency input", error) }
            let otherProject = WorkflowProject(title: "Other", kind: .event, sourceID: "catalog", photoSnapshot: [])
            _ = try await store.create(otherProject, items: [])
            let otherRun = try await store.createRun(projectID: otherProject.id, operation: "test", inputSnapshot: Data("input".utf8), idempotencyKey: "once")
            check.expect(otherRun.id != run.id, "different projects may reuse an idempotency key")
            let coordinator = WorkflowCoordinator(store: store)
            _ = try await coordinator.start(runID: run.id)
            await store.injectFailure(.checkpoint)
            do { try await coordinator.pause(runID: run.id, payload: Data("fault".utf8)); check.expect(false, "checkpoint fault refused") }
            catch WorkflowError.injectedFailure { check.expect(true, "checkpoint fault refused") }
            catch { check.failure("checkpoint fault", error) }
            check.expect(try await store.run(id: run.id)?.status == .running, "checkpoint failure rolls back the pause transition")
            await store.injectFailure(nil)
            do { _ = try await coordinator.start(runID: run.id); check.expect(false, "project mutual exclusion") }
            catch WorkflowError.projectBusy { check.expect(true, "project mutual exclusion") }
            catch { check.failure("project mutual exclusion", error) }
            try await coordinator.pause(runID: run.id, payload: Data("pause".utf8))
            check.expect(try await store.run(id: run.id)?.status == .paused, "pause persists run state")
            _ = try await coordinator.resume(runID: run.id)
            let current = try await store.items(projectID: project.id)
            try await coordinator.complete(runID: run.id, itemID: current[0].id, expectedVersion: current[0].version)
            try await coordinator.fail(runID: run.id, itemID: current[1].id, expectedVersion: current[1].version, kind: .stepFailed)
            let retry = try await coordinator.retryFailed(runID: run.id)
            check.expect(retry.status == .running && retry.retryCount == 1, "failed items retry through explicit lifecycle")
            try await coordinator.cancel(runID: retry.id)
            let retriedCancelled = try await coordinator.retryAll(runID: retry.id)
            let afterCancelledRetry = try await store.items(projectID: project.id)
            check.expect(retriedCancelled.status == .running && afterCancelledRetry.contains { $0.id == current[0].id && $0.state == .completed }
                         && afterCancelledRetry.contains { $0.id == current[1].id && $0.state == .pending }, "coordinator retryAll restores cancelled work without rerunning completed items")
            try await coordinator.cancel(runID: retriedCancelled.id)
            let conflict = try await store.createRun(projectID: project.id, operation: "conflict", inputSnapshot: Data(), idempotencyKey: "conflict")
            _ = try await coordinator.start(runID: conflict.id)
            try await coordinator.pause(runID: conflict.id)
            let external = try await store.items(projectID: project.id).first!
            var changed = external; changed.state = .cancelled
            _ = try await store.updateItem(changed, expectedVersion: external.version, reason: "external change")
            do { _ = try await coordinator.resume(runID: conflict.id); check.expect(false, "resume refuses newer item version") }
            catch WorkflowError.versionConflict { check.expect(true, "resume refuses newer item version") }
            catch { check.failure("resume version conflict", error) }
        } catch { check.failure("coordinator", error) }
        do {
            let running = try await store.createRun(projectID: project.id, operation: "restart", inputSnapshot: Data(), idempotencyKey: "restart")
            _ = try await store.setRun(running.id, to: .running, reason: "start")
            let reopened = WorkflowStore(url: url)
            let restored = try await reopened.recoverInterruptedRuns()
            check.expect(restored.contains { $0.id == running.id && $0.status == .interrupted }, "restart marks running tasks interrupted")
        } catch { check.failure("restart recovery", error) }
        do {
            let newerURL = root.appendingPathComponent("newer.sqlite")
            var database: OpaquePointer?
            sqlite3_open_v2(newerURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
            sqlite3_exec(database, "PRAGMA user_version = 99", nil, nil, nil); sqlite3_close_v2(database)
            do { _ = try await WorkflowStore(url: newerURL).projects(); check.expect(false, "newer schema refused") }
            catch WorkflowError.newerSchema { check.expect(true, "newer schema refused") }
            catch { check.failure("newer schema", error) }
            let corruptURL = root.appendingPathComponent("corrupt.sqlite")
            try Data("not sqlite".utf8).write(to: corruptURL)
            do { _ = try await WorkflowStore(url: corruptURL).projects(); check.expect(false, "corrupt database refused") }
            catch WorkflowError.corruptDatabase { check.expect(true, "corrupt database refused") }
            catch { check.failure("corrupt database", error) }
        } catch { check.failure("database compatibility", error) }
        do {
            let before = try await store.project(project.id)
            await store.injectFailure(.audit)
            do { _ = try await store.transition(projectID: project.id, expectedVersion: before!.version, to: .styleReview, actor: .system, reason: "fault"); check.expect(false, "audit fault refused") }
            catch WorkflowError.injectedFailure { check.expect(true, "audit fault refused") }
            catch { check.failure("audit fault", error) }
            check.expect(try await store.project(project.id)?.version == before?.version, "failed audit rolls back state update")
            await store.injectFailure(nil)
            await store.injectFailure(.state)
            do { _ = try await store.transition(projectID: project.id, expectedVersion: before!.version, to: .styleReview, actor: .system, reason: "state fault"); check.expect(false, "state fault refused") }
            catch WorkflowError.injectedFailure { check.expect(true, "state fault refused") }
            catch { check.failure("state fault", error) }
            check.expect(try await store.project(project.id)?.version == before?.version, "failed state write preserves project version")
            await store.injectFailure(nil)
            try await store.delete(projectID: project.id)
            check.expect(try await store.project(project.id) == nil, "deleting workflow project leaves only workflow records removed")
        } catch { check.failure("rollback/delete", error) }
        print("workflow core checks: \(check.passed) passed, \(check.failed) failed")
        exit(check.failed == 0 ? 0 : 1)
    }
}
