import Foundation

enum ExportWatermarkAssociation {
    @MainActor
    static func batchPlan(for exportRecipe: ExportRecipe, explicit: ExportWatermarkPlan?,
                          availability: (UUID) -> WatermarkRecipeAvailability) -> ExportWatermarkPlan? {
        if let explicit { return explicit }
        guard let id = exportRecipe.watermarkRecipeID else { return nil }
        var plan = ExportWatermarkPlan(mode: .append, recipeID: id)
        switch availability(id) {
        case .available(let recipe):
            _ = plan.apply(recipe, to: nil)
        case .deleted:
            plan.recipeStatus = .deleted
        case .unreadable:
            plan.recipeStatus = .unreadable
        }
        return plan
    }

    @MainActor
    static func status(of id: UUID, in store: WatermarkRecipeStore) -> ExportWatermarkRecipeStatus {
        switch store.availability(of: id) {
        case .available: return .available
        case .deleted: return .deleted
        case .unreadable: return .unreadable
        }
    }

    static func diagnostics(recipeID: UUID?, status: ExportWatermarkRecipeStatus?,
                            placements: [WatermarkPlacement], availableMarks: Set<UUID>,
                            markName: (UUID) -> String?) -> [ExportWatermarkDiagnostic] {
        var result: [ExportWatermarkDiagnostic]
        switch status {
        case .deleted?: return [.deletedRecipe]
        case .unreadable?: return [.unreadableRecipe]
        case .available?, nil: result = []
        }
        let enabled = WatermarkRecipe.finished(placements).filter { $0.on && $0.opacity > 0 }
        let missing = unique(enabled.filter { !availableMarks.contains($0.mark) }.map(\.mark))
        let available = enabled.filter { availableMarks.contains($0.mark) }
        if !enabled.isEmpty, available.isEmpty { result.append(.noAvailableMaterials) }
        result += missing.map { .missingMaterial($0) }
        _ = recipeID
        return result
    }

    private static func unique(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }
    }
}
