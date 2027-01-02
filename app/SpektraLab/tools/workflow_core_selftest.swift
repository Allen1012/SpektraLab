// workflow_core_selftest.swift — isolated persistence, migration and lifecycle proof for the workflow core.

import Foundation
import SQLite3

struct WorkflowCheck {
    var passed = 0
    var failed = 0

    mutating func expect(_ value: Bool, _ message: String) {
        if value { passed += 1 }
        else { failed += 1; print("  FAILED: \(message)") }
    }

    mutating func failure(_ message: String, _ error: Error) {
        failed += 1
        print("  FAILED: \(message): \(error)")
    }
}

private enum SQLiteValue {
    case text(String), integer(Int64), real(Double), blob(Data), null
}


private struct V3Fixture {
    let base: V1Fixture
    let culling: WorkflowCullingRecord
}
private struct V1Fixture {
    let project: WorkflowProject
    let item: WorkflowItem
    let run: WorkflowRun
    let checkpoint: WorkflowCheckpoint
}

@main struct WorkflowCoreSelfTest {
    @MainActor
    static func main() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-core-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        catch { print("workflow core setup failed: \(error)"); exit(1) }

        var check = WorkflowCheck()
        await checkMigration(root: root, check: &check)
        await checkMigrationV2(root: root, check: &check)
        await checkMigrationV3(root: root, check: &check)
        await checkMigrationRollback(root: root, check: &check)
        await checkUnknownEnums(root: root, check: &check)
        await checkCorruptionClassification(root: root, check: &check)
        await checkLifecycleAndService(root: root, check: &check)
        await checkRunCompletionAndRecoveryBarrier(root: root, check: &check)
        await checkScalarConsistencyAndAtomicRecovery(root: root, check: &check)
        await checkTemporaryStoreCleanup(root: root, check: &check)
        await checkExistingCoreBehavior(root: root, check: &check)

        print("workflow core checks: \(check.passed) passed, \(check.failed) failed")
        exit(check.failed == 0 ? 0 : 1)
    }

    @MainActor
    private static func checkMigration(root: URL, check: inout WorkflowCheck) async {
        let url = root.appendingPathComponent("migration.sqlite")
        do {
            let fixture = try createV1Fixture(at: url)
            let store = WorkflowStore(url: url)
            check.expect(try await store.project(fixture.project.id) == fixture.project, "schema v1 project survives migration")
            check.expect(try await store.items(projectID: fixture.project.id) == [fixture.item], "schema v1 item survives migration")
            check.expect(try await store.run(id: fixture.run.id) == fixture.run, "schema v1 run survives migration")
            check.expect(try await store.latestCheckpoint(runID: fixture.run.id) == fixture.checkpoint, "schema v1 checkpoint survives migration")
            let oldAudits = try await store.audits(projectID: fixture.project.id)
            check.expect(oldAudits.count == 1 && oldAudits[0].oldStage == .created && oldAudits[0].newStage == .imported,
                         "schema v1 audit survives migration")
            check.expect(oldAudits.first?.oldRunStatus == nil && oldAudits.first?.newRunStatus == nil,
                         "new audit status columns are null for legacy rows")
            check.expect(try databaseVersion(at: url) == 4, "schema v1 migrates to user_version 4")
            check.expect(try columnCount(at: url, table: "workflow_culling", column: "item_id") == 1
                         && columnCount(at: url, table: "workflow_combination_scope", column: "preset_id") == 1,
                         "schema v4 adds culling and combination-scope tables")
            check.expect(try columnCount(at: url, table: "workflow_audit", column: "old_run_status") == 1
                         && columnCount(at: url, table: "workflow_audit", column: "new_run_status") == 1,
                         "migration adds each audit status column once")

            let transitioned = try await store.transition(projectID: fixture.project.id, expectedVersion: fixture.project.version,
                                                          to: .cullingReady, actor: .system, reason: "post-migration audit")
            check.expect(transitioned.stage == .cullingReady, "new state is writable after migration")
            check.expect(try await store.audits(projectID: fixture.project.id).count == 2, "new audit is writable after migration")

            let reopened = WorkflowStore(url: url)
            check.expect(try await reopened.project(fixture.project.id)?.stage == .cullingReady,
                         "second open reads migrated data without repeating migration")
            check.expect(try databaseVersion(at: url) == 4
                         && columnCount(at: url, table: "workflow_audit", column: "old_run_status") == 1
                         && columnCount(at: url, table: "workflow_audit", column: "new_run_status") == 1,
                         "second open keeps user_version 4 and does not duplicate columns")
        } catch { check.failure("schema v1 migration", error) }
    }

    @MainActor
    private static func checkMigrationV2(root: URL, check: inout WorkflowCheck) async {
        let url = root.appendingPathComponent("migration-v2.sqlite")
        do {
            let fixture = try createV2Fixture(at: url)
            let store = WorkflowStore(url: url)
            let migratedProject = try await store.project(fixture.project.id)
            let migratedItems = try await store.items(projectID: fixture.project.id)
            let migratedRun = try await store.run(id: fixture.run.id)
            let migratedCheckpoint = try await store.latestCheckpoint(runID: fixture.run.id)
            check.expect(migratedProject == fixture.project && migratedItems == [fixture.item]
                         && migratedRun == fixture.run && migratedCheckpoint == fixture.checkpoint,
                         "schema v2 records survive migration to v4")
            check.expect(try databaseVersion(at: url) == 4
                         && columnCount(at: url, table: "workflow_culling", column: "item_id") == 1
                         && columnCount(at: url, table: "workflow_combination_scope", column: "preset_id") == 1,
                         "schema v2 migrates to v4 and adds workflow extension tables")
        } catch { check.failure("schema v2 migration", error) }

        let rollbackURL = root.appendingPathComponent("migration-v2-rollback.sqlite")
        do {
            let fixture = try createV2Fixture(at: rollbackURL)
            let failing = WorkflowStore(url: rollbackURL)
            await failing.injectFailure(.migrationVersion)
            do {
                _ = try await failing.project(fixture.project.id)
                check.expect(false, "schema v2 migration version fault is raised")
            } catch WorkflowError.injectedFailure {
                check.expect(true, "schema v2 migration version fault is raised")
            } catch { check.failure("schema v2 migration fault", error) }
            check.expect(try databaseVersion(at: rollbackURL) == 2
                         && columnCount(at: rollbackURL, table: "workflow_culling", column: "item_id") == 0
                         && columnCount(at: rollbackURL, table: "workflow_combination_scope", column: "preset_id") == 0
                         && legacyRowsReadable(at: rollbackURL, fixture: fixture),
                         "schema v2 migration failure rolls back table, version and old data")
            let retry = WorkflowStore(url: rollbackURL)
            let retriedProject = try await retry.project(fixture.project.id)
            let retriedVersion = try databaseVersion(at: rollbackURL)
            check.expect(retriedProject == fixture.project && retriedVersion == 4,
                         "schema v2 migration succeeds after rollback")
        } catch { check.failure("schema v2 migration rollback", error) }
    }

    @MainActor
    private static func checkMigrationV3(root: URL, check: inout WorkflowCheck) async {
        let url = root.appendingPathComponent("migration-v3.sqlite")
        do {
            let fixture = try createV3Fixture(at: url)
            let store = WorkflowStore(url: url)
            let project = try await store.project(fixture.base.project.id)
            let records = try await store.cullingRecords(projectID: fixture.base.project.id)
            check.expect(project == fixture.base.project && records == [fixture.culling],
                         "schema v3 project and culling decision survive migration")
            check.expect(try databaseVersion(at: url) == 4
                         && columnCount(at: url, table: "workflow_combination_scope", column: "preset_id") == 1,
                         "schema v3 migrates to v4 and adds combination scope table")
        } catch { check.failure("schema v3 migration", error) }

        let rollbackURL = root.appendingPathComponent("migration-v3-rollback.sqlite")
        do {
            let fixture = try createV3Fixture(at: rollbackURL)
            let failing = WorkflowStore(url: rollbackURL)
            await failing.injectFailure(.migrationVersion)
            do {
                _ = try await failing.project(fixture.base.project.id)
                check.expect(false, "schema v3 migration version fault is raised")
            } catch WorkflowError.injectedFailure {
                check.expect(true, "schema v3 migration version fault is raised")
            } catch { check.failure("schema v3 migration fault", error) }
            check.expect(try databaseVersion(at: rollbackURL) == 3
                         && columnCount(at: rollbackURL, table: "workflow_combination_scope", column: "preset_id") == 0
                         && rowCountAtURL(rollbackURL, table: "workflow_culling") == 1,
                         "schema v3 migration failure preserves version and culling data")
            let retry = WorkflowStore(url: rollbackURL)
            let records = try await retry.cullingRecords(projectID: fixture.base.project.id)
            let retriedVersion = try databaseVersion(at: rollbackURL)
            check.expect(records == [fixture.culling] && retriedVersion == 4,
                         "schema v3 migration succeeds after rollback")
        } catch { check.failure("schema v3 migration rollback", error) }
    }

    @MainActor
    private static func checkMigrationRollback(root: URL, check: inout WorkflowCheck) async {
        let points: [WorkflowStore.FaultPoint] = [.migrationFirstColumn, .migrationSecondColumn, .migrationVersion]
        for point in points {
            let url = root.appendingPathComponent("rollback-\(point.rawValue).sqlite")
            do {
                let fixture = try createV1Fixture(at: url)
                let failing = WorkflowStore(url: url)
                await failing.injectFailure(point)
                do {
                    _ = try await failing.projects()
                    check.expect(false, "\(point.rawValue) migration fault is raised")
                } catch WorkflowError.injectedFailure(let rawPoint) {
                    check.expect(rawPoint == point.rawValue, "\(point.rawValue) migration fault is raised")
                } catch { check.failure("\(point.rawValue) injected migration fault", error) }

                check.expect(try databaseVersion(at: url) == 1, "\(point.rawValue) rollback preserves user_version 1")
                check.expect(try columnCount(at: url, table: "workflow_audit", column: "old_run_status") == 0
                             && columnCount(at: url, table: "workflow_audit", column: "new_run_status") == 0,
                             "\(point.rawValue) rollback leaves no half-migrated columns")
                check.expect(try legacyRowsReadable(at: url, fixture: fixture), "\(point.rawValue) rollback preserves every legacy row")

                let retry = WorkflowStore(url: url)
                let migratedProject = try await retry.project(fixture.project.id)
                let migratedItems = try await retry.items(projectID: fixture.project.id)
                let migratedRun = try await retry.run(id: fixture.run.id)
                let migratedCheckpoint = try await retry.latestCheckpoint(runID: fixture.run.id)
                let migratedAudits = try await retry.audits(projectID: fixture.project.id)
                check.expect(migratedProject == fixture.project
                             && migratedItems == [fixture.item]
                             && migratedRun == fixture.run
                             && migratedCheckpoint == fixture.checkpoint
                             && migratedAudits.count == 1,
                             "\(point.rawValue) normal retry migrates and reads all legacy data")
                check.expect(try databaseVersion(at: url) == 4, "\(point.rawValue) normal retry reaches user_version 4")
            } catch { check.failure("\(point.rawValue) migration rollback", error) }
        }
    }

    @MainActor
    private static func checkUnknownEnums(root: URL, check: inout WorkflowCheck) async {
        struct UnknownCase {
            let name: String
            let type: String
            let rawValue: String
            let mutate: (URL, V1Fixture) throws -> Void
            let read: (WorkflowStore, V1Fixture) async throws -> Void
        }
        let cases: [UnknownCase] = [
            .init(name: "project kind", type: "WorkflowProjectKind", rawValue: "futureProject",
                  mutate: { try mutatePayload(at: $0, table: "workflow_project", id: $1.project.id, values: ["kind": "futureProject"]) },
                  read: { store, fixture in _ = try await store.project(fixture.project.id) }),
            .init(name: "product kind", type: "WorkflowProductKind", rawValue: "futureProduct",
                  mutate: { try mutatePayload(at: $0, table: "workflow_project", id: $1.project.id, values: ["kind": "product", "productKind": "futureProduct"]) },
                  read: { store, fixture in _ = try await store.project(fixture.project.id) }),
            .init(name: "project stage", type: "WorkflowStage", rawValue: "futureStage",
                  mutate: { try mutatePayload(at: $0, table: "workflow_project", id: $1.project.id, values: ["stage": "futureStage"]) },
                  read: { store, fixture in _ = try await store.project(fixture.project.id) }),
            .init(name: "audit stage", type: "WorkflowStage", rawValue: "futureAuditStage",
                  mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_audit SET old_stage=?", values: [.text("futureAuditStage")]) },
                  read: { store, fixture in _ = try await store.audits(projectID: fixture.project.id) }),
            .init(name: "run status", type: "WorkflowRunStatus", rawValue: "futureStatus",
                  mutate: { try mutatePayload(at: $0, table: "workflow_run", id: $1.run.id, values: ["status": "futureStatus"]) },
                  read: { store, fixture in _ = try await store.run(id: fixture.run.id) }),
            .init(name: "audit run status", type: "WorkflowRunStatus", rawValue: "futureAuditStatus",
                  mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_audit SET old_run_status=?", values: [.text("futureAuditStatus")]) },
                  read: { store, fixture in _ = try await store.audits(projectID: fixture.project.id) }),
            .init(name: "item state", type: "WorkflowItemState", rawValue: "futureItemState",
                  mutate: { try mutatePayload(at: $0, table: "workflow_item", id: $1.item.id, values: ["state": "futureItemState"]) },
                  read: { store, fixture in _ = try await store.items(projectID: fixture.project.id) }),
            .init(name: "failure kind", type: "WorkflowFailureKind", rawValue: "futureFailure",
                  mutate: { try mutatePayload(at: $0, table: "workflow_item", id: $1.item.id, values: ["failure": "futureFailure"]) },
                  read: { store, fixture in _ = try await store.items(projectID: fixture.project.id) }),
            .init(name: "audit actor", type: "WorkflowActorKind", rawValue: "futureActor",
                  mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_audit SET actor=?", values: [.text("futureActor")]) },
                  read: { store, fixture in _ = try await store.audits(projectID: fixture.project.id) })
        ]

        for value in cases {
            let url = root.appendingPathComponent("unknown-\(value.type).sqlite")
            do {
                let fixture = try createV2Fixture(at: url)
                try value.mutate(url, fixture)
                do {
                    try await value.read(WorkflowStore(url: url), fixture)
                    check.expect(false, "\(value.name) rejects unknown raw value")
                } catch WorkflowError.unsupportedData(let type, let rawValue) {
                    check.expect(type == value.type && rawValue == value.rawValue,
                                 "\(value.name) reports structured type and raw value")
                } catch { check.failure("\(value.name) unknown raw value classification", error) }
            } catch { check.failure("\(value.name) fixture", error) }
        }
    }

    @MainActor
    private static func checkCorruptionClassification(root: URL, check: inout WorkflowCheck) async {
        let invalidJSONURL = root.appendingPathComponent("invalid-json.sqlite")
        do {
            let fixture = try createV2Fixture(at: invalidJSONURL)
            try execute(at: invalidJSONURL, sql: "UPDATE workflow_project SET payload=? WHERE id=?",
                        values: [.blob(Data("{invalid json".utf8)), .text(fixture.project.id.uuidString)])
            do {
                _ = try await WorkflowStore(url: invalidJSONURL).projects()
                check.expect(false, "invalid JSON is rejected")
            } catch WorkflowError.corruptDatabase {
                check.expect(true, "invalid JSON is corrupt data, not an unknown enum")
            } catch { check.failure("invalid JSON classification", error) }
        } catch { check.failure("invalid JSON fixture", error) }

        let corruptPageURL = root.appendingPathComponent("corrupt-page.sqlite")
        do {
            _ = try createV2Fixture(at: corruptPageURL)
            try corruptTableRootPage(at: corruptPageURL, table: "workflow_project")
            check.expect(try databaseVersion(at: corruptPageURL) == 2, "physical corruption fixture keeps PRAGMA user_version readable")
            do {
                _ = try await WorkflowStore(url: corruptPageURL).projects()
                check.expect(false, "corrupt table page is rejected")
            } catch WorkflowError.corruptDatabase {
                check.expect(true, "SQLite physical page corruption is classified as corruptDatabase")
            } catch { check.failure("SQLite physical corruption classification", error) }
        } catch { check.failure("SQLite physical corruption fixture", error) }
    }

    @MainActor
    private static func checkLifecycleAndService(root: URL, check: inout WorkflowCheck) async {
        let listURL = root.appendingPathComponent("project-list.sqlite")
        do {
            let store = WorkflowStore(url: listURL)
            let first = WorkflowProject(title: "First", kind: .event, sourceID: "catalog", photoSnapshot: [])
            let second = WorkflowProject(title: "Second", kind: .event, sourceID: "catalog", photoSnapshot: [])
            _ = try await store.create(first, items: [])
            _ = try await store.create(second, items: [])
            check.expect(try await store.projects().map(\.id) == [first.id, second.id], "projects() reads normal schema in insertion order")
        } catch { check.failure("normal project list", error) }

        let serviceURL = root.appendingPathComponent("service-idempotency.sqlite")
        do {
            let service = WorkflowService(url: serviceURL)
            let project = try await service.createProject(title: "Service", kind: .event, sourceID: "catalog",
                                                          photos: [WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a")])
            let first = try await service.startTestRun(projectID: project.id, operation: "test", input: Data("input".utf8), idempotencyKey: "same")
            do {
                _ = try await service.startTestRun(projectID: project.id, operation: "test", input: Data("input".utf8), idempotencyKey: "same")
                check.expect(false, "service rejects a second executor for an identical running request")
            } catch WorkflowError.projectBusy {
                check.expect(first.status == .running, "service rejects a second executor for an identical running request")
            } catch { check.failure("service running execution ownership", error) }
            try await service.cancel(runID: first.id)
        } catch { check.failure("service idempotency", error) }

        do {
            let serviceURL = root.appendingPathComponent("service-retry-states.sqlite")
            let service = WorkflowService(url: serviceURL)
            let photo = WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a")
            let project = try await service.createProject(title: "Service Retry", kind: .event, sourceID: "catalog", photos: [photo])
            let cancelled = try await service.startTestRun(projectID: project.id, operation: "cancelled", input: Data("same".utf8), idempotencyKey: "cancelled")
            try await service.cancel(runID: cancelled.id)
            let retriedCancelled = try await service.startTestRun(projectID: project.id, operation: "cancelled", input: Data("same".utf8), idempotencyKey: "cancelled")
            check.expect(retriedCancelled.id == cancelled.id && retriedCancelled.status == .running,
                         "service retries an identical cancelled run")
            try await service.cancel(runID: retriedCancelled.id)

            let interrupted = try await service.startTestRun(projectID: project.id, operation: "interrupted", input: Data("same".utf8), idempotencyKey: "interrupted")
            let relaunched = WorkflowService(url: serviceURL)
            let retriedInterrupted = try await relaunched.startTestRun(projectID: project.id, operation: "interrupted", input: Data("same".utf8), idempotencyKey: "interrupted")
            check.expect(retriedInterrupted.id == interrupted.id && retriedInterrupted.status == .running,
                         "service retries an identical interrupted run after launch recovery")
            try await relaunched.cancel(runID: retriedInterrupted.id)
        } catch { check.failure("service cancelled and interrupted retry", error) }

        let exclusionURL = root.appendingPathComponent("retry-exclusion.sqlite")
        do {
            let store = WorkflowStore(url: exclusionURL)
            let photo = WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a")
            let project = WorkflowProject(title: "Exclusion", kind: .event, sourceID: "catalog", photoSnapshot: [photo])
            let item = WorkflowItem(projectID: project.id, photo: photo)
            _ = try await store.create(project, items: [item])
            let failed = try await store.createRun(projectID: project.id, operation: "failed", inputSnapshot: Data(), idempotencyKey: "failed")
            _ = try await store.setRun(failed.id, to: .running, reason: "start failed run")
            _ = try await store.setRun(failed.id, to: .failed, failure: .stepFailed, reason: "fail run")
            let active = try await store.createRun(projectID: project.id, operation: "active", inputSnapshot: Data(), idempotencyKey: "active")
            _ = try await store.setRun(active.id, to: .running, reason: "start active run")
            do {
                _ = try await store.retryRun(runID: failed.id, failedOnly: false, reason: "retry")
                check.expect(false, "retry rejects another running run in the project")
            } catch WorkflowError.projectBusy {
                check.expect(true, "retry rejects another running run in the project")
            } catch { check.failure("retry project exclusion", error) }
        } catch { check.failure("retry exclusion fixture", error) }

        let retryVersionURL = root.appendingPathComponent("retry-version.sqlite")
        do {
            let store = WorkflowStore(url: retryVersionURL)
            let photo = WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a")
            let project = WorkflowProject(title: "Retry Version", kind: .event, sourceID: "catalog", photoSnapshot: [photo])
            let item = WorkflowItem(projectID: project.id, photo: photo)
            _ = try await store.create(project, items: [item])
            let run = try await store.createRun(projectID: project.id, operation: "retry", inputSnapshot: Data(), idempotencyKey: "retry")
            _ = try await store.setRun(run.id, to: .running, reason: "start")
            _ = try await store.setRun(run.id, to: .failed, failure: .stepFailed, reason: "fail")
            var changed = item; changed.state = .cancelled
            _ = try await store.updateItemOutsideRun(changed, expectedVersion: item.version, reason: "external update")
            do {
                _ = try await store.retryRun(runID: run.id, failedOnly: false, reason: "retry")
                check.expect(false, "retry rejects a newer project item version")
            } catch WorkflowError.versionConflict {
                check.expect(true, "retry rejects a newer project item version")
            } catch { check.failure("retry version conflict", error) }
        } catch { check.failure("retry version fixture", error) }

        let cancelURL = root.appendingPathComponent("cancel-exclusion.sqlite")
        do {
            let store = WorkflowStore(url: cancelURL)
            let coordinator = WorkflowCoordinator(store: store)
            let photo = WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a")
            let project = WorkflowProject(title: "Cancel Exclusion", kind: .event, sourceID: "catalog", photoSnapshot: [photo])
            let item = WorkflowItem(projectID: project.id, photo: photo)
            _ = try await store.create(project, items: [item])
            let paused = try await store.createRun(projectID: project.id, operation: "paused", inputSnapshot: Data(), idempotencyKey: "paused")
            _ = try await coordinator.start(runID: paused.id)
            try await coordinator.pause(runID: paused.id)
            let active = try await store.createRun(projectID: project.id, operation: "active", inputSnapshot: Data(), idempotencyKey: "active")
            _ = try await coordinator.start(runID: active.id)
            let before = try await store.items(projectID: project.id)
            do {
                try await store.cancelRunAndItems(runID: paused.id, reason: "cancel paused")
                check.expect(false, "cancelling an older run rejects another running run")
            } catch WorkflowError.projectBusy {
                check.expect(true, "cancelling an older run rejects another running run")
            } catch { check.failure("cancel project exclusion", error) }
            check.expect(try await store.items(projectID: project.id) == before, "rejected cancellation does not change active run items")
        } catch { check.failure("cancel exclusion fixture", error) }
    }

    @MainActor
    private static func checkRunCompletionAndRecoveryBarrier(root: URL, check: inout WorkflowCheck) async {
        let completionURL = root.appendingPathComponent("run-completion.sqlite")
        do {
            let store = WorkflowStore(url: completionURL)
            let coordinator = WorkflowCoordinator(store: store)
            let photos = [
                WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a"),
                WorkflowPhotoSnapshot(reference: "source/b", sourceFingerprint: "sha-b")
            ]
            let project = WorkflowProject(title: "Completion", kind: .event, sourceID: "catalog", photoSnapshot: photos)
            let items = photos.map { WorkflowItem(projectID: project.id, photo: $0) }
            _ = try await store.create(project, items: items)
            let run = try await store.createRun(projectID: project.id, operation: "complete", inputSnapshot: Data(), idempotencyKey: "complete")
            _ = try await coordinator.start(runID: run.id)
            try await coordinator.complete(runID: run.id, itemID: items[0].id, expectedVersion: items[0].version)
            do {
                _ = try await coordinator.finish(runID: run.id)
                check.expect(false, "run cannot finish while a frozen item remains pending")
            } catch WorkflowError.checkpointConflict {
                check.expect(true, "run cannot finish while a frozen item remains pending")
            } catch { check.failure("incomplete run finish", error) }
            try await coordinator.complete(runID: run.id, itemID: items[1].id, expectedVersion: items[1].version)
            let finished = try await coordinator.finish(runID: run.id)
            check.expect(finished.status == .completed, "coordinator finishes a fully completed run")
            let audits = try await store.audits(projectID: project.id)
            check.expect(audits.contains { $0.runID == run.id && $0.oldRunStatus == .running && $0.newRunStatus == .completed },
                         "run completion writes structured status audit")
            let next = try await store.createRun(projectID: project.id, operation: "next", inputSnapshot: Data(), idempotencyKey: "next")
            let nextStarted = try await coordinator.start(runID: next.id)
            check.expect(nextStarted.status == .running, "finishing releases the project for its next run")
            try await coordinator.cancel(runID: next.id)
        } catch { check.failure("run completion and project release", error) }

        let barrierURL = root.appendingPathComponent("recovery-barrier.sqlite")
        do {
            let setup = WorkflowStore(url: barrierURL)
            let photo = WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a")
            let project = WorkflowProject(title: "Recovery Barrier", kind: .event, sourceID: "catalog", photoSnapshot: [photo])
            _ = try await setup.create(project, items: [WorkflowItem(projectID: project.id, photo: photo)])
            let old = try await setup.createRun(projectID: project.id, operation: "old", inputSnapshot: Data(), idempotencyKey: "old")
            _ = try await setup.setRun(old.id, to: .running, reason: "old launch")

            let service = WorkflowService(url: barrierURL)
            let current = try await service.startTestRun(projectID: project.id, operation: "current", input: Data(), idempotencyKey: "current")
            check.expect(try await service.run(old.id)?.status == .interrupted,
                         "service operations await launch recovery before creating a new run")
            check.expect(current.status == .running, "new run starts only after prior running work is interrupted")
            try await service.cancel(runID: current.id)
        } catch { check.failure("service recovery barrier", error) }
    }

    @MainActor
    private static func checkScalarConsistencyAndAtomicRecovery(root: URL, check: inout WorkflowCheck) async {
        struct ScalarMismatch {
            let name: String
            let mutate: (URL, V1Fixture) throws -> Void
            let read: (WorkflowStore, V1Fixture) async throws -> Void
        }
        let otherProjectID = UUID()
        let otherItemID = UUID()
        let otherRunID = UUID()
        let otherCheckpointID = UUID()
        let mismatches: [ScalarMismatch] = [
            .init(name: "project id", mutate: { url, fixture in
                try execute(at: url, sql: "UPDATE workflow_project SET id=? WHERE id=?", values: [.text(otherProjectID.uuidString), .text(fixture.project.id.uuidString)])
            }, read: { store, _ in _ = try await store.project(otherProjectID) }),
            .init(name: "project title", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_project SET title='Changed'") },
                  read: { store, fixture in _ = try await store.project(fixture.project.id) }),
            .init(name: "project stage", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_project SET stage='cullingReady'") },
                  read: { store, fixture in _ = try await store.project(fixture.project.id) }),
            .init(name: "project version", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_project SET version=99") },
                  read: { store, fixture in _ = try await store.project(fixture.project.id) }),
            .init(name: "item id", mutate: { url, fixture in
                try execute(at: url, sql: "UPDATE workflow_item SET id=? WHERE id=?", values: [.text(otherItemID.uuidString), .text(fixture.item.id.uuidString)])
            }, read: { store, fixture in _ = try await store.items(projectID: fixture.project.id) }),
            .init(name: "item project", mutate: { url, _ in
                try execute(at: url, sql: "UPDATE workflow_item SET project_id=?", values: [.text(otherProjectID.uuidString)])
            }, read: { store, _ in _ = try await store.items(projectID: otherProjectID) }),
            .init(name: "item photo reference", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_item SET photo_reference='other/photo'") },
                  read: { store, fixture in _ = try await store.items(projectID: fixture.project.id) }),
            .init(name: "item state", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_item SET state='completed'") },
                  read: { store, fixture in _ = try await store.items(projectID: fixture.project.id) }),
            .init(name: "item version", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_item SET version=99") },
                  read: { store, fixture in _ = try await store.items(projectID: fixture.project.id) }),
            .init(name: "run id", mutate: { url, fixture in
                try execute(at: url, sql: "UPDATE workflow_run SET id=? WHERE id=?", values: [.text(otherRunID.uuidString), .text(fixture.run.id.uuidString)])
            }, read: { store, _ in _ = try await store.run(id: otherRunID) }),
            .init(name: "run project", mutate: { url, _ in
                try execute(at: url, sql: "UPDATE workflow_run SET project_id=?", values: [.text(otherProjectID.uuidString)])
            }, read: { store, fixture in _ = try await store.run(id: fixture.run.id) }),
            .init(name: "run status", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_run SET status='running'") },
                  read: { store, fixture in _ = try await store.run(id: fixture.run.id) }),
            .init(name: "run idempotency key", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_run SET idempotency_key='other-key'") },
                  read: { store, fixture in _ = try await store.run(id: fixture.run.id) }),
            .init(name: "checkpoint id", mutate: { url, fixture in
                try execute(at: url, sql: "UPDATE workflow_checkpoint SET id=? WHERE id=?", values: [.text(otherCheckpointID.uuidString), .text(fixture.checkpoint.id.uuidString)])
            }, read: { store, fixture in _ = try await store.latestCheckpoint(runID: fixture.run.id) }),
            .init(name: "checkpoint run", mutate: { url, _ in
                try execute(at: url, sql: "UPDATE workflow_checkpoint SET run_id=?", values: [.text(otherRunID.uuidString)])
            }, read: { store, _ in _ = try await store.latestCheckpoint(runID: otherRunID) }),
            .init(name: "checkpoint sequence", mutate: { url, _ in try execute(at: url, sql: "UPDATE workflow_checkpoint SET sequence=99") },
                  read: { store, fixture in _ = try await store.latestCheckpoint(runID: fixture.run.id) })
        ]
        for value in mismatches {
            let slug = value.name.replacingOccurrences(of: " ", with: "-")
            let url = root.appendingPathComponent("scalar-mismatch-\(slug).sqlite")
            do {
                let fixture = try createV2Fixture(at: url)
                try value.mutate(url, fixture)
                do {
                    try await value.read(WorkflowStore(url: url), fixture)
                    check.expect(false, "\(value.name) mismatch is rejected")
                } catch WorkflowError.corruptDatabase {
                    check.expect(true, "\(value.name) mismatch is rejected")
                } catch { check.failure("\(value.name) mismatch", error) }
            } catch { check.failure("\(value.name) mismatch fixture", error) }
        }

        struct UnknownScalar {
            let name: String
            let type: String
            let rawValue: String
            let sql: String
            let read: (WorkflowStore, V1Fixture) async throws -> Void
        }
        let unknownScalars: [UnknownScalar] = [
            .init(name: "project stage column", type: "WorkflowStage", rawValue: "futureStage",
                  sql: "UPDATE workflow_project SET stage='futureStage'",
                  read: { store, fixture in _ = try await store.project(fixture.project.id) }),
            .init(name: "item state column", type: "WorkflowItemState", rawValue: "futureItemState",
                  sql: "UPDATE workflow_item SET state='futureItemState'",
                  read: { store, fixture in _ = try await store.items(projectID: fixture.project.id) }),
            .init(name: "run status column", type: "WorkflowRunStatus", rawValue: "futureStatus",
                  sql: "UPDATE workflow_run SET status='futureStatus'",
                  read: { store, fixture in _ = try await store.run(id: fixture.run.id) })
        ]
        for value in unknownScalars {
            let slug = value.name.replacingOccurrences(of: " ", with: "-")
            let url = root.appendingPathComponent("unknown-scalar-\(slug).sqlite")
            do {
                let fixture = try createV2Fixture(at: url)
                try execute(at: url, sql: value.sql)
                do {
                    try await value.read(WorkflowStore(url: url), fixture)
                    check.expect(false, "\(value.name) is rejected")
                } catch WorkflowError.unsupportedData(let type, let rawValue) {
                    check.expect(type == value.type && rawValue == value.rawValue, "\(value.name) is structured")
                } catch { check.failure(value.name, error) }
            } catch { check.failure("\(value.name) fixture", error) }
        }

        let recoveryURL = root.appendingPathComponent("atomic-recovery.sqlite")
        do {
            let store = WorkflowStore(url: recoveryURL)
            let firstProject = WorkflowProject(title: "First Recovery", kind: .event, sourceID: "catalog", photoSnapshot: [])
            let secondProject = WorkflowProject(title: "Second Recovery", kind: .event, sourceID: "catalog", photoSnapshot: [])
            _ = try await store.create(firstProject, items: [])
            _ = try await store.create(secondProject, items: [])
            let firstRun = try await store.createRun(projectID: firstProject.id, operation: "first", inputSnapshot: Data(), idempotencyKey: "first")
            let secondRun = try await store.createRun(projectID: secondProject.id, operation: "second", inputSnapshot: Data(), idempotencyKey: "second")
            _ = try await store.setRun(firstRun.id, to: .running, reason: "first")
            _ = try await store.setRun(secondRun.id, to: .running, reason: "second")
            try execute(at: recoveryURL, sql: "UPDATE workflow_run SET payload=? WHERE id=?",
                        values: [.blob(Data("{invalid json".utf8)), .text(secondRun.id.uuidString)])
            do {
                _ = try await store.recoverInterruptedRuns()
                check.expect(false, "batch recovery rejects a corrupt running record")
            } catch WorkflowError.corruptDatabase {
                check.expect(true, "batch recovery rejects a corrupt running record")
            } catch { check.failure("atomic batch recovery", error) }
            check.expect(try textValueAtURL(recoveryURL, sql: "SELECT status FROM workflow_run WHERE id=?", values: [.text(firstRun.id.uuidString)]) == WorkflowRunStatus.running.rawValue,
                         "batch recovery rolls back earlier running records when a later record is corrupt")
        } catch { check.failure("atomic recovery fixture", error) }
    }

    @MainActor
    private static func checkTemporaryStoreCleanup(root: URL, check: inout WorkflowCheck) async {
        let directory = root.appendingPathComponent("owned-temporary-workflow", isDirectory: true)
        let database = directory.appendingPathComponent("workflow.sqlite")
        do {
            var service: WorkflowService? = WorkflowService(url: database, cleanupDirectory: directory)
            _ = try await service?.projects()
            check.expect(FileManager.default.fileExists(atPath: database.path), "temporary workflow database is created")
            service = nil
            for _ in 0..<20 where FileManager.default.fileExists(atPath: directory.path) {
                await Task.yield()
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            check.expect(!FileManager.default.fileExists(atPath: directory.path),
                         "temporary workflow database, WAL and shared-memory files are removed with their owner")
        } catch { check.failure("temporary workflow cleanup", error) }
    }

    @MainActor
    private static func checkExistingCoreBehavior(root: URL, check: inout WorkflowCheck) async {
        let url = root.appendingPathComponent("existing-core.sqlite")
        do {
            let store = WorkflowStore(url: url)
            let photos = [
                WorkflowPhotoSnapshot(reference: "source/a", sourceFingerprint: "sha-a"),
                WorkflowPhotoSnapshot(reference: "source/b", sourceFingerprint: "sha-b")
            ]
            var project = WorkflowProject(title: "Existing Core", kind: .event, sourceID: "catalog", photoSnapshot: photos)
            let items = photos.map { WorkflowItem(projectID: project.id, photo: $0) }
            _ = try await store.create(project, items: items)
            project = try await store.transition(projectID: project.id, expectedVersion: project.version, to: .imported, actor: .system, reason: "imported")
            project = try await store.transition(projectID: project.id, expectedVersion: project.version, to: .cullingReady, actor: .system, reason: "ready")
            project = try await store.transition(projectID: project.id, expectedVersion: project.version, to: .cullingReview, actor: .system, reason: "review")
            do {
                _ = try await store.transition(projectID: project.id, expectedVersion: project.version, to: .selectionConfirmed, actor: .agent, reason: "agent")
                check.expect(false, "agent cannot cross a human confirmation gate")
            } catch WorkflowError.humanConfirmationRequired {
                check.expect(true, "agent cannot cross a human confirmation gate")
            } catch { check.failure("human confirmation gate", error) }

            let run = try await store.createRun(projectID: project.id, operation: "existing", inputSnapshot: Data("input".utf8), idempotencyKey: "existing")
            let duplicate = try await store.createRun(projectID: project.id, operation: "existing", inputSnapshot: Data("input".utf8), idempotencyKey: "existing")
            check.expect(run.id == duplicate.id, "store idempotency replay returns the original run")
            do {
                _ = try await store.createRun(projectID: project.id, operation: "different", inputSnapshot: Data("input".utf8), idempotencyKey: "existing")
                check.expect(false, "idempotency key rejects different operation")
            } catch WorkflowError.idempotencyConflict {
                check.expect(true, "idempotency key rejects different operation")
            } catch { check.failure("idempotency operation conflict", error) }
            do {
                _ = try await store.createRun(projectID: project.id, operation: "existing", inputSnapshot: Data("changed-input".utf8), idempotencyKey: "existing")
                check.expect(false, "idempotency key rejects different input snapshot")
            } catch WorkflowError.idempotencyConflict {
                check.expect(true, "idempotency key rejects different input snapshot")
            } catch { check.failure("idempotency input conflict", error) }

            let coordinator = WorkflowCoordinator(store: store)
            _ = try await coordinator.start(runID: run.id)
            await store.injectFailure(.checkpoint)
            do {
                try await coordinator.pause(runID: run.id, payload: Data("checkpoint".utf8))
                check.expect(false, "checkpoint fault is raised")
            } catch WorkflowError.injectedFailure {
                check.expect(true, "checkpoint fault is raised")
            } catch { check.failure("checkpoint fault", error) }
            check.expect(try await store.run(id: run.id)?.status == .running, "checkpoint fault rolls back pause state")
            await store.injectFailure(nil)
            try await coordinator.pause(runID: run.id)

            let before = try await store.project(project.id)
            await store.injectFailure(.audit)
            do {
                _ = try await store.transition(projectID: project.id, expectedVersion: before!.version, to: .selectionConfirmed, actor: .user, reason: "audit fault")
                check.expect(false, "audit fault is raised")
            } catch WorkflowError.injectedFailure {
                check.expect(true, "audit fault is raised")
            } catch { check.failure("audit fault", error) }
            check.expect(try await store.project(project.id)?.version == before?.version, "audit fault rolls back project state")
            await store.injectFailure(nil)

            _ = try await coordinator.resume(runID: run.id)
            let recoveredStore = WorkflowStore(url: url)
            let recovered = try await recoveredStore.recoverInterruptedRuns()
            check.expect(recovered.contains { $0.id == run.id && $0.status == .interrupted }, "restart marks running runs interrupted")
        } catch { check.failure("existing core behavior", error) }

        let newerURL = root.appendingPathComponent("newer.sqlite")
        do {
            try withDatabase(at: newerURL) { try exec($0, "PRAGMA user_version = 99") }
            do {
                _ = try await WorkflowStore(url: newerURL).projects()
                check.expect(false, "newer workflow schema is refused")
            } catch WorkflowError.newerSchema {
                check.expect(true, "newer workflow schema is refused")
            } catch { check.failure("newer schema classification", error) }
        } catch { check.failure("newer schema fixture", error) }
    }

    private static func createV1Fixture(at url: URL) throws -> V1Fixture {
        try? FileManager.default.removeItem(at: url)
        let photo = WorkflowPhotoSnapshot(reference: "legacy/source", sourceFingerprint: "legacy-sha", capturedAt: Date(timeIntervalSince1970: 100), metadata: ["camera": "legacy"])
        var project = WorkflowProject(id: UUID(), title: "Legacy", kind: .event, sourceID: "legacy-catalog", photoSnapshot: [photo],
                                      templateVersion: "phase1", privacyMode: "local", version: 3,
                                      createdAt: Date(timeIntervalSince1970: 200), updatedAt: Date(timeIntervalSince1970: 300))
        project.stage = .imported
        let item = WorkflowItem(id: UUID(), projectID: project.id, photo: photo, state: .pending, version: 4,
                                retryCount: 1, failure: nil, updatedAt: Date(timeIntervalSince1970: 400))
        let run = WorkflowRun(id: UUID(), projectID: project.id, operation: "legacy-run", inputSnapshot: Data("legacy-input".utf8),
                              itemVersions: [item.id: item.version], idempotencyKey: "legacy-key", status: .paused, retryCount: 2,
                              failure: nil, createdAt: Date(timeIntervalSince1970: 500), startedAt: Date(timeIntervalSince1970: 600), endedAt: nil)
        let checkpoint = WorkflowCheckpoint(id: UUID(), runID: run.id, sequence: 7, completedItemIDs: [],
                                            payload: Data("legacy-checkpoint".utf8), createdAt: Date(timeIntervalSince1970: 700))
        let encoder = JSONEncoder()
        try withDatabase(at: url) { db in
            try exec(db, "PRAGMA foreign_keys = ON")
            try exec(db, """
                CREATE TABLE workflow_project(
                  id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, stage TEXT NOT NULL, version INTEGER NOT NULL, payload BLOB NOT NULL);
                CREATE TABLE workflow_item(
                  id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                  photo_reference TEXT NOT NULL, state TEXT NOT NULL, version INTEGER NOT NULL, payload BLOB NOT NULL,
                  UNIQUE(project_id, photo_reference));
                CREATE TABLE workflow_run(
                  id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                  status TEXT NOT NULL, idempotency_key TEXT NOT NULL, payload BLOB NOT NULL,
                  UNIQUE(project_id, idempotency_key));
                CREATE TABLE workflow_checkpoint(
                  id TEXT PRIMARY KEY NOT NULL, run_id TEXT NOT NULL REFERENCES workflow_run(id) ON DELETE CASCADE,
                  sequence INTEGER NOT NULL, payload BLOB NOT NULL, UNIQUE(run_id, sequence));
                CREATE TABLE workflow_audit(
                  id INTEGER PRIMARY KEY AUTOINCREMENT, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                  run_id TEXT REFERENCES workflow_run(id) ON DELETE SET NULL, old_stage TEXT, new_stage TEXT,
                  reason TEXT NOT NULL, actor TEXT NOT NULL, created_at REAL NOT NULL);
                CREATE TABLE delivery_manifest(
                  id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE,
                  run_id TEXT REFERENCES workflow_run(id) ON DELETE SET NULL, payload BLOB NOT NULL);
                """)
            try execute(db, sql: "INSERT INTO workflow_project(id,title,stage,version,payload) VALUES(?,?,?,?,?)",
                        values: [.text(project.id.uuidString), .text(project.title), .text(project.stage.rawValue), .integer(Int64(project.version)), .blob(try encoder.encode(project))])
            try execute(db, sql: "INSERT INTO workflow_item(id,project_id,photo_reference,state,version,payload) VALUES(?,?,?,?,?,?)",
                        values: [.text(item.id.uuidString), .text(project.id.uuidString), .text(item.photo.reference), .text(item.state.rawValue), .integer(Int64(item.version)), .blob(try encoder.encode(item))])
            try execute(db, sql: "INSERT INTO workflow_run(id,project_id,status,idempotency_key,payload) VALUES(?,?,?,?,?)",
                        values: [.text(run.id.uuidString), .text(project.id.uuidString), .text(run.status.rawValue), .text(run.idempotencyKey), .blob(try encoder.encode(run))])
            try execute(db, sql: "INSERT INTO workflow_checkpoint(id,run_id,sequence,payload) VALUES(?,?,?,?)",
                        values: [.text(checkpoint.id.uuidString), .text(run.id.uuidString), .integer(Int64(checkpoint.sequence)), .blob(try encoder.encode(checkpoint))])
            try execute(db, sql: "INSERT INTO workflow_audit(project_id,run_id,old_stage,new_stage,reason,actor,created_at) VALUES(?,?,?,?,?,?,?)",
                        values: [.text(project.id.uuidString), .text(run.id.uuidString), .text(WorkflowStage.created.rawValue), .text(WorkflowStage.imported.rawValue), .text("legacy audit"), .text(WorkflowActorKind.user.rawValue), .real(800)])
            try exec(db, "PRAGMA user_version = 1")
        }
        return V1Fixture(project: project, item: item, run: run, checkpoint: checkpoint)
    }

    private static func createV2Fixture(at url: URL) throws -> V1Fixture {
        let fixture = try createV1Fixture(at: url)
        try withDatabase(at: url) { db in
            try exec(db, "ALTER TABLE workflow_audit ADD COLUMN old_run_status TEXT")
            try exec(db, "ALTER TABLE workflow_audit ADD COLUMN new_run_status TEXT")
            try exec(db, "PRAGMA user_version = 2")
        }
        return fixture
    }

    private static func createV3Fixture(at url: URL) throws -> V3Fixture {
        let base = try createV2Fixture(at: url)
        let record = WorkflowCullingRecord(projectID: base.project.id, itemID: base.item.id,
                                           groupKey: "000000-v3", position: 0,
                                           suggestion: .keep, reasons: [.groupRepresentative],
                                           decision: .keep, ruleVersion: "event-v1", version: 2,
                                           updatedAt: Date(timeIntervalSince1970: 900))
        let data = try JSONEncoder().encode(record)
        try withDatabase(at: url) { db in
            try exec(db, "CREATE TABLE workflow_culling(id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES workflow_project(id) ON DELETE CASCADE, item_id TEXT NOT NULL REFERENCES workflow_item(id) ON DELETE CASCADE, group_key TEXT NOT NULL, version INTEGER NOT NULL, payload BLOB NOT NULL, UNIQUE(project_id,item_id))")
            try execute(db, sql: "INSERT INTO workflow_culling(id,project_id,item_id,group_key,version,payload) VALUES(?,?,?,?,?,?)",
                        values: [.text(record.id.uuidString), .text(record.projectID.uuidString),
                                 .text(record.itemID.uuidString), .text(record.groupKey),
                                 .integer(Int64(record.version)), .blob(data)])
            try exec(db, "PRAGMA user_version = 3")
        }
        return V3Fixture(base: base, culling: record)
    }

    private static func mutatePayload(at url: URL, table: String, id: UUID, values: [String: String]) throws {
        try withDatabase(at: url) { db in
            var stmt: OpaquePointer?
            let sql = "SELECT payload FROM \(table) WHERE id=?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw sqliteError(db) }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { throw sqliteError(db) }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw WorkflowError.corruptDatabase("fixture payload is not an object") }
            for (key, value) in values { object[key] = value }
            let changed = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try execute(db, sql: "UPDATE \(table) SET payload=? WHERE id=?", values: [.blob(changed), .text(id.uuidString)])
        }
    }

    private static func legacyRowsReadable(at url: URL, fixture: V1Fixture) throws -> Bool {
        try withDatabase(at: url) { db in
            try rowCount(db, table: "workflow_project") == 1
                && rowCount(db, table: "workflow_item") == 1
                && rowCount(db, table: "workflow_run") == 1
                && rowCount(db, table: "workflow_checkpoint") == 1
                && rowCount(db, table: "workflow_audit") == 1
                && textValue(db, sql: "SELECT title FROM workflow_project WHERE id=?", values: [.text(fixture.project.id.uuidString)]) == fixture.project.title
                && textValue(db, sql: "SELECT photo_reference FROM workflow_item WHERE id=?", values: [.text(fixture.item.id.uuidString)]) == fixture.item.photo.reference
                && textValue(db, sql: "SELECT status FROM workflow_run WHERE id=?", values: [.text(fixture.run.id.uuidString)]) == fixture.run.status.rawValue
        }
    }

    private static func corruptTableRootPage(at url: URL, table: String) throws {
        let (pageSize, rootPage): (Int, Int) = try withDatabase(at: url) { db in
            let size = Int(try integerValue(db, sql: "PRAGMA page_size"))
            let root = Int(try integerValue(db, sql: "SELECT rootpage FROM sqlite_master WHERE type='table' AND name=?", values: [.text(table)]))
            return (size, root)
        }
        guard rootPage > 1 else { throw WorkflowError.corruptDatabase("fixture table unexpectedly uses page 1") }
        var data = try Data(contentsOf: url)
        let offset = (rootPage - 1) * pageSize
        guard data.indices.contains(offset) else { throw WorkflowError.corruptDatabase("fixture root page is outside the database") }
        data[offset] = 0xFF
        try data.write(to: url, options: .atomic)
    }

    private static func databaseVersion(at url: URL) throws -> Int {
        try withDatabase(at: url) { Int(try integerValue($0, sql: "PRAGMA user_version")) }
    }

    private static func columnCount(at url: URL, table: String, column: String) throws -> Int {
        try withDatabase(at: url) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK, let stmt else { throw sqliteError(db) }
            defer { sqlite3_finalize(stmt) }
            var count = 0
            var step = sqlite3_step(stmt)
            while step == SQLITE_ROW {
                if let name = sqlite3_column_text(stmt, 1), String(cString: name) == column { count += 1 }
                step = sqlite3_step(stmt)
            }
            guard step == SQLITE_DONE else { throw sqliteError(db) }
            return count
        }
    }

    private static func rowCountAtURL(_ url: URL, table: String) throws -> Int {
        try withDatabase(at: url) { try rowCount($0, table: table) }
    }

    private static func rowCount(_ db: OpaquePointer, table: String) throws -> Int {
        Int(try integerValue(db, sql: "SELECT COUNT(*) FROM \(table)"))
    }

    private static func integerValue(_ db: OpaquePointer, sql: String, values: [SQLiteValue] = []) throws -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw sqliteError(db) }
        defer { sqlite3_finalize(stmt) }
        try bind(values, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw sqliteError(db) }
        return sqlite3_column_int64(stmt, 0)
    }

    private static func textValue(_ db: OpaquePointer, sql: String, values: [SQLiteValue] = []) throws -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw sqliteError(db) }
        defer { sqlite3_finalize(stmt) }
        try bind(values, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw sqliteError(db) }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private static func textValueAtURL(_ url: URL, sql: String, values: [SQLiteValue] = []) throws -> String? {
        try withDatabase(at: url) { try textValue($0, sql: sql, values: values) }
    }

    private static func execute(at url: URL, sql: String, values: [SQLiteValue] = []) throws {
        try withDatabase(at: url) { try execute($0, sql: sql, values: values) }
    }

    private static func execute(_ db: OpaquePointer, sql: String, values: [SQLiteValue] = []) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw sqliteError(db) }
        defer { sqlite3_finalize(stmt) }
        try bind(values, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw sqliteError(db) }
    }

    private static func bind(_ values: [SQLiteValue], to stmt: OpaquePointer) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case .text(let text): code = sqlite3_bind_text(stmt, index, text, -1, SQLITE_TRANSIENT)
            case .integer(let integer): code = sqlite3_bind_int64(stmt, index, integer)
            case .real(let real): code = sqlite3_bind_double(stmt, index, real)
            case .blob(let data): code = data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
            case .null: code = sqlite3_bind_null(stmt, index)
            }
            guard code == SQLITE_OK else { throw WorkflowError.sqlite("fixture bind failed: \(code)") }
        }
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(db, sql, nil, nil, &message)
        guard code == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(message)
            throw WorkflowError.sqlite(detail)
        }
    }

    private static func withDatabase<T>(at url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open fixture database"
            sqlite3_close_v2(db)
            throw WorkflowError.sqlite(message)
        }
        defer { sqlite3_close_v2(db) }
        return try body(db)
    }

    private static func sqliteError(_ db: OpaquePointer) -> WorkflowError {
        .sqlite(String(cString: sqlite3_errmsg(db)))
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
