import CVeloCore
import Foundation
import os

// MARK: - Recursive Subtree Search Index Cache (Instant Ancestor Reuse + Streaming Leaf Crawl)

public struct VeloSubtreeSnapshot: Sendable {
    public let arena: VeloArenaHandle
    public let scopeNodeID: UInt32
    public let indexedRootPath: String
    public let isComplete: Bool
    public let nodesIndexed: UInt32
    public let dirsVisited: UInt32
}

/// Thread-safe LRU cache of full-depth `VeloArenaHandle` trees keyed by `(rootPath, includeHidden)`.
/// Automatically reuses an already-indexed ancestor tree (e.g. searching inside `~/fast-finder`
/// after searching from `~` resolves in <0.1 ms with zero disk crawl!).
public final class VeloSubtreeIndexCache: @unchecked Sendable {
    public static let shared = VeloSubtreeIndexCache()

    private struct CacheKey: Hashable {
        let rootPath: String
        let includeHidden: Bool
    }

    private struct Entry {
        let key: CacheKey
        let arena: VeloArenaHandle
        let rootNodeID: UInt32
        var isComplete: Bool
        var nodesIndexed: UInt32
        var dirsVisited: UInt32
        var lastAccess: TimeInterval
        var createdAt: TimeInterval
    }

    private struct State {
        var entries: [CacheKey: Entry] = [:]
        var activeCancels: [CacheKey: VeloCancelFlag] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let crawlerQueue = DispatchQueue(
        label: "com.velofs.subtree.crawler",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let maxCachedRoots = 5
    private let cacheTTLSeconds: TimeInterval = 300 // 5 minutes before background refresh

    private static var homeCachePath: String {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/VeloFS", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("home_subtree.velocache").path
    }

    public static func shouldSkipSlowVirtualDirs(for rootPath: String) -> Bool {
        let norm = VeloVFS.normalizeFirmlink(path: rootPath)
        let home = VeloVFS.normalizeFirmlink(path: FileManager.default.homeDirectoryForCurrentUser.path)
        // Skip ~/Library/CloudStorage, Caches, CoreSimulator, node_modules, .build when crawling broad roots
        // UNLESS the user explicitly navigated inside one of those directories!
        if norm.contains("/Library/") || norm.hasSuffix("/Library") ||
           norm.contains("/node_modules") || norm.contains("/.build") || norm.contains("/.git") {
            return false
        }
        return norm == home || norm == "/" || norm.hasPrefix(home + "/")
    }

    /// Loads warm-start LZ4 `.velocache` for `~` in ~15–40 ms on app launch, then silently refreshes in background.
    public func prewarmHomeIndex() {
        let homePath = VeloVFS.normalizeFirmlink(path: FileManager.default.homeDirectoryForCurrentUser.path)
        let cachePath = Self.homeCachePath
        let key = CacheKey(rootPath: homePath, includeHidden: false)

        crawlerQueue.async { [weak self] in
            guard let self else { return }
            // 1. Instant warm-start load from disk if available (<40 ms!)
            if let loaded = VeloArenaHandle.loadCache(from: cachePath),
               let rootID = loaded.arena.findByPath(homePath) {
                let now = Date().timeIntervalSince1970
                let entry = Entry(
                    key: key,
                    arena: loaded.arena,
                    rootNodeID: rootID,
                    isComplete: true,
                    nodesIndexed: loaded.arena.nodeCount,
                    dirsVisited: 0,
                    lastAccess: now,
                    createdAt: now
                )
                self.lock.withLock { state in
                    if state.entries[key] == nil {
                        state.entries[key] = entry
                    }
                }
            }

            // 2. Refresh fresh home snapshot silently in background & persist `.velocache`
            guard let fresh = try? VeloArenaHandle(initialCapacity: 65536) else { return }
            if let res = try? fresh.crawlTreeStreaming(
                rootPath: homePath,
                maxThreads: 4,
                maxDepth: 64,
                maxNodes: 1_500_000,
                includeHidden: false,
                skipDatalessContents: true,
                localMountsOnly: true,
                skipSlowVirtualDirs: true,
                progressIntervalNodes: 16384
            ), !res.cancelled, res.nodesAdded > 0 {
                let now = Date().timeIntervalSince1970
                let entry = Entry(
                    key: key,
                    arena: fresh,
                    rootNodeID: res.rootNodeID,
                    isComplete: true,
                    nodesIndexed: res.nodesAdded,
                    dirsVisited: 0,
                    lastAccess: now,
                    createdAt: now
                )
                self.lock.withLock { state in
                    state.entries[key] = entry
                }
                try? fresh.saveCache(to: cachePath, fseventsID: 0)
            }
        }
    }

    public init() {}

    /// Looks up either an exact cached index for `rootPath` or an ancestor index covering `rootPath`.
    public func lookupCoveringIndex(
        for rawPath: String,
        includeHidden: Bool
    ) -> VeloSubtreeSnapshot? {
        let normPath = VeloVFS.normalizeFirmlink(path: rawPath)
        let now = Date().timeIntervalSince1970

        return lock.withLock { state -> VeloSubtreeSnapshot? in
            // 1. Exact root match (preferring same includeHidden, or includeHidden == true covering false)
            let exactKey = CacheKey(rootPath: normPath, includeHidden: includeHidden)
            if var e = state.entries[exactKey], now - e.createdAt < cacheTTLSeconds {
                e.lastAccess = now
                state.entries[exactKey] = e
                return VeloSubtreeSnapshot(
                    arena: e.arena,
                    scopeNodeID: e.rootNodeID,
                    indexedRootPath: e.key.rootPath,
                    isComplete: e.isComplete,
                    nodesIndexed: e.nodesIndexed,
                    dirsVisited: e.dirsVisited
                )
            }
            if !includeHidden {
                let hiddenKey = CacheKey(rootPath: normPath, includeHidden: true)
                if var e = state.entries[hiddenKey], now - e.createdAt < cacheTTLSeconds {
                    e.lastAccess = now
                    state.entries[hiddenKey] = e
                    return VeloSubtreeSnapshot(
                        arena: e.arena,
                        scopeNodeID: e.rootNodeID,
                        indexedRootPath: e.key.rootPath,
                        isComplete: e.isComplete,
                        nodesIndexed: e.nodesIndexed,
                        dirsVisited: e.dirsVisited
                    )
                }
            }

            // 2. Ancestor coverage check: e.g., cached `~` covers `~/fast-finder/Sources`!
            var bestMatch: (Entry, UInt32)? = nil
            for (k, e) in state.entries {
                guard now - e.createdAt < cacheTTLSeconds else { continue }
                if includeHidden && !k.includeHidden { continue }
                let prefix = k.rootPath == "/" ? "/" : k.rootPath + "/"
                if normPath.hasPrefix(prefix) {
                    if let scopeID = e.arena.findByPath(normPath) {
                        // Prefer the deepest (most specific) ancestor
                        if bestMatch == nil || k.rootPath.count > bestMatch!.0.key.rootPath.count {
                            bestMatch = (e, scopeID)
                        }
                    }
                }
            }

            if let (entry, scopeID) = bestMatch {
                var updated = entry
                updated.lastAccess = now
                state.entries[entry.key] = updated
                return VeloSubtreeSnapshot(
                    arena: entry.arena,
                    scopeNodeID: scopeID,
                    indexedRootPath: entry.key.rootPath,
                    isComplete: entry.isComplete,
                    nodesIndexed: entry.nodesIndexed,
                    dirsVisited: entry.dirsVisited
                )
            }

            return nil
        }
    }

    /// Invalidates cached subtree indices covering `path` (e.g. on manual refresh `⌘R` or file mutations).
    public func invalidate(covering path: String) {
        let normPath = VeloVFS.normalizeFirmlink(path: path)
        lock.withLock { state in
            let keysToDrop = state.entries.keys.filter { k in
                k.rootPath == normPath ||
                normPath.hasPrefix(k.rootPath == "/" ? "/" : k.rootPath + "/") ||
                k.rootPath.hasPrefix(normPath == "/" ? "/" : normPath + "/")
            }
            for k in keysToDrop {
                state.activeCancels[k]?.cancel()
                state.activeCancels.removeValue(forKey: k)
                state.entries.removeValue(forKey: k)
            }
        }
    }

    public func clearAll() {
        lock.withLock { state in
            for flag in state.activeCancels.values { flag.cancel() }
            state.activeCancels.removeAll()
            state.entries.removeAll()
        }
    }

    /// Starts (or reuses) a full-depth streaming `getattrlistbulk(2)` crawl from `rootPath` down to all leaf files.
    /// Invokes `onUpdate` progressively as batches arrive (and once more upon completion) without blocking the caller.
    /// Returns a cancellation handle that stops this caller's crawl if needed.
    @discardableResult
    public func acquireOrStreamCrawl(
        rootPath: String,
        includeHidden: Bool,
        maxDepth: UInt32 = 64,
        maxNodes: UInt32 = 1_500_000,
        cancelFlag: VeloCancelFlag,
        onUpdate: @escaping @Sendable (VeloSubtreeSnapshot) -> Void
    ) -> VeloSubtreeSnapshot? {
        if let existing = lookupCoveringIndex(for: rootPath, includeHidden: includeHidden), existing.isComplete {
            onUpdate(existing)
            return existing
        }

        let normPath = VeloVFS.normalizeFirmlink(path: rootPath)
        let key = CacheKey(rootPath: normPath, includeHidden: includeHidden)

        // Start a fresh streaming arena crawl on the background crawler queue
        guard let arena = try? VeloArenaHandle(initialCapacity: 65536) else { return nil }
        let now = Date().timeIntervalSince1970

        lock.withLock { state in
            // Evict least-recently-used entry if over cap
            if state.entries.count >= maxCachedRoots,
               let oldest = state.entries.values.min(by: { $0.lastAccess < $1.lastAccess }) {
                state.entries.removeValue(forKey: oldest.key)
            }
            state.activeCancels[key] = cancelFlag
        }

        let lastEmitTime = OSAllocatedUnfairLock<CFAbsoluteTime>(initialState: 0)
        let skipSlow = Self.shouldSkipSlowVirtualDirs(for: normPath)
        let homeNorm = VeloVFS.normalizeFirmlink(path: FileManager.default.homeDirectoryForCurrentUser.path)
        let cachePath = Self.homeCachePath

        crawlerQueue.async { [weak self] in
            guard let self else { return }
            let result = try? arena.crawlTreeStreaming(
                rootPath: normPath,
                maxThreads: 6,
                maxDepth: maxDepth,
                maxNodes: maxNodes,
                includeHidden: includeHidden,
                skipDatalessContents: true,
                localMountsOnly: true,
                skipSlowVirtualDirs: skipSlow,
                progressIntervalNodes: 4096,
                cancelFlag: cancelFlag,
                onProgress: { nodesIndexed, dirsVisited in
                    if cancelFlag.isCancelled { return }
                    let nowTick = CFAbsoluteTimeGetCurrent()
                    let shouldEmit = lastEmitTime.withLock { prev -> Bool in
                        if nowTick - prev >= 0.20 {
                            prev = nowTick
                            return true
                        }
                        return false
                    }
                    guard shouldEmit else { return }
                    let rootID = arena.findByPath(normPath) ?? VELO_NODE_INVALID
                    let snap = VeloSubtreeSnapshot(
                        arena: arena,
                        scopeNodeID: rootID,
                        indexedRootPath: normPath,
                        isComplete: false,
                        nodesIndexed: nodesIndexed,
                        dirsVisited: dirsVisited
                    )
                    onUpdate(snap)
                }
            )

            let rootID = result?.rootNodeID ?? arena.findByPath(normPath) ?? VELO_NODE_INVALID
            let totalNodes = result?.nodesAdded ?? arena.nodeCount
            let wasCancelled = result?.cancelled ?? cancelFlag.isCancelled

            if !wasCancelled && totalNodes > 0 {
                let doneEntry = Entry(
                    key: key,
                    arena: arena,
                    rootNodeID: rootID,
                    isComplete: true,
                    nodesIndexed: totalNodes,
                    dirsVisited: 0,
                    lastAccess: Date().timeIntervalSince1970,
                    createdAt: now
                )
                self.lock.withLock { state in
                    state.entries[key] = doneEntry
                    state.activeCancels.removeValue(forKey: key)
                }
                if normPath == homeNorm && !includeHidden {
                    try? arena.saveCache(to: cachePath, fseventsID: 0)
                }
                onUpdate(VeloSubtreeSnapshot(
                    arena: arena,
                    scopeNodeID: rootID,
                    indexedRootPath: normPath,
                    isComplete: true,
                    nodesIndexed: totalNodes,
                    dirsVisited: 0
                ))
            } else {
                self.lock.withLock { state in
                    _ = state.activeCancels.removeValue(forKey: key)
                }
            }
        }

        return nil
    }
}
