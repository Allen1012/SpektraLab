//  WatermarkRecipeStore.swift — durable, independent export watermark recipes.
//
//  Recipes are deliberately stored apart from WatermarkStore's fixed bare index and from edits.
//  A later or damaged entry is held verbatim so one bad recipe never erases the whole library.

import Foundation
import Observation

@MainActor
@Observable
final class WatermarkRecipeStore {
    static let fileName = "watermark-recipes.json"
    static let version = 1

    private(set) var recipes: [WatermarkRecipe] = []
    private(set) var heldCount = 0
    private(set) var problem: String?

    @ObservationIgnored private let url: URL?
    @ObservationIgnored private var raw: [String: Any] = [:]
    @ObservationIgnored private var entries: [Entry] = []
    @ObservationIgnored private var writable = true

    private enum Entry {
        case recipe(UUID, [String: Any])
        case held(Any)
    }

    init(url: URL?) {
        self.url = url
        load()
    }

    func recipe(_ id: WatermarkRecipe.ID) -> WatermarkRecipe? { recipes.first { $0.id == id } }

    /// Adds a complete recipe only. Geometry templates cannot reach this method until a PNG has been selected.
    @discardableResult
    func add(name: String, placements: [WatermarkPlacement]) -> WatermarkRecipe? {
        guard let recipe = WatermarkRecipe(name: uniqueName(name), placements: placements) else { return nil }
        return commit(recipes + [recipe]) ? recipe : nil
    }

    @discardableResult
    func update(_ id: WatermarkRecipe.ID, placements: [WatermarkPlacement]) -> Bool {
        guard let i = recipes.firstIndex(where: { $0.id == id }),
              let replacement = WatermarkRecipe(id: id, name: recipes[i].name, placements: placements) else { return false }
        var next = recipes
        next[i] = replacement
        return commit(next)
    }

    @discardableResult
    func rename(_ id: WatermarkRecipe.ID, to name: String) -> Bool {
        guard let i = recipes.firstIndex(where: { $0.id == id }),
              let clean = WatermarkRecipe.cleanName(name) else { return false }
        var next = recipes
        guard let replacement = WatermarkRecipe(id: id, name: uniqueName(clean, excluding: id), placements: next[i].placements) else { return false }
        next[i] = replacement
        return commit(next)
    }

    @discardableResult
    func remove(_ id: WatermarkRecipe.ID) -> Bool {
        guard recipes.contains(where: { $0.id == id }) else { return false }
        return commit(recipes.filter { $0.id != id })
    }

    private func uniqueName(_ proposed: String, excluding id: UUID? = nil) -> String {
        let clean = WatermarkRecipe.cleanName(proposed) ?? L("Watermark")
        let taken = Set(recipes.filter { $0.id != id }.map { $0.name.lowercased() })
        guard taken.contains(clean.lowercased()) else { return clean }
        for suffix in 2...999 {
            let candidate = String(clean.prefix(max(1, 80 - " \(suffix)".count))) + " \(suffix)"
            if !taken.contains(candidate.lowercased()) { return candidate }
        }
        return clean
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
                problem = L("Watermark recipes were saved by a newer SpektraLab")
            } else {
                unreadable(url)
            }
            return
        }
        raw = top
        raw["recipes"] = nil
        var seen = Set<UUID>()
        for item in list {
            guard let object = item as? [String: Any],
                  let bytes = try? JSONSerialization.data(withJSONObject: object),
                  let recipe = try? JSONDecoder().decode(WatermarkRecipe.self, from: bytes),
                  seen.insert(recipe.id).inserted else {
                entries.append(.held(item)); heldCount += 1
                continue
            }
            recipes.append(recipe)
            entries.append(.recipe(recipe.id, object))
        }
    }

    private func unreadable(_ url: URL) {
        if KeptFileAside.setAside(url, error: CocoaError(.fileReadCorruptFile)) == nil {
            writable = false
        }
        problem = L("Watermark recipes could not be read")
    }

    private func commit(_ next: [WatermarkRecipe]) -> Bool {
        guard writable else { return false }
        guard next.allSatisfy({ WatermarkRecipe.isComplete($0.placements) }) else { return false }
        guard let url else { recipes = next; return true }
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
            problem = nil
            return true
        } catch {
            problem = L("Watermark recipes could not be saved")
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
