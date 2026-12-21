import CoreGraphics
import Foundation
import Observation

/// Decoded pictures kept in memory up to a limit, decoded off the main thread at about the size they are drawn.
/// Sizes are rounded up to steps of 256 px, so a zoom slider doesn't make an entry for every width.
/// Safe from any thread.
public final class PictureCache: @unchecked Sendable {
    public static let shared = PictureCache()
    public static let sizeStep = 256

    private let cache = NSCache<NSString, Entry>()
    private let evictions = Evictions()
    private let lock = NSLock()
    /// Every cache key made for a picture, by its base id, so forget can reach them all: NSCache can't list its keys.
    /// Each names the entry it was made for, so a key is let go when NSCache evicts that entry, not a newer one.
    private var keys: [String: [String: ObjectIdentifier]] = [:]
    /// The base id and key each cached entry was made under, to find them when it's evicted.
    private var owners: [ObjectIdentifier: (baseID: String, key: String)] = [:]
    /// Decodes under way, by cache key, so a picture asked for again while decoding is decoded once.
    private var loading: [String: Loading] = [:]
    private var nextToken = 0

    /// `memoryLimit` in bytes of decoded pixels: 256 MB holds about 250 covers at 720 px.
    public init(memoryLimit: Int = 256 << 20) {
        cache.totalCostLimit = memoryLimit
        cache.delegate = evictions
    }

    public static func step(_ pixels: Int) -> Int {
        max(sizeStep, (pixels + sizeStep - 1) / sizeStep * sizeStep)
    }

    /// The picture when it's decoded already, at once: a cell scrolling back into view draws it on its first frame.
    public func cached(_ source: PictureSource, _ target: PictureTarget) -> CGImage? {
        cache.object(forKey: key(source.id, target.stepped) as NSString)?.image
    }

    public func cached(_ source: PictureSource, maxPixels: Int) -> CGImage? { cached(source, .longSide(maxPixels)) }

    /// The picture, decoded off the main thread when it isn't cached. Nil when it can't be read. Asked for again while
    /// it decodes, the same decode is shared. A picture forgotten while it decodes isn't cached.
    public func image(_ source: PictureSource, _ target: PictureTarget, priority: TaskPriority = .userInitiated) async -> CGImage? {
        let target = target.stepped
        let key = key(source.id, target)
        if let hit = cache.object(forKey: key as NSString) { return hit.image }
        let task = lock.withLock { () -> Task<CGImage?, Never> in
            if let current = loading[key] { return current.task }
            let token = nextToken
            nextToken += 1
            // Starts only once it's listed: finish waits for the lock held here.
            let task = Task.detached(priority: priority) { [self] in
                let image = source.decode(target)
                finish(key, token: token, baseID: source.baseID, image: image)
                return image
            }
            loading[key] = Loading(token: token, baseID: source.baseID, task: task)
            return task
        }
        return await task.value
    }

    public func image(_ source: PictureSource, maxPixels: Int, priority: TaskPriority = .userInitiated) async -> CGImage? {
        await image(source, .longSide(maxPixels), priority: priority)
    }

    /// Decodes pictures ahead of time, such as the first screen of a grid before a snapshot.
    /// Bounded to the machine's core count so a large list doesn't spike memory.
    public func prefetch(_ sources: [PictureSource], _ target: PictureTarget) async {
        let limit = max(2, ProcessInfo.processInfo.activeProcessorCount)
        await withTaskGroup(of: Void.self) { group in
            var next = sources.makeIterator()
            for _ in 0..<limit {
                guard let source = next.next() else { break }
                group.addTask { _ = await self.image(source, target, priority: .utility) }
            }
            while await group.next() != nil {
                if let source = next.next() {
                    group.addTask { _ = await self.image(source, target, priority: .utility) }
                }
            }
        }
    }

    /// Forgets a picture at every size, and every picture made from it with `applying`, for a file replaced at the
    /// same path; the views showing them load them again. A decode of it under way when this is called isn't cached.
    public func forget(_ source: PictureSource) {
        let gone = lock.withLock { () -> [String] in
            pruneEvicted()
            for (key, load) in loading where load.baseID == source.baseID { loading[key] = nil }
            let made = keys.removeValue(forKey: source.baseID) ?? [:]
            for id in made.values { owners[id] = nil }
            return Array(made.keys)
        }
        for key in gone { cache.removeObject(forKey: key as NSString) }
        let ids = Set([source.id, source.baseID] + gone.compactMap { $0.split(separator: "|", maxSplits: 1).last.map(String.init) })
        Task { @MainActor in ids.forEach(PictureRevisions.shared.bump) }
    }

    /// Forgets the picture file at `url`, as `forget(.file(url))`: every size, and every picture made from it with
    /// `applying`. Call it after replacing a file at the same path.
    public func forget(_ url: URL) {
        forget(.file(url))
    }

    public func removeAll() {
        lock.withLock {
            loading.removeAll()
            keys.removeAll()
            owners.removeAll()
        }
        cache.removeAllObjects()
        _ = evictions.drain()
    }

    /// How many cache keys are remembered for `forget`, for tests.
    var trackedKeyCount: Int {
        lock.withLock {
            pruneEvicted()
            return keys.values.reduce(0) { $0 + $1.count }
        }
    }

    /// Caches a finished decode, unless it was forgotten (or everything was) while it ran.
    private func finish(_ key: String, token: Int, baseID: String, image: CGImage?) {
        lock.withLock {
            guard loading[key]?.token == token else { return }
            loading[key] = nil
            pruneEvicted()
            guard let image else { return }
            let entry = Entry(image)
            let id = ObjectIdentifier(entry)
            if let old = keys[baseID, default: [:]].updateValue(id, forKey: key) { owners[old] = nil }
            owners[id] = (baseID, key)
            // Under the lock, so a forget can't slip between listing the key and caching it. NSCache may evict
            // here; its delegate only takes the evictions' own lock, never this one.
            cache.setObject(entry, forKey: key as NSString, cost: image.bytesPerRow * image.height)
        }
    }

    /// Lets go of the keys of entries NSCache evicted. Called with the lock held.
    private func pruneEvicted() {
        for entry in evictions.drain() {
            let id = ObjectIdentifier(entry)
            guard let (baseID, key) = owners.removeValue(forKey: id), keys[baseID]?[key] == id else { continue }
            keys[baseID]?[key] = nil
            if keys[baseID]?.isEmpty == true { keys[baseID] = nil }
        }
    }

    private func key(_ id: String, _ target: PictureTarget) -> String { "\(target.key)|\(id)" }

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private struct Loading {
        let token: Int
        let baseID: String
        let task: Task<CGImage?, Never>
    }

    /// Hears what NSCache evicts, under a lock of its own: NSCache calls it from inside its own calls.
    private final class Evictions: NSObject, NSCacheDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var evicted: [Entry] = []

        func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject object: Any) {
            guard let entry = object as? Entry else { return }
            lock.withLock { evicted.append(entry) }
        }

        func drain() -> [Entry] {
            lock.withLock {
                defer { evicted.removeAll() }
                return evicted
            }
        }
    }
}

/// A number per picture that changes when it's replaced, so the views showing it load it again.
@MainActor @Observable
public final class PictureRevisions {
    public static let shared = PictureRevisions()
    private var revisions: [String: Int] = [:]

    public func revision(of id: String) -> Int { revisions[id] ?? 0 }
    public func bump(_ id: String) { revisions[id, default: 0] += 1 }
}
