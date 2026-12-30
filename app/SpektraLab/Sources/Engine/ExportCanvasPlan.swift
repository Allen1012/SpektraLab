//  ExportCanvasPlan.swift — the one final canvas an export writes and previews.
//
//  The plan does not render. It carries the geometry already chosen by `ExportPlan` and
//  `PrintSheetPlan`, so a preview never re-derives a crop, a turn or a paper rectangle.

import CoreGraphics
import Foundation

/// Read-only geometry of the pixels after the export's turn, finished crop and optional print sheet.
struct ExportCanvasPlan: Equatable, Sendable {
    /// The photograph after the host turn and `printCrop`, before it is put on paper.
    var photo: PixelSize
    /// The file's whole canvas. Equal to `photo` for a normal file, the sheet for Print Layout.
    var canvas: PixelSize
    /// The photograph's rectangle in `canvas`; nil means the whole canvas is the photograph.
    var photoRect: PrintSheetPlan.Box?
    /// The one host turn used by `EngineHost.deliver` before the finished crop.
    var turnsAfter: Int
    /// The exact finished crop used by the writer; nil means none.
    var printCrop: Geometry?
    /// HDR gain maps are generated after this canvas is formed. The preview is its SDR primary image.
    var hasHDRGainMap: Bool

    init(plan: ExportPlan, sheet: PrintSheetPlan? = nil, hasHDRGainMap: Bool) {
        photo = plan.output
        canvas = sheet?.sheet ?? plan.output
        photoRect = sheet?.picture
        turnsAfter = plan.turnsAfter
        printCrop = plan.printCrop
        self.hasHDRGainMap = hasHDRGainMap
    }

    func watermarkOverlayRect(fitted: CGSize, in container: CGSize) -> CGRect {
        let imageOrigin = CGPoint(x: (container.width - fitted.width) / 2,
                                  y: (container.height - fitted.height) / 2)
        guard let photoRect, canvas.width > 0, canvas.height > 0 else {
            return CGRect(origin: imageOrigin, size: fitted)
        }
        let scaleX = fitted.width / CGFloat(canvas.width)
        let scaleY = fitted.height / CGFloat(canvas.height)
        return CGRect(x: imageOrigin.x + CGFloat(photoRect.minX) * scaleX,
                      y: imageOrigin.y + CGFloat(photoRect.minY) * scaleY,
                      width: CGFloat(photoRect.width) * scaleX,
                      height: CGFloat(photoRect.height) * scaleY)
    }
}
