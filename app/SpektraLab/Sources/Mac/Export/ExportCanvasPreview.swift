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
    private(set) var problem: String?
    private(set) var loading = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var ticket = UUID()

    func render(frameID: LibraryFrame.ID?, recipe: ExportRecipe, layout: PrintLayout?, watermarkPlan: ExportWatermarkPlan?,
                exporter: ExportService) {
        task?.cancel()
        exporter.cancelPreview()
        image = nil
        problem = nil
        loading = frameID != nil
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
                let result = try await exporter.withPreview(frameID, recipe: recipe, sheet: layout, watermarkPlan: watermarkPlan) { item in
                    guard let url = item.file else { throw PreviewFailure.notWritten }
                    return try await Task.detached(priority: .userInitiated) { try ExportCanvasPreviewBitmap.read(url) }.value
                }
                guard !Task.isCancelled, self?.ticket == next else { return }
                self?.image = result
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
    let watermarkPlan: ExportWatermarkPlan?
    @Environment(ExportService.self) private var exporter
    @State private var state = ExportCanvasPreviewState()

    private struct Input: Hashable {
        var frameID: LibraryFrame.ID?
        var recipe: ExportRecipe
        var layout: PrintLayout?
        var watermarkPlan: ExportWatermarkPlan?
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image = state.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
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
        .task(id: Input(frameID: frameID, recipe: recipe, layout: layout, watermarkPlan: watermarkPlan)) {
            state.render(frameID: frameID, recipe: recipe, layout: layout, watermarkPlan: watermarkPlan, exporter: exporter)
        }
        .onDisappear { state.cancel(exporter: exporter) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Export Preview"))
    }
}
