import Foundation
import os
import VeloCoreSwift

public enum VeloJobKind: String, Sendable {
    case copy = "Clone / Copy"
    case move = "Move"
    case trash = "Trash"
    case swap = "Atomic Swap"
    case merge = "Conflict Merge"
    case batchRename = "Batch Rename"
}

public enum VeloJobStatus: String, Sendable {
    case running = "Running"
    case paused = "Paused"
    case completed = "Completed"
    case failed = "Failed"
    case cancelled = "Cancelled"
}

public struct VeloFileJob: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let kind: VeloJobKind
    public let title: String
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    public var itemsDone: UInt32
    public var itemsTotal: UInt32
    public var throughputMBps: Double
    public var iops: Double
    public var usedAPFSClone: Bool
    public var status: VeloJobStatus
    public var errorMessage: String?
    public let startedAt: Date
    public var finishedAt: Date?

    public var fractionCompleted: Double {
        if bytesTotal > 0 {
            return min(1.0, max(0.0, Double(bytesDone) / Double(bytesTotal)))
        }
        if itemsTotal > 0 {
            return min(1.0, max(0.0, Double(itemsDone) / Double(itemsTotal)))
        }
        return status == .completed ? 1.0 : 0.0
    }
}

public struct VeloUndoRecord: Sendable, Identifiable, Equatable {
    public enum Kind: Sendable, Equatable {
        case ioLedger
        case batchRename(BatchRenameExecutionResult)
    }

    public let id: UUID
    public let summary: String
    public let timestamp: Date
    public let kind: Kind
    public var undone: Bool
}

public struct VeloClipboardStage: Sendable, Equatable {
    public var urls: [URL]
    public var isCut: Bool

    public init(urls: [URL] = [], isCut: Bool = false) {
        self.urls = urls
        self.isCut = isCut
    }
}

private final class WeakJobsRef: @unchecked Sendable {
    weak var value: VeloFileJobsManager?
    init(value: VeloFileJobsManager?) { self.value = value }
}

private final class JobControlFlag: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (paused: false, cancelled: false))

    var isPaused: Bool { state.withLock { $0.paused } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func setPaused(_ paused: Bool) {
        state.withLock { $0.paused = paused }
    }

    func cancel() {
        state.withLock { $0.cancelled = true }
    }
}

@MainActor
public final class VeloFileJobsManager {
    public static let shared = VeloFileJobsManager()

    public private(set) var jobs: [VeloFileJob] = []
    public private(set) var undoHistory: [VeloUndoRecord] = []
    public private(set) var clipboardStage: VeloClipboardStage = VeloClipboardStage()

    public var onDirectoryDidMutate: ((URL) -> Void)?
    private var observers: [UUID: @MainActor () -> Void] = [:]
    private var controls: [UUID: JobControlFlag] = [:]

    private init() {}

    @discardableResult
    public func addObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    public func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func notify() {
        for handler in observers.values {
            handler()
        }
    }

    public var activeJobCount: Int {
        jobs.filter { $0.status == .running || $0.status == .paused }.count
    }

    public var aggregateThroughputMBps: Double {
        jobs.filter { $0.status == .running }.reduce(0.0) { $0 + $1.throughputMBps }
    }

    // MARK: - Clipboard Staging

    public func stageCopy(urls: [URL]) {
        clipboardStage = VeloClipboardStage(urls: urls, isCut: false)
        notify()
    }

    public func stageCut(urls: [URL]) {
        clipboardStage = VeloClipboardStage(urls: urls, isCut: true)
        notify()
    }

    // MARK: - Job Controls

    public func togglePause(jobID: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }),
              let flag = controls[jobID] else { return }
        if jobs[idx].status == .running {
            flag.setPaused(true)
            jobs[idx].status = .paused
        } else if jobs[idx].status == .paused {
            flag.setPaused(false)
            jobs[idx].status = .running
        }
        notify()
    }

    public func cancelJob(jobID: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }),
              let flag = controls[jobID] else { return }
        flag.cancel()
        jobs[idx].status = .cancelled
        jobs[idx].finishedAt = Date()
        notify()
    }

    public func clearCompleted() {
        jobs.removeAll { $0.status == .completed || $0.status == .cancelled || $0.status == .failed }
        notify()
    }

    // MARK: - Operations

    public func enqueueCopy(urls: [URL], to destinationDir: URL) {
        guard !urls.isEmpty else { return }
        let jobID = UUID()
        let control = JobControlFlag()
        controls[jobID] = control

        let job = VeloFileJob(
            id: jobID,
            kind: .copy,
            title: urls.count == 1 ? "Copy \(urls[0].lastPathComponent)" : "Copy \(urls.count) items",
            bytesDone: 0,
            bytesTotal: 0,
            itemsDone: 0,
            itemsTotal: UInt32(urls.count),
            throughputMBps: 0,
            iops: 0,
            usedAPFSClone: false,
            status: .running,
            errorMessage: nil,
            startedAt: Date(),
            finishedAt: nil
        )
        jobs.insert(job, at: 0)
        notify()

        Task.detached(priority: .userInitiated) { [weak self] in
            let startTime = CFAbsoluteTimeGetCurrent()
            var totalDoneItems: UInt32 = 0
            var totalBytes: UInt64 = 0
            var anyClone = false
            var lastError: String?

            for srcURL in urls {
                while control.isPaused && !control.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if control.isCancelled { break }

                let dstURL = destinationDir.appendingPathComponent(srcURL.lastPathComponent, isDirectory: srcURL.hasDirectoryPath)
                let srcSize = (try? srcURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) } ?? 0

                let completedBytesSnapshot = totalBytes
                let completedItemsSnapshot = totalDoneItems
                let weakRef = WeakJobsRef(value: self)

                do {
                    let cloned = try VeloIO.cloneOrCopy(
                        src: srcURL.path,
                        dst: dstURL.path,
                        verifyBlake3: true,
                        recordUndo: true
                    ) { prog in
                        if control.isCancelled { return false }
                        let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - startTime)
                        let mbps = Double(completedBytesSnapshot + prog.bytesDone) / (1024.0 * 1024.0) / elapsed
                        Task { @MainActor in
                            weakRef.value?.updateJobProgress(
                                jobID: jobID,
                                bytesDone: completedBytesSnapshot + prog.bytesDone,
                                bytesTotal: completedBytesSnapshot + prog.bytesTotal,
                                itemsDone: completedItemsSnapshot,
                                throughputMBps: mbps,
                                usedClone: prog.usedAPFSClone
                            )
                        }
                        return !control.isCancelled
                    }
                    anyClone = anyClone || cloned
                    totalDoneItems += 1
                    totalBytes += srcSize
                } catch {
                    lastError = error.localizedDescription
                }
            }

            let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - startTime)
            let mbps = Double(totalBytes) / (1024.0 * 1024.0) / elapsed
            let iops = Double(totalDoneItems) / elapsed
            let cancelled = control.isCancelled

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finishJob(
                    jobID: jobID,
                    bytesDone: totalBytes,
                    itemsDone: totalDoneItems,
                    throughputMBps: mbps,
                    iops: iops,
                    usedClone: anyClone,
                    cancelled: cancelled,
                    errorMessage: lastError
                )
                if lastError == nil && !cancelled {
                    self.recordIOUndo(summary: "Copy \(totalDoneItems) item(s) -> \(destinationDir.lastPathComponent)")
                }
                self.onDirectoryDidMutate?(destinationDir)
            }
        }
    }

    public func enqueueMove(urls: [URL], to destinationDir: URL) {
        guard !urls.isEmpty else { return }
        let jobID = UUID()
        let control = JobControlFlag()
        controls[jobID] = control

        let job = VeloFileJob(
            id: jobID,
            kind: .move,
            title: urls.count == 1 ? "Move \(urls[0].lastPathComponent)" : "Move \(urls.count) items",
            bytesDone: 0,
            bytesTotal: 0,
            itemsDone: 0,
            itemsTotal: UInt32(urls.count),
            throughputMBps: 0,
            iops: 0,
            usedAPFSClone: false,
            status: .running,
            errorMessage: nil,
            startedAt: Date(),
            finishedAt: nil
        )
        jobs.insert(job, at: 0)
        notify()

        let sourceDirs = Set(urls.map { $0.deletingLastPathComponent() })

        Task.detached(priority: .userInitiated) { [weak self] in
            let startTime = CFAbsoluteTimeGetCurrent()
            var done: UInt32 = 0
            var lastError: String?

            for srcURL in urls {
                while control.isPaused && !control.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if control.isCancelled { break }
                let dstURL = destinationDir.appendingPathComponent(srcURL.lastPathComponent, isDirectory: srcURL.hasDirectoryPath)
                do {
                    try VeloIO.moveExcl(src: srcURL.path, dst: dstURL.path, recordUndo: true)
                    done += 1
                } catch {
                    lastError = error.localizedDescription
                }
            }

            let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - startTime)
            let iops = Double(done) / elapsed
            let cancelled = control.isCancelled

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finishJob(
                    jobID: jobID,
                    bytesDone: 0,
                    itemsDone: done,
                    throughputMBps: 0,
                    iops: iops,
                    usedClone: false,
                    cancelled: cancelled,
                    errorMessage: lastError
                )
                if lastError == nil && !cancelled {
                    self.recordIOUndo(summary: "Move \(done) item(s) -> \(destinationDir.lastPathComponent)")
                }
                for dir in sourceDirs { self.onDirectoryDidMutate?(dir) }
                self.onDirectoryDidMutate?(destinationDir)
            }
        }
    }

    public func enqueueTrash(urls: [URL]) {
        guard !urls.isEmpty else { return }
        let jobID = UUID()
        let control = JobControlFlag()
        controls[jobID] = control

        let job = VeloFileJob(
            id: jobID,
            kind: .trash,
            title: urls.count == 1 ? "Trash \(urls[0].lastPathComponent)" : "Trash \(urls.count) items",
            bytesDone: 0,
            bytesTotal: 0,
            itemsDone: 0,
            itemsTotal: UInt32(urls.count),
            throughputMBps: 0,
            iops: 0,
            usedAPFSClone: false,
            status: .running,
            errorMessage: nil,
            startedAt: Date(),
            finishedAt: nil
        )
        jobs.insert(job, at: 0)
        notify()

        let parentDirs = Set(urls.map { $0.deletingLastPathComponent() })

        Task.detached(priority: .userInitiated) { [weak self] in
            let startTime = CFAbsoluteTimeGetCurrent()
            var done: UInt32 = 0
            var lastError: String?

            for srcURL in urls {
                if control.isCancelled { break }
                do {
                    _ = try VeloIO.trash(path: srcURL.path, recordUndo: true)
                    done += 1
                } catch {
                    lastError = error.localizedDescription
                }
            }
            let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - startTime)
            let cancelled = control.isCancelled

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finishJob(
                    jobID: jobID,
                    bytesDone: 0,
                    itemsDone: done,
                    throughputMBps: 0,
                    iops: Double(done) / elapsed,
                    usedClone: false,
                    cancelled: cancelled,
                    errorMessage: lastError
                )
                if lastError == nil && !cancelled {
                    self.recordIOUndo(summary: "Trash \(done) item(s)")
                }
                for dir in parentDirs { self.onDirectoryDidMutate?(dir) }
            }
        }
    }

    public func performSwapAtomic(urlA: URL, urlB: URL) throws {
        try VeloIO.swapAtomic(pathA: urlA.path, pathB: urlB.path, recordUndo: true)
        recordIOUndo(summary: "Swap \(urlA.lastPathComponent) <-> \(urlB.lastPathComponent)")
        onDirectoryDidMutate?(urlA.deletingLastPathComponent())
        onDirectoryDidMutate?(urlB.deletingLastPathComponent())
    }

    public func recordBatchRename(_ result: BatchRenameExecutionResult) {
        let rec = VeloUndoRecord(
            id: result.id,
            summary: "Batch Rename \(result.renamedCount) item(s)" + (result.usedTwoPhaseCount > 0 ? " (2-phase)" : ""),
            timestamp: Date(),
            kind: .batchRename(result),
            undone: false
        )
        undoHistory.removeAll { $0.undone }
        undoHistory.append(rec)
        if let firstDir = result.pairs.first?.destinationURL.deletingLastPathComponent() {
            onDirectoryDidMutate?(firstDir)
        }
        notify()
    }

    public func recordIOUndo(summary: String) {
        undoHistory.removeAll { $0.undone }
        undoHistory.append(VeloUndoRecord(
            id: UUID(),
            summary: summary,
            timestamp: Date(),
            kind: .ioLedger,
            undone: false
        ))
        notify()
    }

    @discardableResult
    public func undoLast() throws -> String {
        if let idx = undoHistory.lastIndex(where: { !$0.undone }) {
            let rec = undoHistory[idx]
            switch rec.kind {
            case .batchRename(let batch):
                try BatchRenamer.undo(batch)
                undoHistory[idx].undone = true
                if let dir = batch.pairs.first?.sourceURL.deletingLastPathComponent() {
                    onDirectoryDidMutate?(dir)
                }
                notify()
                return "Undid \(rec.summary)"
            case .ioLedger:
                let msg = try VeloIO.undoLast()
                undoHistory[idx].undone = true
                notify()
                return msg
            }
        }
        let msg = try VeloIO.undoLast()
        notify()
        return msg
    }

    @discardableResult
    public func redoLast() throws -> String {
        // Find earliest undone entry in trailing undone block
        var targetIdx: Int?
        for i in stride(from: undoHistory.count - 1, through: 0, by: -1) {
            if undoHistory[i].undone {
                targetIdx = i
            } else {
                break
            }
        }
        if let idx = targetIdx {
            let rec = undoHistory[idx]
            switch rec.kind {
            case .batchRename(let batch):
                try BatchRenamer.redo(batch)
                undoHistory[idx].undone = false
                if let dir = batch.pairs.first?.destinationURL.deletingLastPathComponent() {
                    onDirectoryDidMutate?(dir)
                }
                notify()
                return "Redid \(rec.summary)"
            case .ioLedger:
                let msg = try VeloIO.redoLast()
                undoHistory[idx].undone = false
                notify()
                return msg
            }
        }
        let msg = try VeloIO.redoLast()
        notify()
        return msg
    }

    // MARK: - Private Job State Mutators

    private func updateJobProgress(
        jobID: UUID,
        bytesDone: UInt64,
        bytesTotal: UInt64,
        itemsDone: UInt32,
        throughputMBps: Double,
        usedClone: Bool
    ) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[idx].bytesDone = bytesDone
        jobs[idx].bytesTotal = max(jobs[idx].bytesTotal, bytesTotal)
        jobs[idx].itemsDone = itemsDone
        jobs[idx].throughputMBps = throughputMBps
        jobs[idx].usedAPFSClone = jobs[idx].usedAPFSClone || usedClone
        notify()
    }

    private func finishJob(
        jobID: UUID,
        bytesDone: UInt64,
        itemsDone: UInt32,
        throughputMBps: Double,
        iops: Double,
        usedClone: Bool,
        cancelled: Bool,
        errorMessage: String?
    ) {
        controls.removeValue(forKey: jobID)
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[idx].bytesDone = max(jobs[idx].bytesDone, bytesDone)
        jobs[idx].itemsDone = itemsDone
        jobs[idx].throughputMBps = throughputMBps
        jobs[idx].iops = iops
        jobs[idx].usedAPFSClone = jobs[idx].usedAPFSClone || usedClone
        jobs[idx].finishedAt = Date()
        jobs[idx].errorMessage = errorMessage
        if cancelled {
            jobs[idx].status = .cancelled
        } else if errorMessage != nil {
            jobs[idx].status = .failed
        } else {
            jobs[idx].status = .completed
        }
        notify()
    }
}
