import Foundation

enum ExportWatermarkFrameState: Equatable, Hashable, Sendable {
    case followRecipe, custom, disabled

    var title: String {
        switch self {
        case .followRecipe: return L("Following recipe")
        case .custom: return L("Adjusted")
        case .disabled: return L("Skipped")
        }
    }

    var symbol: String {
        switch self {
        case .followRecipe: return "link"
        case .custom: return "slider.horizontal.3"
        case .disabled: return "eye.slash"
        }
    }

    var debugName: String {
        switch self {
        case .followRecipe: return "follow"
        case .custom: return "custom"
        case .disabled: return "disabled"
        }
    }
}

enum ExportWatermarkEditTarget: String, CaseIterable, Identifiable {
    case batch, current

    var id: String { rawValue }

    var title: String {
        switch self {
        case .batch: return L("Batch default")
        case .current: return L("Current picture")
        }
    }
}

extension ExportWatermarkPlan {
    func frameState(for frameID: UUID) -> ExportWatermarkFrameState {
        switch overrides[frameID] ?? .followRecipe {
        case .followRecipe: return .followRecipe
        case .custom: return .custom
        case .disabled: return .disabled
        }
    }

    func editingPlacements(for frameID: UUID) -> [WatermarkPlacement] {
        guard mode != .off else { return [] }
        switch overrides[frameID] ?? .followRecipe {
        case .followRecipe:
            guard recipeStatus != .deleted, recipeStatus != .unreadable else { return [] }
            return WatermarkRecipe.finished(batchPlacements)
        case .custom(let placements): return WatermarkRecipe.finished(placements)
        case .disabled: return []
        }
    }

    func hasOriginalWatermarks(edit: FrameEdit, isComposite: Bool) -> Bool {
        !WatermarkRules.finished(edit, isComposite: isComposite).isEmpty
            || !WatermarkRules.base(edit, isComposite: isComposite).isEmpty
    }

    func watermarkAccessibilityLabel(frameState: ExportWatermarkFrameState,
                                     hasOriginalWatermarks: Bool) -> String {
        var words = [L("Watermark") + "：" + frameState.title]
        switch mode {
        case .off:
            words = [L("Watermark is off")]
        case .append:
            if hasOriginalWatermarks { words.append(L("Original watermarks are still preserved")) }
        case .replace:
            if hasOriginalWatermarks { words.append(L("Original watermarks will be replaced")) }
        }
        return words.joined(separator: "，")
    }

    mutating func restoreFollow(for frameID: UUID) {
        overrides[frameID] = nil
        customRecipeIDs[frameID] = nil
    }

    mutating func disable(for frameID: UUID) {
        overrides[frameID] = .disabled
        customRecipeIDs[frameID] = nil
    }

    mutating func setCustom(_ placements: [WatermarkPlacement], for frameID: UUID) {
        overrides[frameID] = .custom(WatermarkRecipe.finished(placements))
    }

    mutating func updateCustom(for frameID: UUID, _ update: (inout [WatermarkPlacement]) -> Void) {
        guard mode != .off, frameState(for: frameID) != .disabled else { return }
        if case .followRecipe = overrides[frameID] ?? .followRecipe,
           recipeStatus == .deleted || recipeStatus == .unreadable { return }
        var placements = editingPlacements(for: frameID)
        let associatedRecipeID: WatermarkRecipe.ID?
        if case .custom = overrides[frameID] {
            associatedRecipeID = customRecipeIDs[frameID]
        } else {
            associatedRecipeID = recipeID
        }
        update(&placements)
        setCustom(placements, for: frameID)
        customRecipeIDs[frameID] = associatedRecipeID
    }

    mutating func updateBatch(_ update: (inout [WatermarkPlacement]) -> Void) {
        var placements = batchPlacements
        update(&placements)
        batchPlacements = WatermarkRecipe.finished(placements)
    }

    mutating func apply(_ recipe: WatermarkRecipe, to frameID: UUID?) -> Bool {
        guard mode != .off, case .applied(let next) = recipe.applying(to: [], preservingBase: false) else { return false }
        if let frameID {
            setCustom(next, for: frameID)
            customRecipeIDs[frameID] = recipe.id
            customRecipeStatuses[recipe.id] = .available
        } else {
            batchPlacements = next
            recipeID = recipe.id
            recipeStatus = .available
        }
        return true
    }

    mutating func clearBatchRecipeAssociation() {
        recipeID = nil
        recipeStatus = nil
    }

    mutating func syncCustomToBatch(from frameID: UUID) -> Bool {
        guard case .custom(let placements) = overrides[frameID] else { return false }
        batchPlacements = WatermarkRecipe.finished(placements)
        overrides[frameID] = nil
        customRecipeIDs[frameID] = nil
        return true
    }

    mutating func overwriteAllOverrides(frameIDs: Set<UUID>) {
        for frameID in frameIDs {
            overrides[frameID] = nil
            customRecipeIDs[frameID] = nil
        }
    }
}

struct ExportWatermarkDraft: Equatable, Sendable {
    private(set) var plan: ExportWatermarkPlan
    private var undoStack: [ExportWatermarkPlan] = []
    private var redoStack: [ExportWatermarkPlan] = []
    private var gestureStart: ExportWatermarkPlan?
    private let historyLimit = 100

    init(plan: ExportWatermarkPlan = ExportWatermarkPlan()) {
        self.plan = plan
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var isInteracting: Bool { gestureStart != nil }

    mutating func perform(_ change: (inout ExportWatermarkPlan) -> Void) {
        var next = plan
        change(&next)
        guard next != plan else { return }
        if let start = gestureStart {
            gestureStart = start
            plan = next
        } else {
            record(plan)
            plan = next
            redoStack.removeAll()
        }
    }

    mutating func beginInteraction() {
        guard gestureStart == nil else { return }
        gestureStart = plan
    }

    mutating func endInteraction() {
        guard let start = gestureStart else { return }
        gestureStart = nil
        guard start != plan else { return }
        undoStack.append(start)
        if undoStack.count > historyLimit { undoStack.removeFirst(undoStack.count - historyLimit) }
        redoStack.removeAll()
    }

    mutating func cancelInteraction() {
        guard let start = gestureStart else { return }
        plan = start
        gestureStart = nil
    }

    @discardableResult
    mutating func undo() -> Bool {
        guard let previous = undoStack.popLast() else { return false }
        gestureStart = nil
        redoStack.append(plan)
        plan = previous
        return true
    }

    @discardableResult
    mutating func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        gestureStart = nil
        undoStack.append(plan)
        plan = next
        return true
    }

    mutating func clearHistory() {
        undoStack.removeAll()
        redoStack.removeAll()
        gestureStart = nil
    }

    private mutating func record(_ value: ExportWatermarkPlan) {
        undoStack.append(value)
        if undoStack.count > historyLimit { undoStack.removeFirst(undoStack.count - historyLimit) }
    }
}
