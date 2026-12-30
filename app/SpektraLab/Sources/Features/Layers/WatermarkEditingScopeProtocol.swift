//  WatermarkEditingScopeProtocol.swift — shared canvas editing contract.

import Foundation

@MainActor
protocol WatermarkEditingScope: AnyObject {
    var placements: [WatermarkPlacement] { get }
    var selection: WatermarkSelectionState { get }
    var canvases: WatermarkCanvases? { get }
    var holdsBase: Bool { get }
    func drawsLive(_ placement: WatermarkPlacement) -> Bool
    func select(_ id: UUID)
    func hideControls()
    func removeSelection(for id: UUID)
    func beginGesture()
    func replace(_ id: UUID, with placement: WatermarkPlacement)
    func endGesture()
}
