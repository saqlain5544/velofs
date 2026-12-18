import Darwin
import Foundation
import os

public struct BatchRenameSpec: Sendable, Equatable {
    public var pattern: String
    public var replacement: String
    public var useRegex: Bool
    public var caseSensitive: Bool
    public var startCounter: Int
    public var counterStep: Int
    public var counterPadding: Int

    public init(
        pattern: String,
        replacement: String,
        useRegex: Bool = true,
        caseSensitive: Bool = false,
        startCounter: Int = 1,
        counterStep: Int = 1,
        counterPadding: Int = 2
    ) {
        self.pattern = pattern
        self.replacement = replacement
        self.useRegex = useRegex
        self.caseSensitive = caseSensitive
        self.startCounter = startCounter
        self.counterStep = counterStep
        self.counterPadding = counterPadding
    }
}

public struct BatchRenamePreviewRow: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case unchanged
        case ready
        case caseOnlyRename
        case cycleParticipant
        case collision(String)
        case invalidName(String)

        public var isExecutable: Bool {
            switch self {
            case .ready, .caseOnlyRename, .cycleParticipant:
                return true
            case .unchanged, .collision, .invalidName:
                return false
            }
        }

        public var isError: Bool {
            switch self {
            case .collision, .invalidName:
                return true
            default:
                return false
            }
        }

        public var label: String {
            switch self {
            case .unchanged: return "Unchanged"
            case .ready: return "Ready"
            case .caseOnlyRename: return "Case-Only (2-Phase)"
            case .cycleParticipant: return "Cycle/Chain (2-Phase)"
            case .collision(let msg): return "Collision: \(msg)"
            case .invalidName(let msg): return "Invalid: \(msg)"
            }
        }
    }

    public let sourceURL: URL
    public let originalName: String
    public let proposedName: String
    public let destinationURL: URL
    public let status: Status
    public let needsTwoPhaseTemp: Bool

    public init(
        sourceURL: URL,
        originalName: String,
        proposedName: String,
        destinationURL: URL,
        status: Status,
        needsTwoPhaseTemp: Bool
    ) {
        self.sourceURL = sourceURL
        self.originalName = originalName
        self.proposedName = proposedName
        self.destinationURL = destinationURL
        self.status = status
        self.needsTwoPhaseTemp = needsTwoPhaseTemp
    }
}

public struct BatchRenamePair: Sendable, Equatable {
    public let sourceURL: URL
    public let destinationURL: URL
    public let needsTwoPhaseTemp: Bool

    public init(sourceURL: URL, destinationURL: URL, needsTwoPhaseTemp: Bool) {
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.needsTwoPhaseTemp = needsTwoPhaseTemp
    }
}

public struct BatchRenameExecutionResult: Sendable, Equatable {
    public let id: UUID
    public let renamedCount: Int
    public let usedTwoPhaseCount: Int
    public let pairs: [BatchRenamePair]

    public init(id: UUID = UUID(), renamedCount: Int, usedTwoPhaseCount: Int, pairs: [BatchRenamePair]) {
        self.id = id
        self.renamedCount = renamedCount
        self.usedTwoPhaseCount = usedTwoPhaseCount
        self.pairs = pairs
    }
}

public enum BatchRenameError: Error, Sendable, LocalizedError {
    case invalidRegex(String)
    case unresolvedCollisions([String])
    case renameFailed(source: String, destination: String, errnoCode: Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidRegex(let msg):
            return "Invalid regex pattern: \(msg)"
        case .unresolvedCollisions(let items):
            return "Cannot execute batch rename due to collisions: \(items.joined(separator: ", "))"
        case .renameFailed(let src, let dst, let code):
            return "Failed renaming '\(src)' -> '\(dst)': \(String(cString: strerror(code))) (errno \(code))"
        }
    }
}

/// Thread-safe undo/redo history for batch renames (and unified undo ledger integration).
public final class BatchRenameUndoStore: @unchecked Sendable {
    public static let shared = BatchRenameUndoStore()

    private struct State: Sendable {
        var undoStack: [BatchRenameExecutionResult] = []
        var redoStack: [BatchRenameExecutionResult] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func push(_ result: BatchRenameExecutionResult) {
        state.withLock { s in
            s.undoStack.append(result)
            s.redoStack.removeAll()
        }
    }

    public var canUndo: Bool {
        state.withLock { !$0.undoStack.isEmpty }
    }

    public var canRedo: Bool {
        state.withLock { !$0.redoStack.isEmpty }
    }

    @discardableResult
    public func undoLast() throws -> BatchRenameExecutionResult? {
        guard let item = state.withLock({ s -> BatchRenameExecutionResult? in
            guard !s.undoStack.isEmpty else { return nil }
            return s.undoStack.removeLast()
        }) else {
            return nil
        }
        try BatchRenamer.undo(item)
        state.withLock { $0.redoStack.append(item) }
        return item
    }

    @discardableResult
    public func redoLast() throws -> BatchRenameExecutionResult? {
        guard let item = state.withLock({ s -> BatchRenameExecutionResult? in
            guard !s.redoStack.isEmpty else { return nil }
            return s.redoStack.removeLast()
        }) else {
            return nil
        }
        try BatchRenamer.redo(item)
        state.withLock { $0.undoStack.append(item) }
        return item
    }
}

public enum BatchRenamer {

    public static func plan(urls: [URL], spec: BatchRenameSpec) throws -> [BatchRenamePreviewRow] {
        let regex: NSRegularExpression?
        if spec.useRegex && !spec.pattern.isEmpty {
            let opts: NSRegularExpression.Options = spec.caseSensitive ? [] : [.caseInsensitive]
            do {
                regex = try NSRegularExpression(pattern: spec.pattern, options: opts)
            } catch {
                throw BatchRenameError.invalidRegex(error.localizedDescription)
            }
        } else {
            regex = nil
        }

        struct Draft {
            let srcURL: URL
            let dirURL: URL
            let originalName: String
            let proposedName: String
            let dstURL: URL
            let invalidReason: String?
        }

        var drafts: [Draft] = []
        drafts.reserveCapacity(urls.count)

        for (index, url) in urls.enumerated() {
            let orig = url.lastPathComponent
            let dir = url.deletingLastPathComponent()
            let counterValue = spec.startCounter + index * spec.counterStep
            let counterStr = formatCounter(counterValue, padding: spec.counterPadding)

            let proposed = computeProposedName(
                original: orig,
                spec: spec,
                regex: regex,
                counterString: counterStr
            )

            let invalidReason: String?
            if proposed.isEmpty {
                invalidReason = "Empty filename"
            } else if proposed == "." || proposed == ".." || proposed.contains("/") || proposed.contains("\0") {
                invalidReason = "Illegal path characters"
            } else {
                invalidReason = nil
            }

            let dst = dir.appendingPathComponent(proposed, isDirectory: url.hasDirectoryPath)
            drafts.append(Draft(
                srcURL: url,
                dirURL: dir,
                originalName: orig,
                proposedName: proposed,
                dstURL: dst,
                invalidReason: invalidReason
            ))
        }

        // Build lookup maps per normalized path (case-insensitive check for APFS safety)
        var sourceSetExact: Set<String> = []
        var sourceSetLower: Set<String> = []
        var changedDestCountsLower: [String: Int] = [:]

        for d in drafts {
            sourceSetExact.insert(d.srcURL.path)
            sourceSetLower.insert(d.srcURL.path.lowercased())
            if d.proposedName != d.originalName {
                let key = d.dstURL.path.lowercased()
                changedDestCountsLower[key, default: 0] += 1
            }
        }

        // Identify rows
        var rows: [BatchRenamePreviewRow] = []
        rows.reserveCapacity(drafts.count)

        for d in drafts {
            if let invalid = d.invalidReason {
                rows.append(BatchRenamePreviewRow(
                    sourceURL: d.srcURL,
                    originalName: d.originalName,
                    proposedName: d.proposedName,
                    destinationURL: d.dstURL,
                    status: .invalidName(invalid),
                    needsTwoPhaseTemp: false
                ))
                continue
            }

            if d.proposedName == d.originalName {
                rows.append(BatchRenamePreviewRow(
                    sourceURL: d.srcURL,
                    originalName: d.originalName,
                    proposedName: d.proposedName,
                    destinationURL: d.dstURL,
                    status: .unchanged,
                    needsTwoPhaseTemp: false
                ))
                continue
            }

            let dstLower = d.dstURL.path.lowercased()
            let srcLower = d.srcURL.path.lowercased()

            // Duplicate destination within batch
            if (changedDestCountsLower[dstLower] ?? 0) > 1 {
                rows.append(BatchRenamePreviewRow(
                    sourceURL: d.srcURL,
                    originalName: d.originalName,
                    proposedName: d.proposedName,
                    destinationURL: d.dstURL,
                    status: .collision("Duplicate target '\(d.proposedName)'"),
                    needsTwoPhaseTemp: false
                ))
                continue
            }

            // Case-only self rename (e.g. foo.txt -> Foo.txt)
            if srcLower == dstLower && d.originalName != d.proposedName {
                rows.append(BatchRenamePreviewRow(
                    sourceURL: d.srcURL,
                    originalName: d.originalName,
                    proposedName: d.proposedName,
                    destinationURL: d.dstURL,
                    status: .caseOnlyRename,
                    needsTwoPhaseTemp: true
                ))
                continue
            }

            // Destination is another source in the batch -> cycle or chain (a->b, b->a or a->b, b->c)
            if sourceSetLower.contains(dstLower) {
                // Verify that the other source is itself moving away; if it's unchanged, that's a collision!
                let targetIsUnchanged = drafts.contains {
                    $0.srcURL.path.lowercased() == dstLower && $0.proposedName == $0.originalName
                }
                if targetIsUnchanged {
                    rows.append(BatchRenamePreviewRow(
                        sourceURL: d.srcURL,
                        originalName: d.originalName,
                        proposedName: d.proposedName,
                        destinationURL: d.dstURL,
                        status: .collision("Target '\(d.proposedName)' is kept unchanged"),
                        needsTwoPhaseTemp: false
                    ))
                } else {
                    rows.append(BatchRenamePreviewRow(
                        sourceURL: d.srcURL,
                        originalName: d.originalName,
                        proposedName: d.proposedName,
                        destinationURL: d.dstURL,
                        status: .cycleParticipant,
                        needsTwoPhaseTemp: true
                    ))
                }
                continue
            }

            // Destination already exists on disk outside the batch
            var st = stat()
            if lstat(d.dstURL.path, &st) == 0 {
                rows.append(BatchRenamePreviewRow(
                    sourceURL: d.srcURL,
                    originalName: d.originalName,
                    proposedName: d.proposedName,
                    destinationURL: d.dstURL,
                    status: .collision("'\(d.proposedName)' already exists"),
                    needsTwoPhaseTemp: false
                ))
                continue
            }

            rows.append(BatchRenamePreviewRow(
                sourceURL: d.srcURL,
                originalName: d.originalName,
                proposedName: d.proposedName,
                destinationURL: d.dstURL,
                status: .ready,
                needsTwoPhaseTemp: false
            ))
        }

        return rows
    }

    @discardableResult
    public static func execute(
        rows: [BatchRenamePreviewRow],
        undoStore: BatchRenameUndoStore? = .shared
    ) throws -> BatchRenameExecutionResult {
        let errors = rows.compactMap { row -> String? in
            if row.status.isError {
                return "\(row.originalName): \(row.status.label)"
            }
            return nil
        }
        if !errors.isEmpty {
            throw BatchRenameError.unresolvedCollisions(errors)
        }

        let pairs = rows
            .filter { $0.status.isExecutable }
            .map { BatchRenamePair(sourceURL: $0.sourceURL, destinationURL: $0.destinationURL, needsTwoPhaseTemp: $0.needsTwoPhaseTemp) }

        let usedTwoPhase = try executePairs(pairs)
        let result = BatchRenameExecutionResult(
            renamedCount: pairs.count,
            usedTwoPhaseCount: usedTwoPhase,
            pairs: pairs
        )
        if !pairs.isEmpty {
            undoStore?.push(result)
        }
        return result
    }

    public static func undo(_ result: BatchRenameExecutionResult) throws {
        let reversedPairs = result.pairs.reversed().map { pair in
            BatchRenamePair(
                sourceURL: pair.destinationURL,
                destinationURL: pair.sourceURL,
                needsTwoPhaseTemp: pair.needsTwoPhaseTemp
            )
        }
        _ = try executePairs(reversedPairs)
    }

    public static func redo(_ result: BatchRenameExecutionResult) throws {
        _ = try executePairs(result.pairs)
    }

    // MARK: - Two-Phase Atomic Execution via renamex_np

    @discardableResult
    private static func executePairs(_ pairs: [BatchRenamePair]) throws -> Int {
        guard !pairs.isEmpty else { return 0 }

        var directPairs: [BatchRenamePair] = []
        var stagedPairs: [(pair: BatchRenamePair, tempURL: URL)] = []

        let batchUUID = UUID().uuidString.prefix(8)
        for (idx, pair) in pairs.enumerated() {
            if pair.needsTwoPhaseTemp {
                let dir = pair.sourceURL.deletingLastPathComponent()
                let tempName = ".velofs_ren_\(batchUUID)_\(idx)"
                let tempURL = dir.appendingPathComponent(tempName, isDirectory: pair.sourceURL.hasDirectoryPath)
                stagedPairs.append((pair, tempURL))
            } else {
                directPairs.append(pair)
            }
        }

        // Phase 0: Direct non-conflicting renames
        var completedDirect: [BatchRenamePair] = []
        do {
            for pair in directPairs {
                try atomicRenameExcl(from: pair.sourceURL.path, to: pair.destinationURL.path)
                completedDirect.append(pair)
            }
        } catch {
            // Rollback direct renames
            for pair in completedDirect.reversed() {
                try? atomicRenameExcl(from: pair.destinationURL.path, to: pair.sourceURL.path)
            }
            throw error
        }

        // Phase 1: Stage case-only / cyclical participants to unique temporary names
        var movedToTemp: [(pair: BatchRenamePair, tempURL: URL)] = []
        do {
            for item in stagedPairs {
                try atomicRenameExcl(from: item.pair.sourceURL.path, to: item.tempURL.path)
                movedToTemp.append(item)
            }
        } catch {
            for item in movedToTemp.reversed() {
                try? atomicRenameExcl(from: item.tempURL.path, to: item.pair.sourceURL.path)
            }
            for pair in completedDirect.reversed() {
                try? atomicRenameExcl(from: pair.destinationURL.path, to: pair.sourceURL.path)
            }
            throw error
        }

        // Phase 2: Move temp files to final destinations
        var movedToFinal: [(pair: BatchRenamePair, tempURL: URL)] = []
        do {
            for item in movedToTemp {
                try atomicRenameExcl(from: item.tempURL.path, to: item.pair.destinationURL.path)
                movedToFinal.append(item)
            }
        } catch {
            // Rollback Phase 2 -> temp, then Phase 1 -> source, then direct -> source
            for item in movedToFinal.reversed() {
                try? atomicRenameExcl(from: item.pair.destinationURL.path, to: item.tempURL.path)
            }
            for item in movedToTemp.reversed() {
                try? atomicRenameExcl(from: item.tempURL.path, to: item.pair.sourceURL.path)
            }
            for pair in completedDirect.reversed() {
                try? atomicRenameExcl(from: pair.destinationURL.path, to: pair.sourceURL.path)
            }
            throw error
        }

        return stagedPairs.count
    }

    private static func atomicRenameExcl(from src: String, to dst: String) throws {
        let rc = src.withCString { cSrc in
            dst.withCString { cDst in
                Darwin.renamex_np(cSrc, cDst, UInt32(RENAME_EXCL))
            }
        }
        if rc != 0 {
            throw BatchRenameError.renameFailed(source: src, destination: dst, errnoCode: errno)
        }
    }

    // MARK: - Pattern Substitution

    private static func formatCounter(_ value: Int, padding: Int) -> String {
        if padding <= 1 { return String(value) }
        return String(format: "%0*d", padding, value)
    }

    private static func computeProposedName(
        original: String,
        spec: BatchRenameSpec,
        regex: NSRegularExpression?,
        counterString: String
    ) -> String {
        let templateWithCounter = spec.replacement.replacingOccurrences(of: "{n}", with: counterString)
        if spec.pattern.isEmpty {
            // If pattern is empty and template uses {n} or static text, allow prefix/counter replacement or keep original
            return spec.replacement.isEmpty ? original : templateWithCounter
        }

        if let regex {
            let nsOrig = original as NSString
            let fullRange = NSRange(location: 0, length: nsOrig.length)
            return regex.stringByReplacingMatches(in: original, options: [], range: fullRange, withTemplate: templateWithCounter)
        } else {
            let compareOpts: String.CompareOptions = spec.caseSensitive ? [] : [.caseInsensitive]
            return original.replacingOccurrences(of: spec.pattern, with: templateWithCounter, options: compareOpts)
        }
    }
}
