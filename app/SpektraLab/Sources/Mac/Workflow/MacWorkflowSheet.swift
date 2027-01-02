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
            .navigationTitle(Text(L(shown: "智能摄影工作流")))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if busy, operationKind == .export {
                        Button(L(shown: "停止"), role: .destructive) { operationTask?.cancel() }
                    } else if busy {
                        Button(L(shown: "处理中…")) {}.disabled(true)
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
            Text(L(shown: "使用当前选中的照片创建工作流项目。"))
            Picker(L(shown: "工作流模板"), selection: $projectKind) {
                Text(L(shown: "活动跟拍")).tag(WorkflowProjectKind.event)
                Text(L(shown: "产品拍摄")).tag(WorkflowProjectKind.product)
            }
            .pickerStyle(.segmented)
            if projectKind == .product {
                Picker(L(shown: "产品拍摄模板"), selection: $productKind) {
                    Text(L(shown: "标准商品")).tag(WorkflowProductKind.standardProduct)
                    Text(L(shown: "创意静物")).tag(WorkflowProductKind.creativeStillLife)
                    Text(L(shown: "美食")).tag(WorkflowProductKind.food)
                }
            }
            TextField(L(shown: "项目名称"), text: $title)
                .textFieldStyle(.roundedBorder)
            photoList(selection.rows.map { row in
                WorkflowPhotoSnapshot(reference: row.fileName, sourceFingerprint: row.url.path,
                                      capturedAt: row.captureDate, metadata: ["fileName": row.fileName])
            })
            Button(L(shown: "创建项目")) { perform(createProject) }
                .buttonStyle(.borderedProminent)
                .disabled(busy || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selection.rows.count < 2)
            if !existingProjects.isEmpty {
                Divider()
                Text(L(shown: "继续未完成的工作流项目")).font(.headline)
                ForEach(existingProjects) { existing in
                    Button {
                        perform { try await openProject(existing.id) }
                    } label: {
                        HStack {
                            Text(existing.title)
                            Spacer()
                            Text(stageTitle(existing.stage)).foregroundStyle(.secondary)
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
        Text(L(shown: "当前阶段：\(stageTitle(value.stage))"))
            .font(.caption).foregroundStyle(.secondary)
        photoList(value.photoSnapshot)
        Divider()
        switch value.stage {
        case .created:
            if cullingRecords.isEmpty {
                Text(L(shown: "先分析项目照片，再逐张确认保留、待复核或淘汰。"))
                Button(L(shown: "分析选片")) { perform(analyzeSelection) }
                    .buttonStyle(.borderedProminent).disabled(busy)
            } else {
                cullingReview
                if let selectionProblem {
                    Text(selectionProblem).font(.footnote).foregroundStyle(.orange)
                }
                HStack {
                    Button(L(shown: "接受系统建议")) { perform(acceptSuggestions) }
                    Button(L(shown: "确认选片")) { perform(confirmSelection) }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                }
            }
        case .selectionConfirmed, .batchProcessing:
            if value.stage == .selectionConfirmed {
                Picker(L("Edit Combinations"), selection: $presetID) {
                    Text(L(shown: "选择编辑组合")).tag(UUID?.none)
                    ForEach(availablePresets) { preset in Text(preset.name).tag(Optional(preset.id)) }
                }
                Menu(L(shown: "将编辑组合分配给当前模板")) {
                    ForEach(model.presets.presets) { preset in
                        Button(preset.name) { perform { try await assignCombination(preset.id) } }
                    }
                }
            } else {
                Text(L(shown: "重试会继续使用上次已确认的编辑组合。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button(value.stage == .batchProcessing ? L(shown: "重试批量修图") : L(shown: "应用编辑组合")) {
                perform(.atomicEdit, applyCombination)
            }
            .buttonStyle(.borderedProminent)
            .disabled(busy || (value.stage == .selectionConfirmed && presetID == nil))
        case .exportReview, .exporting:
            if value.stage == .exportReview {
                Picker(L(shown: "导出配方"), selection: $recipeID) {
                    Text(L(shown: "选择导出配方")).tag(UUID?.none)
                    ForEach(model.recipes.recipes.filter { $0.destination == .files }) { recipe in
                        Text(recipe.title ?? recipe.format.rawValue).tag(Optional(recipe.id))
                    }
                }
                HStack {
                    Button(L("Choose Folder…")) { perform(chooseFolder) }
                    Text(folder?.path ?? L(shown: "尚未选择导出目录"))
                        .lineLimit(1).truncationMode(.middle).font(.caption)
                }
            } else {
                Text(L(shown: "重试会继续使用上次已确认的导出配方和目录。"))
                    .font(.footnote).foregroundStyle(.secondary)
                Text(folder?.path ?? L(shown: "正在读取已确认的导出目录…"))
                    .lineLimit(1).truncationMode(.middle).font(.caption)
            }
            Button(value.stage == .exporting ? L(shown: "重试导出") : L("Export")) { perform(.export, exportProject) }
                .buttonStyle(.borderedProminent)
                .disabled(busy || recipeID == nil || folder == nil)
            if !manifests.isEmpty { deliveryList }
        case .delivered:
            Text(L(shown: "已交付")).font(.headline)
            deliveryList
            Button(L("Done")) { dismiss() }.buttonStyle(.borderedProminent)
        default:
            ProgressView().controlSize(.small)
            Text(L(shown: "工作流正在处理当前步骤。"))
        }
    }

    private var selectionReady: Bool {
        guard !cullingRecords.isEmpty, cullingRecords.allSatisfy({ $0.decision != nil }) else { return false }
        return Dictionary(grouping: cullingRecords, by: \.groupKey).values
            .allSatisfy { group in group.contains { $0.decision == .keep } }
    }

    private var selectionProblem: String? {
        guard !cullingRecords.isEmpty else { return L(shown: "请先点击“分析选片”。") }
        let undecided = cullingRecords.filter { $0.decision == nil }.count
        if undecided > 0 { return L(shown: "还有 \(undecided) 张照片未确认，请选择保留、待复核或淘汰。") }
        let missing = Dictionary(grouping: cullingRecords, by: \.groupKey).values
            .filter { group in !group.contains { $0.decision == .keep } }.count
        if missing > 0 { return L(shown: "还有 \(missing) 组没有保留照片，请把每组至少一张设为“保留”。") }
        return nil
    }

    private var orderedGroupKeys: [String] { Array(Set(cullingRecords.map(\.groupKey))).sorted() }
    private func groupNumber(_ key: String) -> Int { (orderedGroupKeys.firstIndex(of: key) ?? 0) + 1 }

    private func stageTitle(_ stage: WorkflowStage) -> String {
        switch stage {
        case .created: L(shown: "已创建")
        case .imported: L(shown: "已导入")
        case .cullingReady: L(shown: "待分析选片")
        case .cullingReview: L(shown: "选片复核")
        case .selectionConfirmed: L(shown: "已确认选片")
        case .styleReview: L(shown: "风格确认")
        case .batchReady: L(shown: "待批量修图")
        case .batchProcessing: L(shown: "批量修图中")
        case .exceptionReview: L(shown: "异常复核")
        case .exportReview: L(shown: "待确认导出")
        case .exporting: L(shown: "导出中")
        case .delivered: L(shown: "已交付")
        }
    }

    private func suggestionTitle(_ suggestion: WorkflowCullingSuggestion) -> String {
        switch suggestion {
        case .keep: L(shown: "建议保留")
        case .review: L(shown: "建议人工复核")
        case .suggestReject: L(shown: "建议淘汰")
        }
    }

    private func reasonTitle(_ reason: WorkflowCullingReason) -> String {
        switch reason {
        case .groupRepresentative: L(shown: "本组代表照片")
        case .existingHighRating: L(shown: "已有较高星级")
        case .severeExposure: L(shown: "曝光严重异常")
        case .unreadableSource: L(shown: "原文件不可读")
        case .duplicateSequence: L(shown: "同组相似候选")
        case .missingCaptureTime: L(shown: "缺少拍摄时间")
        case .productRepresentative: L(shown: "产品组代表照片")
        case .missingProductCode: L(shown: "缺少产品编号")
        case .colourConsistencyRisk: L(shown: "颜色一致性需检查")
        case .highlightRisk: L(shown: "高光需检查")
        case .backgroundRisk: L(shown: "背景需检查")
        case .foodColourRisk: L(shown: "食物颜色需检查")
        case .foodTextureRisk: L(shown: "食物质感需检查")
        }
    }

    private func decisionButton(_ title: String, decision: WorkflowCullingDecision,
                                record: WorkflowCullingRecord) -> some View {
        Button(title) { perform { try await decide(record, decision) } }
            .buttonStyle(.bordered)
            .tint(record.decision == decision ? .orange : .gray)
            .disabled(busy)
    }

    private var cullingReview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L(shown: "选片复核")).font(.headline)
            ForEach(cullingRecords.sorted { ($0.groupKey, $0.position) < ($1.groupKey, $1.position) }) { record in
                let item = workflowItems.first { $0.id == record.itemID }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item?.photo.metadata["fileName"] ?? item?.photo.reference ?? record.itemID.uuidString)
                            .lineLimit(1)
                        Text(L(shown: "第 \(groupNumber(record.groupKey)) 组 · 系统建议：\(suggestionTitle(record.suggestion))"))
                            .font(.caption2).foregroundStyle(.secondary)
                        Text(record.reasons.map(reasonTitle).joined(separator: "、"))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        decisionButton(L(shown: "保留"), decision: .keep, record: record)
                        decisionButton(L(shown: "待复核"), decision: .review, record: record)
                        decisionButton(L(shown: "淘汰"), decision: .reject, record: record)
                    }
                    if record.decision != nil {
                        Button(L(shown: "恢复建议")) { perform { try await restoreSuggestion(record) } }
                            .buttonStyle(.plain).font(.caption)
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
                Text(L(shown: "已输出 \(manifest.files.count) 个文件，失败 \(manifest.failures.count) 个"))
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
            catch is CancellationError { error = L(shown: "已取消") }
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
