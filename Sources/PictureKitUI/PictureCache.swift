import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Observation

/// Decoded pictures kept in memory up to a limit, decoded off the main thread at about the size they are drawn.
/// Sizes are rounded up to steps of 256 px, so a zoom slider doesn't make an entry for every width.
/// Optionally persists decoded thumbnails on disk in `diskCacheDirectory` for fast reloads across launches.
/// Safe from any thread.
public final class PictureCache: @unchecked Sendable {
    public static let shared = PictureCache()
    public static let sizeStep = 256

    public let diskCacheDirectory: URL?

    private let cache = NSCache<NSString, Entry>()
    private let evictions = Evictions()
    private let decodeGate: DecodeGate
    private let lock = NSLock()
    /// Every cache key made for a picture, by its base id, so forget can reach them all: NSCache can't list its keys.
    /// Each names the entry it was made for, so a key is let go when NSCache evicts that entry, not a newer one.
    private var keys: [String: [String: ObjectIdentifier]] = [:]
    /// The base id and key each cached entry was made under, to find them when it's evicted.
    private var owners: [ObjectIdentifier: (baseID: String, key: String)] = [:]
    /// Decodes under way, by cache key, so a picture asked for again while decoding is decoded once.
    private var loading: [String: Loading] = [:]
    private var nextToken = 0
    private var nextWaiterID: UInt64 = 0

    /// `memoryLimit` in bytes of decoded pixels: 256 MB holds about 250 covers at 720 px.
    /// `maxConcurrentDecodes` bounds off-main decodes during fast scrolling.
    /// `diskCacheDirectory`, when set, stores decoded thumbnails on disk keyed by source and target size.
    public init(memoryLimit: Int = 256 << 20,
                maxConcurrentDecodes: Int = max(2, ProcessInfo.processInfo.activeProcessorCount),
                diskCacheDirectory: URL? = nil) {
        self.diskCacheDirectory = diskCacheDirectory
        self.decodeGate = DecodeGate(limit: maxConcurrentDecodes)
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

    /// The picture, decoded off the main thread when it isn't cached. Nil when it can't be read or the calling task
    /// is cancelled. Asked for again while it decodes, the same decode is shared; the shared decode is cancelled only
    /// when its last waiter cancels. A picture forgotten while it decodes isn't cached.
    public func image(_ source: PictureSource, _ target: PictureTarget, priority: TaskPriority = .userInitiated) async -> CGImage? {
        let target = target.stepped
        let key = key(source.id, target)
        if let hit = cache.object(forKey: key as NSString) { return hit.image }
        if Task.isCancelled { return nil }

        let waiterID = lock.withLock { () -> UInt64 in
            let id = nextWaiterID
            nextWaiterID &+= 1
            return id
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enum Action { case immediate(CGImage?), parked }
                let action = lock.withLock { () -> Action in
                    if Task.isCancelled { return .immediate(nil) }
                    if let hit = cache.object(forKey: key as NSString) { return .immediate(hit.image) }
                    if var current = loading[key] {
                        current.waiters[waiterID] = continuation
                        loading[key] = current
                        return .parked
                    }
                    let token = nextToken
                    nextToken += 1
                    // Starts only once it's listed: finish waits for the lock held here.
                    let task = Task.detached(priority: priority) { [self] in
                        await runDecode(key: key, token: token, source: source, target: target)
                    }
                    loading[key] = Loading(token: token, baseID: source.baseID, task: task, waiters: [waiterID: continuation])
                    return .parked
                }
                if case .immediate(let image) = action {
                    continuation.resume(returning: image)
                }
            }
        } onCancel: {
            cancelWaiter(key: key, waiterID: waiterID)
        }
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
    /// same path; the views showing them load them again. A decode of it under way when this is called is cancelled
    /// and isn't cached.
    public func forget(_ source: PictureSource) {
        let (gone, tasksToCancel, waitersToCancel) = lock.withLock { () -> ([String], [Task<Void, Never>], [CheckedContinuation<CGImage?, Never>]) in
            pruneEvicted()
            var tasks: [Task<Void, Never>] = []
            var waiters: [CheckedContinuation<CGImage?, Never>] = []
            for (key, load) in loading where load.baseID == source.baseID {
                loading[key] = nil
                tasks.append(load.task)
                waiters.append(contentsOf: load.waiters.values)
            }
            let made = keys.removeValue(forKey: source.baseID) ?? [:]
            for id in made.values { owners[id] = nil }
            // Removed under the lock so a concurrent finish cannot race and lose a fresh entry.
            for key in made.keys { cache.removeObject(forKey: key as NSString) }
            if let dir = diskCacheDirectory {
                try? FileManager.default.removeItem(at: diskBaseFolder(in: dir, baseID: source.baseID))
            }
            return (Array(made.keys), tasks, waiters)
        }
        for task in tasksToCancel { task.cancel() }
        for waiter in waitersToCancel { waiter.resume(returning: nil) }
        let ids = Set([source.id, source.baseID] + gone.compactMap { $0.split(separator: "|", maxSplits: 1).last.map(String.init) })
        Task { @MainActor in ids.forEach(PictureRevisions.shared.bump) }
    }

    /// Forgets the picture file at `url`, as `forget(.file(url))`: every size, and every picture made from it with
    /// `applying`. Call it after replacing a file at the same path.
    public func forget(_ url: URL) {
        forget(.file(url))
    }

    public func removeAll() {
        let (tasksToCancel, waitersToCancel) = lock.withLock { () -> ([Task<Void, Never>], [CheckedContinuation<CGImage?, Never>]) in
            let loads = Array(loading.values)
            loading.removeAll()
            keys.removeAll()
            owners.removeAll()
            cache.removeAllObjects()
            _ = evictions.drain()
            if let dir = diskCacheDirectory,
               let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for item in items { try? FileManager.default.removeItem(at: item) }
            }
            return (loads.map(\.task), loads.flatMap(\.waiters.values))
        }
        for task in tasksToCancel { task.cancel() }
        for waiter in waitersToCancel { waiter.resume(returning: nil) }
        Task { @MainActor in PictureRevisions.shared.bumpAll() }
    }

    /// How many cache keys are remembered for `forget`, for tests.
    var trackedKeyCount: Int {
        lock.withLock {
            pruneEvicted()
            return keys.values.reduce(0) { $0 + $1.count }
        }
    }

    // MARK: Decoding & Cancellation

    private func runDecode(key: String, token: Int, source: PictureSource, target: PictureTarget) async {
        guard !Task.isCancelled else {
            cancelLoad(key, token: token)
            return
        }
        guard await decodeGate.acquire() else {
            cancelLoad(key, token: token)
            return
        }
        defer { decodeGate.release() }
        guard !Task.isCancelled else {
            cancelLoad(key, token: token)
            return
        }

        if let diskImage = readDiskCache(baseID: source.baseID, key: key) {
            finish(key, token: token, baseID: source.baseID, image: diskImage, stagedDisk: nil)
            return
        }

        let image = source.decode(target)
        guard !Task.isCancelled else {
            cancelLoad(key, token: token)
            return
        }

        var staged: StagedDiskFile?
        if let image, diskCacheDirectory != nil, isStillLoading(key, token: token) {
            staged = stageDiskCache(image, baseID: source.baseID, key: key)
        }
        finish(key, token: token, baseID: source.baseID, image: image, stagedDisk: staged)
    }

    private func isStillLoading(_ key: String, token: Int) -> Bool {
        lock.withLock { loading[key]?.token == token }
    }

    private func cancelWaiter(key: String, waiterID: UInt64) {
        let (taskToCancel, waiter) = lock.withLock { () -> (Task<Void, Never>?, CheckedContinuation<CGImage?, Never>?) in
            guard var load = loading[key], let continuation = load.waiters.removeValue(forKey: waiterID) else {
                return (nil, nil)
            }
            if load.waiters.isEmpty {
                loading[key] = nil
                return (load.task, continuation)
            }
            loading[key] = load
            return (nil, continuation)
        }
        taskToCancel?.cancel()
        waiter?.resume(returning: nil)
    }

    private func cancelLoad(_ key: String, token: Int) {
        let waiters = lock.withLock { () -> [CheckedContinuation<CGImage?, Never>] in
            guard loading[key]?.token == token, let load = loading.removeValue(forKey: key) else { return [] }
            return Array(load.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    /// Caches a finished decode, unless it was forgotten (or everything was) while it ran.
    private func finish(_ key: String, token: Int, baseID: String, image: CGImage?, stagedDisk: StagedDiskFile?) {
        let (waiters, staleTemp) = lock.withLock { () -> ([CheckedContinuation<CGImage?, Never>], URL?) in
            guard loading[key]?.token == token, let load = loading.removeValue(forKey: key) else {
                return ([], stagedDisk?.temp)
            }
            pruneEvicted()
            if let image {
                let entry = Entry(image)
                let id = ObjectIdentifier(entry)
                if let old = keys[baseID, default: [:]].updateValue(id, forKey: key) { owners[old] = nil }
                owners[id] = (baseID, key)
                // Under the lock, so a forget can't slip between listing the key and caching it. NSCache may evict
                // here; its delegate only takes the evictions' own lock, never this one.
                cache.setObject(entry, forKey: key as NSString, cost: image.bytesPerRow * image.height)
                if let stagedDisk {
                    commitDiskCache(stagedDisk)
                }
            } else if let stagedDisk {
                return (Array(load.waiters.values), stagedDisk.temp)
            }
            return (Array(load.waiters.values), nil)
        }
        if let staleTemp { try? FileManager.default.removeItem(at: staleTemp) }
        for waiter in waiters { waiter.resume(returning: image) }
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

    // MARK: Disk Cache

    private struct StagedDiskFile {
        let temp: URL
        let destination: URL
    }

    private func diskBaseFolder(in root: URL, baseID: String) -> URL {
        root.appending(path: Self.sha256Prefix(baseID, bytes: 8), directoryHint: .isDirectory)
    }

    private func diskEntryStem(in root: URL, baseID: String, key: String) -> URL {
        diskBaseFolder(in: root, baseID: baseID).appending(path: Self.sha256Prefix(key, bytes: 16))
    }

    private func readDiskCache(baseID: String, key: String) -> CGImage? {
        guard let root = diskCacheDirectory else { return nil }
        let stem = diskEntryStem(in: root, baseID: baseID, key: key)
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        for ext in ["heic", "png"] {
            let url = stem.appendingPathExtension(ext)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else { continue }
            return image
        }
        return nil
    }

    private func stageDiskCache(_ image: CGImage, baseID: String, key: String) -> StagedDiskFile? {
        guard let root = diskCacheDirectory else { return nil }
        let encoded: (data: Data, ext: String)
        if let heic = try? Pictures.convert(image, to: PictureStyle(format: .heic, quality: 0.85, onlyWhenSmaller: false)) {
            encoded = (heic.data, "heic")
        } else if let png = Pictures.encode(image, as: .png) {
            encoded = (png, "png")
        } else {
            return nil
        }
        let folder = diskBaseFolder(in: root, baseID: baseID)
        let destination = diskEntryStem(in: root, baseID: baseID, key: key).appendingPathExtension(encoded.ext)
        let temp = folder.appending(path: ".\(UUID().uuidString).\(encoded.ext)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try encoded.data.write(to: temp)
            return StagedDiskFile(temp: temp, destination: destination)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return nil
        }
    }

    /// Commits a staged disk cache file while `lock` is held so `forget` cannot race with it.
    private func commitDiskCache(_ staged: StagedDiskFile) {
        let fm = FileManager.default
        let folder = staged.destination.deletingLastPathComponent()
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if fm.fileExists(atPath: staged.destination.path) {
            _ = try? fm.replaceItemAt(staged.destination, withItemAt: staged.temp)
        } else {
            try? fm.moveItem(at: staged.temp, to: staged.destination)
        }
        try? fm.removeItem(at: staged.temp)
    }

    private static func sha256Prefix(_ string: String, bytes: Int) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.prefix(bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func key(_ id: String, _ target: PictureTarget) -> String { "\(target.key)|\(id)" }

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private struct Loading {
        let token: Int
        let baseID: String
        let task: Task<Void, Never>
        var waiters: [UInt64: CheckedContinuation<CGImage?, Never>]
    }

    /// Bounded async concurrency gate with cooperative task cancellation.
    private final class DecodeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var available: Int
        private var waiters: [(id: UInt64, continuation: CheckedContinuation<Bool, Never>)] = []
        private var nextID: UInt64 = 0

        init(limit: Int) {
            self.available = max(1, limit)
        }

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            let waiterID = lock.withLock { () -> UInt64? in
                if available > 0 {
                    available -= 1
                    return nil
                }
                let id = nextID
                nextID &+= 1
                return id
            }
            guard let waiterID else { return true }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    enum Action { case resume(Bool), parked }
                    let action = lock.withLock { () -> Action in
                        if Task.isCancelled { return .resume(false) }
                        if available > 0 {
                            available -= 1
                            return .resume(true)
                        }
                        waiters.append((waiterID, continuation))
                        return .parked
                    }
                    if case .resume(let acquired) = action {
                        continuation.resume(returning: acquired)
                    }
                }
            } onCancel: {
                let cancelled = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    return waiters.remove(at: index).continuation
                }
                cancelled?.resume(returning: false)
            }
        }

        func release() {
            let next = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                if !waiters.isEmpty {
                    return waiters.removeFirst().continuation
                }
                available += 1
                return nil
            }
            next?.resume(returning: true)
        }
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

/// A number per picture that changes when it's replaced, so only the views showing that picture load it again.
@MainActor
public final class PictureRevisions {
    public static let shared = PictureRevisions()

    @MainActor @Observable
    final class Box {
        var value: Int = 0
    }

    /// Weak map of currently observed boxes so mounted views stay tracked without unbounded growth.
    private let live = NSMapTable<NSString, Box>.strongToWeakObjects()
    /// Bounded strong retention for recently accessed/bumped keys so sequential revision(of:)/bump(_:) calls
    /// preserve their count while capping memory.
    private var recent: [String: Box] = [:]
    private var recentOrder: [String] = []
    private var recentHead = 0
    private let maxRecent: Int
    /// Bumped on `bumpAll()` (such as `PictureCache.removeAll()`) to invalidate all observers at once.
    private let allBox = Box()

    init(maxRecent: Int = 1024) {
        self.maxRecent = max(1, maxRecent)
    }

    public func revision(of id: String) -> Int {
        box(for: id).value &+ allBox.value
    }

    public func bump(_ id: String) {
        box(for: id).value &+= 1
    }

    /// Invalidates every observer at once (called by `PictureCache.removeAll()`).
    public func bumpAll() {
        allBox.value &+= 1
    }

    /// Returns the revision and the underlying per-key box so a view can keep the weak entry alive while mounted.
    func observe(_ id: String) -> (revision: Int, box: Box) {
        let b = box(for: id)
        return (b.value &+ allBox.value, b)
    }

    /// Number of boxes held in the bounded strong recent cache, for tests.
    var recentBoxCount: Int { recent.count }

    private func box(for id: String) -> Box {
        let key = id as NSString
        if let existing = live.object(forKey: key) {
            retainRecent(id, existing)
            return existing
        }
        let created = Box()
        live.setObject(created, forKey: key)
        retainRecent(id, created)
        return created
    }

    private func retainRecent(_ id: String, _ box: Box) {
        guard recent[id] == nil else { return }
        recent[id] = box
        recentOrder.append(id)
        if recent.count > maxRecent {
            let evicted = recentOrder[recentHead]
            recentHead += 1
            recent.removeValue(forKey: evicted)
            if recentHead >= maxRecent {
                recentOrder.removeFirst(recentHead)
                recentHead = 0
            }
        }
    }
}
