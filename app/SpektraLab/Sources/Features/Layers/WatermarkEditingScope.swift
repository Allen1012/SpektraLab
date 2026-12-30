//  WatermarkEditingScope.swift — data-range adapters for the shared watermark canvas.
//
//  The canvas never receives FrameEdit or ExportWatermarkPlan directly. These adapters make the
//  persistence boundary explicit: original edits use OpenFrameSession history; export edits only
//  invoke draft callbacks and a preview-refresh callback.

import Foundation

@MainActor
final class OriginalWatermarkScope: WatermarkEditingScope {
    private let session: OpenFrameSession

    init(session: OpenFrameSession) { self.session = session }

    var placements: [WatermarkPlacement] { session.shownMarks }
    var selection: WatermarkSelectionState { .init(placementID: session.watermarkPick, controlsVisible: session.watermarkSelected) }
    var canvases: WatermarkCanvases? { session.watermarkCanvases }
    var holdsBase: Bool { session.edit.holdsBase }

    func drawsLive(_ placement: WatermarkPlacement) -> Bool {
        guard !WatermarkStageHit.space(placement, shown: session.watermarkCanvas, canvases: session.watermarkCanvases,
                                       holdsBase: session.edit.holdsBase).isBase else { return true }
        return !session.developedBaseMarks.contains(placement)
    }

    func select(_ id: UUID) {
        session.watermarkPick = id
        session.watermarkSelected = true
    }

    func hideControls() { session.watermarkSelected = false }

    func removeSelection(for id: UUID) {
        if session.watermarkPick == id {
            session.watermarkPick = nil
            session.watermarkSelected = false
        }
    }

    func beginGesture() { session.beganWatermark() }
    func replace(_ id: UUID, with placement: WatermarkPlacement) { session.moveWatermark(id) { $0 = placement } }
    func endGesture() { session.endedWatermark() }
}
