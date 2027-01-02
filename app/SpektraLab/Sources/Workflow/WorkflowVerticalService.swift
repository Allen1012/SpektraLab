//  WorkflowVerticalService.swift — batch two's smallest real workflow, above the persistent core.
//
//  The adapter owns library, edit and export APIs. This service owns only the approved sequence and
//  persists every transition, run and delivery manifest through WorkflowService.

import Foundation

struct WorkflowDeliveryResult: Codable, Equatable, Sendable {
    var outputSnapshot: Data
    var files: [String]
    var failures: [String]
}

@MainActor
protocol WorkflowVerticalAdapter: AnyObject {
    /// Applies one already-saved edit combination to the project's frozen photo references.
    func applyCombination(photoReferences: [String], presetID: UUID) async throws
    /// Exports the frozen references with an already-saved export recipe.
    func export(photoReferences: [String], recipeID: UUID, folder: URL) async throws -> WorkflowDeliveryResult
}

enum WorkflowVerticalError: Error, Equatable, Sendable {
    case emptyProject
    case wrongProjectKind
    case wrongStage(expected: WorkflowStage, actual: WorkflowStage)
    case deliveryFailed([String])
}

@MainActor
final class WorkflowVerticalService {
    private let workflow: WorkflowService
    private weak var adapter: (any WorkflowVerticalAdapter)?

    init(workflow: WorkflowService, adapter: any WorkflowVerticalAdapter) {
        self.workflow = workflow
        self.adapter = adapter
    }

    func createEventProject(title: String, sourceID: String,
                            photos: [WorkflowPhotoSnapshot]) async throws -> WorkflowProject {
        guard !photos.isEmpty else { throw WorkflowVerticalError.emptyProject }
        return try await workflow.createProject(title: title, kind: .event, sourceID: sourceID, photos: photos)
    }

    func photos(projectID: UUID) async throws -> [WorkflowPhotoSnapshot] {
        guard let project = try await workflow.project(projectID) else { throw WorkflowError.notFound(projectID.uuidString) }
        return project.photoSnapshot
    }

    /// The user confirms that the frozen project photo scope is the selection for this minimal batch.
    func confirmSelection(projectID: UUID) async throws -> WorkflowProject {
        var project = try await requiredProject(projectID, expected: .created)
        guard project.kind == .event else { throw WorkflowVerticalError.wrongProjectKind }
        project = try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                                to: .imported, actor: .system, reason: L(shown: "project photos linked"))
        project = try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                                to: .cullingReady, actor: .system, reason: L(shown: "manual selection ready"))
        project = try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                                to: .cullingReview, actor: .system, reason: L(shown: "manual selection reviewed"))
        return try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                             to: .selectionConfirmed, actor: .user, reason: L(shown: "photographer confirmed selection"))
    }

    /// The photographer approves one existing combination, then the adapter applies it through the app's batch history.
    func approveAndApplyCombination(projectID: UUID, presetID: UUID) async throws -> WorkflowProject {
        guard let adapter else { throw WorkflowError.notFound("workflow vertical adapter") }
        var project = try await requiredProject(projectID, expected: .selectionConfirmed)
        project = try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                                to: .styleReview, actor: .system, reason: L(shown: "combination selected"))
        project = try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                                to: .batchReady, actor: .user, reason: L(shown: "photographer approved combination"))
        project = try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                                to: .batchProcessing, actor: .system, reason: L(shown: "batch edit started"))

        let input = try JSONEncoder().encode(["presetID": presetID.uuidString,
                                              "photoCount": String(project.photoSnapshot.count)])
        let run = try await workflow.startTestRun(projectID: project.id, operation: "apply-combination",
                                                  input: input, idempotencyKey: "apply-combination-\(presetID.uuidString)")
        do {
            try await adapter.applyCombination(photoReferences: project.photoSnapshot.map(\.reference), presetID: presetID)
            for item in try await workflow.items(projectID: project.id) {
                try await workflow.complete(runID: run.id, itemID: item.id, expectedVersion: item.version)
            }
            _ = try await workflow.finish(runID: run.id)
        } catch {
            try? await workflow.fail(runID: run.id, kind: .stepFailed, reason: L(shown: "batch edit failed"))
            throw error
        }

        project = try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                                to: .exceptionReview, actor: .system, reason: L(shown: "batch edit completed"))
        return try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                             to: .exportReview, actor: .user, reason: L(shown: "photographer accepted edit result"))
    }

    /// The photographer confirms export. The manifest is persisted before the project can become delivered.
    func approveExport(projectID: UUID, recipeID: UUID, folder: URL) async throws -> DeliveryManifest {
        guard let adapter else { throw WorkflowError.notFound("workflow vertical adapter") }
        var project = try await requiredProject(projectID, expected: .exportReview)
        project = try await workflow.transition(projectID: project.id, expectedVersion: project.version,
                                                to: .exporting, actor: .user, reason: L(shown: "photographer confirmed export"))
        let input = try JSONEncoder().encode(["recipeID": recipeID.uuidString, "folder": folder.path])
        let run = try await workflow.startTestRun(projectID: project.id, operation: "export",
                                                  input: input, idempotencyKey: "export-\(recipeID.uuidString)-\(project.version)")
        do {
            let result = try await adapter.export(photoReferences: project.photoSnapshot.map(\.reference),
                                                  recipeID: recipeID, folder: folder)
            guard result.failures.isEmpty else { throw WorkflowVerticalError.deliveryFailed(result.failures) }
            let manifest = DeliveryManifest(id: UUID(), projectID: project.id, runID: run.id,
                                            outputSnapshot: result.outputSnapshot, files: result.files,
                                            failures: result.failures, createdAt: Date())
            _ = try await workflow.finalizeDelivery(manifest, expectedProjectVersion: project.version)
            return manifest
        } catch {
            try? await workflow.fail(runID: run.id, kind: .stepFailed, reason: L(shown: "export failed"))
            throw error
        }
    }

    func deliveries(projectID: UUID) async throws -> [DeliveryManifest] {
        try await workflow.manifests(projectID: projectID)
    }

    private func requiredProject(_ id: UUID, expected: WorkflowStage) async throws -> WorkflowProject {
        guard let project = try await workflow.project(id) else { throw WorkflowError.notFound(id.uuidString) }
        guard project.stage == expected else { throw WorkflowVerticalError.wrongStage(expected: expected, actual: project.stage) }
        return project
    }
}
