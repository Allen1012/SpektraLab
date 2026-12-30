//  WatermarkRecipe.swift — reusable watermark recipes and a frozen export batch plan.
//
//  A recipe is not an edit: it names one to four finished-picture placements that can be
//  reused in original-picture editing and export batches. `ExportWatermarkPlan` is the
//  separate, value-semantic snapshot that an ExportService batch owns. Keeping those concepts
//  apart prevents an export-page choice from changing `FrameEdit.watermarks` or a running batch
//  from reading mutable storage.

import Foundation

/// How export-only marks coexist with marks already saved on the photograph.
enum ExportWatermarkApplyMode: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case off, append, replace

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: L("Off")
        case .append: L("Add to original")
        case .replace: L("Replace original")
        }
    }
}

/// A named, reusable list of finished-picture watermark placements for editing or export.
struct WatermarkRecipe: Codable, Equatable, Hashable, Sendable, Identifiable {
    static let currentVersion = 1

    enum CodingKeys: String, CodingKey {
        case id, name, version, placements
    }

    var id: UUID
    var name: String
    var version: Int
    /// Bottom to top. A recipe never owns PNG bytes; `mark` points into `WatermarkStore`.
    var placements: [WatermarkPlacement]

    init?(id: UUID = UUID(), name: String, placements: [WatermarkPlacement], version: Int = currentVersion) {
        let clean = Self.cleanName(name)
        guard let clean, version <= Self.currentVersion, Self.isComplete(placements) else { return nil }
        self.id = id
        self.name = clean
        self.version = version
        self.placements = Self.finished(placements)
    }

    /// A full recipe has one through four enabled finished-picture placements. A missing PNG is
    /// intentionally not invalid here: the reference must survive so the person can repair it later.
    static func isComplete(_ placements: [WatermarkPlacement]) -> Bool {
        (1...WatermarkGeometry.maxPerFrame).contains(placements.count)
            && placements.allSatisfy { $0.stage == .full && $0.on && $0.opacity > 0 }
    }

    static func finished(_ placements: [WatermarkPlacement]) -> [WatermarkPlacement] {
        Array(placements.prefix(WatermarkGeometry.maxPerFrame)).map {
            var p = $0
            p.stage = .full
            return p
        }
    }

    static func cleanName(_ value: String) -> String? {
        let oneLine = value.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oneLine.isEmpty else { return nil }
        return String(oneLine.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        guard version <= Self.currentVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "a newer watermark recipe")
        }
        let id = try c.decode(UUID.self, forKey: .id)
        let name = try c.decode(String.self, forKey: .name)
        let placements = try c.decode([WatermarkPlacement].self, forKey: .placements)
        guard let value = Self.init(id: id, name: name, placements: placements, version: version) else {
            throw DecodingError.dataCorruptedError(forKey: .placements, in: c, debugDescription: "an incomplete watermark recipe")
        }
        self = value
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(Self.currentVersion, forKey: .version)
        try c.encode(Self.finished(placements), forKey: .placements)
    }
}

enum WatermarkRecipeApplicationError: Error, Equatable, Sendable {
    case layerLimit, incomplete, unavailable

    var message: String {
        switch self {
        case .layerLimit: return L("A photo holds at most 4 watermarks.")
        case .incomplete: return L("Choose a PNG watermark before saving a recipe")
        case .unavailable: return L("Watermarks can't be edited on this picture.")
        }
    }
}

enum WatermarkRecipeApplicationResult: Equatable, Sendable {
    case applied([WatermarkPlacement])
    case refused(WatermarkRecipeApplicationError)
}

extension WatermarkRecipe {
    func instantiatedPlacements() -> [WatermarkPlacement] {
        placements.map { placement in
            var next = placement
            next.id = UUID()
            next.stage = .full
            return next
        }
    }

    func applying(to current: [WatermarkPlacement], preservingBase: Bool) -> WatermarkRecipeApplicationResult {
        guard Self.isComplete(placements) else { return .refused(.incomplete) }
        let kept = preservingBase ? current.filter { $0.stage == .base } : []
        let next = kept + instantiatedPlacements()
        guard next.count <= WatermarkGeometry.maxPerFrame else { return .refused(.layerLimit) }
        return .applied(next)
    }
}

/// A non-persisted geometry starter. It becomes a recipe only after a PNG is selected.
enum WatermarkGeometryTemplate: String, CaseIterable, Hashable, Sendable, Identifiable {
    case topLeft, topRight, bottomRight, bottomLeftWhite, centreProof

    var id: String { rawValue }

    var title: String {
        switch self {
        case .topLeft: L("Top Left")
        case .topRight: L("Top Right")
        case .bottomRight: L("Bottom Right")
        case .bottomLeftWhite: L("Bottom Left White")
        case .centreProof: L("Center Proof")
        }
    }

    /// Makes a complete placement only once the caller supplies a PNG identifier.
    func placement(mark: UUID, aspect: Double = 1) -> WatermarkPlacement {
        let canvas = CGSize(width: 1_000, height: 1_000)
        let size: Double
        let opacity: Double
        let rotation: Double
        let fill: String?
        let center: CGPoint
        switch self {
        case .topLeft:
            size = 0.22; opacity = 0.90; rotation = 0; fill = nil
            center = CGPoint(x: 40 + size * 500, y: 40 + size / max(aspect, 0.01) * 500)
        case .topRight:
            size = 0.22; opacity = 0.90; rotation = 0; fill = nil
            center = CGPoint(x: 1_000 - 40 - size * 500, y: 40 + size / max(aspect, 0.01) * 500)
        case .bottomRight:
            size = 0.22; opacity = 0.90; rotation = 0; fill = nil
            center = CGPoint(x: 1_000 - 40 - size * 500, y: 1_000 - 40 - size / max(aspect, 0.01) * 500)
        case .bottomLeftWhite:
            size = 0.22; opacity = 0.88; rotation = 0; fill = "#FFFFFF"
            center = CGPoint(x: 40 + size * 500, y: 1_000 - 40 - size / max(aspect, 0.01) * 500)
        case .centreProof:
            size = 0.45; opacity = 0.25; rotation = -30 * .pi / 180; fill = "#FFFFFF"
            center = CGPoint(x: 500, y: 500)
        }
        let initial = WatermarkPlacement(mark: mark, dx: 0, dy: 0, size: size, rotation: rotation, opacity: opacity, fill: fill)
        return WatermarkGeometry.settled(WatermarkGeometry.placement(initial, centeredAt: center, canvas: canvas), canvas: canvas, aspect: aspect)
    }
}

enum ExportWatermarkOverride: Equatable, Hashable, Sendable {
    case followRecipe
    case custom([WatermarkPlacement])
    case disabled
}

enum ExportWatermarkRecipeStatus: Equatable, Hashable, Sendable {
    case available, deleted, unreadable
}

enum ExportWatermarkDiagnostic: Equatable, Hashable, Sendable {
    case missingMaterial(UUID)
    case noAvailableMaterials
    case layerLimit(Int)
    case deletedRecipe
    case unreadableRecipe

    func message(markName: (UUID) -> String? = { _ in nil }) -> String {
        switch self {
        case .missingMaterial(let id):
            return L("Missing watermark PNG: \(markName(id) ?? id.uuidString)")
        case .noAvailableMaterials:
            return L("No watermark materials are available")
        case .layerLimit(let count):
            return L("\(count) watermark layers exceed the four-layer limit and will not be exported.")
        case .deletedRecipe:
            return L("The default watermark recipe was deleted")
        case .unreadableRecipe:
            return L("The default watermark recipe is unreadable")
        }
    }
}

/// The export page's value-semantic state. `snapshot()` is deliberately explicit at the batch boundary.
struct ExportWatermarkPlan: Equatable, Hashable, Sendable {
    var mode: ExportWatermarkApplyMode = .off
    var recipeID: WatermarkRecipe.ID?
    var recipeStatus: ExportWatermarkRecipeStatus? = nil
    var batchPlacements: [WatermarkPlacement] = []
    var overrides: [UUID: ExportWatermarkOverride] = [:]
    var customRecipeIDs: [UUID: WatermarkRecipe.ID] = [:]
    var customRecipeStatuses: [WatermarkRecipe.ID: ExportWatermarkRecipeStatus] = [:]
    var availableMarkIDs: Set<UUID>? = nil

    func snapshot(availableMarks: Set<UUID>? = nil) -> ExportWatermarkPlan {
        var value = self
        value.batchPlacements = WatermarkRecipe.finished(batchPlacements)
        value.overrides = overrides.mapValues { entry in
            switch entry {
            case .followRecipe, .disabled: return entry
            case .custom(let placements): return .custom(WatermarkRecipe.finished(placements))
            }
        }
        value.customRecipeIDs = value.customRecipeIDs.filter { frameID, _ in
            if case .custom = value.overrides[frameID] { return true }
            return false
        }
        if let availableMarks { value.availableMarkIDs = availableMarks }
        return value
    }

    func exportPlacements(for frameID: UUID) -> [WatermarkPlacement] {
        guard mode != .off else { return [] }
        let placements: [WatermarkPlacement]
        switch overrides[frameID] ?? .followRecipe {
        case .followRecipe:
            guard recipeStatus != .deleted, recipeStatus != .unreadable else { return [] }
            placements = batchPlacements
        case .custom(let custom): placements = custom
        case .disabled: placements = []
        }
        return WatermarkRecipe.finished(placements).filter { $0.on && $0.opacity > 0 }
    }

    func recipeID(for frameID: UUID) -> WatermarkRecipe.ID? {
        if case .custom = overrides[frameID] { return customRecipeIDs[frameID] }
        return recipeID
    }

    func recipeStatus(for frameID: UUID) -> ExportWatermarkRecipeStatus? {
        if case .custom = overrides[frameID] {
            guard let id = customRecipeIDs[frameID] else { return nil }
            return customRecipeStatuses[id] ?? .available
        }
        return recipeStatus
    }
}

/// Whether the original base-watermark pass participates in this export.
enum ExportWatermarkSourcePolicy: Equatable, Sendable {
    case original, suppress
}

/// The one answer passed to previews and exports. `sourcePolicy` controls original base marks;
/// `allowsFullRenderCache` is false exactly where a replace export could otherwise reuse pixels with a base mark.
struct ResolvedExportWatermarks: Equatable, Sendable {
    var sourcePolicy: ExportWatermarkSourcePolicy
    var finishedMarks: [WatermarkPlacement]
    var exportFinishedMarks: [WatermarkPlacement] = []
    var allowsFullRenderCache: Bool
    var missingMarks: [UUID]
    var truncatedCount: Int
    var truncatedPlacements: [WatermarkPlacement] = []
    var diagnostics: [ExportWatermarkDiagnostic] = []
}

enum ExportWatermarkResolver {
    /// Resolves one frame without mutating its edit. `availableMarks` is supplied by the caller's material library;
    /// nil means availability is unknown and therefore preserves the placements for the renderer to resolve.
    static func resolve(plan: ExportWatermarkPlan?, frameID: UUID, edit: FrameEdit, isComposite: Bool,
                        availableMarks: Set<UUID>? = nil) -> ResolvedExportWatermarks {
        let originalFinished = WatermarkRules.finished(edit, isComposite: isComposite)
        let originalBase = WatermarkRules.base(edit, isComposite: isComposite)
        guard let plan, plan.mode != .off else {
            return .init(sourcePolicy: .original, finishedMarks: originalFinished,
                         allowsFullRenderCache: true, missingMarks: [], truncatedCount: 0)
        }

        let export = plan.exportPlacements(for: frameID)
        let available: ([WatermarkPlacement], [UUID])
        let original: ([WatermarkPlacement], [UUID])
        if let availableMarks {
            let originalMissing = (originalFinished + originalBase).filter { !availableMarks.contains($0.mark) }.map(\.mark)
            let originalUniqueMissing = Self.unique(originalMissing)
            original = (originalFinished.filter { availableMarks.contains($0.mark) }, originalUniqueMissing)
            let missing = Self.unique(export.filter { !availableMarks.contains($0.mark) }.map(\.mark))
            available = (export.filter { availableMarks.contains($0.mark) }, missing)
        } else {
            original = (originalFinished, [])
            available = (export, [])
        }

        let recipeDiagnostics: [ExportWatermarkDiagnostic]
        switch plan.recipeStatus(for: frameID) {
        case .deleted?: recipeDiagnostics = [.deletedRecipe]
        case .unreadable?: recipeDiagnostics = [.unreadableRecipe]
        case .available?, nil: recipeDiagnostics = []
        }
        let noAvailable: [ExportWatermarkDiagnostic]
        if !export.isEmpty, available.0.isEmpty, !available.1.isEmpty {
            noAvailable = [.noAvailableMaterials]
        } else {
            noAvailable = []
        }

        switch plan.mode {
        case .off:
            return .init(sourcePolicy: .original, finishedMarks: originalFinished,
                         allowsFullRenderCache: true, missingMarks: [], truncatedCount: 0)
        case .append:
            let joined = original.0 + available.0
            let result = Array(joined.prefix(WatermarkGeometry.maxPerFrame))
            let truncatedPlacements = Array(joined.dropFirst(result.count))
            let missing = Self.unique(original.1 + available.1)
            let truncated = max(0, joined.count - result.count)
            let originalCount = min(original.0.count, result.count)
            let limitedDiagnostics = truncated > 0 ? [ExportWatermarkDiagnostic.layerLimit(truncated)] : []
            let diagnostics = recipeDiagnostics + noAvailable + missing.map { .missingMaterial($0) } + limitedDiagnostics
            return .init(sourcePolicy: .original, finishedMarks: result,
                         exportFinishedMarks: Array(result.dropFirst(originalCount)), allowsFullRenderCache: true,
                         missingMarks: missing, truncatedCount: truncated,
                         truncatedPlacements: truncatedPlacements,
                         diagnostics: diagnostics)
        case .replace:
            let result = Array(available.0.prefix(WatermarkGeometry.maxPerFrame))
            let truncatedPlacements = Array(available.0.dropFirst(result.count))
            let truncated = max(0, available.0.count - result.count)
            let limitedDiagnostics = truncated > 0 ? [ExportWatermarkDiagnostic.layerLimit(truncated)] : []
            let diagnostics = recipeDiagnostics + noAvailable + available.1.map { .missingMaterial($0) } + limitedDiagnostics
            return .init(sourcePolicy: .suppress, finishedMarks: result,
                         exportFinishedMarks: result, allowsFullRenderCache: originalBase.isEmpty,
                         missingMarks: available.1, truncatedCount: truncated,
                         truncatedPlacements: truncatedPlacements,
                         diagnostics: diagnostics)
        }
    }

    private static func unique(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }
    }
}
