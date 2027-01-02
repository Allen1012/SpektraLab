//  MacWorkflowSheet.swift — batch two's deliberately small, user-reachable event workflow.

import SwiftUI

struct WorkflowProjectSelection: Identifiable {
    let id = UUID()
    let rows: [MacImage]
    let revision: Int
}

struct MacWorkflowSheet: View {
    let selection: WorkflowProjectSelection
    let model: AppServices
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var projectKind: WorkflowProjectKind = .event
    @State private var productKind: WorkflowProductKind = .standardProduct
    @State private var project: WorkflowProject?
    @State private var presetID: UUID?
    @State private var recipeID: UUID?
    @State private var folder: URL?
    private enum OperationKind { case ordinary, atomicEdit, export }

    @State private var manifests: [DeliveryManifest] = []
    @State private var cullingRecords: [WorkflowCullingRecord] = []
    @State private var workflowItems: [WorkflowItem] = []
    @State private var combinationScopes: [WorkflowCombinationScope] = []
    @State private var existingProjects: [WorkflowProject] = []
    @State private var busy = false
    @State private var error: String?
    @State private var operationKind: OperationKind?
    @State private var operationTask: Task<Void, Never>?

    private var vertical: WorkflowVerticalService { model.workflowVertical }
    private var availablePresets: [LookPreset] {
        guard let project else { return [] }
        let allowed = Set(combinationScopes.filter { $0.matches(project: project) }.map(\.presetID))
        return model.presets.presets.filter { allowed.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                if let project { projectBody(project) }
                else { createBody }
                if let error { Text(error).foregroundStyle(.red).font(.footnote) }
            }
            .padding(20)
            .frame(minWidth: 620, minHeight: 520)
            .navigationTitle(Text(L(shown: "Workflow Project")))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if busy, operationKind == .export {
                        Button(L(shown: "Stop"), role: .destructive) { operationTask?.cancel() }
                    } else if busy {
                        Button(L(shown: "Working…")) {}.disabled(true)
                    } else {
                        Button(L("Cancel")) { dismiss() }
                    }
                }
            }
            .interactiveDismissDisabled(busy)
            .task { await loadExistingProjects() }
            .onDisappear { if operationKind == .export { operationTask?.cancel() } }
        }
    }

    private var createBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L(shown: "Create a workflow from the selected photographs."))
            Picker(L(shown: "Workflow Template"), selection: $projectKind) {
                Text(L(shown: "Event Coverage")).tag(WorkflowProjectKind.event)
                Text(L(shown: "Product Photography")).tag(WorkflowProjectKind.product)
            }
            .pickerStyle(.segmented)
            if projectKind == .product {
                Picker(L(shown: "Product Template"), selection: $productKind) {
                    Text(L(shown: "Standard Product")).tag(WorkflowProductKind.standardProduct)
                    Text(L(shown: "Creative Still Life")).tag(WorkflowProductKind.creativeStillLife)
                    Text(L(shown: "Food")).tag(WorkflowProductKind.food)
                }
            }
            TextField(L(shown: "Project Name"), text: $title)
                .textFieldStyle(.roundedBorder)
            photoList(selection.rows.map { row in
                WorkflowPhotoSnapshot(reference: row.fileName, sourceFingerprint: row.url.path,
                                      capturedAt: row.captureDate, metadata: ["fileName": row.fileName])
            })
            Button(L(shown: "Create Project")) { perform(createProject) }
                .buttonStyle(.borderedProminent)
                .disabled(busy || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selection.rows.count < 2)
            if !existingProjects.isEmpty {
                Divider()
                Text(L(shown: "Continue a Workflow Project")).font(.headline)
                ForEach(existingProjects) { existing in
                    Button {
                        perform { try await openProject(existing.id) }
                    } label: {
                        HStack {
                            Text(existing.title)
                            Spacer()
                            Text(existing.stage.rawValue).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func projectBody(_ value: WorkflowProject) -> some View {
        Text(value.title).font(.title2.bold())
        Text(L(shown: "Stage: \(value.stage.rawValue)"))
            .font(.caption).foregroundStyle(.secondary)
        photoList(value.photoSnapshot)
        Divider()
        switch value.stage {
        case .created:
            if cullingRecords.isEmpty {
                Text(L(shown: "Analyze the frozen photographs before confirming the selection."))
                Button(L(shown: "Analyze Selection")) { perform(analyzeSelection) }
                    .buttonStyle(.borderedProminent).disabled(busy)
            } else {
                cullingReview
                HStack {
                    Button(L(shown: "Accept Suggestions")) { perform(acceptSuggestions) }
                    Button(L(shown: "Confirm Selection")) { perform(confirmSelection) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!selectionReady || busy)
                }
            }
        case .selectionConfirmed, .batchProcessing:
            if value.stage == .selectionConfirmed {
                Picker(L("Edit Combinations"), selection: $presetID) {
                    Text(L(shown: "Choose a combination")).tag(UUID?.none)
                    ForEach(availablePresets) { preset in Text(preset.name).tag(Optional(preset.id)) }
                }
                Menu(L(shown: "Assign Combination to This Template")) {
                    ForEach(model.presets.presets) { preset in
                        Button(preset.name) { perform { try await assignCombination(preset.id) } }
                    }
                }
            } else {
                Text(L(shown: "Retry uses the combination snapshot approved for the failed run."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button(value.stage == .batchProcessing ? L(shown: "Retry Combination") : L(shown: "Apply Combination")) {
                perform(.atomicEdit, applyCombination)
            }
            .buttonStyle(.borderedProminent)
            .disabled(busy || (value.stage == .selectionConfirmed && presetID == nil))
        case .exportReview, .exporting:
            if value.stage == .exportReview {
                Picker(L(shown: "Export Recipe"), selection: $recipeID) {
                    Text(L(shown: "Choose an export recipe")).tag(UUID?.none)
                    ForEach(model.recipes.recipes.filter { $0.destination == .files }) { recipe in
                        Text(recipe.title ?? recipe.format.rawValue).tag(Optional(recipe.id))
                    }
                }
                HStack {
                    Button(L("Choose Folder…")) { perform(chooseFolder) }
                    Text(folder?.path ?? L(shown: "No folder selected"))
                        .lineLimit(1).truncationMode(.middle).font(.caption)
                }
            } else {
                Text(L(shown: "Retry uses the export recipe and folder approved for the failed run."))
                    .font(.footnote).foregroundStyle(.secondary)
                Text(folder?.path ?? L(shown: "Loading approved folder…"))
                    .lineLimit(1).truncationMode(.middle).font(.caption)
            }
            Button(value.stage == .exporting ? L(shown: "Retry Export") : L("Export")) { perform(.export, exportProject) }
                .buttonStyle(.borderedProminent)
                .disabled(busy || recipeID == nil || folder == nil)
            if !manifests.isEmpty { deliveryList }
        case .delivered:
            Text(L(shown: "Delivered")).font(.headline)
            deliveryList
            Button(L("Done")) { dismiss() }.buttonStyle(.borderedProminent)
        default:
            ProgressView().controlSize(.small)
            Text(L(shown: "This minimal workflow is processing its current step."))
        }
    }

    private var selectionReady: Bool {
        guard !cullingRecords.isEmpty, cullingRecords.allSatisfy({ $0.decision != nil }) else { return false }
        return Dictionary(grouping: cullingRecords, by: \.groupKey).values
            .allSatisfy { group in group.contains { $0.decision == .keep } }
    }

    private var cullingReview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L(shown: "Selection Review")).font(.headline)
            ForEach(cullingRecords.sorted { ($0.groupKey, $0.position) < ($1.groupKey, $1.position) }) { record in
                let item = workflowItems.first { $0.id == record.itemID }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item?.photo.metadata["fileName"] ?? item?.photo.reference ?? record.itemID.uuidString)
                            .lineLimit(1)
                        Text(L(shown: "Group \(record.groupKey) · Suggested \(record.suggestion.rawValue) · \(record.reasons.map(\.rawValue).joined(separator: ", "))"))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Menu(record.decision?.rawValue ?? L(shown: "Not Reviewed")) {
                        Button(L(shown: "Keep")) { perform { try await decide(record, .keep) } }
                        Button(L(shown: "Review")) { perform { try await decide(record, .review) } }
                        Button(L(shown: "Reject")) { perform { try await decide(record, .reject) } }
                        if record.decision != nil {
                            Divider()
                            Button(L(shown: "Restore Suggestion")) { perform { try await restoreSuggestion(record) } }
                        }
                    }
                }
                Divider()
            }
        }
    }

    private func photoList(_ photos: [WorkflowPhotoSnapshot]) -> some View {
        List(photos.indices, id: \.self) { index in
            let photo = photos[index]
            HStack {
                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                Text(photo.metadata["fileName"] ?? photo.reference).lineLimit(1)
            }
        }
        .frame(minHeight: 180)
    }

    private var deliveryList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(manifests, id: \.id) { manifest in
                Text(L(shown: "\(manifest.files.count) files · \(manifest.failures.count) failures"))
                    .font(.caption)
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        perform(.ordinary, operation)
    }

    private func perform(_ kind: OperationKind, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        operationKind = kind
        error = nil
        operationTask = Task { @MainActor in
            defer { busy = false; operationKind = nil; operationTask = nil }
            do { try await operation() }
            catch is CancellationError { error = L(shown: "Cancelled") }
            catch { self.error = error.localizedDescription }
            if let id = project?.id { await reloadProject(id) }
            await loadExistingProjects()
        }
    }

    @MainActor
    private func loadExistingProjects() async {
        combinationScopes = (try? await model.workflow.combinationScopes()) ?? []
        existingProjects = ((try? await model.workflow.projects()) ?? [])
            .filter { $0.stage != .delivered }
            .sorted { $0.updatedAt > $1.updatedAt }
        if let presetID, !availablePresets.contains(where: { $0.id == presetID }) { self.presetID = nil }
    }

    @MainActor
    private func reloadProject(_ id: UUID) async {
        if let current = try? await model.workflow.project(id) {
            project = current
            if current.stage == .exporting,
               let approved = try? await vertical.approvedExport(projectID: id),
               let recipe = try? JSONDecoder().decode(ExportRecipe.self, from: approved.recipeSnapshot) {
                recipeID = recipe.id
                folder = URL(fileURLWithPath: approved.destinationPath, isDirectory: true)
            }
        }
        if let saved = try? await vertical.deliveries(projectID: id) { manifests = saved }
        if let records = try? await model.workflow.cullingRecords(projectID: id) { cullingRecords = records }
        if let items = try? await model.workflow.items(projectID: id) { workflowItems = items }
    }

    @MainActor
    private func openProject(_ id: UUID) async throws {
        guard try await model.workflow.project(id) != nil else { throw WorkflowError.notFound(id.uuidString) }
        await reloadProject(id)
    }

    @MainActor
    private func createProject() async throws {
        guard model.macLibrary.sourceRevision == selection.revision,
              selection.rows.allSatisfy({ row in model.macLibrary.images.contains { $0.id == row.id } }) else {
            throw MacWorkflowVerticalAdapter.Error.sourceChanged
        }
        let photos = try selection.rows.map(MacWorkflowVerticalAdapter.snapshot)
        let sourceID = selection.rows.first?.id.source.uuidString ?? ""
        project = try await vertical.createProject(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                                   kind: projectKind,
                                                   productKind: projectKind == .product ? productKind : nil,
                                                   sourceID: sourceID, photos: photos)
    }

    @MainActor
    private func analyzeSelection() async throws {
        guard let id = project?.id else { return }
        cullingRecords = try await model.workflow.analyzeCulling(projectID: id)
        workflowItems = try await model.workflow.items(projectID: id)
    }

    @MainActor
    private func acceptSuggestions() async throws {
        guard let id = project?.id else { return }
        cullingRecords = try await model.workflow.acceptCullingSuggestions(projectID: id)
    }

    @MainActor
    private func decide(_ record: WorkflowCullingRecord, _ decision: WorkflowCullingDecision) async throws {
        _ = try await model.workflow.decideCulling(recordID: record.id, expectedVersion: record.version, decision: decision)
        if let id = project?.id { cullingRecords = try await model.workflow.cullingRecords(projectID: id) }
    }

    @MainActor
    private func restoreSuggestion(_ record: WorkflowCullingRecord) async throws {
        _ = try await model.workflow.clearCullingDecision(recordID: record.id, expectedVersion: record.version)
        if let id = project?.id { cullingRecords = try await model.workflow.cullingRecords(projectID: id) }
    }

    @MainActor
    private func confirmSelection() async throws {
        guard let id = project?.id else { return }
        project = try await vertical.confirmSelection(projectID: id)
    }

    @MainActor
    private func assignCombination(_ id: UUID) async throws {
        guard let project else { return }
        try await model.workflow.setCombinationScope(presetID: id, projectKind: project.kind,
                                                     productKind: project.productKind)
        combinationScopes = try await model.workflow.combinationScopes()
        presetID = id
    }

    @MainActor
    private func applyCombination() async throws {
        guard let id = project?.id else { return }
        project = try await vertical.approveAndApplyCombination(projectID: id, presetID: presetID)
    }

    @MainActor
    private func chooseFolder() async throws {
        folder = await MacOpenPanel.chooseFolder(over: nil)
    }

    @MainActor
    private func exportProject() async throws {
        guard let id = project?.id, let recipeID, let folder else { return }
        _ = try await vertical.approveExport(projectID: id, recipeID: recipeID, folder: folder)
        project = try await model.workflow.project(id)
        manifests = try await vertical.deliveries(projectID: id)
    }
}
