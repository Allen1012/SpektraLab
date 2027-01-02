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

struct WorkflowApprovedExport: Equatable, Sendable {
    var recipeSnapshot: Data
    var destinationPath: String
}

private struct WorkflowVerticalCommandSnapshot: Codable, Equatable, Sendable {
    var photoReferences: [String]
    var settingsSnapshot: Data
    var combinationScope: WorkflowCombinationScope
}

private struct WorkflowExportCommandSnapshot: Codable, Equatable, Sendable {
    var photoReferences: [String]
    var recipeSnapshot: Data
    var destinationPath: String
}

@MainActor
protocol WorkflowVerticalAdapter: AnyObject {
    /// Resolves the current saved combination before any workflow transition suspends.
    func combinationSnapshot(presetID: UUID) throws -> Data
    /// Resolves the current saved export recipe before any workflow transition suspends.
    func exportRecipeSnapshot(recipeID: UUID) throws -> Data
    /// Applies one immutable, already-approved edit combination to the project's frozen photo references.
    func applyCombination(photoReferences: [String], snapshot: Data) async throws
    /// Exports the frozen references with the immutable, already-approved export recipe.
    func export(photoReferences: [String], recipeSnapshot: Data, folder: URL) async throws -> WorkflowDeliveryResult
}

enum WorkflowVerticalError: Error, Equatable, Sendable, LocalizedError {
    case emptyProject
    case insufficientPhotos(minimum: Int)
    case wrongProjectKind
    case invalidTemplate
    case wrongStage(expected: WorkflowStage, actual: WorkflowStage)
    case deliveryFailed([String])
    case cullingIncomplete
    case terminationFailed(primary: String, persistence: String)

    var errorDescription: String? {
        switch self {
        case .emptyProject: L(shown: "Choose photographs before creating a workflow project.")
        case .insufficientPhotos(let minimum): L(shown: "Choose at least \(minimum) photographs for this workflow.")
        case .wrongProjectKind: L(shown: "This workflow project uses another template.")
        case .invalidTemplate: L(shown: "Choose a product subtype only for a product workflow.")
        case .wrongStage(let expected, let actual): L(shown: "Workflow stage is \(actual.rawValue), expected \(expected.rawValue).")
        case .deliveryFailed(let failures): L(shown: "Some files were not delivered: \(failures.joined(separator: "; "))")
        case .cullingIncomplete: L(shown: "Review every photograph and keep at least one candidate in each group.")
        case .terminationFailed(let primary, let persistence):
            L(shown: "The operation failed (\(primary)) and its workflow state could not be saved (\(persistence)).")
        }
    }
}

@MainActor
final class WorkflowVerticalService {
    private let workflow: WorkflowService
    private weak var adapter: (any WorkflowVerticalAdapter)?

    init(workflow: WorkflowService, adapter: any WorkflowVerticalAdapter) {
        self.workflow = workflow
        self.adapter = adapter
    }

    func createProject(title: String, kind: WorkflowProjectKind, productKind: WorkflowProductKind? = nil,
                       sourceID: String, photos: [WorkflowPhotoSnapshot]) async throws -> WorkflowProject {
        guard !photos.isEmpty else { throw WorkflowVerticalError.emptyProject }
        guard photos.count >= 2 else { throw WorkflowVerticalError.insufficientPhotos(minimum: 2) }
        guard kind == .event ? productKind == nil : productKind != nil else {
            throw WorkflowVerticalError.invalidTemplate
        }
        return try await workflow.createProject(title: title, kind: kind, productKind: productKind,
                                                sourceID: sourceID, photos: photos)
    }

    func createEventProject(title: String, sourceID: String,
                            photos: [WorkflowPhotoSnapshot]) async throws -> WorkflowProject {
        try await createProject(title: title, kind: .event, sourceID: sourceID, photos: photos)
    }

    func photos(projectID: UUID) async throws -> [WorkflowPhotoSnapshot] {
        guard let project = try await workflow.project(projectID) else { throw WorkflowError.notFound(projectID.uuidString) }
        return project.photoSnapshot
    }

    /// The user confirms that the frozen project photo scope is the selection for this minimal batch.
    func confirmSelection(projectID: UUID) async throws -> WorkflowProject {
        let project = try await requiredProject(projectID, expected: .created)
        let records = try await workflow.cullingRecords(projectID: project.id)
        let groups = Dictionary(grouping: records, by: \.groupKey)
        let keptItemIDs = Set(records.compactMap { $0.decision == .keep ? $0.itemID : nil })
        let items = try await workflow.items(projectID: project.id)
        let keptReferences = items.filter { keptItemIDs.contains($0.id) }.map(\.photo.reference)
        guard records.count == project.photoSnapshot.count,
              records.allSatisfy({ $0.decision != nil }),
              groups.values.allSatisfy({ group in group.contains { $0.decision == .keep } }),
              !keptReferences.isEmpty else {
            throw WorkflowVerticalError.cullingIncomplete
        }
        return try await workflow.advance(projectID: project.id, expectedVersion: project.version, steps: [
            .init(stage: .imported, actor: .system, reason: L(shown: "project photos linked")),
            .init(stage: .cullingReady, actor: .system, reason: L(shown: "manual selection ready")),
            .init(stage: .cullingReview, actor: .system, reason: L(shown: "manual selection reviewed")),
            .init(stage: .selectionConfirmed, actor: .user, reason: L(shown: "photographer confirmed selection"))
        ], confirmedPhotoReferences: keptReferences)
    }

    /// The photographer approves one existing combination, then the adapter applies its immutable snapshot.
    /// A failed attempt remains in batchProcessing and the same entry retries its failed run.
    func approveAndApplyCombination(projectID: UUID, presetID: UUID?) async throws -> WorkflowProject {
        guard let adapter else { throw WorkflowError.notFound("workflow vertical adapter") }
        guard var project = try await workflow.project(projectID) else {
            throw WorkflowError.notFound(projectID.uuidString)
        }
        guard project.stage == .selectionConfirmed || project.stage == .batchProcessing else {
            throw WorkflowVerticalError.wrongStage(expected: .selectionConfirmed, actual: project.stage)
        }
        let references: [String]
        let settingsSnapshot: Data
        let input: Data
        let run: WorkflowRun
        if project.stage == .batchProcessing {
            guard let prior = try await workflow.latestRun(projectID: project.id, operation: "apply-combination"),
                  [.failed, .cancelled, .interrupted].contains(prior.status) else {
                throw WorkflowError.projectBusy(project.id)
            }
            let approved = try JSONDecoder().decode(WorkflowVerticalCommandSnapshot.self, from: prior.inputSnapshot)
            guard approved.combinationScope.matches(project: project) else {
                throw WorkflowError.corruptDatabase("approved combination scope disagrees with the project template")
            }
            settingsSnapshot = approved.settingsSnapshot
            references = approved.photoReferences
            input = prior.inputSnapshot
            run = try await workflow.startTestRun(projectID: project.id, operation: "apply-combination",
                                                  input: input, idempotencyKey: prior.idempotencyKey)
        } else {
            let scope = try await confirmedScope(projectID: project.id)
            references = scope.references
            guard let presetID else { throw WorkflowError.notFound("approved edit combination") }
            guard let combinationScope = try await workflow.combinationScope(presetID: presetID),
                  combinationScope.matches(project: project) else {
                throw WorkflowError.notFound("edit combination is not assigned to this workflow template")
            }
            settingsSnapshot = try adapter.combinationSnapshot(presetID: presetID)
            input = try JSONEncoder().encode(WorkflowVerticalCommandSnapshot(photoReferences: references,
                                                                              settingsSnapshot: settingsSnapshot,
                                                                              combinationScope: combinationScope))
            let begun = try await workflow.beginApprovedRun(
                projectID: project.id, expectedProjectVersion: project.version,
                steps: [
                    .init(stage: .styleReview, actor: .system, reason: L(shown: "combination selected")),
                    .init(stage: .batchReady, actor: .user, reason: L(shown: "photographer approved combination")),
                    .init(stage: .batchProcessing, actor: .system, reason: L(shown: "batch edit started"))
                ],
                operation: "apply-combination", input: input,
                idempotencyKey: "apply-combination-\(Self.fingerprint(input))",
                itemIDs: scope.itemIDs)
            project = begun.0
            run = begun.1
        }

        do {
            try Task.checkCancellation()
            // LibraryBatch.apply is one history transaction. Once it starts, this batch lets that atomic step finish.
            try await adapter.applyCombination(photoReferences: references, snapshot: settingsSnapshot)
            return try await workflow.finalizeCombination(runID: run.id, expectedProjectVersion: project.version)
        } catch is CancellationError {
            do { try await workflow.cancel(runID: run.id) }
            catch {
                throw WorkflowVerticalError.terminationFailed(primary: "cancelled", persistence: error.localizedDescription)
            }
            throw CancellationError()
        } catch {
            let primary = error
            do { try await workflow.fail(runID: run.id, kind: .stepFailed, reason: L(shown: "batch edit failed")) }
            catch {
                throw WorkflowVerticalError.terminationFailed(primary: primary.localizedDescription,
                                                             persistence: error.localizedDescription)
            }
            throw primary
        }
    }

    /// The photographer confirms export. Failed or cancelled attempts remain in exporting and can retry here.
    func approveExport(projectID: UUID, recipeID: UUID, folder: URL) async throws -> DeliveryManifest {
        guard let adapter else { throw WorkflowError.notFound("workflow vertical adapter") }
        guard var project = try await workflow.project(projectID) else { throw WorkflowError.notFound(projectID.uuidString) }
        guard project.stage == .exportReview || project.stage == .exporting else {
            throw WorkflowVerticalError.wrongStage(expected: .exportReview, actual: project.stage)
        }
        let references: [String]
        let recipeSnapshot: Data
        let destination: URL
        let input: Data
        let run: WorkflowRun
        if project.stage == .exporting {
            guard let prior = try await workflow.latestRun(projectID: project.id, operation: "export"),
                  [.failed, .cancelled, .interrupted].contains(prior.status) else {
                throw WorkflowError.projectBusy(project.id)
            }
            let approved = try JSONDecoder().decode(WorkflowExportCommandSnapshot.self, from: prior.inputSnapshot)
            references = approved.photoReferences
            recipeSnapshot = approved.recipeSnapshot
            destination = URL(fileURLWithPath: approved.destinationPath, isDirectory: true)
            input = prior.inputSnapshot
            run = try await workflow.startTestRun(projectID: project.id, operation: "export",
                                                  input: input, idempotencyKey: prior.idempotencyKey)
        } else {
            let scope = try await confirmedScope(projectID: project.id)
            references = scope.references
            recipeSnapshot = try adapter.exportRecipeSnapshot(recipeID: recipeID)
            destination = folder.standardizedFileURL
            input = try JSONEncoder().encode(WorkflowExportCommandSnapshot(
                photoReferences: references, recipeSnapshot: recipeSnapshot,
                destinationPath: destination.path))
            let begun = try await workflow.beginApprovedRun(
                projectID: project.id, expectedProjectVersion: project.version,
                steps: [.init(stage: .exporting, actor: .user, reason: L(shown: "photographer confirmed export"))],
                operation: "export", input: input,
                idempotencyKey: "export-\(Self.fingerprint(input))",
                itemIDs: scope.itemIDs)
            project = begun.0
            run = begun.1
        }
        do {
            let result = try await adapter.export(photoReferences: references,
                                                  recipeSnapshot: recipeSnapshot, folder: destination)
            let manifest = DeliveryManifest(id: UUID(), projectID: project.id, runID: run.id,
                                            outputSnapshot: input, files: result.files,
                                            failures: result.failures, createdAt: Date())
            guard result.failures.isEmpty else {
                try await workflow.save(manifest)
                throw WorkflowVerticalError.deliveryFailed(result.failures)
            }
            _ = try await workflow.finalizeDelivery(manifest, expectedProjectVersion: project.version)
            return manifest
        } catch is CancellationError {
            do { try await workflow.cancel(runID: run.id) }
            catch {
                throw WorkflowVerticalError.terminationFailed(primary: "cancelled", persistence: error.localizedDescription)
            }
            throw CancellationError()
        } catch {
            let primary = error
            do { try await workflow.fail(runID: run.id, kind: .stepFailed, reason: L(shown: "export failed")) }
            catch {
                throw WorkflowVerticalError.terminationFailed(primary: primary.localizedDescription,
                                                             persistence: error.localizedDescription)
            }
            throw primary
        }
    }

    func approvedExport(projectID: UUID) async throws -> WorkflowApprovedExport? {
        guard let run = try await workflow.latestRun(projectID: projectID, operation: "export") else { return nil }
        let command = try JSONDecoder().decode(WorkflowExportCommandSnapshot.self, from: run.inputSnapshot)
        return WorkflowApprovedExport(recipeSnapshot: command.recipeSnapshot, destinationPath: command.destinationPath)
    }

    func deliveries(projectID: UUID) async throws -> [DeliveryManifest] {
        try await workflow.manifests(projectID: projectID)
    }

    private func confirmedScope(projectID: UUID) async throws -> (references: [String], itemIDs: Set<UUID>) {
        guard let project = try await workflow.project(projectID),
              let confirmed = project.confirmedPhotoReferences, !confirmed.isEmpty else {
            throw WorkflowVerticalError.cullingIncomplete
        }
        let confirmedSet = Set(confirmed)
        let items = try await workflow.items(projectID: projectID)
        let selectedByReference = Dictionary(uniqueKeysWithValues: items.map { ($0.photo.reference, $0) })
        let selected = confirmed.compactMap { selectedByReference[$0] }
        guard selected.count == confirmedSet.count else {
            throw WorkflowError.corruptDatabase("confirmed photo scope cannot be resolved")
        }
        return (confirmed, Set(selected.map(\.id)))
    }

    private static func fingerprint(_ data: Data) -> String {
        // FNV-1a is not a security hash; it is a stable, compact idempotency discriminator for this local snapshot.
        var value: UInt64 = 0xcbf29ce484222325
        for byte in data { value = (value ^ UInt64(byte)) &* 0x100000001b3 }
        return String(value, radix: 16)
    }

    private func requiredProject(_ id: UUID, expected: WorkflowStage) async throws -> WorkflowProject {
        guard let project = try await workflow.project(id) else { throw WorkflowError.notFound(id.uuidString) }
        guard project.stage == expected else { throw WorkflowVerticalError.wrongStage(expected: expected, actual: project.stage) }
        return project
    }
}
