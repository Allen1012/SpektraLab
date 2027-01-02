// workflow_vertical_selftest.swift — minimal event workflow from frozen photos to persisted delivery.

import Foundation

@MainActor
private final class FakeVerticalAdapter: WorkflowVerticalAdapter {
    var combinationData = Data("preset".utf8)
    var recipeData = Data("recipe".utf8)
    var appliedReferences: [String] = []
    var appliedSnapshot: Data?
    var exportedReferences: [String] = []
    var exportedSnapshot: Data?
    var exportedFolder: URL?
    var exportResult = WorkflowDeliveryResult(outputSnapshot: Data("recipe".utf8),
                                              files: ["/delivery/a.jpg", "/delivery/b.jpg"], failures: [])
    var applyError: Error?
    var exportError: Error?
    var waitForApplyCancellation = false
    var applyCalls = 0
    var waitForCancellation = false

    func combinationSnapshot(presetID: UUID) throws -> Data { combinationData }
    func exportRecipeSnapshot(recipeID: UUID) throws -> Data { recipeData }

    func applyCombination(photoReferences: [String], snapshot: Data) async throws {
        applyCalls += 1
        if let applyError { throw applyError }
        if waitForApplyCancellation {
            while true { try await Task.sleep(for: .seconds(1)) }
        }
        appliedReferences = photoReferences
        appliedSnapshot = snapshot
    }

    func export(photoReferences: [String], recipeSnapshot: Data, folder: URL) async throws -> WorkflowDeliveryResult {
        if let exportError { throw exportError }
        if waitForCancellation {
            while true { try await Task.sleep(for: .seconds(1)) }
        }
        exportedReferences = photoReferences
        exportedSnapshot = recipeSnapshot
        exportedFolder = folder
        return exportResult
    }
}

private struct VerticalCheck {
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

@main
struct WorkflowVerticalSelfTest {
    @MainActor
    static func main() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workflow-vertical-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        catch { print("workflow vertical setup failed: \(error)"); exit(1) }

        var check = VerticalCheck()
        await checkHappyPath(root: root, check: &check)
        await checkProductPath(root: root, check: &check)
        await checkRejectedScope(root: root, check: &check)
        await checkConfirmationAndFailureBoundaries(root: root, check: &check)
        await checkCancellationAndManifestOwnership(root: root, check: &check)
        print("workflow vertical checks: \(check.passed) passed, \(check.failed) failed")
        exit(check.failed == 0 ? 0 : 1)
    }

    @MainActor
    private static func checkHappyPath(root: URL, check: inout VerticalCheck) async {
        let url = root.appendingPathComponent("happy.sqlite")
        do {
            let workflow = WorkflowService(url: url)
            let adapter = FakeVerticalAdapter()
            let vertical = WorkflowVerticalService(workflow: workflow, adapter: adapter)
            let photos = [
                WorkflowPhotoSnapshot(reference: "photo-a", sourceFingerprint: "sha-a"),
                WorkflowPhotoSnapshot(reference: "photo-b", sourceFingerprint: "sha-b")
            ]
            var project = try await vertical.createEventProject(title: "Small Event", sourceID: "catalog", photos: photos)
            check.expect(project.stage == .created, "project starts at created")
            check.expect(try await vertical.photos(projectID: project.id) == photos, "project reopens its frozen photo scope")

            project = try await prepareSelection(project: project, workflow: workflow, vertical: vertical)
            check.expect(project.stage == .selectionConfirmed, "photographer confirmation reaches selectionConfirmed")
            let selectionAudits = try await workflow.audits(projectID: project.id)
            check.expect(selectionAudits.contains { $0.newStage == .selectionConfirmed && $0.actor == .user },
                         "selection confirmation is audited as a user action")

            let presetID = UUID()
            try await assignPreset(presetID, to: project, workflow: workflow)
            project = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: presetID)
            check.expect(project.stage == .exportReview, "approved combination reaches export review")
            check.expect(adapter.appliedReferences == photos.map(\.reference) && adapter.appliedSnapshot == adapter.combinationData,
                         "adapter receives the frozen photo scope and approved preset snapshot")
            check.expect(try await workflow.items(projectID: project.id).allSatisfy { $0.state == .completed },
                         "batch edit run completes every workflow item")

            let recipeID = UUID()
            let folder = root.appendingPathComponent("delivery", isDirectory: true)
            let manifest = try await vertical.approveExport(projectID: project.id, recipeID: recipeID, folder: folder)
            check.expect(adapter.exportedReferences == photos.map(\.reference)
                         && adapter.exportedSnapshot == adapter.recipeData && adapter.exportedFolder == folder,
                         "adapter receives the approved recipe snapshot, folder and frozen photo scope")
            let manifestObject = (try? JSONSerialization.jsonObject(with: manifest.outputSnapshot)) as? [String: Any]
            check.expect(manifest.files == adapter.exportResult.files && manifest.failures.isEmpty
                         && manifestObject?["destinationPath"] as? String == folder.standardizedFileURL.path,
                         "delivery manifest records successful files and the approved destination snapshot")
            check.expect(try await workflow.project(project.id)?.stage == .delivered,
                         "project is delivered only after its manifest is saved")
            check.expect(try await vertical.deliveries(projectID: project.id) == [manifest],
                         "delivery manifest is queryable")

            let reopenedWorkflow = WorkflowService(url: url)
            let reopenedAdapter = FakeVerticalAdapter()
            let reopened = WorkflowVerticalService(workflow: reopenedWorkflow, adapter: reopenedAdapter)
            check.expect(try await reopened.deliveries(projectID: project.id) == [manifest],
                         "delivery manifest survives service reopening")
        } catch { check.failure("minimal vertical happy path", error) }
    }

    @MainActor
    private static func checkProductPath(root: URL, check: inout VerticalCheck) async {
        let url = root.appendingPathComponent("product.sqlite")
        do {
            let workflow = WorkflowService(url: url)
            let adapter = FakeVerticalAdapter()
            let vertical = WorkflowVerticalService(workflow: workflow, adapter: adapter)
            let photos = [
                WorkflowPhotoSnapshot(reference: "dish-front", sourceFingerprint: "dish-front",
                                      metadata: ["fileName": "DISH_front.nef", "productCode": "DISH"]),
                WorkflowPhotoSnapshot(reference: "dish-side", sourceFingerprint: "dish-side",
                                      metadata: ["fileName": "DISH_side.nef", "productCode": "DISH", "foodTextureRisk": "true"])
            ]
            var project = try await vertical.createProject(title: "Food", kind: .product, productKind: .food,
                                                           sourceID: "catalog", photos: photos)
            let records = try await workflow.analyzeCulling(projectID: project.id)
            check.expect(records.allSatisfy { $0.ruleVersion == "product-v1-food" },
                         "food project uses its isolated product rule version")
            _ = try await workflow.acceptCullingSuggestions(projectID: project.id)
            project = try await vertical.confirmSelection(projectID: project.id)
            let foodPreset = UUID()
            try await workflow.setCombinationScope(presetID: foodPreset, projectKind: .event, productKind: nil)
            do {
                _ = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: foodPreset)
                check.expect(false, "event combination is rejected by a food project")
            } catch WorkflowError.notFound {
                let unchanged = try await workflow.project(project.id)
                check.expect(unchanged?.stage == .selectionConfirmed,
                             "event combination is rejected by a food project")
            } catch { check.failure("food combination scope isolation", error) }
            try await assignPreset(foodPreset, to: project, workflow: workflow)
            project = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: foodPreset)
            let manifest = try await vertical.approveExport(projectID: project.id, recipeID: UUID(), folder: root)
            let delivered = try await workflow.project(project.id)
            check.expect(project.stage == .exportReview && manifest.failures.isEmpty
                         && delivered?.stage == .delivered,
                         "food template reuses the approved edit and delivery vertical")
        } catch { check.failure("product and food vertical path", error) }
    }

    @MainActor
    private static func checkRejectedScope(root: URL, check: inout VerticalCheck) async {
        let url = root.appendingPathComponent("rejected-scope.sqlite")
        do {
            let workflow = WorkflowService(url: url)
            let adapter = FakeVerticalAdapter()
            let vertical = WorkflowVerticalService(workflow: workflow, adapter: adapter)
            let time = Date(timeIntervalSince1970: 10)
            let photos = [
                WorkflowPhotoSnapshot(reference: "keep", sourceFingerprint: "sha-keep", capturedAt: time,
                                      metadata: ["rating": "5", "cameraModel": "A"]),
                WorkflowPhotoSnapshot(reference: "reject", sourceFingerprint: "sha-reject", capturedAt: time.addingTimeInterval(1),
                                      metadata: ["rating": "0", "cameraModel": "A"])
            ]
            var project = try await vertical.createEventProject(title: "Rejected Scope", sourceID: "catalog", photos: photos)
            let records = try await workflow.analyzeEventCulling(projectID: project.id)
            for record in records {
                let decision: WorkflowCullingDecision = record.suggestion == .keep ? .keep : .reject
                _ = try await workflow.decideCulling(recordID: record.id, expectedVersion: record.version, decision: decision)
            }
            project = try await vertical.confirmSelection(projectID: project.id)
            check.expect(project.confirmedPhotoReferences == ["keep"], "selection confirmation freezes only kept photographs")
            let scopedPreset = UUID()
            try await assignPreset(scopedPreset, to: project, workflow: workflow)
            project = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: scopedPreset)
            check.expect(adapter.appliedReferences == ["keep"], "rejected photograph is excluded from combination application")
            _ = try await vertical.approveExport(projectID: project.id, recipeID: UUID(), folder: root)
            check.expect(adapter.exportedReferences == ["keep"], "rejected photograph is excluded from export")
            let items = try await workflow.items(projectID: project.id)
            let rejectedItem = items.first { $0.photo.reference == "reject" }
            check.expect(rejectedItem?.state == .pending, "rejected photograph remains untouched in workflow storage")
        } catch { check.failure("rejected photograph scope", error) }
    }

    @MainActor
    private static func checkConfirmationAndFailureBoundaries(root: URL, check: inout VerticalCheck) async {
        let url = root.appendingPathComponent("boundaries.sqlite")
        do {
            let workflow = WorkflowService(url: url)
            let adapter = FakeVerticalAdapter()
            let vertical = WorkflowVerticalService(workflow: workflow, adapter: adapter)
            do {
                _ = try await vertical.createEventProject(title: "Empty", sourceID: "catalog", photos: [])
                check.expect(false, "empty project is rejected")
            } catch WorkflowVerticalError.emptyProject {
                check.expect(true, "empty project is rejected")
            }
            do {
                _ = try await vertical.createEventProject(
                    title: "Single", sourceID: "catalog",
                    photos: [WorkflowPhotoSnapshot(reference: "photo-a", sourceFingerprint: "sha-a")])
                check.expect(false, "single-photo project is rejected before batch review")
            } catch WorkflowVerticalError.insufficientPhotos(let minimum) {
                check.expect(minimum == 2, "single-photo project is rejected before batch review")
            } catch { check.failure("single-photo project boundary", error) }

            let photos = [
                WorkflowPhotoSnapshot(reference: "photo-a", sourceFingerprint: "sha-a"),
                WorkflowPhotoSnapshot(reference: "photo-b", sourceFingerprint: "sha-b")
            ]
            var project = try await vertical.createEventProject(title: "Failure", sourceID: "catalog", photos: photos)
            _ = try await workflow.analyzeEventCulling(projectID: project.id)
            _ = try await workflow.acceptCullingSuggestions(projectID: project.id)
            await workflow.store.injectFailure(.audit)
            do {
                _ = try await vertical.confirmSelection(projectID: project.id)
                check.expect(false, "selection confirmation rolls back every internal stage on audit failure")
            } catch WorkflowError.injectedFailure {
                check.expect(try await workflow.project(project.id)?.stage == .created,
                             "selection confirmation rolls back every internal stage on audit failure")
            } catch { check.failure("selection confirmation atomic advance", error) }
            await workflow.store.injectFailure(nil)
            do {
                _ = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: UUID())
                check.expect(false, "batch edit cannot skip selection confirmation")
            } catch WorkflowVerticalError.wrongStage {
                check.expect(true, "batch edit cannot skip selection confirmation")
            }
            project = try await prepareSelection(project: project, workflow: workflow, vertical: vertical)
            let presetID = UUID()
            try await assignPreset(presetID, to: project, workflow: workflow)
            await workflow.store.injectFailure(.audit)
            do {
                _ = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: presetID)
                check.expect(false, "combination approval rolls back every internal stage on audit failure")
            } catch WorkflowError.injectedFailure {
                check.expect(try await workflow.project(project.id)?.stage == .selectionConfirmed,
                             "combination approval rolls back every internal stage on audit failure")
            } catch { check.failure("combination approval atomic advance", error) }
            await workflow.store.injectFailure(nil)
            let approvedCombination = Data("approved-A".utf8)
            adapter.combinationData = approvedCombination
            adapter.applyError = WorkflowVerticalError.deliveryFailed(["edit failed"])
            do {
                _ = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: presetID)
                check.expect(false, "failed batch edit is reported")
            } catch WorkflowVerticalError.deliveryFailed {
                check.expect(true, "failed batch edit is reported")
            }
            check.expect(try await workflow.project(project.id)?.stage == .batchProcessing,
                         "failed batch edit stays at its retryable processing stage")
            adapter.applyError = nil
            adapter.combinationData = Data("changed-B".utf8)
            project = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: nil)
            check.expect(project.stage == .exportReview && adapter.appliedSnapshot == approvedCombination,
                         "retry reuses the originally approved combination snapshot")

            let recipeID = UUID()
            await workflow.store.injectFailure(.audit)
            do {
                _ = try await vertical.approveExport(projectID: project.id, recipeID: recipeID, folder: root)
                check.expect(false, "export approval and run creation roll back together on audit failure")
            } catch WorkflowError.injectedFailure {
                let rolledBackProject = try await workflow.project(project.id)
                let rolledBackRun = try await workflow.latestRun(projectID: project.id, operation: "export")
                check.expect(rolledBackProject?.stage == .exportReview && rolledBackRun == nil,
                             "export approval and run creation roll back together on audit failure")
            } catch { check.failure("export approval atomic begin", error) }
            await workflow.store.injectFailure(nil)
            adapter.exportResult = WorkflowDeliveryResult(outputSnapshot: adapter.recipeData, files: ["/delivery/a.jpg"],
                                                          failures: ["photo-b: failed"])
            do {
                _ = try await vertical.approveExport(projectID: project.id, recipeID: recipeID, folder: root)
                check.expect(false, "failed output cannot mark a project delivered")
            } catch WorkflowVerticalError.deliveryFailed {
                check.expect(true, "failed output cannot mark a project delivered")
            }
            check.expect(try await workflow.project(project.id)?.stage == .exporting,
                         "failed export remains in exporting for explicit retry")
            let partial = try await vertical.deliveries(projectID: project.id)
            check.expect(partial.count == 1 && partial[0].files == ["/delivery/a.jpg"] && !partial[0].failures.isEmpty,
                         "failed export records partial files and failures")

            adapter.exportResult = WorkflowDeliveryResult(outputSnapshot: adapter.recipeData,
                                                          files: ["/delivery/a-2.jpg", "/delivery/b.jpg"], failures: [])
            let retryFolder = root.appendingPathComponent("retry-destination", isDirectory: true)
            let completed = try await vertical.approveExport(projectID: project.id, recipeID: recipeID, folder: retryFolder)
            let deliveredProject = try await workflow.project(project.id)
            check.expect(completed.failures.isEmpty && deliveredProject?.stage == .delivered,
                         "same public entry retries failed export and reaches delivered")
            let attempts = try await vertical.deliveries(projectID: project.id)
            let finalSnapshot = (try? JSONSerialization.jsonObject(with: attempts.last?.outputSnapshot ?? Data())) as? [String: Any]
            check.expect(attempts.count == 2 && attempts[0].runID == attempts[1].runID
                         && finalSnapshot?["destinationPath"] as? String == root.standardizedFileURL.path,
                         "retry preserves the approved destination and reuses the failed run")
        } catch { check.failure("vertical confirmation and failure boundaries", error) }
    }

    @MainActor
    private static func checkCancellationAndManifestOwnership(root: URL, check: inout VerticalCheck) async {
        let url = root.appendingPathComponent("cancellation.sqlite")
        do {
            let workflow = WorkflowService(url: url)
            let adapter = FakeVerticalAdapter()
            let vertical = WorkflowVerticalService(workflow: workflow, adapter: adapter)
            let photos = [
                WorkflowPhotoSnapshot(reference: "photo-a", sourceFingerprint: "sha-a"),
                WorkflowPhotoSnapshot(reference: "photo-b", sourceFingerprint: "sha-b")
            ]

            var concurrent = try await vertical.createEventProject(title: "Concurrent Edit", sourceID: "catalog", photos: photos)
            concurrent = try await prepareSelection(project: concurrent, workflow: workflow, vertical: vertical)
            let concurrentPreset = UUID()
            try await assignPreset(concurrentPreset, to: concurrent, workflow: workflow)
            adapter.waitForApplyCancellation = true
            let firstEdit = Task { try await vertical.approveAndApplyCombination(projectID: concurrent.id, presetID: concurrentPreset) }
            for _ in 0..<100 {
                if try await workflow.project(concurrent.id)?.stage == .batchProcessing { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            do {
                _ = try await vertical.approveAndApplyCombination(projectID: concurrent.id, presetID: concurrentPreset)
                check.expect(false, "running combination rejects a second executor")
            } catch WorkflowError.projectBusy {
                check.expect(adapter.applyCalls == 1, "running combination rejects a second executor")
            } catch { check.failure("combination execution ownership", error) }
            firstEdit.cancel()
            do { _ = try await firstEdit.value; check.expect(false, "cancelled combination reports cancellation") }
            catch is CancellationError { check.expect(true, "cancelled combination reports cancellation") }
            catch { check.failure("cancelled combination result", error) }
            let concurrentAudits = try await workflow.audits(projectID: concurrent.id)
            check.expect(concurrentAudits.contains { $0.newRunStatus == .cancelled },
                         "cancelled combination persists a cancelled run")
            adapter.waitForApplyCancellation = false

            var project = try await vertical.createEventProject(title: "Cancellation", sourceID: "catalog", photos: photos)
            project = try await prepareSelection(project: project, workflow: workflow, vertical: vertical)
            let cancellationPreset = UUID()
            try await assignPreset(cancellationPreset, to: project, workflow: workflow)
            project = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: cancellationPreset)
            adapter.waitForCancellation = true
            let task = Task { try await vertical.approveExport(projectID: project.id, recipeID: UUID(), folder: root) }
            for _ in 0..<100 {
                if try await workflow.project(project.id)?.stage == .exporting { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            task.cancel()
            do {
                _ = try await task.value
                check.expect(false, "cancelled export reports cancellation")
            } catch is CancellationError {
                check.expect(true, "cancelled export reports cancellation")
            } catch { check.failure("cancelled export result", error) }
            let audits = try await workflow.audits(projectID: project.id)
            check.expect(audits.contains { $0.oldRunStatus == .running && $0.newRunStatus == .cancelled },
                         "cancelled export persists a structured cancelled run")

            let other = try await workflow.createProject(title: "Other", kind: .event, sourceID: "catalog", photos: photos)
            let otherRun = try await workflow.startTestRun(projectID: other.id, operation: "other", input: Data(), idempotencyKey: "other")
            let crossed = DeliveryManifest(id: UUID(), projectID: project.id, runID: otherRun.id,
                                           outputSnapshot: Data(), files: [], failures: [], createdAt: Date())
            do {
                try await workflow.save(crossed)
                check.expect(false, "manifest rejects a run owned by another project")
            } catch WorkflowError.corruptDatabase {
                check.expect(true, "manifest rejects a run owned by another project")
            } catch { check.failure("manifest project/run ownership", error) }
            try await workflow.cancel(runID: otherRun.id)
        } catch { check.failure("vertical cancellation and manifest ownership", error) }
    }

    @MainActor
    private static func assignPreset(_ id: UUID, to project: WorkflowProject,
                                     workflow: WorkflowService) async throws {
        try await workflow.setCombinationScope(presetID: id, projectKind: project.kind,
                                               productKind: project.productKind)
    }

    @MainActor
    private static func prepareSelection(project: WorkflowProject, workflow: WorkflowService,
                                         vertical: WorkflowVerticalService) async throws -> WorkflowProject {
        _ = try await workflow.analyzeEventCulling(projectID: project.id)
        _ = try await workflow.acceptCullingSuggestions(projectID: project.id)
        return try await vertical.confirmSelection(projectID: project.id)
    }
}
