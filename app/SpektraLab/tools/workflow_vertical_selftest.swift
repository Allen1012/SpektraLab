// workflow_vertical_selftest.swift — minimal event workflow from frozen photos to persisted delivery.

import Foundation

@MainActor
private final class FakeVerticalAdapter: WorkflowVerticalAdapter {
    var appliedReferences: [String] = []
    var appliedPreset: UUID?
    var exportedReferences: [String] = []
    var exportedRecipe: UUID?
    var exportedFolder: URL?
    var exportResult = WorkflowDeliveryResult(outputSnapshot: Data("recipe".utf8),
                                              files: ["/delivery/a.jpg", "/delivery/b.jpg"], failures: [])
    var applyError: Error?
    var exportError: Error?

    func applyCombination(photoReferences: [String], presetID: UUID) async throws {
        if let applyError { throw applyError }
        appliedReferences = photoReferences
        appliedPreset = presetID
    }

    func export(photoReferences: [String], recipeID: UUID, folder: URL) async throws -> WorkflowDeliveryResult {
        if let exportError { throw exportError }
        exportedReferences = photoReferences
        exportedRecipe = recipeID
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
        await checkConfirmationAndFailureBoundaries(root: root, check: &check)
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

            project = try await vertical.confirmSelection(projectID: project.id)
            check.expect(project.stage == .selectionConfirmed, "photographer confirmation reaches selectionConfirmed")
            let selectionAudits = try await workflow.audits(projectID: project.id)
            check.expect(selectionAudits.contains { $0.newStage == .selectionConfirmed && $0.actor == .user },
                         "selection confirmation is audited as a user action")

            let presetID = UUID()
            project = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: presetID)
            check.expect(project.stage == .exportReview, "approved combination reaches export review")
            check.expect(adapter.appliedReferences == photos.map(\.reference) && adapter.appliedPreset == presetID,
                         "adapter receives the frozen photo scope and approved preset")
            check.expect(try await workflow.items(projectID: project.id).allSatisfy { $0.state == .completed },
                         "batch edit run completes every workflow item")

            let recipeID = UUID()
            let folder = root.appendingPathComponent("delivery", isDirectory: true)
            let manifest = try await vertical.approveExport(projectID: project.id, recipeID: recipeID, folder: folder)
            check.expect(adapter.exportedReferences == photos.map(\.reference)
                         && adapter.exportedRecipe == recipeID && adapter.exportedFolder == folder,
                         "adapter receives the approved recipe, folder and frozen photo scope")
            check.expect(manifest.files == adapter.exportResult.files && manifest.failures.isEmpty,
                         "delivery manifest records successful output files")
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

            let photos = [
                WorkflowPhotoSnapshot(reference: "photo-a", sourceFingerprint: "sha-a"),
                WorkflowPhotoSnapshot(reference: "photo-b", sourceFingerprint: "sha-b")
            ]
            var project = try await vertical.createEventProject(title: "Failure", sourceID: "catalog", photos: photos)
            do {
                _ = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: UUID())
                check.expect(false, "batch edit cannot skip selection confirmation")
            } catch WorkflowVerticalError.wrongStage {
                check.expect(true, "batch edit cannot skip selection confirmation")
            }
            project = try await vertical.confirmSelection(projectID: project.id)
            project = try await vertical.approveAndApplyCombination(projectID: project.id, presetID: UUID())
            adapter.exportResult = WorkflowDeliveryResult(outputSnapshot: Data(), files: ["/delivery/a.jpg"],
                                                          failures: ["photo-b: failed"])
            do {
                _ = try await vertical.approveExport(projectID: project.id, recipeID: UUID(), folder: root)
                check.expect(false, "failed output cannot mark a project delivered")
            } catch WorkflowVerticalError.deliveryFailed {
                check.expect(true, "failed output cannot mark a project delivered")
            }
            check.expect(try await workflow.project(project.id)?.stage == .exporting,
                         "failed export remains in exporting for explicit retry")
            check.expect(try await vertical.deliveries(projectID: project.id).isEmpty,
                         "failed export writes no delivery manifest")
        } catch { check.failure("vertical confirmation and failure boundaries", error) }
    }
}
