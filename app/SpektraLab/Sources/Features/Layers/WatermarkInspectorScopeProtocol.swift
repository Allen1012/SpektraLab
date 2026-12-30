//  WatermarkInspectorScopeProtocol.swift — data boundary contract for WatermarkInspectorPanel.

import Foundation

@MainActor
protocol WatermarkInspectorScope: AnyObject {
    var placements: [WatermarkPlacement] { get }
    var selection: WatermarkSelectionState { get }
    var canAdd: Bool { get }
    var allowsBaseStage: Bool { get }
    func select(_ id: UUID)
    func add(_ mark: WatermarkMark)
    func remove(_ id: UUID)
    func reorder(_ id: UUID, by delta: Int)
    func change(_ id: UUID, _ update: (inout WatermarkPlacement) -> Void)
    func switchStage(_ id: UUID, to stage: WatermarkStage)
    func beginInteraction()
    func endInteraction()
}
