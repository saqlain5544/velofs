import AppKit
import CVeloCore
import Foundation
import VeloCoreSwift

public struct BrowserFileItem: Sendable, Equatable, Hashable {
    public let url: URL
    public let name: String
    public let nodeID: UInt32
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let isHidden: Bool
    public let isDataless: Bool
    public let isAppBundle: Bool
    public let isExecutable: Bool
    public let isClone: Bool
    public let logicalBytes: UInt64
    public let physicalBytes: UInt64
    public let mtimeSec: Int64
    public let birthtimeSec: Int64
    public let lastUsedSec: Int64?
    public let mode: UInt16
    public let uid: UInt32
    public let gid: UInt32
    public let gitStatus: VeloGitStatus
    public let finderTags: [String]
    public let kindDescription: String
    public let ext: String
    public let matchPositions: [UInt16]
    public let relativeSubpath: String?
    public let contentMatchLine: UInt64?
    public let contentMatchPreview: String?

    public init(
        url: URL,
        name: String,
        nodeID: UInt32 = VELO_NODE_INVALID,
        isDirectory: Bool,
        isSymlink: Bool = false,
        isHidden: Bool = false,
        isDataless: Bool = false,
        isAppBundle: Bool = false,
        isExecutable: Bool = false,
        isClone: Bool = false,
        logicalBytes: UInt64 = 0,
        physicalBytes: UInt64 = 0,
        mtimeSec: Int64 = 0,
        birthtimeSec: Int64 = 0,
        lastUsedSec: Int64? = nil,
        mode: UInt16 = 0o644,
        uid: UInt32 = 0,
        gid: UInt32 = 0,
        gitStatus: VeloGitStatus = VELO_GIT_NONE,
        finderTags: [String] = [],
        kindDescription: String = "File",
        ext: String = "",
        matchPositions: [UInt16] = [],
        relativeSubpath: String? = nil,
        contentMatchLine: UInt64? = nil,
        contentMatchPreview: String? = nil
    ) {
        self.url = url
        self.name = name
        self.nodeID = nodeID
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.isHidden = isHidden
        self.isDataless = isDataless
        self.isAppBundle = isAppBundle
        self.isExecutable = isExecutable
        self.isClone = isClone
        self.logicalBytes = logicalBytes
        self.physicalBytes = physicalBytes
        self.mtimeSec = mtimeSec
        self.birthtimeSec = birthtimeSec
        self.lastUsedSec = lastUsedSec
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.gitStatus = gitStatus
        self.finderTags = finderTags
        self.kindDescription = kindDescription
        self.ext = ext
        self.matchPositions = matchPositions
        self.relativeSubpath = relativeSubpath
        self.contentMatchLine = contentMatchLine
        self.contentMatchPreview = contentMatchPreview
    }

    public init(dirEntry entry: VeloDirEntryItem, parentURL: URL, nodeID: UInt32 = VELO_NODE_INVALID, gitStatus: VeloGitStatus = VELO_GIT_NONE) {
        let itemURL = parentURL.appendingPathComponent(entry.name, isDirectory: entry.isDirectory)
        let extStr = entry.isDirectory && !entry.isAppBundle ? "" : itemURL.pathExtension.lowercased()
        let kindStr: String
        if entry.isAppBundle {
            kindStr = "Application"
        } else if entry.isDirectory {
            kindStr = "Folder"
        } else if entry.isSymlink {
            kindStr = "Alias / Symlink"
        } else if entry.isDataless {
            kindStr = "iCloud Dataless"
        } else if !extStr.isEmpty {
            kindStr = "\(extStr.uppercased()) File"
        } else if entry.isExecutable {
            kindStr = "Unix Executable"
        } else {
            kindStr = "Document"
        }

        self.init(
            url: itemURL,
            name: entry.name,
            nodeID: nodeID,
            isDirectory: entry.isDirectory,
            isSymlink: entry.isSymlink,
            isHidden: entry.isHidden,
            isDataless: entry.isDataless,
            isAppBundle: entry.isAppBundle,
            isExecutable: entry.isExecutable,
            isClone: entry.isClone,
            logicalBytes: entry.logicalBytes,
            physicalBytes: entry.physicalBytes,
            mtimeSec: entry.mtimeSec,
            birthtimeSec: entry.birthtimeSec,
            lastUsedSec: nil,
            mode: entry.mode,
            uid: entry.uid,
            gid: entry.gid,
            gitStatus: gitStatus,
            finderTags: [],
            kindDescription: kindStr,
            ext: extStr,
            matchPositions: []
        )
    }

    public init(
        nodeEntry entry: VeloNodeEntry,
        fullPath: String,
        matchPositions: [UInt16] = [],
        relativeTo rootPath: String? = nil,
        contentMatchLine: UInt64? = nil,
        contentMatchPreview: String? = nil
    ) {
        let itemURL = URL(fileURLWithPath: fullPath, isDirectory: entry.isDirectory)
        let extStr = entry.isDirectory && !entry.isAppBundle ? "" : itemURL.pathExtension.lowercased()
        let kindStr = entry.isAppBundle ? "Application" : (entry.isDirectory ? "Folder" : (extStr.isEmpty ? "File" : "\(extStr.uppercased()) File"))

        var relDir: String? = nil
        if let rootPath {
            let parentPath = itemURL.deletingLastPathComponent().path
            let normRoot = rootPath.hasSuffix("/") && rootPath.count > 1 ? String(rootPath.dropLast()) : rootPath
            if parentPath != normRoot {
                let prefix = normRoot == "/" ? "/" : normRoot + "/"
                if parentPath.hasPrefix(prefix) {
                    relDir = String(parentPath.dropFirst(prefix.count))
                } else {
                    relDir = parentPath
                }
            }
        }

        self.init(
            url: itemURL,
            name: entry.name,
            nodeID: entry.nodeID,
            isDirectory: entry.isDirectory,
            isSymlink: entry.isSymlink,
            isHidden: entry.isHidden,
            isDataless: entry.isDataless,
            isAppBundle: entry.isAppBundle,
            isExecutable: entry.isExecutable,
            isClone: entry.isClone,
            logicalBytes: entry.logicalBytes,
            physicalBytes: entry.physicalBytes,
            mtimeSec: entry.mtimeSec,
            birthtimeSec: entry.birthtimeSec,
            lastUsedSec: nil,
            mode: entry.isDirectory ? 0o755 : 0o644,
            uid: 0,
            gid: 0,
            gitStatus: VeloGitStatus(rawValue: UInt32(entry.gitStatus)),
            finderTags: [],
            kindDescription: kindStr,
            ext: extStr,
            matchPositions: matchPositions,
            relativeSubpath: relDir,
            contentMatchLine: contentMatchLine,
            contentMatchPreview: contentMatchPreview
        )
    }
}

public enum BrowserFormatting {
    public static func sort(_ items: [BrowserFileItem], by column: VeloSortColumn, ascending: Bool) -> [BrowserFileItem] {
        items.sorted { lhs, rhs in
            // Keep directories grouped first when sorting by name/kind/ext
            if column == .name || column == .kind || column == .ext {
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory
                }
            }
            let cmp: ComparisonResult
            switch column {
            case .name:
                cmp = lhs.name.localizedStandardCompare(rhs.name)
            case .git:
                if lhs.gitStatus.rawValue != rhs.gitStatus.rawValue {
                    cmp = lhs.gitStatus.rawValue > rhs.gitStatus.rawValue ? .orderedAscending : .orderedDescending
                } else {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                }
            case .size:
                if lhs.logicalBytes != rhs.logicalBytes {
                    cmp = lhs.logicalBytes < rhs.logicalBytes ? .orderedAscending : .orderedDescending
                } else {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                }
            case .modified:
                if lhs.mtimeSec != rhs.mtimeSec {
                    cmp = lhs.mtimeSec < rhs.mtimeSec ? .orderedAscending : .orderedDescending
                } else {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                }
            case .lastUsed:
                let lu = lhs.lastUsedSec ?? lhs.mtimeSec
                let ru = rhs.lastUsedSec ?? rhs.mtimeSec
                if lu != ru {
                    cmp = lu < ru ? .orderedAscending : .orderedDescending
                } else {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                }
            case .kind:
                let kCmp = lhs.kindDescription.localizedStandardCompare(rhs.kindDescription)
                cmp = kCmp == .orderedSame ? lhs.name.localizedStandardCompare(rhs.name) : kCmp
            case .permissions:
                if lhs.mode != rhs.mode {
                    cmp = lhs.mode < rhs.mode ? .orderedAscending : .orderedDescending
                } else {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                }
            case .owner:
                if lhs.uid != rhs.uid {
                    cmp = lhs.uid < rhs.uid ? .orderedAscending : .orderedDescending
                } else {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                }
            case .tags:
                let lt = lhs.finderTags.joined(separator: ",")
                let rt = rhs.finderTags.joined(separator: ",")
                let tCmp = lt.localizedStandardCompare(rt)
                cmp = tCmp == .orderedSame ? lhs.name.localizedStandardCompare(rhs.name) : tCmp
            case .ext:
                let eCmp = lhs.ext.localizedStandardCompare(rhs.ext)
                cmp = eCmp == .orderedSame ? lhs.name.localizedStandardCompare(rhs.name) : eCmp
            }
            return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        if bytes < 1000 { return "\(bytes) B" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    @MainActor
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    @MainActor
    public static func formatDate(_ epochSec: Int64) -> String {
        guard epochSec > 0 else { return "—" }
        return dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(epochSec)))
    }

    public static func formatPermissions(_ mode: UInt16, isDir: Bool, isSymlink: Bool) -> String {
        let prefix = isSymlink ? "l" : (isDir ? "d" : "-")
        let chars: [Character] = ["r", "w", "x"]
        var perm = prefix
        for shift in stride(from: 6, through: 0, by: -3) {
            let triad = (mode >> shift) & 0o7
            for bit in 0..<3 {
                let mask = UInt16(1 << (2 - bit))
                perm.append((triad & mask) != 0 ? chars[bit] : "-")
            }
        }
        return perm
    }

    public static func gitBadge(_ status: VeloGitStatus) -> (text: String, color: NSColor) {
        switch status {
        case VELO_GIT_MODIFIED:   return ("M", .systemOrange)
        case VELO_GIT_STAGED:     return ("A", .systemTeal)
        case VELO_GIT_UNTRACKED:  return ("?", .systemYellow)
        case VELO_GIT_CONFLICTED: return ("!", .systemRed)
        case VELO_GIT_IGNORED:    return ("·", .tertiaryLabelColor)
        case VELO_GIT_CLEAN:      return ("✓", .systemGreen)
        default:                  return ("", .clear)
        }
    }

    @MainActor
    public static func highlightedName(
        _ name: String,
        matchPositions: [UInt16],
        baseColor: NSColor,
        accentColor: NSColor,
        font: NSFont
    ) -> NSAttributedString {
        let attr = NSMutableAttributedString(string: name, attributes: [
            .font: font,
            .foregroundColor: baseColor
        ])
        guard !matchPositions.isEmpty else { return attr }

        let utf8Bytes = Array(name.utf8)
        let boldFont = NSFont.systemFont(ofSize: font.pointSize, weight: .bold)

        for byteOffset in matchPositions {
            let idx = Int(byteOffset)
            guard idx >= 0 && idx < utf8Bytes.count else { continue }
            // Map UTF-8 byte index safely to UTF-16 NSRange
            let prefixBytes = utf8Bytes.prefix(idx)
            let prefixStr = String(decoding: prefixBytes, as: UTF8.self)
            let utf16Start = (prefixStr as NSString).length
            let charByteLen = utf8SequenceLength(utf8Bytes[idx])
            let charEnd = min(utf8Bytes.count, idx + charByteLen)
            let charStr = String(decoding: utf8Bytes[idx..<charEnd], as: UTF8.self)
            let utf16Len = max(1, (charStr as NSString).length)
            if utf16Start + utf16Len <= attr.length {
                let range = NSRange(location: utf16Start, length: utf16Len)
                attr.addAttributes([
                    .foregroundColor: accentColor,
                    .font: boldFont,
                    .underlineStyle: NSUnderlineStyle.single.rawValue
                ], range: range)
            }
        }
        return attr
    }

    private static func utf8SequenceLength(_ leadByte: UInt8) -> Int {
        if leadByte < 0x80 { return 1 }
        if leadByte < 0xE0 { return 2 }
        if leadByte < 0xF0 { return 3 }
        return 4
    }
}
