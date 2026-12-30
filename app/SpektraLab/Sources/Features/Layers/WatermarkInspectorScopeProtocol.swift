//  WatermarkInspectorScopeProtocol.swift — data boundary contract for WatermarkInspectorPanel.

import Foundation

@MainActor
protocol WatermarkInspectorScope: AnyObject {
    var placements: [WatermarkPlacement] { get }
    var selection: WatermarkSelectionState { get }
    var canAdd: Bool { get }
    var allowsBaseStage: Bool { get }
    var recipePlacements: [WatermarkPlacement] { get }
    var recipeAppliedNotice: String { get }
    var recipeScopeNote: String { get }
    func select(_ id: UUID)
    func add(_ mark: WatermarkMark)
    func remove(_ id: UUID)
    func reorder(_ id: UUID, by delta: Int)
    func change(_ id: UUID, _ update: (inout WatermarkPlacement) -> Void)
    func switchStage(_ id: UUID, to stage: WatermarkStage)
    func applyRecipe(_ recipe: WatermarkRecipe) -> WatermarkRecipeApplicationResult
    func beginInteraction()
    func endInteraction()
}
