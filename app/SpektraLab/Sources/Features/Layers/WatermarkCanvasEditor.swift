//  WatermarkCanvasEditor.swift — one watermark canvas editor shared by Develop/Edit and Export.
//
//  The caller owns where placements are persisted. This component owns only the common visual and
//  pointer contract: selection visibility, hit testing, move, resize, rotate, snap and bounds.

import SwiftUI
import UIKit

struct WatermarkCanvasEditor: View {
    let placements: [WatermarkPlacement]
    @Binding var selected: UUID?
    @Binding var selectedVisible: Bool
    let canvas: CGSize
    var canvases: WatermarkCanvases? = nil
    var holdsBase = false
    let store: WatermarkStore
    var drawsLive: (WatermarkPlacement) -> Bool = { _ in true }
    let changed: (UUID, WatermarkPlacement) -> Void
    let began: () -> Void
    let ended: () -> Void

    @Environment(\.displayScale) private var scale
    @State private var drag: (touch: WatermarkTouch, start: WatermarkPlacement, at: CGPoint)?
    @State private var guides: WatermarkGuides = []

    private static let handle = WatermarkCanvasStage.handle
    private static let reach = WatermarkCanvasStage.handleReach
    private static let rotateDistance = WatermarkCanvasStage.rotateDistance
    private static let snapTolerance = WatermarkCanvasStage.snapTolerance

    private func aspect(_ id: UUID) -> Double {
        store.info(id).map { Double($0.w) / Double(max($0.h, 1)) } ?? 1
    }

    private func space(_ placement: WatermarkPlacement) -> WatermarkStageHit.Space {
        WatermarkStageHit.space(placement, shown: canvas, canvases: canvases, holdsBase: holdsBase)
    }

    private func local(_ placement: WatermarkPlacement) -> WatermarkFrame {
        let space = space(placement)
        return WatermarkGeometry.frame(of: placement, canvas: space.canvas, aspect: aspect(placement.mark)).through(space.toLocal)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(placements.filter { $0.on && drawsLive($0) }) { markView($0) }
            ForEach(WatermarkGeometry.lines(for: guides, canvas: canvas), id: \.from.x) { line in
                Path { $0.move(to: line.from); $0.addLine(to: line.to) }
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            if selectedVisible, let selected, let placement = placements.first(where: { $0.id == selected }) {
                handles(placement)
            }
        }
        .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
        .overlay { pointer.padding(-WatermarkCanvasStage.pointerMargin) }
        .simultaneousGesture(SpatialTapGesture().onEnded { tap in
            // A blank click only hides the editor chrome. It does not clear the placement or modify data.
            if selected != nil && WatermarkStageHit.hit(tap.location, in: placements, selected: selected, shown: canvas,
                                                        canvases: canvases, holdsBase: holdsBase, aspect: aspect) == nil {
                selectedVisible = false
            }
        })
        .onDisappear { finish() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watermark.canvas.editor")
    }

    @ViewBuilder private func markView(_ placement: WatermarkPlacement) -> some View {
        let frame = local(placement)
        Group {
            if let image = WatermarkOverlayPixels.shared.image(placement.mark, width: Int((frame.size.width * scale).rounded()), store: store, fill: placement.fill) {
                Image(uiImage: image).resizable().interpolation(.high)
            } else { Color.clear }
        }
        .frame(width: max(frame.size.width, 1), height: max(frame.size.height, 1))
        .rotationEffect(.radians(frame.rotation))
        .opacity(frame.opacity)
        .position(frame.center)
        .allowsHitTesting(false)
    }

    @ViewBuilder private func handles(_ placement: WatermarkPlacement) -> some View {
        let frame = local(placement), corners = frame.corners
        let knob = WatermarkGeometry.rotateHandle(of: frame, distance: Self.rotateDistance)
        let top = CGPoint(x: (corners[0].x + corners[1].x) / 2, y: (corners[0].y + corners[1].y) / 2)
        Path { path in path.addLines(corners); path.closeSubpath() }.stroke(Theme.accent, lineWidth: 1).allowsHitTesting(false)
        Path { $0.move(to: top); $0.addLine(to: knob) }.stroke(Theme.accent, lineWidth: 1).allowsHitTesting(false)
        ForEach(0..<4, id: \.self) { i in
            Circle().fill(Color.white).overlay(Circle().stroke(Theme.accent, lineWidth: 1.5))
                .frame(width: Self.handle, height: Self.handle).position(corners[i]).allowsHitTesting(false)
        }
        Circle().fill(Theme.accent).overlay(Circle().stroke(Color.white, lineWidth: 1.5))
            .frame(width: Self.handle + 1, height: Self.handle + 1).position(knob).allowsHitTesting(false)
    }

    private var pointer: some View {
        WatermarkPointer(inset: WatermarkCanvasStage.pointerMargin,
                         takes: { point in hit(point) != nil },
                         began: { point in
                            guard drag == nil, let touch = hit(point), let start = placements.first(where: { $0.id == touch.placement }) else { return }
                            selected = touch.placement
                            selectedVisible = true
                            drag = (touch, start, point)
                            began()
                         },
                         moved: { start, point in move(to: point, from: start) },
                         ended: { finish() })
    }

    private func hit(_ point: CGPoint) -> WatermarkTouch? {
        WatermarkStageHit.hit(point, in: placements, selected: selected, shown: canvas, canvases: canvases,
                               holdsBase: holdsBase, aspect: aspect)
    }

    private func move(to point: CGPoint, from startLocation: CGPoint) {
        guard let drag else { return }
        let startSpace = space(drag.start)
        let back = startSpace.toLocal.inverted()
        let translated = CGSize(width: (point.x - startLocation.x) * back.a + (point.y - startLocation.y) * back.c,
                                height: (point.x - startLocation.x) * back.b + (point.y - startLocation.y) * back.d)
        let location = point.applying(back), at = drag.at.applying(back)
        let tolerance = Self.snapTolerance * Double(sqrt(abs(back.a * back.d - back.b * back.c)))
        let a = aspect(drag.start.mark)
        var next: WatermarkPlacement
        var held: WatermarkGuides = []
        switch drag.touch.part {
        case .body:
            next = WatermarkGeometry.moved(drag.start, by: translated, canvas: startSpace.canvas)
            let snap = WatermarkGeometry.snapped(next, canvas: startSpace.canvas, aspect: a, tolerance: tolerance)
            next = WatermarkGeometry.kept(snap.placement, canvas: startSpace.canvas, aspect: a)
            held = startSpace.isBase ? [] : snap.guides.subtracting(.rightAngle)
        case .handle(let corner):
            next = WatermarkGeometry.kept(WatermarkGeometry.resized(drag.start, handle: corner, to: location, canvas: startSpace.canvas, aspect: a), canvas: startSpace.canvas, aspect: a)
        case .rotate:
            next = WatermarkGeometry.turned(drag.start, canvas: startSpace.canvas, aspect: a, from: at, to: location, shift: MacModifiers.shift)
            if !MacModifiers.shift { next.rotation = WatermarkGeometry.snapped(next, canvas: startSpace.canvas, aspect: a, tolerance: 0).placement.rotation }
        }
        guides = held
        changed(drag.start.id, next)
    }

    private func finish() {
        defer { guides = []; drag = nil; ended() }
        guard let drag, let current = placements.first(where: { $0.id == drag.start.id }) else { return }
        let space = space(current)
        changed(current.id, WatermarkGeometry.settled(current, canvas: space.canvas, aspect: aspect(current.mark)))
    }
}
