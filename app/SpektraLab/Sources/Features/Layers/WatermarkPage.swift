//  WatermarkPage.swift — original-frame adapter around the shared watermark inspector.
//
//  Material, layer and common property controls live in WatermarkInspectorPanel. This page keeps
//  only original-frame concerns: base/full-stage explanation and geometry-aware numeric edits.

import SwiftUI
import UIKit

struct WatermarkPage: View {
    let session: OpenFrameSession
    let placement: WatermarkPlacement?
    @Environment(AppServices.self) private var model
    @State private var importing = false
    @State private var refusal: (name: String, refusal: WatermarkRefusal)?
    @State private var recipeID: WatermarkRecipe.ID?

    private var store: WatermarkStore { model.watermarks }
    private var scope: OriginalWatermarkInspectorScope { OriginalWatermarkInspectorScope(session: session) }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                WatermarkInspectorPanel(scope: scope, store: store, recipeStore: model.watermarkRecipes,
                                        selectedRecipeID: $recipeID,
                                        importPNG: { Task { @MainActor in await importWatermarkPNGs() } },
                                        importing: importing,
                                        manage: { WatermarkAddDisc.openSettings(model) },
                                        stageNote: stageNote)
                if let selected = currentPlacement {
                    FoldRule()
                    numbers(selected)
                }
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
        .onAppear {
            #if DEBUG
            MacLayersDrive.attachRecipeApply { id in
                guard let recipe = model.watermarkRecipes.recipe(id) else { return }
                if case .applied = session.applyWatermarkRecipe(recipe) { recipeID = id }
            }
            #endif
        }
        .onDisappear {
            #if DEBUG
            MacLayersDrive.detachRecipeApply()
            #endif
        }
        .alert(L("Can't Add"), isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })) {
            Button(L("OK"), role: .cancel) {}
        } message: {
            Text(refusal.map { "“\($0.name)”\n" + $0.refusal.message } ?? "")
        }
        .accessibilityIdentifier("layers.page")
    }

    private func importWatermarkPNGs() async {
        guard !importing, let urls = await MacOpenPanel.choosePNGs(), !urls.isEmpty else { return }
        importing = true
        defer { importing = false }
        var firstRefusal: (String, WatermarkRefusal)?
        var selected: WatermarkMark?
        for url in urls {
            switch await store.add(fileAt: url) {
            case .success(.new(let mark)), .success(.existing(let mark)):
                selected = mark
            case .failure(let reason):
                if firstRefusal == nil { firstRefusal = (url.lastPathComponent, reason) }
            }
        }
        if let selected {
            scope.add(selected)
        }
        if let firstRefusal { refusal = firstRefusal }
    }

    private var currentPlacement: WatermarkPlacement? {
        let id = session.watermarkPick ?? placement?.id
        return session.edit.watermarks.first { $0.id == id }
    }

    /// A fill's word as a colour to draw in sRGB.
    static func colour(_ word: String) -> Color {
        guard let (red, green, blue) = WatermarkFill.rgb(word) else { return .white }
        return Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
    }

    private func stageNote(_ placement: WatermarkPlacement) -> String? {
        if placement.stage == .full {
            return session.edit.filmEdge.effective
                ? L("Full image covers the whole film: the watermark can sit on the film edge.")
                : L("Full image: over the finished picture, untouched by the film.")
        }
        if !session.edit.holdsBase {
            return L("Apply Film Emulation is off: Base works as Full image.")
        }
        if session.edit.filmEdge.effective {
            return L("Base stays on the picture, inside the film edge. To put the watermark on the film edge, choose Full image.")
        }
        return L("Base: under the film; grain, halation and colour go over it.")
    }

    private func numbers(_ placement: WatermarkPlacement) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L("Size")).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text).frame(width: 64, alignment: .leading)
                SliderField(shown: String(format: "%.1f %%", placement.size * 100), width: 72,
                            parse: { SliderField.number(from: $0.replacingOccurrences(of: "%", with: "")).map { $0 / 100 } },
                            commit: { value in setSize(value, placement: placement) })
                    .accessibilityLabel(L("Size"))
                Spacer(minLength: 8)
                Text(L("Rotation")).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text)
                SliderField(shown: String(format: "%.1f°", WatermarkGeometry.degrees(placement.rotation)), width: 64,
                            parse: { SliderField.number(from: $0.replacingOccurrences(of: "°", with: "")) },
                            commit: { value in setTurn(value, placement: placement) })
                    .accessibilityLabel(L("Rotation"))
            }
            Text(L("Size is a share of the picture’s short side. Drag the watermark on the picture, its corners to size it, the dot above it to turn it."))
                .font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func setSize(_ value: Double, placement: WatermarkPlacement) {
        let canvas = session.markCanvas(placement)
        let aspect = store.info(placement.mark).map { Double($0.w) / Double(max($0.h, 1)) } ?? 1
        session.changeWatermark(placement.id) { mark in
            mark.size = min(max(value, WatermarkGeometry.minSize), WatermarkGeometry.maxSize(canvas: canvas, aspect: aspect))
            mark = WatermarkGeometry.settled(mark, canvas: canvas, aspect: aspect)
        }
    }

    private func setTurn(_ degrees: Double, placement: WatermarkPlacement) {
        let canvas = session.markCanvas(placement)
        let aspect = store.info(placement.mark).map { Double($0.w) / Double(max($0.h, 1)) } ?? 1
        session.changeWatermark(placement.id) { mark in
            mark.rotation = WatermarkGeometry.normalised(degrees * .pi / 180)
            mark = WatermarkGeometry.settled(mark, canvas: canvas, aspect: aspect)
        }
    }
}
