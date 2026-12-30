//  ExportWatermarkEditingScope.swift — export-draft adapter for the shared watermark canvas.
//
//  This scope is intentionally closure-only: it does not import or retain OpenFrameSession or
//  FrameEdit, so canvas edits can only reach the caller's export draft and preview-refresh hooks.

import Foundation

@MainActor
final class ExportWatermarkScope: WatermarkEditingScope {
    private let placementsNow: () -> [WatermarkPlacement]
    private let selectionNow: () -> WatermarkSelectionState
    private let selected: (UUID) -> Void
    private let hidden: () -> Void
    private let removed: (UUID) -> Void
    private let began: () -> Void
    private let replaced: (UUID, WatermarkPlacement) -> Void
    private let ended: () -> Void

    init(placements: @escaping () -> [WatermarkPlacement], selection: @escaping () -> WatermarkSelectionState,
         select: @escaping (UUID) -> Void, hideControls: @escaping () -> Void, removeSelection: @escaping (UUID) -> Void,
         beginGesture: @escaping () -> Void, replace: @escaping (UUID, WatermarkPlacement) -> Void,
         endGesture: @escaping () -> Void) {
        placementsNow = placements; selectionNow = selection; selected = select; hidden = hideControls
        removed = removeSelection; began = beginGesture; replaced = replace; ended = endGesture
    }

    var placements: [WatermarkPlacement] { placementsNow() }
    var selection: WatermarkSelectionState { selectionNow() }
    var canvases: WatermarkCanvases? { nil }
    var holdsBase: Bool { false }
    func drawsLive(_: WatermarkPlacement) -> Bool { true }
    func select(_ id: UUID) { selected(id) }
    func hideControls() { hidden() }
    func removeSelection(for id: UUID) { removed(id) }
    func beginGesture() { began() }
    func replace(_ id: UUID, with placement: WatermarkPlacement) { replaced(id, placement) }
    func endGesture() { ended() }
}
