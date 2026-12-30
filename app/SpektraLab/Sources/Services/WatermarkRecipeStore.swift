//  WatermarkRecipeStore.swift — durable, independent export watermark recipes.
//
//  Recipes are deliberately stored apart from WatermarkStore's fixed bare index and from edits.
//  A later or damaged entry is held verbatim so one bad recipe never erases the whole library.

import Foundation
import Observation

enum WatermarkRecipeAvailability: Equatable, Sendable {
    case available(WatermarkRecipe)
    case deleted
    case unreadable
}

enum WatermarkRecipeError: Equatable, Sendable {
    case emptyName, duplicateName, incompletePlacements, missingMaterials, notFound
    case notWritable, writeFailed, unreadable, newerVersion

    var message: String {
        switch self {
        case .emptyName: return L("Enter a watermark recipe name")
        case .duplicateName: return L("A watermark recipe with this name already exists")
        case .incompletePlacements: return L("Choose a PNG watermark before saving a recipe")
        case .missingMaterials: return L("Some watermark PNGs are missing")
        case .notFound: return L("This watermark recipe no longer exists")
        case .notWritable, .writeFailed: return L("Watermark recipes could not be saved")
        case .unreadable: return L("Watermark recipes could not be read")
        case .newerVersion: return L("Watermark recipes were saved by a newer SpektraLab")
        }
    }
}

@MainActor
@Observable
final class WatermarkRecipeStore {
    static let fileName = "watermark-recipes.json"
    static let version = 1

    private(set) var recipes: [WatermarkRecipe] = []
    private(set) var heldCount = 0
    private(set) var unreadableRecipeIDs: Set<UUID> = []
    private(set) var error: WatermarkRecipeError?

    var problem: String? { error?.message }

    @ObservationIgnored private let url: URL?
    @ObservationIgnored private var raw: [String: Any] = [:]
    @ObservationIgnored private var entries: [Entry] = []
    @ObservationIgnored private var writable = true
    @ObservationIgnored private var libraryError: WatermarkRecipeError?

    private enum Entry {
        case recipe(UUID, [String: Any])
        case held(Any)
    }

    init(url: URL?) {
        self.url = url
        load()
    }

    func recipe(_ id: WatermarkRecipe.ID) -> WatermarkRecipe? { recipes.first { $0.id == id } }

    func availability(of id: WatermarkRecipe.ID) -> WatermarkRecipeAvailability {
        if let recipe = recipe(id) { return .available(recipe) }
        if unreadableRecipeIDs.contains(id) || libraryError == .unreadable || libraryError == .newerVersion {
            return .unreadable
        }
        return .deleted
    }

    /// Adds a complete recipe only. Geometry templates cannot reach this method until a PNG has been selected.
    /// An existing name is refused rather than silently becoming a numbered second recipe.
    @discardableResult
    func add(name: String, placements: [WatermarkPlacement], availableMarks: Set<UUID>? = nil) -> WatermarkRecipe? {
        prepareForMutation()
        guard let clean = WatermarkRecipe.cleanName(name) else {
            setActionProblem(.emptyName)
            return nil
        }
        guard !taken(clean) else {
            setActionProblem(.duplicateName)
            return nil
        }
        guard let recipe = WatermarkRecipe(name: clean, placements: placements) else {
            setActionProblem(.incompletePlacements)
            return nil
        }
        if let availableMarks, !placements.allSatisfy({ availableMarks.contains($0.mark) }) {
            setActionProblem(.missingMaterials)
            return nil
        }
        return commit(recipes + [recipe]) ? recipe : nil
    }

    @discardableResult
    func update(_ id: WatermarkRecipe.ID, placements: [WatermarkPlacement], availableMarks: Set<UUID>? = nil) -> Bool {
        prepareForMutation()
        guard let i = recipes.firstIndex(where: { $0.id == id }) else {
            setActionProblem(.notFound)
            return false
        }
        guard WatermarkRecipe.isComplete(placements),
              let replacement = WatermarkRecipe(id: id, name: recipes[i].name, placements: placements) else {
            setActionProblem(.incompletePlacements)
            return false
        }
        if let availableMarks, !placements.allSatisfy({ availableMarks.contains($0.mark) }) {
            setActionProblem(.missingMaterials)
            return false
        }
        var next = recipes
        next[i] = replacement
        return commit(next)
    }

    @discardableResult
    func rename(_ id: WatermarkRecipe.ID, to name: String) -> Bool {
        prepareForMutation()
        guard let i = recipes.firstIndex(where: { $0.id == id }) else {
            setActionProblem(.notFound)
            return false
        }
        guard let clean = WatermarkRecipe.cleanName(name) else {
            setActionProblem(.emptyName)
            return false
        }
        guard !taken(clean, excluding: id) else {
            setActionProblem(.duplicateName)
            return false
        }
        var next = recipes
        guard let replacement = WatermarkRecipe(id: id, name: clean, placements: next[i].placements) else {
            setActionProblem(.incompletePlacements)
            return false
        }
        next[i] = replacement
        return commit(next)
    }

    @discardableResult
    func remove(_ id: WatermarkRecipe.ID) -> Bool {
        prepareForMutation()
        guard recipes.contains(where: { $0.id == id }) else {
            setActionProblem(.notFound)
            return false
        }
        return commit(recipes.filter { $0.id != id })
    }

    func clearProblem() {
        if writable { clearActionProblem() } else if error == nil { setActionProblem(.notWritable) }
    }

    private func prepareForMutation() {
        if writable { clearActionProblem() } else if error == nil { setActionProblem(.notWritable) }
    }

    private func clearActionProblem() {
        error = libraryError
    }

    private func setActionProblem(_ problem: WatermarkRecipeError) {
        error = libraryError ?? problem
    }

    private func setLibraryProblem(_ problem: WatermarkRecipeError) {
        libraryError = problem
        error = problem
    }

    private func taken(_ name: String, excluding id: UUID? = nil) -> Bool {
        recipes.contains { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    private func load() {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url),
              let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            unreadable(url)
            return
        }
        guard let version = top["version"] as? Int, version <= Self.version,
              let list = top["recipes"] as? [Any] else {
            if (top["version"] as? Int ?? 0) > Self.version {
                writable = false
                setLibraryProblem(.newerVersion)
            } else {
                unreadable(url)
            }
            return
        }
        raw = top
        raw["recipes"] = nil
        var seen = Set<UUID>()
        for item in list {
            if let object = item as? [String: Any],
               let bytes = try? JSONSerialization.data(withJSONObject: object),
               let recipe = try? JSONDecoder().decode(WatermarkRecipe.self, from: bytes),
               seen.insert(recipe.id).inserted {
                recipes.append(recipe)
                entries.append(.recipe(recipe.id, object))
            } else {
                if let object = item as? [String: Any],
                   let word = object["id"] as? String,
                   let id = UUID(uuidString: word) {
                    unreadableRecipeIDs.insert(id)
                }
                entries.append(.held(item)); heldCount += 1
            }
        }
    }

    private func unreadable(_ url: URL) {
        if KeptFileAside.setAside(url, error: CocoaError(.fileReadCorruptFile)) == nil {
            writable = false
        }
        setLibraryProblem(.unreadable)
    }

    private func commit(_ next: [WatermarkRecipe]) -> Bool {
        guard writable else {
            if error == nil { setActionProblem(.notWritable) }
            return false
        }
        guard next.allSatisfy({ WatermarkRecipe.isComplete($0.placements) }) else {
            setActionProblem(.incompletePlacements)
            return false
        }
        guard let url else {
            recipes = next
            clearActionProblem()
            return true
        }
        do {
            func object(_ recipe: WatermarkRecipe) throws -> [String: Any] {
                try JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe)) as? [String: Any] ?? [:]
            }
            var previous: [UUID: [String: Any]] = [:]
            for case .recipe(let id, let value) in entries { previous[id] = value }
            var fresh = try next.map { ($0.id, Self.merged(previous[$0.id] ?? [:], try object($0))) }
            var written: [Entry] = []
            for entry in entries {
                switch entry {
                case .held: written.append(entry)
                case .recipe:
                    if !fresh.isEmpty { let pair = fresh.removeFirst(); written.append(.recipe(pair.0, pair.1)) }
                }
            }
            written += fresh.map { .recipe($0.0, $0.1) }
            var document = raw
            document["version"] = Self.version
            document["recipes"] = written.map { entry -> Any in
                switch entry {
                case .recipe(_, let value): value
                case .held(let value): value
                }
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .prettyPrinted]).write(to: url, options: .atomic)
            recipes = next
            entries = written
            heldCount = written.filter { if case .held = $0 { true } else { false } }.count
            unreadableRecipeIDs = Set(written.compactMap { entry in
                guard case .held(let value) = entry, let object = value as? [String: Any],
                      let word = object["id"] as? String else { return nil }
                return UUID(uuidString: word)
            })
            clearActionProblem()
            return true
        } catch {
            setActionProblem(.writeFailed)
            return false
        }
    }

    /// Keeps keys this build does not own when a known recipe is edited.
    private static func merged(_ old: [String: Any], _ new: [String: Any]) -> [String: Any] {
        var value = old
        for (key, next) in new {
            if let prior = old[key] as? [String: Any], let nested = next as? [String: Any] {
                value[key] = merged(prior, nested)
            } else {
                value[key] = next
            }
        }
        return value
    }
}
