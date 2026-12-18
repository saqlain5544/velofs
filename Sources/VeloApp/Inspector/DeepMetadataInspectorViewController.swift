import AppKit
import AVFoundation
import CoreMedia
import CoreServices
import CVeloCore
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import VeloCoreSwift

// MARK: - Sendable Snapshot Models

private struct XattrSnapshot: Sendable {
    let name: String
    let size: Int
    let decodedPreview: String
    let rawData: Data
}

private struct ForensicsSnapshot: Sendable {
    let kind: VeloFileKind
    let errorCode: Int32
    let logicalBytes: UInt64
    let physicalBytes: UInt64
    let sparsePercent: Double
    let isApfsClone: Bool
    let isDataless: Bool
    let ino: UInt64
    let dev: Int32
    let nlink: UInt32
    let mode: UInt16
    let uid: UInt32
    let gid: UInt32
    let userName: String
    let groupName: String
    let permSymbolic: String
    let permOctal: String
    let bsdFlagsStr: String
    let aclSummary: String
    let mtimeSec: Int64
    let atimeSec: Int64
    let ctimeSec: Int64
    let birthtimeSec: Int64
    let mdLastUsedSec: Int64?
    let symlinkTarget: String
    let symlinkBroken: Bool
    let magicDescription: String
    let quarantineSummary: String
    let whereFroms: String
    let xattrs: [XattrSnapshot]
    let finderTags: [String]
    let spotlightComment: String
}

private struct GitSnapshot: Sendable {
    let inRepo: Bool
    let repoRoot: String
    let branch: String
    let headOid: String
    let commitSummary: String
    let fileStatus: VeloGitStatus
    let dirtyCount: UInt32
    let stagedCount: UInt32
    let untrackedCount: UInt32
}

private struct MachOSliceSnapshot: Sendable {
    let arch: String
    let minOS: String
    let sdkVersion: String
    let isPie: Bool
    let hasCodeSignature: Bool
    let teamID: String
    let signingID: String
}

private struct MachOSnapshot: Sendable {
    let isMachO: Bool
    let isFat: Bool
    let slices: [MachOSliceSnapshot]
    let dylibs: [String]
    let entitlementsXML: String
}

private struct ExifSnapshot: Sendable {
    let width: Int
    let height: Int
    let dpiWidth: Double?
    let dpiHeight: Double?
    let colorModel: String?
    let profileName: String?
    let cameraMake: String?
    let cameraModel: String?
    let lensModel: String?
    let focalLength: Double?
    let fNumber: Double?
    let exposureTime: Double?
    let iso: Int?
    let gpsLatitude: Double?
    let gpsLongitude: Double?
}

private struct MediaSnapshot: Sendable {
    let durationSeconds: Double
    let videoCodec: String?
    let dimensions: String?
    let frameRate: Float?
    let videoBitrateKbps: Float?
    let audioCodec: String?
    let sampleRateHz: Double?
    let channelCount: Int?
}

private struct PdfSnapshot: Sendable {
    let version: String
    let pageCount: Int
    let producer: String?
    let creator: String?
    let author: String?
    let isEncrypted: Bool
}

private struct HashSnapshot: Sendable {
    let blake3Hex: String
    let sha256Hex: String
    let crc32cHex: String
    let fromCache: Bool
    let skippedDataless: Bool
    let throughputMbps: Double
}

private struct OpenFDSnapshot: Sendable {
    let pid: Int32
    let procName: String
    let fd: Int32
    let openFlags: UInt32
}

private struct HardlinkItem: Sendable {
    let url: URL
    let path: String
}

// MARK: - Helper Formatting

private enum InspectorFormatting {
    @MainActor static let monoSmall = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    @MainActor static let monoSmallBold = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
    @MainActor static let labelFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    @MainActor static let valueFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    @MainActor static let sectionFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)

    static func formatBytes(_ bytes: UInt64, useIEC: Bool) -> String {
        let base: Double = useIEC ? 1024.0 : 1000.0
        let units = useIEC
            ? ["B", "KiB", "MiB", "GiB", "TiB"]
            : ["B", "KB", "MB", "GB", "TB"]
        if bytes < UInt64(base) {
            return "\(bytes) B"
        }
        var value = Double(bytes)
        var idx = 0
        while value >= base && idx < units.count - 1 {
            value /= base
            idx += 1
        }
        return String(format: "%.2f %@ (%llu B)", value, units[idx], bytes)
    }

    static func formatTimestamp(_ sec: Int64) -> String {
        guard sec > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(sec))
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        return fmt.string(from: date)
    }

    static func formatGitStatus(_ status: VeloGitStatus) -> (String, NSColor) {
        switch status {
        case VELO_GIT_CLEAN:      return ("CLEAN", .systemGreen)
        case VELO_GIT_MODIFIED:   return ("MODIFIED", .systemOrange)
        case VELO_GIT_STAGED:     return ("STAGED", .systemTeal)
        case VELO_GIT_UNTRACKED:  return ("UNTRACKED", .systemYellow)
        case VELO_GIT_IGNORED:    return ("IGNORED", .secondaryLabelColor)
        case VELO_GIT_CONFLICTED: return ("CONFLICTED", .systemRed)
        default:                  return ("NONE", .secondaryLabelColor)
        }
    }

    static func formatOpenFlags(_ flags: UInt32) -> String {
        var parts: [String] = []
        let acc = Int32(flags) & O_ACCMODE
        if acc == O_RDONLY { parts.append("O_RDONLY") }
        else if acc == O_WRONLY { parts.append("O_WRONLY") }
        else if acc == O_RDWR { parts.append("O_RDWR") }
        if (Int32(flags) & O_APPEND) != 0 { parts.append("O_APPEND") }
        if (Int32(flags) & O_NONBLOCK) != 0 { parts.append("O_NONBLOCK") }
        if (Int32(flags) & O_SHLOCK) != 0 { parts.append("O_SHLOCK") }
        if (Int32(flags) & O_EXLOCK) != 0 { parts.append("O_EXLOCK") }
        if parts.isEmpty {
            return String(format: "0x%x", flags)
        }
        return parts.joined(separator: " | ")
    }

    static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let len = bytes.firstIndex(of: 0) ?? bytes.count
            return String(decoding: bytes.prefix(len), as: UTF8.self)
        }
    }
}

// MARK: - Main View Controller

@MainActor
public final class DeepMetadataInspectorViewController: NSViewController {

    // MARK: Public Callbacks
    public var onRevealHardlink: ((URL) -> Void)?
    public var onTagOrCommentUpdated: ((URL) -> Void)?

    // MARK: State
    private var inspectGeneration: UInt64 = 0
    private var activeTasks: [Task<Void, Never>] = []
    private var currentURL: URL?
    private var currentArenaHandle: VeloArenaHandle?
    private var currentArena: OpaquePointer?
    private var currentNodeID: UInt32 = VELO_NODE_INVALID
    private var currentForensics: ForensicsSnapshot?
    private var currentHashes: HashSnapshot?
    private var currentOpenFDs: [OpenFDSnapshot] = []
    private var hardlinkSiblings: [HardlinkItem] = []
    private var useIECUnits: Bool = true
    private var openFDsLoadedForGen: UInt64 = 0

    // MARK: Top Header & Tabs
    private let titleLabel = NSTextField(labelWithString: "No Selection")
    private let subtitleLabel = NSTextField(labelWithString: "Select a file or folder to inspect")
    private let badgeStack = NSStackView()
    private let tabSegment = NSSegmentedControl(
        labels: ["General", "Domain & Git", "xattr & Hashes", "PIDs & Origin"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let tabView = NSTabView()

    // MARK: Tab 1 (General & APFS) Controls
    private let unitToggleButton = NSButton(title: "IEC (KiB)", target: nil, action: nil)
    private let logicalBytesVal = NSTextField(labelWithString: "—")
    private let physicalBytesVal = NSTextField(labelWithString: "—")
    private let sparseVal = NSTextField(labelWithString: "—")
    private let devInoVal = NSTextField(labelWithString: "—")
    private let hardlinkButton = NSButton(title: "—", target: nil, action: nil)
    private let symlinkVal = NSTextField(labelWithString: "—")
    private let magicVal = NSTextField(labelWithString: "—")
    private let permVal = NSTextField(labelWithString: "—")
    private let ownerVal = NSTextField(labelWithString: "—")
    private let bsdFlagsVal = NSTextField(labelWithString: "—")
    private let aclVal = NSTextField(labelWithString: "—")
    private let birthtimeVal = NSTextField(labelWithString: "—")
    private let mtimeVal = NSTextField(labelWithString: "—")
    private let ctimeVal = NSTextField(labelWithString: "—")
    private let atimeVal = NSTextField(labelWithString: "—")
    private let effectiveAccessVal = NSTextField(labelWithString: "—")
    private let effectiveAccessBadge = NSTextField(labelWithString: "")
    private let finderTagsField = NSTextField()
    private let saveTagsButton = NSButton(title: "Save Tags", target: nil, action: nil)
    private let spotlightCommentField = NSTextField()
    private let saveCommentButton = NSButton(title: "Save Comment", target: nil, action: nil)

    // MARK: Tab 2 (Domain / Media / Git) Controls
    private let domainStack = NSStackView()

    // MARK: Tab 3 (xattr & Hashes) Controls
    private let xattrTable = NSTableView()
    private let addXattrButton = NSButton(title: "+ Add", target: nil, action: nil)
    private let removeXattrButton = NSButton(title: "− Remove", target: nil, action: nil)
    private let copyXattrButton = NSButton(title: "Copy Value", target: nil, action: nil)

    private let computeHashesButton = NSButton(title: "Compute Hashes", target: nil, action: nil)
    private let compareClipboardButton = NSButton(title: "Compare with Clipboard", target: nil, action: nil)
    private let hashStatusLabel = NSTextField(labelWithString: "Ready")
    private let clipboardMatchLabel = NSTextField(labelWithString: "")
    private let blake3Val = NSTextField(labelWithString: "—")
    private let sha256Val = NSTextField(labelWithString: "—")
    private let crc32cVal = NSTextField(labelWithString: "—")

    // MARK: Tab 4 (Open PIDs & Provenance) Controls
    private let quarantineVal = NSTextField(wrappingLabelWithString: "None")
    private let whereFromsVal = NSTextField(wrappingLabelWithString: "None")
    private let provenanceVal = NSTextField(wrappingLabelWithString: "None")
    private let refreshPidsButton = NSButton(title: "Refresh PIDs", target: nil, action: nil)
    private let pidTable = NSTableView()

    private var activePopover: NSPopover?

    // MARK: Lifecycle

    public init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is unsupported")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 640))
        root.wantsLayer = true
        self.view = root
        buildUI(in: root)
    }

    // MARK: Public API

    public func inspect(url: URL, arenaHandle: VeloArenaHandle?, nodeID: UInt32) {
        self.currentArenaHandle = arenaHandle
        inspect(url: url, arena: arenaHandle?.rawPointer, nodeID: nodeID)
    }

    public func inspect(url: URL, arena: OpaquePointer?, nodeID: UInt32) {
        _ = view
        cancelActiveTasks()
        inspectGeneration &+= 1
        let gen = inspectGeneration

        currentURL = url
        currentArena = arena
        if arena == nil { currentArenaHandle = nil }
        currentNodeID = nodeID
        currentForensics = nil
        currentHashes = nil
        currentOpenFDs = []
        hardlinkSiblings = []

        titleLabel.stringValue = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        subtitleLabel.stringValue = url.path
        resetPlaceholders(status: "Inspecting...")

        let path = url.path
        let retainedHandle = currentArenaHandle
        let arenaBox = UncheckedOpaqueBox(pointer: arena)

        // 1. Forensics + Spotlight LastUsed + Hardlinks on dedicated forensics GCD queue
        VeloBackgroundQueues.forensics.async { [weak self] in
            let snap = Self.loadForensics(path: path, url: url)
            var siblings: [HardlinkItem] = []
            if let snap, snap.nlink > 1, let arenaPtr = retainedHandle?.rawPointer ?? arenaBox.pointer {
                siblings = Self.lookupHardlinks(arena: arenaPtr, dev: snap.dev, ino: snap.ino)
            }
            Task { @MainActor [weak self] in
                guard let self, self.inspectGeneration == gen else { return }
                if let snap {
                    self.applyForensics(snap, hardlinks: siblings)
                    self.dispatchDomainAndHashTasks(url: url, path: path, forensics: snap, gen: gen)
                } else {
                    self.subtitleLabel.stringValue = "Failed to stat \(path)"
                }
            }
        }

        // 2. Live Open PIDs only when Tab 4 is active (avoids expensive proc_listpids scan on every keypress)
        if tabSegment.selectedSegment == 3 {
            loadOpenFDsAsync(path: path, gen: gen)
        }
    }

    private func loadOpenFDsAsync(path: String, gen: UInt64) {
        openFDsLoadedForGen = gen
        VeloBackgroundQueues.openFDs.async { [weak self] in
            let fds = Self.loadOpenFDs(path: path)
            Task { @MainActor [weak self] in
                guard let self, self.inspectGeneration == gen else { return }
                self.currentOpenFDs = fds
                self.pidTable.reloadData()
            }
        }
    }

    public func clear() {
        cancelActiveTasks()
        inspectGeneration &+= 1
        currentURL = nil
        currentArenaHandle = nil
        currentArena = nil
        currentNodeID = VELO_NODE_INVALID
        currentForensics = nil
        currentHashes = nil
        currentOpenFDs = []
        hardlinkSiblings = []
        titleLabel.stringValue = "No Selection"
        subtitleLabel.stringValue = "Select a file or folder to inspect"
        resetPlaceholders(status: "Idle")
    }

    // MARK: Task Dispatch

    private func cancelActiveTasks() {
        for t in activeTasks { t.cancel() }
        activeTasks.removeAll()
    }

    private func dispatchDomainAndHashTasks(url: URL, path: String, forensics: ForensicsSnapshot, gen: UInt64) {
        VeloBackgroundQueues.forensics.async { [weak self] in
            let gitSnap = Self.loadGit(path: path)
            var machoSnap: MachOSnapshot?
            var exifSnap: ExifSnapshot?
            var pdfSnap: PdfSnapshot?
            var needsMedia = false

            if !forensics.isDataless {
                if forensics.kind == VELO_KIND_REGULAR || forensics.kind == VELO_KIND_DIRECTORY {
                    machoSnap = Self.loadMachO(path: path)
                }
                if forensics.kind == VELO_KIND_REGULAR {
                    let utType = UTType(filenameExtension: url.pathExtension)
                    if let ut = utType, ut.conforms(to: .image) {
                        exifSnap = Self.loadExif(url: url)
                    } else if let ut = utType, ut.conforms(to: .audiovisualContent) {
                        needsMedia = true
                    } else if let ut = utType, ut.conforms(to: .pdf) {
                        pdfSnap = Self.loadPdf(url: url)
                    }
                }
            }

            Task { [weak self] in
                let mediaSnap: MediaSnapshot? = needsMedia ? await Self.loadMedia(url: url) : nil
                await MainActor.run {
                    guard let self, self.inspectGeneration == gen else { return }
                    self.renderDomainTab(
                        isDataless: forensics.isDataless,
                        git: gitSnap,
                        macho: machoSnap,
                        exif: exifSnap,
                        media: mediaSnap,
                        pdf: pdfSnap
                    )
                }
            }
        }

        // Auto-hash regular non-dataless files up to 64 MiB; larger files computed on demand
        if forensics.isDataless {
            hashStatusLabel.stringValue = "Skipped (SF_DATALESS cloud placeholder)"
            computeHashesButton.isEnabled = false
        } else if forensics.kind == VELO_KIND_REGULAR {
            computeHashesButton.isEnabled = true
            if forensics.logicalBytes <= 64 * 1024 * 1024 {
                runHashTask(path: path, gen: gen)
            } else {
                hashStatusLabel.stringValue = "Large file — click Compute Hashes"
            }
        } else {
            computeHashesButton.isEnabled = false
            hashStatusLabel.stringValue = "Regular files only"
        }
    }

    private func runHashTask(path: String, gen: UInt64) {
        hashStatusLabel.stringValue = "Computing BLAKE3 / SHA-256 / CRC32C..."
        VeloBackgroundQueues.forensics.async { [weak self] in
            let snap = Self.loadHashes(path: path)
            Task { @MainActor [weak self] in
                guard let self, self.inspectGeneration == gen else { return }
                if let snap {
                    self.applyHashes(snap)
                } else {
                    self.hashStatusLabel.stringValue = "Hashing failed"
                }
            }
        }
    }

    // MARK: Background C/Framework Workers (nonisolated)

    private nonisolated static func loadForensics(path: String, url: URL) -> ForensicsSnapshot? {
        var info = VeloForensicsInfo()
        let rc = path.withCString { cpath in
            velo_forensics_inspect(cpath, &info)
        }
        guard rc == 0 else {
            velo_forensics_free(&info)
            return nil
        }
        defer { velo_forensics_free(&info) }

        var xattrs: [XattrSnapshot] = []
        var finderTags: [String] = []
        var spotlightComment = ""

        if let ptr = info.xattrs {
            for i in 0..<info.xattr_count {
                let item = ptr[i]
                let name = item.name.map { String(cString: $0) } ?? ""
                let preview = item.decoded_preview.map { String(cString: $0) } ?? ""
                let rawData: Data
                if let v = item.value, item.size > 0 {
                    rawData = Data(bytes: v, count: item.size)
                } else {
                    rawData = Data()
                }
                xattrs.append(XattrSnapshot(name: name, size: item.size, decodedPreview: preview, rawData: rawData))

                if name == "com.apple.metadata:_kMDItemUserTags", !rawData.isEmpty {
                    if let arr = try? PropertyListSerialization.propertyList(from: rawData, options: [], format: nil) as? [String] {
                        finderTags = arr.map { rawTag in
                            if let nl = rawTag.firstIndex(of: "\n") {
                                return String(rawTag[..<nl])
                            }
                            return rawTag
                        }
                    }
                } else if name == "com.apple.metadata:kMDItemComment", !rawData.isEmpty {
                    if let str = try? PropertyListSerialization.propertyList(from: rawData, options: [], format: nil) as? String {
                        spotlightComment = str
                    }
                }
            }
        }

        var mdLastUsedSec: Int64?
        if let mdItem = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) {
            if let attr = MDItemCopyAttribute(mdItem, kMDItemLastUsedDate) as? Date {
                mdLastUsedSec = Int64(attr.timeIntervalSince1970)
            }
        }

        return ForensicsSnapshot(
            kind: info.kind,
            errorCode: info.error_code,
            logicalBytes: info.logical_bytes,
            physicalBytes: info.physical_bytes,
            sparsePercent: info.sparse_percent,
            isApfsClone: info.is_apfs_clone,
            isDataless: info.is_dataless,
            ino: info.ino,
            dev: info.dev,
            nlink: info.nlink,
            mode: info.mode,
            uid: info.uid,
            gid: info.gid,
            userName: InspectorFormatting.cString(info.user_name),
            groupName: InspectorFormatting.cString(info.group_name),
            permSymbolic: InspectorFormatting.cString(info.perm_symbolic),
            permOctal: InspectorFormatting.cString(info.perm_octal),
            bsdFlagsStr: InspectorFormatting.cString(info.bsd_flags_str),
            aclSummary: InspectorFormatting.cString(info.acl_summary),
            mtimeSec: info.mtime_sec,
            atimeSec: info.atime_sec,
            ctimeSec: info.ctime_sec,
            birthtimeSec: info.birthtime_sec,
            mdLastUsedSec: mdLastUsedSec,
            symlinkTarget: InspectorFormatting.cString(info.symlink_target),
            symlinkBroken: info.symlink_broken,
            magicDescription: InspectorFormatting.cString(info.magic_description),
            quarantineSummary: InspectorFormatting.cString(info.quarantine_summary),
            whereFroms: InspectorFormatting.cString(info.where_froms),
            xattrs: xattrs,
            finderTags: finderTags,
            spotlightComment: spotlightComment
        )
    }

    private nonisolated static func lookupHardlinks(arena: OpaquePointer, dev: Int32, ino: UInt64) -> [HardlinkItem] {
        let maxNodes = 64
        var nodeIDs = [VeloNodeID](repeating: VELO_NODE_INVALID, count: maxNodes)
        let count = nodeIDs.withUnsafeMutableBufferPointer { buf in
            velo_arena_find_hardlinks(arena, dev, ino, buf.baseAddress, maxNodes)
        }
        var result: [HardlinkItem] = []
        var pathBuf = [CChar](repeating: 0, count: 4096)
        for i in 0..<min(count, maxNodes) {
            let nid = nodeIDs[i]
            let plen = pathBuf.withUnsafeMutableBufferPointer { buf in
                velo_arena_get_path(arena, nid, buf.baseAddress, buf.count)
            }
            if plen > 0 {
                let p = pathBuf.withUnsafeBufferPointer { buf in
                    String(decoding: UnsafeRawBufferPointer(buf).prefix(plen), as: UTF8.self)
                }
                result.append(HardlinkItem(url: URL(fileURLWithPath: p), path: p))
            }
        }
        return result
    }

    private nonisolated static func loadGit(path: String) -> GitSnapshot? {
        var g = VeloGitRepoInfo()
        let rc = path.withCString { velo_git_inspect_file($0, &g) }
        guard rc == 0 else { return nil }
        return GitSnapshot(
            inRepo: g.in_repo,
            repoRoot: InspectorFormatting.cString(g.repo_root),
            branch: InspectorFormatting.cString(g.branch),
            headOid: InspectorFormatting.cString(g.head_oid),
            commitSummary: InspectorFormatting.cString(g.commit_summary),
            fileStatus: g.file_status,
            dirtyCount: g.dirty_count,
            stagedCount: g.staged_count,
            untrackedCount: g.untracked_count
        )
    }

    private nonisolated static func loadMachO(path: String) -> MachOSnapshot? {
        var m = VeloMachOInfo()
        let rc = path.withCString { velo_macho_inspect($0, &m) }
        defer { velo_macho_free(&m) }
        guard rc == 0, m.is_macho else { return nil }

        var slices: [MachOSliceSnapshot] = []
        if let sPtr = m.slices {
            for i in 0..<m.slice_count {
                let s = sPtr[i]
                slices.append(MachOSliceSnapshot(
                    arch: InspectorFormatting.cString(s.arch),
                    minOS: InspectorFormatting.cString(s.min_os),
                    sdkVersion: InspectorFormatting.cString(s.sdk_version),
                    isPie: s.is_pie,
                    hasCodeSignature: s.has_code_signature,
                    teamID: InspectorFormatting.cString(s.team_id),
                    signingID: InspectorFormatting.cString(s.signing_id)
                ))
            }
        }

        var dylibs: [String] = []
        if let dPtr = m.dylibs {
            for i in 0..<m.dylib_count {
                if let cstr = dPtr[i] {
                    dylibs.append(String(cString: cstr))
                }
            }
        }

        let entXML = m.entitlements_xml.map { String(cString: $0) } ?? ""
        return MachOSnapshot(
            isMachO: m.is_macho,
            isFat: m.is_fat,
            slices: slices,
            dylibs: dylibs,
            entitlementsXML: entXML
        )
    }

    private nonisolated static func loadExif(url: URL) -> ExifSnapshot? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts as CFDictionary) as? [CFString: Any]
        else { return nil }

        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let dpiW = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue
        let dpiH = (props[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue
        let colorModel = props[kCGImagePropertyColorModel] as? String
        let profileName = props[kCGImagePropertyProfileName] as? String

        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]

        var lat = (gps?[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue
        if let latVal = lat, (gps?[kCGImagePropertyGPSLatitudeRef] as? String) == "S" {
            lat = -latVal
        }
        var lon = (gps?[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue
        if let lonVal = lon, (gps?[kCGImagePropertyGPSLongitudeRef] as? String) == "W" {
            lon = -lonVal
        }

        let isoArr = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber]

        return ExifSnapshot(
            width: width,
            height: height,
            dpiWidth: dpiW,
            dpiHeight: dpiH,
            colorModel: colorModel,
            profileName: profileName,
            cameraMake: tiff?[kCGImagePropertyTIFFMake] as? String,
            cameraModel: tiff?[kCGImagePropertyTIFFModel] as? String,
            lensModel: exif?[kCGImagePropertyExifLensModel] as? String,
            focalLength: (exif?[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue,
            fNumber: (exif?[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue,
            exposureTime: (exif?[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue,
            iso: isoArr?.first?.intValue,
            gpsLatitude: lat,
            gpsLongitude: lon
        )
    }

    private nonisolated static func loadMedia(url: URL) async -> MediaSnapshot? {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let tracks = try await asset.load(.tracks)
            let durSec = CMTimeGetSeconds(duration)

            var videoCodec: String?
            var dims: String?
            var fps: Float?
            var vBitrateKbps: Float?
            var audioCodec: String?
            var sampleRate: Double?
            var channels: Int?

            for track in tracks {
                if Task.isCancelled { return nil }
                let fmts = try await track.load(.formatDescriptions)
                if track.mediaType == .video {
                    if let first = fmts.first {
                        let sub = CMFormatDescriptionGetMediaSubType(first)
                        videoCodec = fourCCString(sub)
                        let d = CMVideoFormatDescriptionGetDimensions(first)
                        dims = "\(d.width) × \(d.height)"
                    }
                    fps = try? await track.load(.nominalFrameRate)
                    if let br = try? await track.load(.estimatedDataRate), br > 0 {
                        vBitrateKbps = br / 1000.0
                    }
                } else if track.mediaType == .audio {
                    if let first = fmts.first {
                        let sub = CMFormatDescriptionGetMediaSubType(first)
                        audioCodec = fourCCString(sub)
                        if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(first) {
                            sampleRate = asbd.pointee.mSampleRate
                            channels = Int(asbd.pointee.mChannelsPerFrame)
                        }
                    }
                }
            }

            return MediaSnapshot(
                durationSeconds: durSec.isFinite ? durSec : 0,
                videoCodec: videoCodec,
                dimensions: dims,
                frameRate: fps,
                videoBitrateKbps: vBitrateKbps,
                audioCodec: audioCodec,
                sampleRateHz: sampleRate,
                channelCount: channels
            )
        } catch {
            return nil
        }
    }

    private nonisolated static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        let s = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? String(format: "0x%08x", code) : s
    }

    private nonisolated static func loadPdf(url: URL) -> PdfSnapshot? {
        guard let doc = PDFDocument(url: url) else { return nil }
        let attrs = doc.documentAttributes ?? [:]
        return PdfSnapshot(
            version: "\(doc.majorVersion).\(doc.minorVersion)",
            pageCount: doc.pageCount,
            producer: attrs[PDFDocumentAttribute.producerAttribute] as? String,
            creator: attrs[PDFDocumentAttribute.creatorAttribute] as? String,
            author: attrs[PDFDocumentAttribute.authorAttribute] as? String,
            isEncrypted: doc.isEncrypted
        )
    }

    private nonisolated static func loadHashes(path: String) -> HashSnapshot? {
        var res = VeloHashResult()
        let rc = path.withCString { velo_hash_file($0, true, true, true, &res) }
        guard rc == 0 else { return nil }
        return HashSnapshot(
            blake3Hex: InspectorFormatting.cString(res.blake3_hex),
            sha256Hex: InspectorFormatting.cString(res.sha256_hex),
            crc32cHex: InspectorFormatting.cString(res.crc32c_hex),
            fromCache: res.from_cache,
            skippedDataless: res.skipped_dataless,
            throughputMbps: res.throughput_mbps
        )
    }

    private nonisolated static func loadOpenFDs(path: String) -> [OpenFDSnapshot] {
        var ptr: UnsafeMutablePointer<VeloOpenFDInfo>?
        var count: Int = 0
        let rc = path.withCString { velo_open_fds_for_path($0, &ptr, &count) }
        guard rc == 0, let base = ptr else {
            velo_open_fds_free(ptr)
            return []
        }
        defer { velo_open_fds_free(base) }

        var list: [OpenFDSnapshot] = []
        list.reserveCapacity(count)
        for i in 0..<count {
            let item = base[i]
            list.append(OpenFDSnapshot(
                pid: item.pid,
                procName: InspectorFormatting.cString(item.proc_name),
                fd: item.fd,
                openFlags: item.open_flags
            ))
        }
        return list
    }

    // MARK: Applying Snapshots to UI

    private func resetPlaceholders(status: String) {
        for v in badgeStack.arrangedSubviews {
            badgeStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        logicalBytesVal.stringValue = "—"
        physicalBytesVal.stringValue = "—"
        sparseVal.stringValue = "—"
        devInoVal.stringValue = "—"
        hardlinkButton.title = "—"
        hardlinkButton.isEnabled = false
        symlinkVal.stringValue = "—"
        magicVal.stringValue = "—"
        permVal.stringValue = "—"
        ownerVal.stringValue = "—"
        bsdFlagsVal.stringValue = "—"
        aclVal.stringValue = "—"
        birthtimeVal.stringValue = "—"
        mtimeVal.stringValue = "—"
        ctimeVal.stringValue = "—"
        atimeVal.stringValue = "—"
        effectiveAccessVal.stringValue = "—"
        effectiveAccessBadge.stringValue = ""
        finderTagsField.stringValue = ""
        spotlightCommentField.stringValue = ""

        for v in domainStack.arrangedSubviews {
            domainStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let ph = NSTextField(labelWithString: status)
        ph.font = InspectorFormatting.valueFont
        ph.textColor = .secondaryLabelColor
        domainStack.addArrangedSubview(ph)

        xattrTable.reloadData()
        pidTable.reloadData()

        blake3Val.stringValue = "—"
        sha256Val.stringValue = "—"
        crc32cVal.stringValue = "—"
        hashStatusLabel.stringValue = status
        clipboardMatchLabel.stringValue = ""

        quarantineVal.stringValue = "None"
        whereFromsVal.stringValue = "None"
        provenanceVal.stringValue = "None"
    }

    private func applyForensics(_ f: ForensicsSnapshot, hardlinks: [HardlinkItem]) {
        currentForensics = f
        hardlinkSiblings = hardlinks

        // Header badges
        for v in badgeStack.arrangedSubviews {
            badgeStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        badgeStack.addArrangedSubview(makeBadge(kindLabel(f.kind), color: .controlAccentColor))
        if f.isApfsClone {
            badgeStack.addArrangedSubview(makeBadge("APFS CLONE", color: .systemTeal))
        }
        if f.isDataless {
            badgeStack.addArrangedSubview(makeBadge("DATALESS (iCloud)", color: .systemBlue))
        }
        if f.kind == VELO_KIND_SYMLINK && f.symlinkBroken {
            badgeStack.addArrangedSubview(makeBadge("BROKEN LINK", color: .systemRed))
        }

        refreshSizeLabels()
        devInoVal.stringValue = "(\(f.dev), \(f.ino))"

        if f.nlink > 1 {
            hardlinkButton.title = "\(f.nlink) links ▾"
            hardlinkButton.isEnabled = !hardlinks.isEmpty || currentArena != nil
        } else {
            hardlinkButton.title = "\(f.nlink)"
            hardlinkButton.isEnabled = false
        }

        if f.kind == VELO_KIND_SYMLINK {
            let status = f.symlinkBroken ? " [BROKEN]" : ""
            symlinkVal.stringValue = "\(f.symlinkTarget)\(status)"
            symlinkVal.textColor = f.symlinkBroken ? .systemRed : .labelColor
        } else {
            symlinkVal.stringValue = "Not a symlink"
            symlinkVal.textColor = .secondaryLabelColor
        }

        magicVal.stringValue = f.magicDescription
        permVal.stringValue = "\(f.permSymbolic) (\(f.permOctal))"
        ownerVal.stringValue = "\(f.userName):\(f.groupName) (\(f.uid):\(f.gid))"
        bsdFlagsVal.stringValue = f.bsdFlagsStr
        aclVal.stringValue = f.aclSummary

        birthtimeVal.stringValue = InspectorFormatting.formatTimestamp(f.birthtimeSec)
        mtimeVal.stringValue = InspectorFormatting.formatTimestamp(f.mtimeSec)
        ctimeVal.stringValue = InspectorFormatting.formatTimestamp(f.ctimeSec)
        atimeVal.stringValue = InspectorFormatting.formatTimestamp(f.atimeSec)

        // Effective Last Accessed = max(kMDItemLastUsedDate, st_atime)
        if let mdSec = f.mdLastUsedSec, mdSec > f.atimeSec {
            effectiveAccessVal.stringValue = InspectorFormatting.formatTimestamp(mdSec)
            effectiveAccessBadge.stringValue = "Spotlight"
            effectiveAccessBadge.textColor = .systemBlue
        } else if let mdSec = f.mdLastUsedSec, mdSec == f.atimeSec {
            effectiveAccessVal.stringValue = InspectorFormatting.formatTimestamp(f.atimeSec)
            effectiveAccessBadge.stringValue = "Spotlight = st_atime"
            effectiveAccessBadge.textColor = .secondaryLabelColor
        } else {
            effectiveAccessVal.stringValue = InspectorFormatting.formatTimestamp(f.atimeSec)
            effectiveAccessBadge.stringValue = "st_atime"
            effectiveAccessBadge.textColor = .systemOrange
        }

        finderTagsField.stringValue = f.finderTags.joined(separator: ", ")
        spotlightCommentField.stringValue = f.spotlightComment

        // Provenance Tab 4
        quarantineVal.stringValue = f.quarantineSummary.isEmpty ? "None" : f.quarantineSummary
        whereFromsVal.stringValue = f.whereFroms.isEmpty ? "None" : f.whereFroms
        if let prov = f.xattrs.first(where: { $0.name == "com.apple.provenance" }) {
            provenanceVal.stringValue = prov.decodedPreview
        } else {
            provenanceVal.stringValue = "None"
        }

        xattrTable.reloadData()
    }

    private func refreshSizeLabels() {
        guard let f = currentForensics else { return }
        logicalBytesVal.stringValue = InspectorFormatting.formatBytes(f.logicalBytes, useIEC: useIECUnits)
        physicalBytesVal.stringValue = InspectorFormatting.formatBytes(f.physicalBytes, useIEC: useIECUnits)
        if f.sparsePercent > 0.01 {
            sparseVal.stringValue = String(format: "%.1f%% sparse", f.sparsePercent)
            sparseVal.textColor = .systemTeal
        } else {
            sparseVal.stringValue = "0.0%"
            sparseVal.textColor = .secondaryLabelColor
        }
    }

    private func applyHashes(_ h: HashSnapshot) {
        currentHashes = h
        if h.skippedDataless {
            hashStatusLabel.stringValue = "Skipped (SF_DATALESS)"
            return
        }
        blake3Val.stringValue = h.blake3Hex
        sha256Val.stringValue = h.sha256Hex
        crc32cVal.stringValue = h.crc32cHex
        if h.fromCache {
            hashStatusLabel.stringValue = "LRU Cache Hit"
        } else {
            hashStatusLabel.stringValue = String(format: "%.1f MB/s", h.throughputMbps)
        }
    }

    private func renderDomainTab(
        isDataless: Bool,
        git: GitSnapshot?,
        macho: MachOSnapshot?,
        exif: ExifSnapshot?,
        media: MediaSnapshot?,
        pdf: PdfSnapshot?
    ) {
        for v in domainStack.arrangedSubviews {
            domainStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        // Git Card
        var gitRows: [(String, String, Bool)] = []
        if let g = git, g.inRepo {
            let (stStr, _) = InspectorFormatting.formatGitStatus(g.fileStatus)
            gitRows = [
                ("Repo Root", g.repoRoot, true),
                ("Branch", g.branch.isEmpty ? "—" : g.branch, true),
                ("HEAD OID", g.headOid.isEmpty ? "—" : String(g.headOid.prefix(12)), true),
                ("Status", stStr, true),
                ("Repo Counts", "dirty: \(g.dirtyCount) | staged: \(g.stagedCount) | untracked: \(g.untrackedCount)", true),
                ("HEAD Commit", g.commitSummary.isEmpty ? "—" : g.commitSummary, false)
            ]
        } else {
            gitRows = [("Repository", "Not inside a Git repository", false)]
        }
        domainStack.addArrangedSubview(makeCard(title: "Git Forensics", rows: gitRows))

        if isDataless {
            domainStack.addArrangedSubview(makeCard(
                title: "Binary & Media Parsers",
                rows: [("Notice", "Skipped for SF_DATALESS file to prevent iCloud hydration.", false)]
            ))
            return
        }

        // Mach-O Card
        if let m = macho, m.isMachO {
            var rows: [(String, String, Bool)] = [
                ("Format", m.isFat ? "Universal (Fat) Mach-O (\(m.slices.count) slices)" : "Thin Mach-O", false)
            ]
            for (idx, s) in m.slices.enumerated() {
                let sig = s.hasCodeSignature ? "signed (\(s.signingID)) team=\(s.teamID.isEmpty ? "none" : s.teamID)" : "unsigned"
                rows.append((
                    "Slice \(idx)",
                    "\(s.arch) | \(s.minOS) | SDK \(s.sdkVersion) | PIE: \(s.isPie ? "yes" : "no") | \(sig)",
                    true
                ))
            }
            if !m.dylibs.isEmpty {
                let preview = m.dylibs.prefix(12).joined(separator: "\n")
                let suffix = m.dylibs.count > 12 ? "\n... (+\(m.dylibs.count - 12) more)" : ""
                rows.append(("Dylibs (\(m.dylibs.count))", preview + suffix, true))
            }
            if !m.entitlementsXML.isEmpty {
                let trimmed = String(m.entitlementsXML.prefix(800))
                rows.append(("Entitlements", trimmed, true))
            }
            domainStack.addArrangedSubview(makeCard(title: "Mach-O & Code Signature", rows: rows))
        }

        // Image EXIF Card
        if let e = exif {
            var rows: [(String, String, Bool)] = [
                ("Dimensions", "\(e.width) × \(e.height) px", true)
            ]
            if let dw = e.dpiWidth, let dh = e.dpiHeight {
                rows.append(("DPI", String(format: "%.0f × %.0f", dw, dh), true))
            }
            if let cm = e.colorModel {
                rows.append(("Color", "\(cm)\(e.profileName.map { " (\($0))" } ?? "")", false))
            }
            if e.cameraMake != nil || e.cameraModel != nil {
                rows.append(("Camera", [e.cameraMake, e.cameraModel].compactMap { $0 }.joined(separator: " "), false))
            }
            if let lens = e.lensModel { rows.append(("Lens", lens, false)) }
            if let fl = e.focalLength { rows.append(("Focal", String(format: "%.1f mm", fl), true)) }
            if let fn = e.fNumber { rows.append(("Aperture", String(format: "f/%.1f", fn), true)) }
            if let exp = e.exposureTime {
                let expStr = exp < 1.0 && exp > 0 ? String(format: "1/%.0f s", 1.0 / exp) : String(format: "%.2f s", exp)
                rows.append(("Shutter", expStr, true))
            }
            if let iso = e.iso { rows.append(("ISO", "\(iso)", true)) }
            if let lat = e.gpsLatitude, let lon = e.gpsLongitude {
                rows.append(("GPS", String(format: "%.5f, %.5f", lat, lon), true))
            }
            domainStack.addArrangedSubview(makeCard(title: "Image & EXIF", rows: rows))
        }

        // AVFoundation Media Card
        if let av = media {
            var rows: [(String, String, Bool)] = [
                ("Duration", String(format: "%.2f s", av.durationSeconds), true)
            ]
            if let vc = av.videoCodec { rows.append(("Video Codec", vc, true)) }
            if let dim = av.dimensions { rows.append(("Resolution", dim, true)) }
            if let fps = av.frameRate, fps > 0 { rows.append(("Frame Rate", String(format: "%.2f fps", fps), true)) }
            if let br = av.videoBitrateKbps { rows.append(("Bitrate", String(format: "%.0f kbps", br), true)) }
            if let ac = av.audioCodec { rows.append(("Audio Codec", ac, true)) }
            if let sr = av.sampleRateHz { rows.append(("Sample Rate", String(format: "%.0f Hz", sr), true)) }
            if let ch = av.channelCount { rows.append(("Channels", "\(ch)", true)) }
            domainStack.addArrangedSubview(makeCard(title: "AVFoundation Media", rows: rows))
        }

        // PDF Card
        if let p = pdf {
            var rows: [(String, String, Bool)] = [
                ("PDF Version", p.version, true),
                ("Pages", "\(p.pageCount)", true),
                ("Encrypted", p.isEncrypted ? "Yes" : "No", false)
            ]
            if let prod = p.producer { rows.append(("Producer", prod, false)) }
            if let cr = p.creator { rows.append(("Creator", cr, false)) }
            if let au = p.author { rows.append(("Author", au, false)) }
            domainStack.addArrangedSubview(makeCard(title: "PDF Metadata", rows: rows))
        }
    }

    // MARK: Actions

    @objc private func onTabChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        if idx >= 0 && idx < tabView.numberOfTabViewItems {
            tabView.selectTabViewItem(at: idx)
            if idx == 3, let url = currentURL, openFDsLoadedForGen != inspectGeneration {
                loadOpenFDsAsync(path: url.path, gen: inspectGeneration)
            }
        }
    }

    @objc private func onToggleUnits(_ sender: NSButton) {
        useIECUnits.toggle()
        unitToggleButton.title = useIECUnits ? "IEC (KiB)" : "SI (KB)"
        refreshSizeLabels()
    }

    @objc private func onShowHardlinks(_ sender: NSButton) {
        guard let f = currentForensics else { return }
        if hardlinkSiblings.isEmpty, let arena = currentArena {
            hardlinkSiblings = Self.lookupHardlinks(arena: arena, dev: f.dev, ino: f.ino)
        }

        let popVC = NSViewController()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)

        let hdr = NSTextField(labelWithString: "Hardlink Siblings (dev=\(f.dev), ino=\(f.ino))")
        hdr.font = InspectorFormatting.sectionFont
        stack.addArrangedSubview(hdr)

        if hardlinkSiblings.isEmpty {
            let empty = NSTextField(labelWithString: "No indexed siblings found in VeloArena")
            empty.font = InspectorFormatting.valueFont
            empty.textColor = .secondaryLabelColor
            stack.addArrangedSubview(empty)
        } else {
            for (idx, item) in hardlinkSiblings.enumerated() {
                let btn = NSButton(title: item.path, target: self, action: #selector(onHardlinkRowClicked(_:)))
                btn.tag = idx
                btn.bezelStyle = .inline
                btn.font = InspectorFormatting.monoSmall
                stack.addArrangedSubview(btn)
            }
        }

        popVC.view = stack
        let pop = NSPopover()
        pop.contentViewController = popVC
        pop.behavior = .transient
        activePopover?.close()
        activePopover = pop
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    @objc private func onHardlinkRowClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0 && idx < hardlinkSiblings.count else { return }
        let targetURL = hardlinkSiblings[idx].url
        activePopover?.close()
        onRevealHardlink?(targetURL)
    }

    @objc private func onSaveFinderTags(_ sender: Any?) {
        guard let url = currentURL else { return }
        let raw = finderTagsField.stringValue
        let tags = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let attrName = "com.apple.metadata:_kMDItemUserTags"
        let rc: Int32
        if tags.isEmpty {
            rc = url.path.withCString { p in attrName.withCString { a in velo_xattr_remove(p, a) } }
        } else if let plistData = try? PropertyListSerialization.data(fromPropertyList: tags, format: .binary, options: 0) {
            rc = url.path.withCString { p in
                attrName.withCString { a in
                    plistData.withUnsafeBytes { rawBuf in
                        velo_xattr_set(p, a, rawBuf.bindMemory(to: UInt8.self).baseAddress, plistData.count)
                    }
                }
            }
        } else {
            return
        }

        if rc == 0 {
            onTagOrCommentUpdated?(url)
            inspect(url: url, arena: currentArena, nodeID: currentNodeID)
        }
    }

    @objc private func onSaveSpotlightComment(_ sender: Any?) {
        guard let url = currentURL else { return }
        let comment = spotlightCommentField.stringValue.trimmingCharacters(in: .newlines)
        let attrName = "com.apple.metadata:kMDItemComment"
        let rc: Int32
        if comment.isEmpty {
            rc = url.path.withCString { p in attrName.withCString { a in velo_xattr_remove(p, a) } }
        } else if let plistData = try? PropertyListSerialization.data(fromPropertyList: comment, format: .binary, options: 0) {
            rc = url.path.withCString { p in
                attrName.withCString { a in
                    plistData.withUnsafeBytes { rawBuf in
                        velo_xattr_set(p, a, rawBuf.bindMemory(to: UInt8.self).baseAddress, plistData.count)
                    }
                }
            }
        } else {
            return
        }

        if rc == 0 {
            onTagOrCommentUpdated?(url)
            inspect(url: url, arena: currentArena, nodeID: currentNodeID)
        }
    }

    @objc private func onAddXattr(_ sender: Any?) {
        guard let url = currentURL, let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Add Extended Attribute"
        alert.informativeText = "Enter xattr name and UTF-8 value:"
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")

        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 280, height: 54))
        stack.orientation = .vertical
        stack.spacing = 6
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        nameField.placeholderString = "com.example.note"
        nameField.font = InspectorFormatting.monoSmall
        let valField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        valField.placeholderString = "value"
        valField.font = InspectorFormatting.monoSmall
        stack.addArrangedSubview(nameField)
        stack.addArrangedSubview(valField)
        alert.accessoryView = stack

        alert.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let data = Data(valField.stringValue.utf8)
            let rc = url.path.withCString { p in
                name.withCString { a in
                    data.withUnsafeBytes { buf in
                        velo_xattr_set(p, a, buf.bindMemory(to: UInt8.self).baseAddress, data.count)
                    }
                }
            }
            if rc == 0 {
                Task { @MainActor in
                    self?.inspect(url: url, arena: self?.currentArena, nodeID: self?.currentNodeID ?? VELO_NODE_INVALID)
                }
            }
        }
    }

    @objc private func onRemoveXattr(_ sender: Any?) {
        guard let url = currentURL, let f = currentForensics else { return }
        let row = xattrTable.selectedRow
        guard row >= 0 && row < f.xattrs.count else { return }
        let name = f.xattrs[row].name
        let rc = url.path.withCString { p in name.withCString { a in velo_xattr_remove(p, a) } }
        if rc == 0 {
            inspect(url: url, arena: currentArena, nodeID: currentNodeID)
        }
    }

    @objc private func onCopyXattrValue(_ sender: Any?) {
        guard let f = currentForensics else { return }
        let row = xattrTable.selectedRow
        guard row >= 0 && row < f.xattrs.count else { return }
        let entry = f.xattrs[row]
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.decodedPreview, forType: .string)
    }

    @objc private func onComputeHashes(_ sender: Any?) {
        guard let url = currentURL else { return }
        runHashTask(path: url.path, gen: inspectGeneration)
    }

    @objc private func onCompareWithClipboard(_ sender: Any?) {
        guard let h = currentHashes else {
            clipboardMatchLabel.stringValue = "Compute hashes first"
            clipboardMatchLabel.textColor = .secondaryLabelColor
            return
        }
        guard let clip = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(), !clip.isEmpty
        else {
            clipboardMatchLabel.stringValue = "Clipboard empty"
            clipboardMatchLabel.textColor = .secondaryLabelColor
            return
        }

        if clip == h.blake3Hex {
            clipboardMatchLabel.stringValue = "MATCH (BLAKE3)"
            clipboardMatchLabel.textColor = .systemGreen
        } else if clip == h.sha256Hex {
            clipboardMatchLabel.stringValue = "MATCH (SHA-256)"
            clipboardMatchLabel.textColor = .systemGreen
        } else if clip == h.crc32cHex {
            clipboardMatchLabel.stringValue = "MATCH (CRC32C)"
            clipboardMatchLabel.textColor = .systemGreen
        } else {
            clipboardMatchLabel.stringValue = "MISMATCH"
            clipboardMatchLabel.textColor = .systemRed
        }
    }

    @objc private func onCopyHash(_ sender: NSButton) {
        guard let h = currentHashes else { return }
        let str: String
        switch sender.tag {
        case 0: str = h.blake3Hex
        case 1: str = h.sha256Hex
        default: str = h.crc32cHex
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(str, forType: .string)
    }

    @objc private func onRefreshPids(_ sender: Any?) {
        guard let url = currentURL else { return }
        loadOpenFDsAsync(path: url.path, gen: inspectGeneration)
    }

    // MARK: UI Construction

    private func buildUI(in root: NSView) {
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.font = InspectorFormatting.monoSmall
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badgeStack.orientation = .horizontal
        badgeStack.spacing = 6
        badgeStack.veloAllowSplitResize()

        tabSegment.selectedSegment = 0
        tabSegment.segmentStyle = .texturedRounded
        tabSegment.segmentDistribution = .fillEqually
        tabSegment.controlSize = .small
        tabSegment.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tabSegment.target = self
        tabSegment.action = #selector(onTabChanged(_:))

        tabView.tabViewType = .noTabsNoBorder
        tabView.setContentHuggingPriority(.defaultLow, for: .vertical)
        tabView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tabView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tabView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        tabView.addTabViewItem(makeTabItem(id: "general", view: buildGeneralTab()))
        tabView.addTabViewItem(makeTabItem(id: "domain", view: buildDomainTab()))
        tabView.addTabViewItem(makeTabItem(id: "xattr", view: buildXattrAndHashTab()))
        tabView.addTabViewItem(makeTabItem(id: "pids", view: buildPidsAndProvenanceTab()))

        let mainStack = NSStackView(views: [titleLabel, subtitleLabel, badgeStack, tabSegment, tabView])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 6
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.veloAllowSplitResize()
        root.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            tabSegment.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            tabView.widthAnchor.constraint(equalTo: mainStack.widthAnchor)
        ])
    }

    private func makeTabItem(id: String, view: NSView) -> NSTabViewItem {
        let item = NSTabViewItem(identifier: id)
        item.view = view
        return item
    }

    private func buildGeneralTab() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.veloAllowSplitResize()

        unitToggleButton.bezelStyle = .rounded
        unitToggleButton.controlSize = .small
        unitToggleButton.target = self
        unitToggleButton.action = #selector(onToggleUnits(_:))

        hardlinkButton.bezelStyle = .inline
        hardlinkButton.font = InspectorFormatting.monoSmallBold
        hardlinkButton.target = self
        hardlinkButton.action = #selector(onShowHardlinks(_:))

        let sizeHeader = NSStackView(views: [makeSectionHeader("Storage & APFS"), NSView(), unitToggleButton])
        sizeHeader.orientation = .horizontal
        sizeHeader.veloAllowSplitResize()
        stack.addArrangedSubview(sizeHeader)
        sizeHeader.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(makeKeyValueGrid([
            ("Logical Size", configureValueLabel(logicalBytesVal, mono: true)),
            ("Physical Size", configureValueLabel(physicalBytesVal, mono: true)),
            ("Sparse", configureValueLabel(sparseVal, mono: true)),
            ("(dev, ino)", configureValueLabel(devInoVal, mono: true)),
            ("Hardlinks", hardlinkButton),
            ("Symlink", configureValueLabel(symlinkVal, mono: true)),
            ("Magic", configureValueLabel(magicVal, mono: false))
        ]))

        stack.addArrangedSubview(makeSectionHeader("Permissions & Security"))
        stack.addArrangedSubview(makeKeyValueGrid([
            ("Mode", configureValueLabel(permVal, mono: true)),
            ("Owner", configureValueLabel(ownerVal, mono: true)),
            ("BSD Flags", configureValueLabel(bsdFlagsVal, mono: true)),
            ("ACL", configureValueLabel(aclVal, mono: false))
        ]))

        stack.addArrangedSubview(makeSectionHeader("Timestamps"))
        effectiveAccessBadge.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        let effRow = NSStackView(views: [configureValueLabel(effectiveAccessVal, mono: true), effectiveAccessBadge])
        effRow.orientation = .horizontal
        effRow.spacing = 6
        effRow.veloAllowSplitResize()

        stack.addArrangedSubview(makeKeyValueGrid([
            ("Created", configureValueLabel(birthtimeVal, mono: true)),
            ("Modified", configureValueLabel(mtimeVal, mono: true)),
            ("Changed", configureValueLabel(ctimeVal, mono: true)),
            ("Accessed", configureValueLabel(atimeVal, mono: true)),
            ("Effective Last", effRow)
        ]))

        stack.addArrangedSubview(makeSectionHeader("Finder Tags & Spotlight Comment"))
        finderTagsField.font = InspectorFormatting.valueFont
        finderTagsField.placeholderString = "Comma-separated Finder tags (e.g. Red, Work)"
        finderTagsField.target = self
        finderTagsField.action = #selector(onSaveFinderTags(_:))

        saveTagsButton.controlSize = .small
        saveTagsButton.target = self
        saveTagsButton.action = #selector(onSaveFinderTags(_:))

        let tagRow = NSStackView(views: [finderTagsField, saveTagsButton])
        tagRow.orientation = .horizontal
        tagRow.spacing = 6
        tagRow.veloAllowSplitResize()
        stack.addArrangedSubview(tagRow)
        tagRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        spotlightCommentField.font = InspectorFormatting.valueFont
        spotlightCommentField.placeholderString = "Spotlight comment..."
        spotlightCommentField.target = self
        spotlightCommentField.action = #selector(onSaveSpotlightComment(_:))

        saveCommentButton.controlSize = .small
        saveCommentButton.target = self
        saveCommentButton.action = #selector(onSaveSpotlightComment(_:))

        let cmtRow = NSStackView(views: [spotlightCommentField, saveCommentButton])
        cmtRow.orientation = .horizontal
        cmtRow.spacing = 6
        cmtRow.veloAllowSplitResize()
        stack.addArrangedSubview(cmtRow)
        cmtRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        return wrapInScrollView(stack)
    }

    private func buildDomainTab() -> NSView {
        domainStack.orientation = .vertical
        domainStack.alignment = .leading
        domainStack.spacing = 10
        domainStack.veloAllowSplitResize()
        return wrapInScrollView(domainStack)
    }

    private func buildXattrAndHashTab() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.veloAllowSplitResize()

        addXattrButton.controlSize = .small
        addXattrButton.target = self
        addXattrButton.action = #selector(onAddXattr(_:))

        removeXattrButton.controlSize = .small
        removeXattrButton.target = self
        removeXattrButton.action = #selector(onRemoveXattr(_:))

        copyXattrButton.controlSize = .small
        copyXattrButton.target = self
        copyXattrButton.action = #selector(onCopyXattrValue(_:))

        let xHdr = NSStackView(views: [makeSectionHeader("Extended Attributes (xattr)"), NSView(), addXattrButton, removeXattrButton, copyXattrButton])
        xHdr.orientation = .horizontal
        xHdr.spacing = 4
        xHdr.veloAllowSplitResize()
        stack.addArrangedSubview(xHdr)
        xHdr.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let xScroll = NSScrollView()
        xScroll.hasVerticalScroller = true
        xScroll.borderType = .bezelBorder
        xattrTable.usesAlternatingRowBackgroundColors = true
        xattrTable.dataSource = self
        xattrTable.delegate = self
        xattrTable.addTableColumn(makeColumn(id: "x_name", title: "Attribute", width: 150))
        xattrTable.addTableColumn(makeColumn(id: "x_size", title: "Bytes", width: 55))
        xattrTable.addTableColumn(makeColumn(id: "x_preview", title: "Decoded Preview", width: 180))
        xScroll.documentView = xattrTable
        stack.addArrangedSubview(xScroll)
        xScroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        xScroll.heightAnchor.constraint(equalToConstant: 210).isActive = true

        computeHashesButton.controlSize = .small
        computeHashesButton.target = self
        computeHashesButton.action = #selector(onComputeHashes(_:))

        compareClipboardButton.controlSize = .small
        compareClipboardButton.target = self
        compareClipboardButton.action = #selector(onCompareWithClipboard(_:))

        hashStatusLabel.font = InspectorFormatting.monoSmall
        hashStatusLabel.textColor = .secondaryLabelColor
        clipboardMatchLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)

        let hHdr = NSStackView(views: [makeSectionHeader("Cryptographic Hashes"), NSView(), computeHashesButton, compareClipboardButton])
        hHdr.orientation = .horizontal
        hHdr.spacing = 4
        hHdr.veloAllowSplitResize()
        stack.addArrangedSubview(hHdr)
        hHdr.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let statusRow = NSStackView(views: [hashStatusLabel, NSView(), clipboardMatchLabel])
        statusRow.orientation = .horizontal
        statusRow.veloAllowSplitResize()
        stack.addArrangedSubview(statusRow)
        statusRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(makeKeyValueGrid([
            ("BLAKE3", makeHashRow(blake3Val, tag: 0)),
            ("SHA-256", makeHashRow(sha256Val, tag: 1)),
            ("CRC32C", makeHashRow(crc32cVal, tag: 2))
        ]))

        return wrapInScrollView(stack)
    }

    private func buildPidsAndProvenanceTab() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.veloAllowSplitResize()

        stack.addArrangedSubview(makeSectionHeader("Provenance & Quarantine"))
        quarantineVal.font = InspectorFormatting.monoSmall
        quarantineVal.isSelectable = true
        whereFromsVal.font = InspectorFormatting.monoSmall
        whereFromsVal.isSelectable = true
        provenanceVal.font = InspectorFormatting.monoSmall
        provenanceVal.isSelectable = true

        stack.addArrangedSubview(makeKeyValueGrid([
            ("Quarantine", quarantineVal),
            ("WhereFroms", whereFromsVal),
            ("Provenance", provenanceVal)
        ]))

        refreshPidsButton.controlSize = .small
        refreshPidsButton.target = self
        refreshPidsButton.action = #selector(onRefreshPids(_:))

        let pHdr = NSStackView(views: [makeSectionHeader("Live Open File Descriptors"), NSView(), refreshPidsButton])
        pHdr.orientation = .horizontal
        pHdr.veloAllowSplitResize()
        stack.addArrangedSubview(pHdr)
        pHdr.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let pScroll = NSScrollView()
        pScroll.hasVerticalScroller = true
        pScroll.borderType = .bezelBorder
        pidTable.usesAlternatingRowBackgroundColors = true
        pidTable.dataSource = self
        pidTable.delegate = self
        pidTable.addTableColumn(makeColumn(id: "p_pid", title: "PID", width: 55))
        pidTable.addTableColumn(makeColumn(id: "p_name", title: "Process", width: 130))
        pidTable.addTableColumn(makeColumn(id: "p_fd", title: "FD", width: 45))
        pidTable.addTableColumn(makeColumn(id: "p_flags", title: "Open Flags", width: 150))
        pScroll.documentView = pidTable
        stack.addArrangedSubview(pScroll)
        pScroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        pScroll.heightAnchor.constraint(equalToConstant: 260).isActive = true

        return wrapInScrollView(stack)
    }

    // MARK: UI Helpers

    private func wrapInScrollView(_ content: NSView) -> NSScrollView {
        content.translatesAutoresizingMaskIntoConstraints = false
        content.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        content.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        let clip = NSClipView()
        clip.drawsBackground = false
        scroll.contentView = clip

        let container = FlippedContainerView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        scroll.documentView = container

        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
            container.widthAnchor.constraint(equalTo: clip.widthAnchor)
        ])
        return scroll
    }

    private func makeSectionHeader(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = InspectorFormatting.sectionFont
        lbl.textColor = .labelColor
        lbl.lineBreakMode = .byTruncatingTail
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return lbl
    }

    private func configureValueLabel(_ lbl: NSTextField, mono: Bool) -> NSTextField {
        lbl.font = mono ? InspectorFormatting.monoSmall : InspectorFormatting.valueFont
        lbl.isSelectable = true
        lbl.lineBreakMode = .byTruncatingMiddle
        lbl.maximumNumberOfLines = 1
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return lbl
    }

    private func makeHashRow(_ label: NSTextField, tag: Int) -> NSStackView {
        let copyBtn = NSButton(title: "Copy", target: self, action: #selector(onCopyHash(_:)))
        copyBtn.controlSize = .mini
        copyBtn.tag = tag
        let row = NSStackView(views: [configureValueLabel(label, mono: true), copyBtn])
        row.orientation = .horizontal
        row.spacing = 6
        row.veloAllowSplitResize()
        return row
    }

    private func makeKeyValueGrid(_ rows: [(String, NSView)]) -> NSGridView {
        let gridRows: [[NSView]] = rows.map { key, val in
            let k = NSTextField(labelWithString: key)
            k.font = InspectorFormatting.labelFont
            k.textColor = .secondaryLabelColor
            k.alignment = .right
            val.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return [k, val]
        }
        let grid = NSGridView(views: gridRows)
        grid.rowSpacing = 4
        grid.columnSpacing = 10
        grid.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        grid.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        if grid.numberOfColumns >= 2 {
            grid.column(at: 0).width = 96
        }
        return grid
    }

    private func makeCard(title: String, rows: [(String, String, Bool)]) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 6
        box.borderWidth = 1
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.titlePosition = .noTitle

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.veloAllowSplitResize()

        stack.addArrangedSubview(makeSectionHeader(title))
        let kv: [(String, NSView)] = rows.map { k, v, mono in
            let lbl = NSTextField(wrappingLabelWithString: v)
            lbl.font = mono ? InspectorFormatting.monoSmall : InspectorFormatting.valueFont
            lbl.isSelectable = true
            return (k, lbl)
        }
        stack.addArrangedSubview(makeKeyValueGrid(kv))

        box.contentView?.addSubview(stack)
        if let cv = box.contentView {
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: cv.topAnchor, constant: 8),
                stack.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -8),
                stack.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -8)
            ])
        }
        return box
    }

    private func makeBadge(_ text: String, color: NSColor) -> NSView {
        let lbl = NSTextField(labelWithString: " \(text) ")
        lbl.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        lbl.textColor = color
        lbl.wantsLayer = true
        lbl.layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
        lbl.layer?.cornerRadius = 4
        return lbl
    }

    private func makeColumn(id: String, title: String, width: CGFloat) -> NSTableColumn {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        col.title = title
        col.width = width
        return col
    }

    private func kindLabel(_ k: VeloFileKind) -> String {
        switch k {
        case VELO_KIND_REGULAR:           return "REGULAR"
        case VELO_KIND_DIRECTORY:         return "DIRECTORY"
        case VELO_KIND_SYMLINK:           return "SYMLINK"
        case VELO_KIND_CLOUD_DATALESS:    return "CLOUD DATALESS"
        case VELO_KIND_SPECIAL_DEVICE:    return "SPECIAL"
        case VELO_KIND_PERMISSION_DENIED: return "NO PERMISSION"
        case VELO_KIND_NOT_FOUND:         return "NOT FOUND"
        default:                          return "UNKNOWN"
        }
    }
}

// MARK: - NSTableViewDataSource & NSTableViewDelegate

extension DeepMetadataInspectorViewController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === xattrTable {
            return currentForensics?.xattrs.count ?? 0
        }
        if tableView === pidTable {
            return currentOpenFDs.count
        }
        return 0
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let colID = tableColumn?.identifier.rawValue else { return nil }
        let cell = NSTextField(labelWithString: "")
        cell.lineBreakMode = .byTruncatingTail
        cell.isSelectable = true

        if tableView === xattrTable, let list = currentForensics?.xattrs, row < list.count {
            let item = list[row]
            cell.font = InspectorFormatting.monoSmall
            switch colID {
            case "x_name":    cell.stringValue = item.name
            case "x_size":    cell.stringValue = "\(item.size)"
            case "x_preview": cell.stringValue = item.decodedPreview
            default: break
            }
            return cell
        }

        if tableView === pidTable, row < currentOpenFDs.count {
            let item = currentOpenFDs[row]
            cell.font = InspectorFormatting.monoSmall
            switch colID {
            case "p_pid":   cell.stringValue = "\(item.pid)"
            case "p_name":  cell.stringValue = item.procName
            case "p_fd":    cell.stringValue = "\(item.fd)"
            case "p_flags": cell.stringValue = InspectorFormatting.formatOpenFlags(item.openFlags)
            default: break
            }
            return cell
        }

        return nil
    }
}

// MARK: - Concurrency & Scroll Support

private struct UncheckedOpaqueBox: @unchecked Sendable {
    let pointer: OpaquePointer?
}

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}
