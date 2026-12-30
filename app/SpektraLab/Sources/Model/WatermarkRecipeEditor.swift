import Foundation
import Observation

@MainActor
@Observable
final class WatermarkRecipeEditor {
    let store: WatermarkRecipeStore
    var selectedRecipeID: UUID?
    var name: String
    var renameDraft = ""
    var renameError: String?
    var renaming = false
    var notice: String?

    init(store: WatermarkRecipeStore, selectedRecipeID: UUID?) {
        self.store = store
        self.selectedRecipeID = selectedRecipeID
        name = selectedRecipeID.flatMap { store.recipe($0)?.name } ?? ""
    }

    var selectedRecipe: WatermarkRecipe? {
        selectedRecipeID.flatMap { store.recipe($0) }
    }

    var hasMissingSelection: Bool {
        selectedRecipeID != nil && selectedRecipe == nil
    }

    @discardableResult
    func selectRecipeID(_ id: UUID?) -> Bool {
        guard selectedRecipeID != id else { return false }
        selectedRecipeID = id
        name = id.flatMap { store.recipe($0)?.name } ?? ""
        notice = nil
        return true
    }

    @discardableResult
    func apply(_ recipe: WatermarkRecipe,
               using applyRecipe: (WatermarkRecipe) -> WatermarkRecipeApplicationResult,
               appliedNotice: String) -> Bool {
        store.clearProblem()
        notice = nil
        switch applyRecipe(recipe) {
        case .applied:
            selectedRecipeID = recipe.id
            name = recipe.name
            notice = appliedNotice
            return true
        case .refused(let reason):
            notice = reason.message
            return false
        }
    }

    @discardableResult
    func saveAsNew(placements: [WatermarkPlacement], availableMarks: Set<UUID>?) -> WatermarkRecipe? {
        notice = nil
        guard let saved = store.add(name: name, placements: placements, availableMarks: availableMarks) else { return nil }
        selectedRecipeID = saved.id
        name = saved.name
        notice = L("Watermark recipe saved.")
        return saved
    }

    @discardableResult
    func update(placements: [WatermarkPlacement], availableMarks: Set<UUID>?) -> Bool {
        guard let id = selectedRecipeID else {
            store.clearProblem()
            return false
        }
        notice = nil
        guard store.update(id, placements: placements, availableMarks: availableMarks) else { return false }
        name = store.recipe(id)?.name ?? name
        notice = L("Watermark recipe updated.")
        return true
    }

    func beginRename() {
        guard let recipe = selectedRecipe else {
            renameError = WatermarkRecipeError.notFound.message
            renaming = true
            return
        }
        renameDraft = recipe.name
        renameError = nil
        renaming = true
    }

    @discardableResult
    func commitRename() -> Bool {
        guard let id = selectedRecipeID else {
            renameError = WatermarkRecipeError.notFound.message
            return false
        }
        store.clearProblem()
        guard store.rename(id, to: renameDraft), let renamed = store.recipe(id) else {
            renameError = store.error?.message ?? WatermarkRecipeError.emptyName.message
            return false
        }
        name = renamed.name
        renameError = nil
        renaming = false
        notice = L("Watermark recipe renamed without changing its watermark settings.")
        return true
    }

    func reconcile() {
        guard let id = selectedRecipeID else { return }
        guard let recipe = store.recipe(id) else {
            name = ""
            notice = nil
            if renaming {
                renaming = false
                renameError = WatermarkRecipeError.notFound.message
            }
            return
        }
        if !renaming { name = recipe.name }
    }
}
