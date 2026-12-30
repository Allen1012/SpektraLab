import SwiftUI

struct WatermarkRecipeControls: View {
    @Bindable var editor: WatermarkRecipeEditor
    let scope: any WatermarkInspectorScope
    let availableMarks: Set<UUID>
    @FocusState private var renameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Watermark Recipes"))
                .font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text)
            Menu {
                if editor.store.recipes.isEmpty { Text(L("No saved watermark recipes")) }
                ForEach(editor.store.recipes) { recipe in
                    Button(recipe.name) {
                        editor.apply(recipe, using: scope.applyRecipe, appliedNotice: scope.recipeAppliedNotice)
                    }
                }
            } label: {
                HStack {
                    Text(editor.selectedRecipe?.name
                         ?? (editor.hasMissingSelection ? WatermarkRecipeError.notFound.message : L("Add from Recipe…")))
                        .font(Theme.Font.ui(13, .medium))
                        .lineLimit(1)
                    Spacer()
                    Chevron()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle(scale: 1))
            .disabled(editor.store.recipes.isEmpty)
            .accessibilityIdentifier("watermark.recipe.select")
            Text(scope.recipeScopeNote)
                .font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
            if editor.hasMissingSelection {
                Text(WatermarkRecipeError.notFound.message)
                    .font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("watermark.recipe.notFound")
            }
            if hasMissingMaterials {
                Text(L("Some watermark PNGs are missing"))
                    .font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("watermark.recipe.missing")
            }
            if editor.store.recipes.isEmpty {
                Text(L("No saved watermark recipes"))
                    .font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.dim)
            }
            TextField(L("Watermark Recipe Name"), text: $editor.name)
                .font(Theme.Font.ui(12, .medium))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("watermark.recipe.name")
            HStack(spacing: 8) {
                Button(L("Save as New Recipe")) {
                    editor.saveAsNew(placements: scope.recipePlacements, availableMarks: availableMarks)
                }
                if editor.selectedRecipe != nil {
                    Button(L("Update Recipe")) {
                        editor.update(placements: scope.recipePlacements, availableMarks: availableMarks)
                    }
                    Button(L("Rename Recipe")) { editor.beginRename() }
                }
            }
            .font(Theme.Font.ui(12, .semibold))
            .buttonStyle(PressStyle(scale: 1))
            if let error = editor.store.error {
                Text(error.message).font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("watermark.recipe.error")
            }
            if let notice = editor.notice {
                Text(notice).font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("watermark.recipe.notice")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .onAppear { editor.reconcile() }
        .onChange(of: editor.store.recipes) { _, _ in editor.reconcile() }
        .sheet(isPresented: $editor.renaming) { renameSheet }
        .accessibilityIdentifier("watermark.recipe.controls")
    }

    private var hasMissingMaterials: Bool {
        let selectedRecipeIsMissing = editor.selectedRecipe?.placements.contains {
            !availableMarks.contains($0.mark)
        } ?? false
        return selectedRecipeIsMissing || scope.placements.contains { !availableMarks.contains($0.mark) }
    }

    private var renameSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Rename Watermark Recipe")).font(Theme.Font.sheetTitle).foregroundStyle(Theme.text)
            TextField(L("Watermark Recipe Name"), text: $editor.renameDraft)
                .font(Theme.Font.ui(12, .medium))
                .focused($renameFocused)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("watermark.recipe.rename.name")
            if let renameError = editor.renameError {
                Text(renameError).font(Theme.Font.ui(12)).foregroundStyle(Theme.danger)
                    .accessibilityIdentifier("watermark.recipe.rename.error")
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { editor.renaming = false }
                Button(L("Save")) { editor.commitRename() }
                    .accessibilityIdentifier("watermark.recipe.rename.save")
            }
            .font(Theme.Font.ui(12, .semibold))
        }
        .padding(20)
        .frame(width: 360)
        .background(Theme.background)
        .onAppear { renameFocused = true }
    }
}
