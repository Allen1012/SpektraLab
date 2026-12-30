//  ExportWatermarkCanvasStage.swift — export draft adapter for the shared watermark canvas editor.
//
//  All hit testing, handles, snapping and gesture maths live in `WatermarkCanvasEditor`.
//  This adapter only changes the destination from an edit to the in-memory export draft.

import SwiftUI

struct ExportWatermarkCanvasStage: View {
    let placements: [WatermarkPlacement]
    @Binding var selected: UUID?
    @Binding var selectedVisible: Bool
    let store: WatermarkStore
    let changed: (UUID, WatermarkPlacement) -> Void
    let interactionChanged: (Bool) -> Void

    var body: some View {
        GeometryReader { geometry in
            WatermarkCanvasEditor(scope: ExportWatermarkScope(
                                    placements: { placements },
                                    selection: { .init(placementID: selected, controlsVisible: selectedVisible) },
                                    select: { id in selected = id; selectedVisible = true },
                                    hideControls: { selectedVisible = false },
                                    removeSelection: { id in if selected == id { selected = nil; selectedVisible = false } },
                                    beginGesture: { interactionChanged(true) },
                                    replace: changed,
                                    endGesture: { interactionChanged(false) }),
                                  canvas: geometry.size, store: store)
        }
        .accessibilityIdentifier("export.watermark.stage")
    }
}
