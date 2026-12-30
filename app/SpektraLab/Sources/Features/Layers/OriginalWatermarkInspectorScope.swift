//  OriginalWatermarkInspectorScope.swift — original-frame adapter for WatermarkInspectorPanel.

import Foundation

@MainActor
final class OriginalWatermarkInspectorScope: WatermarkInspectorScope {
    private let session: OpenFrameSession

    init(session: OpenFrameSession) { self.session = session }

    var placements: [WatermarkPlacement] { session.edit.watermarks }
    var selection: WatermarkSelectionState { .init(placementID: session.watermarkPick, controlsVisible: session.watermarkSelected) }
    var canAdd: Bool { WatermarkGeometry.canAdd(to: session.edit.watermarks) }
    var allowsBaseStage: Bool { true }
    var recipePlacements: [WatermarkPlacement] { session.edit.watermarks.filter { $0.stage == .full } }
    var recipeAppliedNotice: String { L("Watermark recipe applied to this picture. Base watermarks were kept.") }
    var recipeScopeNote: String { L("Applying a recipe replaces finished watermarks and keeps base watermarks.") }

    func select(_ id: UUID) { session.watermarkPick = id; session.watermarkSelected = true }
    func add(_ mark: WatermarkMark) {
        guard let id = session.addWatermark(mark) else { return }
        session.watermarkPick = id
        session.watermarkSelected = true
    }
    func remove(_ id: UUID) { session.removeWatermark(id) }
    func reorder(_ id: UUID, by delta: Int) { session.reorderWatermark(id, by: delta) }
    func change(_ id: UUID, _ update: (inout WatermarkPlacement) -> Void) { session.changeWatermark(id, update) }
    func switchStage(_ id: UUID, to stage: WatermarkStage) { session.switchWatermarkStage(id, to: stage) }
    func applyRecipe(_ recipe: WatermarkRecipe) -> WatermarkRecipeApplicationResult { session.applyWatermarkRecipe(recipe) }
    func beginInteraction() { session.beganWatermark() }
    func endInteraction() { session.endedWatermark() }
}
