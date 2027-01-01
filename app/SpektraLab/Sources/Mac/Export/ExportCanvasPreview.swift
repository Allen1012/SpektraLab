//  ExportCanvasPreview.swift — a cancellable, downsampled view of the file Export will write.
//
//  It intentionally does not reuse BrowserViewerSplit: that surface is a library/develop preview,
//  while this one reads the temporary file made by ExportService's actual export order.

import ImageIO
import Observation
import SwiftUI

@MainActor
@Observable
final class ExportCanvasPreviewState {
    private(set) var image: CGImage?
    private(set) var canvasPlan: ExportCanvasPlan?
    private(set) var problem: String?
    private(set) var loading = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var ticket = UUID()

    func render(frameID: LibraryFrame.ID?, recipe: ExportRecipe, layout: PrintLayout?, watermarkPlan: ExportWatermarkPlan?,
                exporter: ExportService) {
        task?.cancel()
        exporter.cancelPreview()
        // Keep the last valid final canvas while a replacement is rendered. Gestures lay their live watermark
        // overlay on this image, so position and size changes never flash an empty or black preview.
        problem = nil
        loading = frameID != nil && image == nil
        let next = UUID()
        ticket = next
        guard let frameID else { loading = false; return }
        task = Task { [weak self, exporter] in
            do {
                // A cancelled preview owns its temporary service until its worker observes cancellation.
                // Wait briefly instead of allowing a stale service to make this input look like a permanent failure.
                for _ in 0..<20 where exporter.isRenderingPreview {
                    try await Task.sleep(for: .milliseconds(25))
                    if Task.isCancelled { return }
                }
                // The retained bitmap carries the developed 底片 marks through the real film chain. The live overlay draws only
                // the 成片 marks, so a gesture remains responsive without losing the base marks or drawing them twice.
                let backgroundPlan = watermarkPlan
                let result: (CGImage, ExportCanvasPlan?)? = try await exporter.withPreview(frameID, recipe: recipe, sheet: layout, watermarkPlan: backgroundPlan) { item in
                    guard let url = item.file else { throw PreviewFailure.notWritten }
                    let image = try await Task.detached(priority: .userInitiated) { try ExportCanvasPreviewBitmap.read(url) }.value
                    return (image, item.canvasPlan)
                }
                guard !Task.isCancelled, self?.ticket == next else { return }
                self?.image = result?.0
                self?.canvasPlan = result?.1
                self?.problem = result == nil ? L("The export preview could not be made") : nil
                self?.loading = false
            } catch {
                guard !Task.isCancelled, self?.ticket == next else { return }
                self?.problem = L("The export preview could not be made")
                self?.loading = false
            }
        }
    }

    func cancel(exporter: ExportService) {
        task?.cancel()
        task = nil
        exporter.cancelPreview()
        canvasPlan = nil
        loading = false
    }

    private enum PreviewFailure: Error { case notWritten }
}

enum ExportCanvasPreviewBitmap {
    /// Decode and downsample outside the main actor. The source is the real temporary export file.
    static func read(_ url: URL, longestEdge: Int = 1_920) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: longestEdge,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }
}

struct ExportCanvasPreview: View {
    let frameID: LibraryFrame.ID?
    let recipe: ExportRecipe
    let layout: PrintLayout?
    /// Changes only after a gesture ends or a non-gesture configuration changes.
    let refreshID: UUID
    let watermarkPlan: ExportWatermarkPlan?
    let overlayPlacements: [WatermarkPlacement]
    /// Print Layout guides are preview chrome only; the real export bitmap remains untouched.
    let guidePlan: PrintSheetPlan?
    let guidesVisible: Bool
    var interactive: Bool
    @Binding var selectedPlacement: UUID?
    @Binding var selectionVisible: Bool
    let draftChanged: (UUID, WatermarkPlacement) -> Void
    let interactionChanged: (Bool) -> Void
    @Environment(AppServices.self) private var model
    @Environment(ExportService.self) private var exporter
    @State private var state = ExportCanvasPreviewState()

    private struct Input: Hashable {
        var frameID: LibraryFrame.ID?

        var recipe: ExportRecipe
        var layout: PrintLayout?
        var refreshID: UUID
    }

    init(frameID: LibraryFrame.ID?, recipe: ExportRecipe, layout: PrintLayout?, refreshID: UUID,
         watermarkPlan: ExportWatermarkPlan?, overlayPlacements: [WatermarkPlacement],
         guidePlan: PrintSheetPlan? = nil, guidesVisible: Bool = false, interactive: Bool = true,
         selectedPlacement: Binding<UUID?>, selectionVisible: Binding<Bool>,
         draftChanged: @escaping (UUID, WatermarkPlacement) -> Void,
         interactionChanged: @escaping (Bool) -> Void) {
        self.frameID = frameID; self.recipe = recipe; self.layout = layout; self.refreshID = refreshID
        self.watermarkPlan = watermarkPlan; self.overlayPlacements = overlayPlacements
        self.guidePlan = guidePlan; self.guidesVisible = guidesVisible; self.interactive = interactive
        _selectedPlacement = selectedPlacement; _selectionVisible = selectionVisible
        self.draftChanged = draftChanged; self.interactionChanged = interactionChanged
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image = state.image {
                    let aspect = CGFloat(image.width) / CGFloat(max(image.height, 1))
                    let fitted = geo.size.width / max(geo.size.height, 1) > aspect
                        ? CGSize(width: geo.size.height * aspect, height: geo.size.height)
                        : CGSize(width: geo.size.width, height: geo.size.width / max(aspect, 0.01))
                    ZStack {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: fitted.width, height: fitted.height)
                            #if DEBUG
                            .background {
                                if let guidePlan {
                                    GeometryReader { proxy in
                                        Color.clear.onChange(of: proxy.frame(in: .global), initial: true) { _, rect in
                                            ExportCanvasPreview.sheetRect = rect
                                            ExportCanvasPreview.drawnGuidePlan = guidePlan
                                        }
                                    }
                                }
                            }
                            #endif
                        if let guidePlan {
                            PrintSheetGuidesOverlay(plan: guidePlan, visible: guidesVisible)
                                .frame(width: fitted.width, height: fitted.height)
                        }
                        let overlayRect = overlayRect(in: fitted, container: geo.size)
                        ExportWatermarkCanvasStage(placements: overlayPlacements, selected: $selectedPlacement,
                                                    selectedVisible: $selectionVisible, store: model.watermarks, changed: draftChanged,
                                                    interactionChanged: interactionChanged)
                            .frame(width: overlayRect.width, height: overlayRect.height)
                            .position(x: overlayRect.midX, y: overlayRect.midY)
                            .allowsHitTesting(interactive)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                } else if state.loading {
                    ProgressView(L("Preparing export preview"))
                        .tint(Theme.secondaryText)
                } else if let problem = state.problem {
                    Text(problem).font(MacMetric.font(13)).foregroundStyle(Theme.danger)
                        .multilineTextAlignment(.center).padding(MacMetric.pt(16))
                } else {
                    Text(L("No image selected")).font(MacMetric.font(13)).foregroundStyle(Theme.dim)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Theme.background)
        #if DEBUG
        .background {
            GeometryReader { proxy in
                Color.clear.onChange(of: proxy.size.width, initial: true) { _, width in
                    ExportCanvasPreview.roomWidth = width
                }
            }
        }
        #endif
        .task(id: Input(frameID: frameID, recipe: recipe, layout: layout, refreshID: refreshID)) {
            state.render(frameID: frameID, recipe: recipe, layout: layout, watermarkPlan: watermarkPlan, exporter: exporter)
        }
        .onDisappear { state.cancel(exporter: exporter) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Export Preview"))
    }

    private func overlayRect(in fitted: CGSize, container: CGSize) -> CGRect {
        if let plan = state.canvasPlan {
            return plan.watermarkOverlayRect(fitted: fitted, in: container)
        }
        let origin = CGPoint(x: (container.width - fitted.width) / 2, y: (container.height - fitted.height) / 2)
        return CGRect(origin: origin, size: fitted)
    }
}

#if DEBUG
extension ExportCanvasPreview {
    /// The actual temporary-export sheet rectangle and plan drawn in the Export page.
    static var sheetRect: CGRect = .zero
    static var drawnGuidePlan: PrintSheetPlan?
    static var roomWidth: CGFloat = 0
}
#endif
