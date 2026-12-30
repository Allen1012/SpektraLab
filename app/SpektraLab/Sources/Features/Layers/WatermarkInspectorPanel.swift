//  WatermarkInspectorPanel.swift — shared material, recipe, layer and property controls for watermark canvases.
//
//  The panel owns the common inspector presentation only. A scope determines whether an action is
//  persisted through an original-frame history transaction or an in-memory export draft.

import SwiftUI
import UIKit

struct WatermarkInspectorPanel: View {
    let scope: any WatermarkInspectorScope
    let store: WatermarkStore
    let importPNG: () -> Void
    let importing: Bool
    let manage: (() -> Void)?
    let message: String?
    let stageNote: (WatermarkPlacement) -> String?
    let selectedRecipeID: Binding<WatermarkRecipe.ID?>
    @State private var recipeEditor: WatermarkRecipeEditor
    @State private var opacityEditing = false
    @State private var colourTask: Task<Void, Never>?

    init(scope: any WatermarkInspectorScope, store: WatermarkStore, recipeStore: WatermarkRecipeStore,
         selectedRecipeID: Binding<WatermarkRecipe.ID?>, importPNG: @escaping () -> Void,
         importing: Bool = false, manage: (() -> Void)? = nil, message: String? = nil,
         stageNote: @escaping (WatermarkPlacement) -> String? = { _ in nil }) {
        self.scope = scope; self.store = store; self.importPNG = importPNG; self.importing = importing
        self.manage = manage; self.message = message; self.stageNote = stageNote
        let initialRecipeID = selectedRecipeID.wrappedValue
        self.selectedRecipeID = selectedRecipeID
        _recipeEditor = State(initialValue: WatermarkRecipeEditor(store: recipeStore,
                                                                 selectedRecipeID: initialRecipeID))
    }

    var body: some View {
        let selected = selectedPlacement
        VStack(alignment: .leading, spacing: 0) {
            materials(selected)
            FoldRule()
            WatermarkRecipeControls(editor: recipeEditor, scope: scope, availableMarks: Set(store.marks.map(\.id)))
            FoldRule()
            layers
            if let selected {
                FoldRule()
                opacity(selected)
                FoldRule()
                fill(selected)
                if scope.allowsBaseStage {
                    FoldRule()
                    stage(selected)
                }
                FoldRule()
                canvasHint(selected)
                FoldRule()
                CapsuleButton(title: L("Delete Watermark"), primary: false, height: 30) { scope.remove(selected.id) }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .accessibilityIdentifier("watermark.inspector.delete")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("watermark.inspector")
        .onChange(of: recipeEditor.selectedRecipeID) { _, id in
            if selectedRecipeID.wrappedValue != id { selectedRecipeID.wrappedValue = id }
        }
        .onChange(of: selectedRecipeID.wrappedValue) { _, id in
            recipeEditor.selectRecipeID(id)
        }
        .onDisappear { colourTask?.cancel(); scope.endInteraction() }
    }

    private var selectedPlacement: WatermarkPlacement? {
        guard let id = scope.selection.placementID else { return nil }
        return scope.placements.first { $0.id == id }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.dim)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func materials(_ selected: WatermarkPlacement?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                title(L("Watermark"))
                Spacer()
                Menu {
                    if store.marks.isEmpty { Text(L("No watermarks yet")) }
                    ForEach(store.marks) { mark in
                        Button(mark.name) { scope.add(mark) }.disabled(!scope.canAdd)
                    }
                } label: {
                    Label(L("Add Watermark"), systemImage: "plus")
                        .font(Theme.Font.ui(12, .semibold))
                }
                .buttonStyle(PressStyle())
                .disabled(!scope.canAdd || store.marks.isEmpty)
                .accessibilityIdentifier("watermark.inspector.add")
            }
            Button { importPNG() } label: {
                Label(L("Import PNG Watermark…"), systemImage: "square.and.arrow.down")
            }
            .buttonStyle(PressStyle(scale: 1))
            .disabled(importing)
            .accessibilityIdentifier("watermark.inspector.import")
            if let manage {
                Button(action: manage) {
                    Label(L("Manage Watermarks…"), systemImage: "slider.horizontal.3")
                }
                .buttonStyle(PressStyle(scale: 1))
                .accessibilityIdentifier("watermark.inspector.manage")
            }
            if !scope.canAdd { note(L("A photo holds at most 4 watermarks.")) }
            if let message { note(message) }
            if store.marks.isEmpty {
                note(L("Import and select a PNG watermark before setting position and size."))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 56, maximum: 72), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(store.marks) { mark in
                        let on = selected?.mark == mark.id
                        Button { chooseMaterial(mark, selected: selected) } label: {
                            WatermarkThumbnail(mark: mark.id, cell: 4)
                                .frame(height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(on ? Theme.accent : Theme.rule, lineWidth: on ? 2 : 0.5))
                        }
                        .buttonStyle(PressStyle())
                        .help(mark.name)
                        .accessibilityLabel(mark.name)
                        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func chooseMaterial(_ mark: WatermarkMark, selected: WatermarkPlacement?) {
        guard let selected else { scope.add(mark); return }
        scope.change(selected.id) { $0.mark = mark.id }
        scope.select(selected.id)
    }

    private var layers: some View {
        VStack(alignment: .leading, spacing: 6) {
            title(L("Watermark"))
            if scope.placements.isEmpty {
                note(L("Import and select a PNG watermark before setting position and size."))
            } else {
                ForEach(Array(scope.placements.enumerated()), id: \.element.id) { index, placement in
                    layer(placement, index: index)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func layer(_ placement: WatermarkPlacement, index: Int) -> some View {
        let selected = scope.selection.placementID == placement.id
        return HStack(spacing: 8) {
            Button { scope.select(placement.id) } label: {
                HStack(spacing: 8) {
                    WatermarkThumbnail(mark: placement.mark, cell: 3)
                        .frame(width: 28, height: 20)
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    Text(store.mark(placement.mark)?.name ?? L("Some watermark PNGs are missing"))
                        .font(Theme.Font.ui(12.5, selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Theme.onSelection : Theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text("\(index + 1)").font(Theme.Font.ui(11, .medium).monospacedDigit()).foregroundStyle(Theme.dim)
                }
                .padding(.horizontal, 8).frame(height: 30)
                .background(selected ? Theme.selection : Theme.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(PressStyle())
            Button { scope.reorder(placement.id, by: -1) } label: { Image(systemName: "arrow.down") }
                .disabled(index == 0).buttonStyle(.plain)
            Button { scope.reorder(placement.id, by: 1) } label: { Image(systemName: "arrow.up") }
                .disabled(index >= scope.placements.count - 1).buttonStyle(.plain)
            Button(role: .destructive) { scope.remove(placement.id) } label: { Image(systemName: "trash") }
                .buttonStyle(.plain)
        }
        .accessibilityIdentifier("watermark.inspector.layer.\(placement.id.uuidString)")
    }

    private func opacity(_ placement: WatermarkPlacement) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(L("Opacity")).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                .frame(width: 64, alignment: .leading)
                .onTapGesture(count: 2) { scope.change(placement.id) { $0.opacity = 1 } }
            SliderTrack(value: Binding(get: { placement.opacity }, set: { value in scope.change(placement.id) { $0.opacity = value } }),
                        range: 0...1, rest: 1, step: 0.01, detentAtRest: false, showsRest: false,
                        onEditingChanged: { down in
                            guard down != opacityEditing else { return }
                            opacityEditing = down
                            down ? scope.beginInteraction() : scope.endInteraction()
                        })
                .frame(height: 28)
            SliderField(shown: "\(Int((placement.opacity * 100).rounded())) %", width: 62,
                        parse: { SliderField.number(from: $0.replacingOccurrences(of: "%", with: "")).map { $0 / 100 } },
                        commit: { value in scope.change(placement.id) { $0.opacity = value.clamped(to: 0...1) } })
        }
        .padding(.horizontal, 16).frame(height: 48)
        .accessibilityIdentifier("watermark.inspector.opacity")
    }

    private func fill(_ placement: WatermarkPlacement) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            title(L("Fill", as: "a watermark's colour"))
            HStack(spacing: 6) {
                Button { scope.change(placement.id) { $0.fill = nil } } label: {
                    Text(L("Native", as: "a watermark's own colours")).font(Theme.Font.ui(12.5, placement.fill == nil ? .semibold : .medium))
                        .foregroundStyle(placement.fill == nil ? Theme.onSelection : Theme.text)
                        .padding(.horizontal, 10).frame(height: 26)
                        .background(placement.fill == nil ? Theme.selection : Theme.card, in: Capsule())
                }
                .buttonStyle(PressStyle())
                ForEach(WatermarkFill.swatches, id: \.self) { word in
                    let on = placement.fill == word
                    Button { scope.change(placement.id) { $0.fill = word } } label: {
                        Circle().fill(WatermarkPage.colour(word)).frame(width: 20, height: 20)
                            .overlay(Circle().strokeBorder(Theme.rule, lineWidth: 0.5)).padding(2)
                            .overlay(Circle().strokeBorder(on ? Theme.accent : .clear, lineWidth: 2))
                    }
                    .buttonStyle(PressStyle())
                    .help(word)
                }
                ColorPicker(L("Fill colour"), selection: Binding(get: { WatermarkPage.colour(placement.fill ?? "#FFFFFF") },
                                                                  set: { pick($0, placement: placement) }), supportsOpacity: false)
                    .labelsHidden().help(L("Another colour…"))
                    .accessibilityIdentifier("watermark.inspector.fill.picker")
            }
            note(placement.fill == nil ? L("Native: the PNG’s own colours.")
                                       : L("Filled: the watermark’s shape in one colour, its own transparency kept."))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func pick(_ colour: Color, placement: WatermarkPlacement) {
        var red: CGFloat = 1, green: CGFloat = 1, blue: CGFloat = 1, alpha: CGFloat = 1
        UIColor(colour).resolvedColor(with: UITraitCollection.current).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let word = WatermarkFill.word(r: Double(red), g: Double(green), b: Double(blue))
        guard word != placement.fill else { return }
        scope.beginInteraction()
        scope.change(placement.id) { $0.fill = word }
        colourTask?.cancel()
        colourTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            scope.endInteraction()
        }
    }

    private func stage(_ placement: WatermarkPlacement) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            title(L("Over", as: "a watermark laid over"))
            HStack(spacing: 8) {
                stageCard(.full, placement: placement)
                stageCard(.base, placement: placement)
            }
            if let note = stageNote(placement) { self.note(note) }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func stageCard(_ stage: WatermarkStage, placement: WatermarkPlacement) -> some View {
        let selected = placement.stage == stage
        return Button { scope.switchStage(placement.id, to: stage) } label: {
            Text(stage.label).font(Theme.Font.ui(12.5, selected ? .semibold : .medium))
                .foregroundStyle(selected ? Theme.onSelection : Theme.text)
                .frame(maxWidth: .infinity).frame(height: LayerButton.height)
                .background(selected ? Theme.selection : Theme.card, in: Capsule())
        }
        .buttonStyle(PressStyle())
        .accessibilityIdentifier("watermark.inspector.stage.\(stage.rawValue)")
    }

    private func canvasHint(_ placement: WatermarkPlacement) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            title(L("Watermark"))
            note(L("Drag the watermark on the preview. Drag its corners to resize, and the dot above it to rotate."))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .accessibilityValue(scope.selection.controlsVisible ? L("on") : L("off"))
    }
}
