//  ExportWatermarkInspectorScope.swift — batch-draft adapter for WatermarkInspectorPanel.

import Foundation

@MainActor
final class ExportWatermarkInspectorScope: WatermarkInspectorScope {
    private let placementsNow: () -> [WatermarkPlacement]
    private let selectionNow: () -> WatermarkSelectionState
    private let selected: (UUID) -> Void
    private let added: (WatermarkMark) -> Void
    private let removed: (UUID) -> Void
    private let reordered: (UUID, Int) -> Void
    private let changed: (UUID, (inout WatermarkPlacement) -> Void) -> Void
    private let applied: (WatermarkRecipe) -> WatermarkRecipeApplicationResult
    private let appliedNotice: String
    private let began: () -> Void
    private let ended: () -> Void

    init(placements: @escaping () -> [WatermarkPlacement], selection: @escaping () -> WatermarkSelectionState,
         select: @escaping (UUID) -> Void, add: @escaping (WatermarkMark) -> Void,
         remove: @escaping (UUID) -> Void, reorder: @escaping (UUID, Int) -> Void,
         change: @escaping (UUID, (inout WatermarkPlacement) -> Void) -> Void,
         applyRecipe: @escaping (WatermarkRecipe) -> WatermarkRecipeApplicationResult, appliedNotice: String,
         beginInteraction: @escaping () -> Void, endInteraction: @escaping () -> Void) {
        placementsNow = placements; selectionNow = selection; selected = select; added = add
        removed = remove; reordered = reorder; changed = change; applied = applyRecipe
        self.appliedNotice = appliedNotice; began = beginInteraction; ended = endInteraction
    }

    var placements: [WatermarkPlacement] { placementsNow() }
    var selection: WatermarkSelectionState { selectionNow() }
    var canAdd: Bool { WatermarkGeometry.canAdd(to: placementsNow()) }
    var allowsBaseStage: Bool { false }
    var recipePlacements: [WatermarkPlacement] { WatermarkRecipe.finished(placementsNow()) }
    var recipeAppliedNotice: String { appliedNotice }
    var recipeScopeNote: String { L("Applying a recipe replaces this batch's watermarks without changing original pictures.") }

    func select(_ id: UUID) { selected(id) }
    func add(_ mark: WatermarkMark) { added(mark) }
    func remove(_ id: UUID) { removed(id) }
    func reorder(_ id: UUID, by delta: Int) { reordered(id, delta) }
    func change(_ id: UUID, _ update: (inout WatermarkPlacement) -> Void) { changed(id, update) }
    func switchStage(_ id: UUID, to stage: WatermarkStage) {
        guard stage == .full else { return }
        changed(id) { $0.stage = .full }
    }
    func applyRecipe(_ recipe: WatermarkRecipe) -> WatermarkRecipeApplicationResult { applied(recipe) }
    func beginInteraction() { began() }
    func endInteraction() { ended() }
}
