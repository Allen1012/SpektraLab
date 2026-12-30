import CoreGraphics
import Foundation

final class WatermarkPixelSnapshot: WatermarkPixels, @unchecked Sendable {
    private struct Key: Hashable {
        let id: UUID
        let width: Int
    }

    private let infos: [UUID: WatermarkMark]
    private let pngs: [UUID: Data]
    private let lock = NSLock()
    private var images: [Key: CGImage] = [:]
    private var order: [Key] = []
    private var heldBytes = 0

    init(marks: [WatermarkMark], pngs: [UUID: Data]) {
        let kept = marks.filter { pngs[$0.id] != nil }
        let infos = Dictionary(uniqueKeysWithValues: kept.map { ($0.id, $0) })
        self.infos = infos
        self.pngs = pngs.filter { infos[$0.key] != nil }
    }

    var availableIDs: Set<UUID> { Set(infos.keys) }

    func info(_ id: UUID) -> WatermarkMark? { infos[id] }

    func bitmap(_ id: UUID, width: Int?) -> CGImage? {
        guard let mark = infos[id], let png = pngs[id] else { return nil }
        let target = max(1, width ?? mark.w)
        let key = Key(id: id, width: target)
        lock.lock()
        if let cached = images[key] {
            order.removeAll { $0 == key }
            order.append(key)
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let full = WatermarkStore.decodeSRGB(png) else { return nil }
        let made = target == full.width ? full : WatermarkStore.resample(full, width: target)
        guard let image = made else { return nil }
        lock.lock()
        if let cached = images[key] {
            order.removeAll { $0 == key }
            order.append(key)
            lock.unlock()
            return cached
        }
        images[key] = image
        order.append(key)
        heldBytes += image.bytesPerRow * image.height
        while heldBytes > 64 * 1024 * 1024, order.count > 1 {
            let old = order.removeFirst()
            if let gone = images.removeValue(forKey: old) { heldBytes -= gone.bytesPerRow * gone.height }
        }
        lock.unlock()
        return image
    }
}

extension WatermarkStore {
    @MainActor
    func pixelSnapshot(for ids: Set<UUID>) -> WatermarkPixelSnapshot {
        let selected = marks.filter { ids.contains($0.id) }
        var pngs: [UUID: Data] = [:]
        for mark in selected {
            if let data = try? Data(contentsOf: fileURL(mark.id)) { pngs[mark.id] = data }
        }
        return WatermarkPixelSnapshot(marks: selected, pngs: pngs)
    }
}
