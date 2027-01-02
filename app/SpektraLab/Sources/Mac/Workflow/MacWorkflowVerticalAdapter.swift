//  MacWorkflowVerticalAdapter.swift — the Mac app's real adapter for batch two's minimal workflow.

import Foundation

@MainActor
final class MacWorkflowVerticalAdapter: WorkflowVerticalAdapter {
    enum Error: Swift.Error, Equatable, LocalizedError {
        case invalidReference
        case sourceChanged
        case unavailablePhotos([String])
        case presetMissing
        case batchReviewFailed(String)
        case recipeMissing
        case recipeNotFileDestination
        case exportRefused

        var errorDescription: String? {
            switch self {
            case .invalidReference: L(shown: "The workflow photo reference could not be read.")
            case .sourceChanged: L(shown: "Open the project's library source and try again.")
            case .unavailablePhotos(let names): L(shown: "Some workflow photographs are unavailable: \(names.joined(separator: ", "))")
            case .presetMissing: L(shown: "The approved edit combination is no longer available.")
            case .batchReviewFailed(let reason): reason
            case .recipeMissing: L(shown: "The approved export recipe is no longer available.")
            case .recipeNotFileDestination: L(shown: "Choose an export recipe that saves to files.")
            case .exportRefused: L(shown: "Export is busy or the selected photographs cannot be exported.")
            }
        }
    }

    private struct PhotoReference: Codable, Equatable {
        var source: UUID
        var image: String
        var variant: String?
    }

    private weak var model: AppServices?

    init(model: AppServices) { self.model = model }

    static func snapshot(_ row: MacImage) throws -> WorkflowPhotoSnapshot {
        let reference = PhotoReference(source: row.id.source, image: row.id.image, variant: row.id.variant)
        let data = try JSONEncoder().encode(reference)
        var metadata = [
            "fileName": row.fileName,
            "path": row.url.path,
            "rating": String(row.rating)
        ]
        if let captured = row.capturedLocal { metadata["capturedLocal"] = captured }
        if let camera = row.cameraModel { metadata["cameraModel"] = camera }
        if let color = row.colorLabel { metadata["colorLabel"] = String(color.rawValue) }
        metadata["parentFolder"] = row.url.deletingLastPathComponent().lastPathComponent
        let stem = row.url.deletingPathExtension().lastPathComponent
        if let prefix = stem.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " }).first, !prefix.isEmpty {
            metadata["productCode"] = String(prefix)
        }
        return WorkflowPhotoSnapshot(reference: data.base64EncodedString(),
                                     sourceFingerprint: row.url.standardizedFileURL.path + "#" + (row.id.variant ?? "primary"),
                                     capturedAt: row.captureDate, metadata: metadata)
    }

    func rows(photoReferences: [String]) throws -> [MacImage] {
        guard let model else { throw Error.sourceChanged }
        let available = Dictionary(model.macLibrary.images.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rows: [MacImage] = []
        var missing: [String] = []
        for encoded in photoReferences {
            guard let data = Data(base64Encoded: encoded),
                  let reference = try? JSONDecoder().decode(PhotoReference.self, from: data) else {
                throw Error.invalidReference
            }
            let id = MacImage.ID(source: reference.source, image: reference.image, variant: reference.variant)
            if let row = available[id], !row.isOffline, !row.isRemoved, !row.isTrashed { rows.append(row) }
            else { missing.append(reference.image) }
        }
        guard missing.isEmpty else { throw Error.unavailablePhotos(missing) }
        guard rows.count == photoReferences.count else { throw Error.sourceChanged }
        return rows
    }

    func combinationSnapshot(presetID: UUID) throws -> Data {
        guard let model, let preset = model.presets.presets.first(where: { $0.id == presetID }) else { throw Error.presetMissing }
        return try JSONEncoder().encode(preset)
    }

    func exportRecipeSnapshot(recipeID: UUID) throws -> Data {
        guard let model, let recipe = model.recipes.recipe(recipeID) else { throw Error.recipeMissing }
        guard recipe.destination == .files else { throw Error.recipeNotFileDestination }
        return try JSONEncoder().encode(recipe)
    }

    func applyCombination(photoReferences: [String], snapshot: Data) async throws {
        guard let model else { throw Error.sourceChanged }
        let rows = try rows(photoReferences: photoReferences)
        let preset = try JSONDecoder().decode(LookPreset.self, from: snapshot)
        if rows.count == 1 {
            let resolved = preset.batchClip(selected: preset.applicableClip.groups)
            guard !resolved.loading, !resolved.clip.groups.isEmpty, resolved.clip.missingMaterialsLine == nil else {
                throw Error.batchReviewFailed(resolved.clip.missingMaterialsLine ?? "The combination is not ready")
            }
            let frames = try await model.macLibrary.frames(forRows: rows)
            guard let frame = frames[rows[0].id] else { throw Error.unavailablePhotos([rows[0].fileName]) }
            MacLibraryActions.shared.pasteCombination(resolved.clip, frames: [frame], model: model)
            return
        }
        let selection = BatchEditSelection(rows: rows, revision: model.macLibrary.sourceRevision)
        let batch = LibraryBatch(selection: selection,
                                 operation: .combination(preset, preset.applicableClip.groups))
        let plan = batch.review(model)
        guard plan.ready, plan.skipped.isEmpty, plan.eligible.count == rows.count else {
            throw Error.batchReviewFailed(plan.problem ?? plan.skipped.joined(separator: "\n"))
        }
        try await batch.apply(plan, model: model)
    }

    private static func uncancellableDelay() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { continuation.resume() }
        }
    }

    func export(photoReferences: [String], recipeSnapshot: Data, folder: URL) async throws -> WorkflowDeliveryResult {
        guard let model else { throw Error.sourceChanged }
        let rows = try rows(photoReferences: photoReferences)
        let recipe = try JSONDecoder().decode(ExportRecipe.self, from: recipeSnapshot)
        guard recipe.destination == .files else { throw Error.recipeNotFileDestination }
        let frameMap = try await model.macLibrary.frames(forRows: rows)
        let frames = rows.compactMap { frameMap[$0.id] }
        let missing = rows.filter { frameMap[$0.id] == nil }.map(\.fileName)
        guard missing.isEmpty, frames.count == rows.count else { throw Error.unavailablePhotos(missing) }

        let run = MacExportRun.shared
        guard !run.isRunning else { throw Error.exportRefused }
        if run.isFinished { run.reset() }
        guard run.start(frames, recipe: recipe, folder: folder, exporter: model.exporter,
                        pictureIDs: Set(rows.map(\.id))) else { throw Error.exportRefused }
        do {
            try await withTaskCancellationHandler {
                while run.isRunning {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(25))
                }
            } onCancel: {
                Task { @MainActor in run.stop() }
            }
        } catch is CancellationError {
            // A cancelled task cannot use Task.sleep for this wait: it would throw immediately.
            while run.isRunning { await Self.uncancellableDelay() }
            throw CancellationError()
        }
        let files = run.lines.compactMap { line -> String? in
            if case .saved(let url) = line.state { return url.path }
            return nil
        }
        let failures = run.lines.compactMap { line -> String? in
            line.problem.map { "\(line.name): \($0)" } ?? (line.state == .stopped ? "\(line.name): stopped" : nil)
        }
        return WorkflowDeliveryResult(outputSnapshot: recipeSnapshot, files: files, failures: failures)
    }
}
