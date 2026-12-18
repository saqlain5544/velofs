import CVeloCore
import Darwin
import Foundation
import os

// MARK: - VeloCancelFlag (Thread-Safe C Cancellation Token)

public final class VeloCancelFlag: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Int32>

    public init() {
        let ptr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        ptr.initialize(to: 0)
        self.storage = ptr
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    public func cancel() {
        storage.pointee = 1
    }

    public var isCancelled: Bool {
        storage.pointee != 0
    }

    public var rawPointer: UnsafePointer<Int32> {
        UnsafePointer(storage)
    }
}

public struct VeloPipeRegexFilterSwift: Sendable, Equatable {
    public let pattern: String
    public let target: VeloRegexTarget
    public let caseSensitive: Bool
    public let negated: Bool

    public init(pattern: String, target: VeloRegexTarget, caseSensitive: Bool, negated: Bool = false) {
        self.pattern = pattern
        self.target = target
        self.caseSensitive = caseSensitive
        self.negated = negated
    }
}

public struct VeloPipeEvalSpecSwift: Sendable {
    public var fuzzyQuery: String?
    public var typeFilter: VeloFilterType = VELO_FILTER_TYPE_ANY
    public var typeNegated: Bool = false
    public var semanticType: VeloSemanticType = VELO_SEMANTIC_ANY
    public var semanticNegated: Bool = false
    public var probeExtensionlessText: Bool = true
    public var extensions: [String] = []
    public var excludedExtensions: [String] = []
    public var regexFilters: [VeloPipeRegexFilterSwift] = []
    public var minSize: Int64 = -1
    public var maxSize: Int64 = -1
    public var minSizeExclusive: Bool = false
    public var maxSizeExclusive: Bool = false
    public var mtimeAfterSec: Int64 = -1
    public var mtimeBeforeSec: Int64 = -1
    public var birthtimeAfterSec: Int64 = -1
    public var birthtimeBeforeSec: Int64 = -1
    public var minDepth: Int32 = -1
    public var maxDepth: Int32 = -1
    public var hiddenFilter: Int8 = -1
    public var datalessFilter: Int8 = -1
    public var executableFilter: Int8 = -1
    public var gitFilter: Int8 = -1
    public var scopeParentID: UInt32 = VELO_NODE_INVALID
    public var excludeScopeRoot: Bool = true
    public var sortKey: VeloPipeSortKey = VELO_PIPE_SORT_SCORE
    public var sortAscending: Bool = false
    public var maxResults: Int = 1000

    public init() {}
}

public struct VeloPipeEvalOutput: Sendable {
    public let matches: [VeloFuzzyResultItem]
    public let totalMatched: Int
    public let nodesScanned: Int
    public let elapsedMs: Double
    public let cancelled: Bool
    public let regexErrorIndex: Int
}

public struct VeloCrawlStreamingResult: Sendable {
    public let rootNodeID: UInt32
    public let nodesAdded: UInt32
    public let cancelled: Bool
}

// MARK: - Error Type

public struct VeloCoreError: Error, Sendable, LocalizedError, Equatable {
    public let errnoCode: Int32
    public let operation: String
    public let message: String

    public init(errnoCode: Int32, operation: String, message: String? = nil) {
        self.errnoCode = errnoCode
        self.operation = operation
        if let message {
            self.message = message
        } else if errnoCode != 0 {
            self.message = String(cString: strerror(errnoCode))
        } else {
            self.message = "Operation failed"
        }
    }

    public var errorDescription: String? {
        "\(operation): \(message) (errno \(errnoCode))"
    }
}

// MARK: - Sendable Value Models

public struct VeloNodeEntry: Sendable, Equatable, Hashable {
    public let nodeID: UInt32
    public let parentID: UInt32
    public let flags: UInt32
    public let logicalBytes: UInt64
    public let physicalBytes: UInt64
    public let mtimeSec: Int64
    public let birthtimeSec: Int64
    public let ino: UInt64
    public let dev: Int32
    public let extID: UInt16
    public let gitStatus: UInt8
    public let tagMask: UInt8
    public let frecency: Float
    public let name: String

    public init(
        nodeID: UInt32,
        parentID: UInt32,
        flags: UInt32,
        logicalBytes: UInt64,
        physicalBytes: UInt64,
        mtimeSec: Int64,
        birthtimeSec: Int64,
        ino: UInt64,
        dev: Int32,
        extID: UInt16,
        gitStatus: UInt8,
        tagMask: UInt8,
        frecency: Float,
        name: String
    ) {
        self.nodeID = nodeID
        self.parentID = parentID
        self.flags = flags
        self.logicalBytes = logicalBytes
        self.physicalBytes = physicalBytes
        self.mtimeSec = mtimeSec
        self.birthtimeSec = birthtimeSec
        self.ino = ino
        self.dev = dev
        self.extID = extID
        self.gitStatus = gitStatus
        self.tagMask = tagMask
        self.frecency = frecency
        self.name = name
    }

    public var isDirectory: Bool { (flags & UInt32(VELO_FLAG_DIR.rawValue)) != 0 }
    public var isFile: Bool { (flags & UInt32(VELO_FLAG_FILE.rawValue)) != 0 }
    public var isSymlink: Bool { (flags & UInt32(VELO_FLAG_SYMLINK.rawValue)) != 0 }
    public var isHidden: Bool { (flags & UInt32(VELO_FLAG_HIDDEN.rawValue)) != 0 }
    public var isDataless: Bool { (flags & UInt32(VELO_FLAG_DATALESS.rawValue)) != 0 }
    public var isAppBundle: Bool { (flags & UInt32(VELO_FLAG_APP_BUNDLE.rawValue)) != 0 }
    public var isExecutable: Bool { (flags & UInt32(VELO_FLAG_EXECUTABLE.rawValue)) != 0 }
    public var isBrokenLink: Bool { (flags & UInt32(VELO_FLAG_BROKEN_LINK.rawValue)) != 0 }
    public var isSpecial: Bool { (flags & UInt32(VELO_FLAG_SPECIAL.rawValue)) != 0 }
    public var isClone: Bool { (flags & UInt32(VELO_FLAG_CLONE.rawValue)) != 0 }
    public var isTombstone: Bool { (flags & UInt32(VELO_FLAG_TOMBSTONE.rawValue)) != 0 }
}

public struct VeloDirEntryItem: Sendable, Equatable, Hashable {
    public let name: String
    public let flags: UInt32
    public let logicalBytes: UInt64
    public let physicalBytes: UInt64
    public let mtimeSec: Int64
    public let mtimeNsec: Int64
    public let birthtimeSec: Int64
    public let ino: UInt64
    public let dev: Int32
    public let mode: UInt16
    public let uid: UInt32
    public let gid: UInt32
    public let bsdFlags: UInt32
    public let nlink: UInt32

    public var isDirectory: Bool { (flags & UInt32(VELO_FLAG_DIR.rawValue)) != 0 }
    public var isSymlink: Bool { (flags & UInt32(VELO_FLAG_SYMLINK.rawValue)) != 0 }
    public var isHidden: Bool { (flags & UInt32(VELO_FLAG_HIDDEN.rawValue)) != 0 }
    public var isDataless: Bool { (flags & UInt32(VELO_FLAG_DATALESS.rawValue)) != 0 }
    public var isAppBundle: Bool { (flags & UInt32(VELO_FLAG_APP_BUNDLE.rawValue)) != 0 }
    public var isExecutable: Bool { (flags & UInt32(VELO_FLAG_EXECUTABLE.rawValue)) != 0 }
    public var isBrokenLink: Bool { (flags & UInt32(VELO_FLAG_BROKEN_LINK.rawValue)) != 0 }
    public var isClone: Bool { (flags & UInt32(VELO_FLAG_CLONE.rawValue)) != 0 }
}

public struct VeloDirListingResult: Sendable {
    public let entries: [VeloDirEntryItem]
    public let errorCode: Int32
    public let isLocalVolume: Bool
    public let permissionDenied: Bool
}

public struct VeloStatClassification: Sendable {
    public let kind: VeloFileKind
    public let errorCode: Int32
    public let size: UInt64
    public let flags: UInt32
    public let mode: mode_t
}

public struct VeloFuzzyResultItem: Sendable, Equatable {
    public let nodeID: UInt32
    public let score: Int32
    public let matchPositions: [UInt16]
}

public struct VeloFuzzySearchOutput: Sendable {
    public let matches: [VeloFuzzyResultItem]
    public let stage1Survivors: Int
    public let elapsedMs: Double
}

public struct VeloContentMatchItem: Sendable, Equatable, Hashable {
    public let filePath: String
    public let lineNumber: UInt64
    public let byteOffset: UInt64
    public let matchColumn: UInt16
    public let matchLength: UInt16
    public let linePreview: String
}

public struct VeloContentSearchOutput: Sendable {
    public let matches: [VeloContentMatchItem]
    public let filesScanned: Int
    public let filesSkippedDataless: Int
    public let filesSkippedBinary: Int
    public let elapsedMs: Double
}

public enum VeloConflictKindSwift: UInt32, Sendable, Equatable {
    case unique = 0
    case newer = 1
    case older = 2
    case identical = 3
    case typeMismatch = 4

    public init(cValue: VeloConflictKind) {
        self = VeloConflictKindSwift(rawValue: cValue.rawValue) ?? .unique
    }

    public var cValue: VeloConflictKind {
        VeloConflictKind(rawValue: rawValue)
    }

    public var label: String {
        switch self {
        case .unique: return "Unique"
        case .newer: return "Newer"
        case .older: return "Older"
        case .identical: return "Identical"
        case .typeMismatch: return "Type Mismatch"
        }
    }
}

public enum VeloConflictResolutionSwift: UInt32, Sendable, Equatable, CaseIterable {
    case keepNewer = 0
    case overwrite = 1
    case skip = 2
    case renameBoth = 3
    case cloneBackup = 4

    public init(cValue: VeloConflictResolution) {
        self = VeloConflictResolutionSwift(rawValue: cValue.rawValue) ?? .keepNewer
    }

    public var cValue: VeloConflictResolution {
        VeloConflictResolution(rawValue: rawValue)
    }

    public var label: String {
        switch self {
        case .keepNewer: return "Keep Newer"
        case .overwrite: return "Overwrite"
        case .skip: return "Skip"
        case .renameBoth: return "Rename Both"
        case .cloneBackup: return "Clone Backup"
        }
    }
}

public struct VeloConflictItem: Sendable, Equatable {
    public let relPath: String
    public let srcPath: String
    public let dstPath: String
    public let srcSize: UInt64
    public let dstSize: UInt64
    public let srcMtime: Int64
    public let dstMtime: Int64
    public let kind: VeloConflictKindSwift
    public var resolution: VeloConflictResolutionSwift

    public init(
        relPath: String,
        srcPath: String,
        dstPath: String,
        srcSize: UInt64,
        dstSize: UInt64,
        srcMtime: Int64,
        dstMtime: Int64,
        kind: VeloConflictKindSwift,
        resolution: VeloConflictResolutionSwift
    ) {
        self.relPath = relPath
        self.srcPath = srcPath
        self.dstPath = dstPath
        self.srcSize = srcSize
        self.dstSize = dstSize
        self.srcMtime = srcMtime
        self.dstMtime = dstMtime
        self.kind = kind
        self.resolution = resolution
    }
}

public struct VeloIOProgressSnapshot: Sendable {
    public let bytesDone: UInt64
    public let bytesTotal: UInt64
    public let itemsDone: UInt32
    public let itemsTotal: UInt32
    public let usedAPFSClone: Bool
    public let cancelled: Bool
}

public struct VeloBusyPIDItem: Sendable, Equatable {
    public let pid: Int32
    public let processName: String
    public let openPath: String
}

public struct VeloCrawlOptionsSwift: Sendable {
    public var maxThreads: UInt32
    public var maxDepth: UInt32
    public var includeHidden: Bool
    public var skipDatalessContents: Bool
    public var localMountsOnly: Bool

    public init(
        maxThreads: UInt32 = 4,
        maxDepth: UInt32 = 16,
        includeHidden: Bool = false,
        skipDatalessContents: Bool = true,
        localMountsOnly: Bool = true
    ) {
        self.maxThreads = maxThreads
        self.maxDepth = maxDepth
        self.includeHidden = includeHidden
        self.skipDatalessContents = skipDatalessContents
        self.localMountsOnly = localMountsOnly
    }
}

// MARK: - Internal C-String Helpers

private func decodeFixedCString<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        let len = bytes.firstIndex(of: 0) ?? bytes.count
        return String(decoding: bytes.prefix(len), as: UTF8.self)
    }
}

private struct SendableOpaqueBox: @unchecked Sendable {
    var pointer: OpaquePointer?
}

// MARK: - VeloArenaHandle

/// Thread-safe RAII Swift wrapper around `VeloArena *`.
public final class VeloArenaHandle: @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<SendableOpaqueBox>

    public init(initialCapacity: UInt32 = 4096) throws {
        guard let ptr = velo_arena_create(initialCapacity) else {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : ENOMEM, operation: "velo_arena_create")
        }
        self.state = OSAllocatedUnfairLock(initialState: SendableOpaqueBox(pointer: ptr))
    }

    private init(adopting pointer: OpaquePointer) {
        self.state = OSAllocatedUnfairLock(initialState: SendableOpaqueBox(pointer: pointer))
    }

    deinit {
        destroy()
    }

    public func destroy() {
        let box = state.withLock { current -> SendableOpaqueBox in
            let p = current
            current = SendableOpaqueBox(pointer: nil)
            return p
        }
        if let ptr = box.pointer {
            velo_arena_destroy(ptr)
        }
    }

    /// Raw pointer for C-ABI consumers such as Preview & Inspector controllers.
    /// Valid while this `VeloArenaHandle` remains alive and un-destroyed.
    public var rawPointer: OpaquePointer? {
        state.withLock { $0 }.pointer
    }

    public func addNode(
        parentID: UInt32 = VELO_NODE_INVALID,
        name: String,
        flags: UInt32,
        logicalBytes: UInt64 = 0,
        physicalBytes: UInt64 = 0,
        mtimeSec: Int64 = 0,
        birthtimeSec: Int64 = 0,
        ino: UInt64 = 0,
        dev: Int32 = 0,
        gitStatus: UInt8 = 0,
        tagMask: UInt8 = 0
    ) -> UInt32 {
        guard let ptr = rawPointer else { return VELO_NODE_INVALID }
        let utf8 = Array(name.utf8)
        let len = UInt16(min(utf8.count, Int(UInt16.max)))
        return utf8.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: CChar.self).baseAddress
            return velo_arena_add_node(
                ptr,
                parentID,
                base,
                len,
                flags,
                logicalBytes,
                physicalBytes,
                mtimeSec,
                birthtimeSec,
                ino,
                dev,
                gitStatus,
                tagMask
            )
        }
    }

    public func markTombstone(nodeID: UInt32) {
        guard let ptr = rawPointer else { return }
        velo_arena_mark_tombstone(ptr, nodeID)
    }

    public func getNode(nodeID: UInt32) -> VeloNodeEntry? {
        guard let ptr = rawPointer, nodeID != VELO_NODE_INVALID else { return nil }
        var view = VeloNodeView()
        guard velo_arena_get_node(ptr, nodeID, &view) else { return nil }
        let nameStr: String
        if let nPtr = view.name, view.name_len > 0 {
            let raw = UnsafeBufferPointer(
                start: UnsafeRawPointer(nPtr).assumingMemoryBound(to: UInt8.self),
                count: Int(view.name_len)
            )
            nameStr = String(decoding: raw, as: UTF8.self)
        } else {
            nameStr = ""
        }
        return VeloNodeEntry(
            nodeID: view.node_id,
            parentID: view.parent_id,
            flags: view.flags,
            logicalBytes: view.logical_bytes,
            physicalBytes: view.physical_bytes,
            mtimeSec: view.mtime_sec,
            birthtimeSec: view.birthtime_sec,
            ino: view.ino,
            dev: view.dev,
            extID: view.ext_id,
            gitStatus: view.git_status,
            tagMask: view.tag_mask,
            frecency: view.frecency,
            name: nameStr
        )
    }

    public func getPath(nodeID: UInt32) -> String? {
        guard let ptr = rawPointer, nodeID != VELO_NODE_INVALID else { return nil }
        var buf = [CChar](repeating: 0, count: 4096)
        let len = buf.withUnsafeMutableBufferPointer { b in
            velo_arena_get_path(ptr, nodeID, b.baseAddress, b.count)
        }
        guard len > 0 else { return nil }
        return buf.withUnsafeBufferPointer { b in
            String(decoding: UnsafeRawBufferPointer(b).prefix(len), as: UTF8.self)
        }
    }

    public func findByPath(_ path: String) -> UInt32? {
        guard let ptr = rawPointer else { return nil }
        let nid = path.withCString { velo_arena_find_by_path(ptr, $0) }
        return nid == VELO_NODE_INVALID ? nil : nid
    }

    public var nodeCount: UInt32 {
        guard let ptr = rawPointer else { return 0 }
        return velo_arena_node_count(ptr)
    }

    public var ramBytes: Int {
        guard let ptr = rawPointer else { return 0 }
        return velo_arena_ram_bytes(ptr)
    }

    public func touchFrecency(nodeID: UInt32, delta: Float = 1.0) {
        guard let ptr = rawPointer, nodeID != VELO_NODE_INVALID else { return }
        velo_arena_touch_frecency(ptr, nodeID, delta)
    }

    public func setGitStatus(nodeID: UInt32, status: VeloGitStatus) {
        guard let ptr = rawPointer, nodeID != VELO_NODE_INVALID else { return }
        velo_arena_set_git_status(ptr, nodeID, UInt8(status.rawValue))
    }

    public func findHardlinks(dev: Int32, ino: UInt64, maxNodes: Int = 64) -> [UInt32] {
        guard let ptr = rawPointer, maxNodes > 0, ino != 0 else { return [] }
        var out = [VeloNodeID](repeating: VELO_NODE_INVALID, count: maxNodes)
        let count = out.withUnsafeMutableBufferPointer { buf in
            velo_arena_find_hardlinks(ptr, dev, ino, buf.baseAddress, maxNodes)
        }
        return Array(out.prefix(min(count, maxNodes)))
    }

    public func saveCache(to cachePath: String, fseventsID: UInt64) throws {
        guard let ptr = rawPointer else {
            throw VeloCoreError(errnoCode: EINVAL, operation: "velo_arena_save_cache", message: "Arena destroyed")
        }
        let rc = cachePath.withCString { velo_arena_save_cache(ptr, $0, fseventsID) }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_arena_save_cache")
        }
    }

    public static func loadCache(from cachePath: String) -> (arena: VeloArenaHandle, fseventsID: UInt64)? {
        var eventID: UInt64 = 0
        guard let ptr = cachePath.withCString({ velo_arena_load_cache($0, &eventID) }) else {
            return nil
        }
        return (VeloArenaHandle(adopting: ptr), eventID)
    }

    @discardableResult
    public func crawlTree(rootPath: String, options: VeloCrawlOptionsSwift = .init()) throws -> UInt32 {
        guard let ptr = rawPointer else {
            throw VeloCoreError(errnoCode: EINVAL, operation: "velo_crawl_tree", message: "Arena destroyed")
        }
        var cOpts = VeloCrawlOptions(
            max_threads: options.maxThreads,
            max_depth: options.maxDepth,
            include_hidden: options.includeHidden,
            skip_dataless_contents: options.skipDatalessContents,
            local_mounts_only: options.localMountsOnly
        )
        var added: UInt32 = 0
        let rc = rootPath.withCString { cPath in
            velo_crawl_tree(ptr, cPath, &cOpts, &added)
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_crawl_tree")
        }
        return added
    }

    private final class CrawlProgressBox: @unchecked Sendable {
        let handler: @Sendable (UInt32, UInt32) -> Void
        init(handler: @escaping @Sendable (UInt32, UInt32) -> Void) {
            self.handler = handler
        }
    }

    @discardableResult
    public func crawlTreeStreaming(
        rootPath: String,
        maxThreads: UInt32 = 6,
        maxDepth: UInt32 = 64,
        maxNodes: UInt32 = 1_500_000,
        includeHidden: Bool = false,
        skipDatalessContents: Bool = true,
        localMountsOnly: Bool = true,
        skipSlowVirtualDirs: Bool = false,
        progressIntervalNodes: UInt32 = 4096,
        cancelFlag: VeloCancelFlag? = nil,
        onProgress: (@Sendable (_ nodesIndexed: UInt32, _ dirsVisited: UInt32) -> Void)? = nil
    ) throws -> VeloCrawlStreamingResult {
        guard let ptr = rawPointer else {
            throw VeloCoreError(errnoCode: EINVAL, operation: "velo_crawl_tree_ex", message: "Arena destroyed")
        }
        let progBox = onProgress.map { CrawlProgressBox(handler: $0) }
        let progCtx = progBox.map { Unmanaged.passUnretained($0).toOpaque() }
        let cProg: VeloCrawlProgressCallback? = progBox == nil ? nil : { ctx, nodes, dirs in
            guard let ctx else { return }
            let box = Unmanaged<CrawlProgressBox>.fromOpaque(ctx).takeUnretainedValue()
            box.handler(nodes, dirs)
        }
        var cOpts = VeloCrawlOptionsEx(
            max_threads: maxThreads,
            max_depth: maxDepth,
            max_nodes: maxNodes,
            include_hidden: includeHidden,
            skip_dataless_contents: skipDatalessContents,
            local_mounts_only: localMountsOnly,
            skip_slow_virtual_dirs: skipSlowVirtualDirs,
            cancel_flag: cancelFlag?.rawPointer,
            progress_cb: cProg,
            progress_ctx: progCtx,
            progress_interval_nodes: progressIntervalNodes
        )
        var rootID: VeloNodeID = VELO_NODE_INVALID
        var added: UInt32 = 0
        var cancelled = false
        let rc = withExtendedLifetime((progBox, cancelFlag)) {
            rootPath.withCString { cPath in
                velo_crawl_tree_ex(ptr, cPath, &cOpts, &rootID, &added, &cancelled)
            }
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_crawl_tree_ex")
        }
        return VeloCrawlStreamingResult(rootNodeID: rootID, nodesAdded: added, cancelled: cancelled)
    }

    public func evalPipe(
        _ spec: VeloPipeEvalSpecSwift,
        cancelFlag: VeloCancelFlag? = nil
    ) throws -> VeloPipeEvalOutput {
        guard let ptr = rawPointer else {
            throw VeloCoreError(errnoCode: EINVAL, operation: "velo_pipe_eval_arena", message: "Arena destroyed")
        }

        let fuzzyCStr = spec.fuzzyQuery.flatMap { $0.isEmpty ? nil : strdup($0) }
        defer { if let fuzzyCStr { free(fuzzyCStr) } }

        let extCStrs = spec.extensions.map { strdup($0) }
        defer { for p in extCStrs { if let p { free(p) } } }
        let extPtrs: [UnsafePointer<CChar>?] = extCStrs.map { $0.map { UnsafePointer($0) } }

        let exExtCStrs = spec.excludedExtensions.map { strdup($0) }
        defer { for p in exExtCStrs { if let p { free(p) } } }
        let exExtPtrs: [UnsafePointer<CChar>?] = exExtCStrs.map { $0.map { UnsafePointer($0) } }

        let regexPatCStrs = spec.regexFilters.map { strdup($0.pattern) }
        defer { for p in regexPatCStrs { if let p { free(p) } } }
        var cRegexFilters: [VeloRegexFilter] = []
        cRegexFilters.reserveCapacity(spec.regexFilters.count)
        for (idx, rf) in spec.regexFilters.enumerated() {
            cRegexFilters.append(VeloRegexFilter(
                pattern: regexPatCStrs[idx].map { UnsafePointer($0) },
                target: rf.target,
                case_sensitive: rf.caseSensitive,
                negated: rf.negated
            ))
        }

        var results = VeloPipeResults()
        let rc: Int32 = withExtendedLifetime(cancelFlag) {
            extPtrs.withUnsafeBufferPointer { extBuf in
                exExtPtrs.withUnsafeBufferPointer { exExtBuf in
                    cRegexFilters.withUnsafeBufferPointer { reBuf in
                        var cSpec = VeloPipeFilterSpec(
                            fuzzy_query: fuzzyCStr.map { UnsafePointer($0) },
                            type_filter: spec.typeFilter,
                            type_negated: spec.typeNegated,
                            semantic_type: spec.semanticType,
                            semantic_negated: spec.semanticNegated,
                            probe_extensionless_text: spec.probeExtensionlessText,
                            extensions: extBuf.baseAddress,
                            ext_count: extBuf.count,
                            excluded_extensions: exExtBuf.baseAddress,
                            excluded_ext_count: exExtBuf.count,
                            regex_filters: reBuf.baseAddress,
                            regex_count: reBuf.count,
                            min_size: spec.minSize,
                            max_size: spec.maxSize,
                            min_size_exclusive: spec.minSizeExclusive,
                            max_size_exclusive: spec.maxSizeExclusive,
                            mtime_after_sec: spec.mtimeAfterSec,
                            mtime_before_sec: spec.mtimeBeforeSec,
                            birthtime_after_sec: spec.birthtimeAfterSec,
                            birthtime_before_sec: spec.birthtimeBeforeSec,
                            min_depth: spec.minDepth,
                            max_depth: spec.maxDepth,
                            hidden_filter: spec.hiddenFilter,
                            dataless_filter: spec.datalessFilter,
                            executable_filter: spec.executableFilter,
                            git_filter: spec.gitFilter,
                            scope_parent_id: spec.scopeParentID,
                            exclude_scope_root: spec.excludeScopeRoot,
                            sort_key: spec.sortKey,
                            sort_ascending: spec.sortAscending,
                            max_results: spec.maxResults,
                            cancel_flag: cancelFlag?.rawPointer
                        )
                        return velo_pipe_eval_arena(ptr, &cSpec, &results)
                    }
                }
            }
        }
        defer { velo_pipe_results_free(&results) }

        if rc != 0 {
            if results.regex_error_index >= 0 {
                throw VeloCoreError(
                    errnoCode: EINVAL,
                    operation: "velo_pipe_eval_arena",
                    message: "Invalid regular expression at filter #\(results.regex_error_index + 1)"
                )
            }
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_pipe_eval_arena")
        }

        var items: [VeloFuzzyResultItem] = []
        items.reserveCapacity(results.count)
        if let base = results.matches {
            for i in 0..<results.count {
                let m = base[i]
                let posCount = min(Int(m.match_count), Int(VELO_MAX_MATCH_POSITIONS))
                let positions: [UInt16] = withUnsafeBytes(of: m.match_positions) { raw in
                    let typed = raw.bindMemory(to: UInt16.self)
                    return Array(typed.prefix(posCount))
                }
                items.append(VeloFuzzyResultItem(nodeID: m.node_id, score: m.score, matchPositions: positions))
            }
        }
        return VeloPipeEvalOutput(
            matches: items,
            totalMatched: results.total_matched,
            nodesScanned: results.nodes_scanned,
            elapsedMs: results.elapsed_ms,
            cancelled: results.cancelled,
            regexErrorIndex: Int(results.regex_error_index)
        )
    }

    public func fuzzySearch(
        query rawQuery: String,
        scopeParentID: UInt32 = VELO_NODE_INVALID,
        maxResults: Int = 500
    ) throws -> VeloFuzzySearchOutput {
        guard let ptr = rawPointer else {
            throw VeloCoreError(errnoCode: EINVAL, operation: "velo_fuzzy_search", message: "Arena destroyed")
        }
        var parsed = VeloParsedQuery()
        let parseRC = rawQuery.withCString { velo_query_parse($0, &parsed) }
        guard parseRC == 0 else {
            velo_query_free(&parsed)
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EINVAL, operation: "velo_query_parse")
        }
        defer { velo_query_free(&parsed) }

        var results = VeloFuzzyResults()
        let searchRC = velo_fuzzy_search(ptr, &parsed, scopeParentID, maxResults, &results)
        defer { velo_fuzzy_results_free(&results) }
        guard searchRC == 0 else {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_fuzzy_search")
        }

        var items: [VeloFuzzyResultItem] = []
        items.reserveCapacity(results.count)
        if let base = results.matches {
            for i in 0..<results.count {
                let m = base[i]
                let posCount = min(Int(m.match_count), Int(VELO_MAX_MATCH_POSITIONS))
                let positions: [UInt16] = withUnsafeBytes(of: m.match_positions) { raw in
                    let typed = raw.bindMemory(to: UInt16.self)
                    return Array(typed.prefix(posCount))
                }
                items.append(VeloFuzzyResultItem(nodeID: m.node_id, score: m.score, matchPositions: positions))
            }
        }
        return VeloFuzzySearchOutput(
            matches: items,
            stage1Survivors: results.stage1_survivors,
            elapsedMs: results.elapsed_ms
        )
    }
}

// MARK: - VeloWatcherHandle

/// Thread-safe RAII wrapper around `VeloWatcher *` with `@Sendable` event delivery.
public final class VeloWatcherHandle: @unchecked Sendable {
    public typealias EventHandler = @Sendable (_ path: String, _ eventFlags: UInt32) -> Void

    private final class CallbackBox: @unchecked Sendable {
        let handler: EventHandler
        init(handler: @escaping EventHandler) {
            self.handler = handler
        }
    }

    private let arena: VeloArenaHandle
    private let callbackBox: CallbackBox
    private let watcherState: OSAllocatedUnfairLock<SendableOpaqueBox>

    public init(arena: VeloArenaHandle, onEvent: @escaping EventHandler) throws {
        self.arena = arena
        self.callbackBox = CallbackBox(handler: onEvent)

        let ctxPtr = Unmanaged.passUnretained(callbackBox).toOpaque()
        let cCallback: VeloWatcherCallback = { ctx, cPath, flags in
            guard let ctx, let cPath else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
            box.handler(String(cString: cPath), flags)
        }

        guard let ptr = velo_watcher_create(arena.rawPointer, cCallback, ctxPtr) else {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_watcher_create")
        }
        self.watcherState = OSAllocatedUnfairLock(initialState: SendableOpaqueBox(pointer: ptr))
    }

    deinit {
        destroy()
    }

    public func destroy() {
        let box = watcherState.withLock { current -> SendableOpaqueBox in
            let p = current
            current = SendableOpaqueBox(pointer: nil)
            return p
        }
        if let ptr = box.pointer {
            // velo_watcher_destroy synchronously stops FSEvents and joins kq_thread.
            velo_watcher_destroy(ptr)
        }
    }

    public func watchDir(_ dirPath: String) throws {
        guard let ptr = watcherState.withLock({ $0 }).pointer else {
            throw VeloCoreError(errnoCode: EINVAL, operation: "velo_watcher_watch_dir", message: "Watcher destroyed")
        }
        let rc = dirPath.withCString { velo_watcher_watch_dir(ptr, $0) }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_watcher_watch_dir")
        }
    }

    public func startFSEvents(rootPath: String, sinceEventID: UInt64 = 0) throws {
        guard let ptr = watcherState.withLock({ $0 }).pointer else {
            throw VeloCoreError(errnoCode: EINVAL, operation: "velo_watcher_start_fsevents", message: "Watcher destroyed")
        }
        let rc = rootPath.withCString { velo_watcher_start_fsevents(ptr, $0, sinceEventID) }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_watcher_start_fsevents")
        }
    }

    public var latestEventID: UInt64 {
        guard let ptr = watcherState.withLock({ $0 }).pointer else { return 0 }
        return velo_watcher_latest_event_id(ptr)
    }
}

// MARK: - VeloVFS

public enum VeloVFS {
    public static func listDirBulk(path: String, includeHidden: Bool) throws -> VeloDirListingResult {
        var listing = VeloDirListing()
        let rc = path.withCString { velo_list_dir_bulk($0, includeHidden, &listing) }
        defer { velo_dir_listing_free(&listing) }

        if rc != 0 && listing.permission_denied {
            return VeloDirListingResult(
                entries: [],
                errorCode: listing.error_code != 0 ? listing.error_code : EACCES,
                isLocalVolume: listing.is_local_volume,
                permissionDenied: true
            )
        }
        if rc != 0 {
            let err = listing.error_code != 0 ? listing.error_code : (errno != 0 ? errno : EIO)
            throw VeloCoreError(errnoCode: err, operation: "velo_list_dir_bulk")
        }

        var items: [VeloDirEntryItem] = []
        items.reserveCapacity(listing.count)
        if let base = listing.entries {
            for i in 0..<listing.count {
                let e = base[i]
                let nameStr: String
                if let nPtr = e.name, e.name_len > 0 {
                    let raw = UnsafeBufferPointer(
                        start: UnsafeRawPointer(nPtr).assumingMemoryBound(to: UInt8.self),
                        count: Int(e.name_len)
                    )
                    nameStr = String(decoding: raw, as: UTF8.self)
                } else {
                    nameStr = ""
                }
                items.append(VeloDirEntryItem(
                    name: nameStr,
                    flags: e.flags,
                    logicalBytes: e.logical_bytes,
                    physicalBytes: e.physical_bytes,
                    mtimeSec: e.mtime_sec,
                    mtimeNsec: e.mtime_nsec,
                    birthtimeSec: e.birthtime_sec,
                    ino: e.ino,
                    dev: e.dev,
                    mode: e.mode,
                    uid: e.uid,
                    gid: e.gid,
                    bsdFlags: e.bsd_flags,
                    nlink: e.nlink
                ))
            }
        }
        return VeloDirListingResult(
            entries: items,
            errorCode: listing.error_code,
            isLocalVolume: listing.is_local_volume,
            permissionDenied: listing.permission_denied
        )
    }

    public static func statClassify(path: String) -> VeloStatClassification {
        var err: Int32 = 0
        var size: UInt64 = 0
        var flags: UInt32 = 0
        var mode: mode_t = 0
        let kind = path.withCString { velo_stat_classify($0, &err, &size, &flags, &mode) }
        return VeloStatClassification(kind: kind, errorCode: err, size: size, flags: flags, mode: mode)
    }

    public static func normalizeFirmlink(path: String) -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let ok = path.withCString { cPath in
            buf.withUnsafeMutableBufferPointer { out in
                velo_normalize_firmlink(cPath, out.baseAddress, out.count)
            }
        }
        guard ok else { return path }
        return buf.withUnsafeBufferPointer { b in
            String(cString: b.baseAddress!)
        }
    }

    public static func isLocalMount(path: String) -> Bool {
        var err: Int32 = 0
        return path.withCString { velo_is_local_mount($0, &err) }
    }

    public static func contentSearch(
        rootOrFile: String,
        pattern: String,
        useRegex: Bool = false,
        caseSensitive: Bool = false,
        maxMatches: Int = 2000
    ) throws -> VeloContentSearchOutput {
        var results = VeloContentResults()
        let rc = rootOrFile.withCString { cRoot in
            pattern.withCString { cPat in
                velo_content_search(cRoot, cPat, useRegex, caseSensitive, maxMatches, &results)
            }
        }
        defer { velo_content_results_free(&results) }

        guard rc == 0 else {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_content_search")
        }

        var items: [VeloContentMatchItem] = []
        items.reserveCapacity(results.count)
        if let base = results.matches {
            for i in 0..<results.count {
                let m = base[i]
                let filePath = m.file_path.map { String(cString: $0) } ?? ""
                let preview = m.line_preview.map { String(cString: $0) } ?? ""
                items.append(VeloContentMatchItem(
                    filePath: filePath,
                    lineNumber: m.line_number,
                    byteOffset: m.byte_offset,
                    matchColumn: m.match_col,
                    matchLength: m.match_len,
                    linePreview: preview
                ))
            }
        }
        return VeloContentSearchOutput(
            matches: items,
            filesScanned: results.files_scanned,
            filesSkippedDataless: results.files_skipped_dataless,
            filesSkippedBinary: results.files_skipped_binary,
            elapsedMs: results.elapsed_ms
        )
    }

    public static func contentSearchFiles(
        paths: [String],
        pattern: String,
        useRegex: Bool = false,
        caseSensitive: Bool = false,
        stopAfterFirstPerFile: Bool = false,
        maxMatches: Int = 2000,
        cancelFlag: VeloCancelFlag? = nil
    ) throws -> VeloContentSearchOutput {
        guard !paths.isEmpty else {
            return VeloContentSearchOutput(matches: [], filesScanned: 0, filesSkippedDataless: 0, filesSkippedBinary: 0, elapsedMs: 0)
        }
        let cPaths = paths.map { strdup($0) }
        defer { for p in cPaths { if let p { free(p) } } }
        let ptrs: [UnsafePointer<CChar>?] = cPaths.map { $0.map { UnsafePointer($0) } }

        var results = VeloContentResults()
        let rc: Int32 = withExtendedLifetime(cancelFlag) {
            ptrs.withUnsafeBufferPointer { buf in
                pattern.withCString { cPat in
                    velo_content_search_files(
                        buf.baseAddress,
                        buf.count,
                        cPat,
                        useRegex,
                        caseSensitive,
                        stopAfterFirstPerFile,
                        maxMatches,
                        cancelFlag?.rawPointer,
                        &results
                    )
                }
            }
        }
        defer { velo_content_results_free(&results) }
        guard rc == 0 else {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EINVAL, operation: "velo_content_search_files")
        }

        var items: [VeloContentMatchItem] = []
        items.reserveCapacity(results.count)
        if let base = results.matches {
            for i in 0..<results.count {
                let m = base[i]
                let filePath = m.file_path.map { String(cString: $0) } ?? ""
                let preview = m.line_preview.map { String(cString: $0) } ?? ""
                items.append(VeloContentMatchItem(
                    filePath: filePath,
                    lineNumber: m.line_number,
                    byteOffset: m.byte_offset,
                    matchColumn: m.match_col,
                    matchLength: m.match_len,
                    linePreview: preview
                ))
            }
        }
        return VeloContentSearchOutput(
            matches: items,
            filesScanned: results.files_scanned,
            filesSkippedDataless: results.files_skipped_dataless,
            filesSkippedBinary: results.files_skipped_binary,
            elapsedMs: results.elapsed_ms
        )
    }

    public static func isTextFileProbe(path: String) -> Bool {
        path.withCString { velo_file_is_text_probe($0) }
    }

    /// Direct scalar Smith-Waterman fuzzy score helper for UI ranking (e.g. Command Palette).
    public static func fuzzyScore(candidate: String, pattern: String, caseSensitive: Bool = false, isBasename: Bool = true) -> (score: Int32, positions: [UInt16]) {
        var positions = [UInt16](repeating: 0, count: Int(VELO_MAX_MATCH_POSITIONS))
        var posCount: UInt16 = 0
        let candUTF8 = Array(candidate.utf8)
        let patUTF8 = Array(pattern.utf8)
        let score: Int32 = candUTF8.withUnsafeBytes { cRaw in
            patUTF8.withUnsafeBytes { pRaw in
                positions.withUnsafeMutableBufferPointer { posBuf in
                    velo_sw_score_scalar(
                        cRaw.bindMemory(to: CChar.self).baseAddress,
                        candUTF8.count,
                        pRaw.bindMemory(to: CChar.self).baseAddress,
                        patUTF8.count,
                        caseSensitive,
                        isBasename,
                        posBuf.baseAddress,
                        &posCount
                    )
                }
            }
        }
        return (score, Array(positions.prefix(min(Int(posCount), Int(VELO_MAX_MATCH_POSITIONS)))))
    }
}

// MARK: - VeloIO

public enum VeloIO {
    public static var defaultLedgerPath: String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport.appendingPathComponent("VeloFS", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("io_ledger.tsv").path
    }

    private final class ProgressBox {
        let callback: @Sendable (VeloIOProgressSnapshot) -> Bool
        init(callback: @escaping @Sendable (VeloIOProgressSnapshot) -> Bool) {
            self.callback = callback
        }
    }

    @discardableResult
    public static func cloneOrCopy(
        src: String,
        dst: String,
        verifyBlake3: Bool = true,
        recordUndo: Bool = true,
        ledgerPath: String? = defaultLedgerPath,
        progress: (@Sendable (VeloIOProgressSnapshot) -> Bool)? = nil
    ) throws -> Bool {
        var usedClone = false
        let box = progress.map { ProgressBox(callback: $0) }
        let boxPtr = box.map { Unmanaged.passUnretained($0).toOpaque() }
        let cProgress: VeloIOProgressCallback? = box == nil ? nil : { ctx, progPtr in
            guard let ctx, let progPtr else { return true }
            let b = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
            let p = progPtr.pointee
            return b.callback(VeloIOProgressSnapshot(
                bytesDone: p.bytes_done,
                bytesTotal: p.bytes_total,
                itemsDone: p.items_done,
                itemsTotal: p.items_total,
                usedAPFSClone: p.used_apfs_clone,
                cancelled: p.cancelled
            ))
        }

        let rc = withExtendedLifetime(box) {
            src.withCString { cSrc in
                dst.withCString { cDst in
                    withOptionalCString(ledgerPath) { cLedger in
                        velo_io_clone_or_copy(
                            cSrc,
                            cDst,
                            verifyBlake3,
                            recordUndo,
                            cLedger,
                            cProgress,
                            boxPtr,
                            &usedClone
                        )
                    }
                }
            }
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_io_clone_or_copy")
        }
        return usedClone
    }

    public static func moveExcl(
        src: String,
        dst: String,
        recordUndo: Bool = true,
        ledgerPath: String? = defaultLedgerPath
    ) throws {
        let rc = src.withCString { cSrc in
            dst.withCString { cDst in
                withOptionalCString(ledgerPath) { cLedger in
                    velo_io_move_excl(cSrc, cDst, recordUndo, cLedger)
                }
            }
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_io_move_excl")
        }
    }

    public static func swapAtomic(
        pathA: String,
        pathB: String,
        recordUndo: Bool = true,
        ledgerPath: String? = defaultLedgerPath
    ) throws {
        let rc = pathA.withCString { cA in
            pathB.withCString { cB in
                withOptionalCString(ledgerPath) { cLedger in
                    velo_io_swap_atomic(cA, cB, recordUndo, cLedger)
                }
            }
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_io_swap_atomic")
        }
    }

    @discardableResult
    public static func trash(
        path: String,
        recordUndo: Bool = true,
        ledgerPath: String? = defaultLedgerPath
    ) throws -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let rc = path.withCString { cPath in
            withOptionalCString(ledgerPath) { cLedger in
                buf.withUnsafeMutableBufferPointer { outBuf in
                    velo_io_trash(cPath, recordUndo, cLedger, outBuf.baseAddress, outBuf.count)
                }
            }
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_io_trash")
        }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    public static func analyzeConflicts(srcDir: String, dstDir: String) throws -> [VeloConflictItem] {
        var matrix = VeloConflictMatrix()
        let rc = srcDir.withCString { cSrc in
            dstDir.withCString { cDst in
                velo_io_analyze_conflicts(cSrc, cDst, &matrix)
            }
        }
        defer { velo_io_conflict_matrix_free(&matrix) }
        guard rc == 0 else {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_io_analyze_conflicts")
        }

        var items: [VeloConflictItem] = []
        items.reserveCapacity(matrix.count)
        if let base = matrix.entries {
            for i in 0..<matrix.count {
                let e = base[i]
                items.append(VeloConflictItem(
                    relPath: e.rel_path.map { String(cString: $0) } ?? "",
                    srcPath: e.src_path.map { String(cString: $0) } ?? "",
                    dstPath: e.dst_path.map { String(cString: $0) } ?? "",
                    srcSize: e.src_size,
                    dstSize: e.dst_size,
                    srcMtime: e.src_mtime,
                    dstMtime: e.dst_mtime,
                    kind: VeloConflictKindSwift(cValue: e.kind),
                    resolution: VeloConflictResolutionSwift(cValue: e.resolution)
                ))
            }
        }
        return items
    }

    public static func applyConflicts(
        _ items: [VeloConflictItem],
        isMove: Bool,
        ledgerPath: String? = defaultLedgerPath
    ) throws {
        var cEntries: [VeloConflictEntry] = items.map { item in
            VeloConflictEntry(
                rel_path: strdup(item.relPath),
                src_path: strdup(item.srcPath),
                dst_path: strdup(item.dstPath),
                src_size: item.srcSize,
                dst_size: item.dstSize,
                src_mtime: item.srcMtime,
                dst_mtime: item.dstMtime,
                kind: item.kind.cValue,
                resolution: item.resolution.cValue
            )
        }
        defer {
            for e in cEntries {
                free(e.rel_path)
                free(e.src_path)
                free(e.dst_path)
            }
        }
        let rc = cEntries.withUnsafeMutableBufferPointer { buf in
            var matrix = VeloConflictMatrix(entries: buf.baseAddress, count: buf.count)
            return withOptionalCString(ledgerPath) { cLedger in
                velo_io_apply_conflicts(&matrix, isMove, cLedger)
            }
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_io_apply_conflicts")
        }
    }

    @discardableResult
    public static func undoLast(ledgerPath: String? = defaultLedgerPath) throws -> String {
        var buf = [CChar](repeating: 0, count: 1024)
        let rc = withOptionalCString(ledgerPath) { cLedger in
            buf.withUnsafeMutableBufferPointer { out in
                velo_io_undo_last(cLedger, out.baseAddress, out.count)
            }
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : ENOENT, operation: "velo_io_undo_last")
        }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    @discardableResult
    public static func redoLast(ledgerPath: String? = defaultLedgerPath) throws -> String {
        var buf = [CChar](repeating: 0, count: 1024)
        let rc = withOptionalCString(ledgerPath) { cLedger in
            buf.withUnsafeMutableBufferPointer { out in
                velo_io_redo_last(cLedger, out.baseAddress, out.count)
            }
        }
        if rc != 0 {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : ENOENT, operation: "velo_io_redo_last")
        }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    public static func findBusyPIDs(mountOrPath: String) throws -> [VeloBusyPIDItem] {
        var list = VeloBusyPIDList()
        let rc = mountOrPath.withCString { velo_io_find_busy_pids($0, &list) }
        defer { velo_io_busy_pids_free(&list) }
        guard rc == 0 else {
            throw VeloCoreError(errnoCode: errno != 0 ? errno : EIO, operation: "velo_io_find_busy_pids")
        }
        var out: [VeloBusyPIDItem] = []
        out.reserveCapacity(list.count)
        if let base = list.items {
            for i in 0..<list.count {
                let item = base[i]
                out.append(VeloBusyPIDItem(
                    pid: item.pid,
                    processName: decodeFixedCString(item.proc_name),
                    openPath: decodeFixedCString(item.open_path)
                ))
            }
        }
        return out
    }
}

private func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    if let string {
        return string.withCString { body($0) }
    }
    return body(nil)
}
