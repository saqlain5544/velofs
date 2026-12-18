import Foundation

public struct VeloCommand: Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let category: String
    public let shortcutHint: String
    public let keywords: [String]
    public let customActionIndex: Int?

    public init(
        id: String,
        title: String,
        subtitle: String,
        category: String,
        shortcutHint: String = "",
        keywords: [String] = [],
        customActionIndex: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.shortcutHint = shortcutHint
        self.keywords = keywords
        self.customActionIndex = customActionIndex
    }
}

public struct RankedVeloCommand: Sendable, Equatable {
    public let command: VeloCommand
    public let score: Int32
    public let matchPositions: [UInt16]

    public init(command: VeloCommand, score: Int32, matchPositions: [UInt16]) {
        self.command = command
        self.score = score
        self.matchPositions = matchPositions
    }
}

@MainActor
public final class CommandRegistry {
    public static let shared = CommandRegistry()

    private let builtInCommands: [VeloCommand]
    private var customCommands: [VeloCommand] = []

    public init() {
        self.builtInCommands = Self.makeBuiltInCommands()
    }

    public var allCommands: [VeloCommand] {
        builtInCommands + customCommands
    }

    public func command(forID id: String) -> VeloCommand? {
        allCommands.first { $0.id == id }
    }

    public func syncCustomActions(from config: VeloConfig) {
        customCommands = config.customActions.enumerated().map { idx, rule in
            VeloCommand(
                id: "custom.\(idx)",
                title: rule.name,
                subtitle: "\(rule.command) \(rule.arguments.joined(separator: " "))",
                category: "Custom Action",
                shortcutHint: rule.shortcut,
                keywords: ["custom", "action", rule.command, rule.name],
                customActionIndex: idx
            )
        }
    }

    public func search(_ rawQuery: String, maxResults: Int = 60) -> [RankedVeloCommand] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let pool = allCommands
        if query.isEmpty {
            return Array(pool.prefix(maxResults)).map {
                RankedVeloCommand(command: $0, score: 0, matchPositions: [])
            }
        }

        var scored: [RankedVeloCommand] = []
        scored.reserveCapacity(pool.count)

        for cmd in pool {
            let (titleScore, titlePositions) = VeloVFS.fuzzyScore(
                candidate: cmd.title,
                pattern: query,
                caseSensitive: false,
                isBasename: true
            )
            let metaCandidate = "\(cmd.category) \(cmd.subtitle) \(cmd.keywords.joined(separator: " "))"
            let (metaScore, _) = VeloVFS.fuzzyScore(
                candidate: metaCandidate,
                pattern: query,
                caseSensitive: false,
                isBasename: false
            )

            let bestScore: Int32
            let positions: [UInt16]
            if titleScore > 0 && titleScore >= metaScore {
                bestScore = titleScore + 25
                positions = titlePositions
            } else if metaScore > 0 {
                bestScore = metaScore
                positions = titleScore > 0 ? titlePositions : []
            } else {
                continue
            }

            scored.append(RankedVeloCommand(command: cmd, score: bestScore, matchPositions: positions))
        }

        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.command.title < $1.command.title
        }
        return Array(scored.prefix(maxResults))
    }

    private static func makeBuiltInCommands() -> [VeloCommand] {
        [
            // Navigation
            VeloCommand(id: "nav.back", title: "Navigate Back", subtitle: "Go to previous directory in history", category: "Navigation", shortcutHint: "⌘[", keywords: ["back", "history"]),
            VeloCommand(id: "nav.forward", title: "Navigate Forward", subtitle: "Go to next directory in history", category: "Navigation", shortcutHint: "⌘]", keywords: ["forward", "history"]),
            VeloCommand(id: "nav.up", title: "Go to Parent Directory", subtitle: "Move up one directory level", category: "Navigation", shortcutHint: "⌘↑ / h", keywords: ["parent", "up"]),
            VeloCommand(id: "nav.home", title: "Go to Home (~)", subtitle: "Open user home directory", category: "Navigation", shortcutHint: "gh", keywords: ["home", "user"]),
            VeloCommand(id: "nav.root", title: "Go to Root (/)", subtitle: "Open root filesystem", category: "Navigation", shortcutHint: "gr", keywords: ["root", "slash"]),
            VeloCommand(id: "nav.goToPath", title: "Edit Location Path", subtitle: "Focus omnibar path editor", category: "Navigation", shortcutHint: "⌘L", keywords: ["path", "omnibar", "jump"]),
            VeloCommand(id: "nav.refresh", title: "Refresh & Re-Index Directory", subtitle: "Rescan active directory via getattrlistbulk", category: "Navigation", shortcutHint: "⌘R", keywords: ["reload", "rescan"]),

            // Tabs, Sidebar, Panes & Preview
            VeloCommand(id: "tab.new", title: "New Workspace Tab", subtitle: "Open a new tab in current directory", category: "Workspace", shortcutHint: "⌘T", keywords: ["tab", "new"]),
            VeloCommand(id: "tab.close", title: "Close Active Tab", subtitle: "Close current workspace tab", category: "Workspace", shortcutHint: "⌘W", keywords: ["tab", "close"]),
            VeloCommand(id: "tab.next", title: "Next Tab", subtitle: "Switch to next workspace tab", category: "Workspace", shortcutHint: "⌃Tab", keywords: ["tab", "next"]),
            VeloCommand(id: "tab.prev", title: "Previous Tab", subtitle: "Switch to previous workspace tab", category: "Workspace", shortcutHint: "⌃⇧Tab", keywords: ["tab", "prev"]),
            VeloCommand(id: "pane.toggleDual", title: "Toggle Dual-Pane Split", subtitle: "Show or hide secondary Orthodox pane", category: "Workspace", shortcutHint: "⌘D", keywords: ["dual", "split", "orthodox"]),
            VeloCommand(id: "pane.switchFocus", title: "Switch Active Pane Focus", subtitle: "Toggle focus between left and right panes", category: "Workspace", shortcutHint: "Tab", keywords: ["pane", "focus"]),
            VeloCommand(id: "sidebar.toggle", title: "Toggle Places Sidebar", subtitle: "Collapse or expand left places rail", category: "Workspace", shortcutHint: "⌘⌃S", keywords: ["sidebar", "places", "volumes"]),
            VeloCommand(id: "preview.toggle", title: "Toggle Universal Preview", subtitle: "Show or hide right preview pane", category: "Workspace", shortcutHint: "⌘⌥P", keywords: ["preview", "quicklook", "metal"]),
            VeloCommand(id: "preview.zen", title: "Toggle Preview Zen Mode", subtitle: "Maximize preview pane over workspace", category: "Workspace", shortcutHint: "Space", keywords: ["zen", "maximize"]),
            VeloCommand(id: "inspector.toggle", title: "Toggle Deep Metadata Inspector", subtitle: "Show or hide APFS, xattr, Git & Mach-O inspector", category: "Workspace", shortcutHint: ";i", keywords: ["inspector", "xattr", "forensics"]),

            // Layouts
            VeloCommand(id: "layout.outline", title: "Outline Tree View", subtitle: "120Hz expandable file tree table", category: "Layout", shortcutHint: "⌘1", keywords: ["outline", "tree", "list"]),
            VeloCommand(id: "layout.miller", title: "Miller Columns View", subtitle: "Horizontal cascading column browser", category: "Layout", shortcutHint: "⌘2", keywords: ["miller", "columns"]),
            VeloCommand(id: "layout.dualPane", title: "Dual-Pane Commander View", subtitle: "Orthodox side-by-side split view", category: "Layout", shortcutHint: "⌘3", keywords: ["dual", "commander"]),
            VeloCommand(id: "layout.grid", title: "Metal Thumbnail Grid View", subtitle: "GPU atlas thumbnail grid (48px–320px)", category: "Layout", shortcutHint: "⌘4", keywords: ["grid", "metal", "thumbnails"]),

            // Sorting & Columns
            VeloCommand(id: "sort.name", title: "Sort by Name", subtitle: "Order items alphabetically", category: "Sort", keywords: ["sort", "name"]),
            VeloCommand(id: "sort.size", title: "Sort by Size", subtitle: "Order items by logical/physical byte size", category: "Sort", keywords: ["sort", "size"]),
            VeloCommand(id: "sort.modified", title: "Sort by Modified Date", subtitle: "Order items by mtime", category: "Sort", keywords: ["sort", "date", "modified"]),
            VeloCommand(id: "sort.lastUsed", title: "Sort by Last Used", subtitle: "Order items by Spotlight Last Used / frecency", category: "Sort", keywords: ["sort", "last used", "frecency"]),
            VeloCommand(id: "sort.kind", title: "Sort by Kind", subtitle: "Order items by file type", category: "Sort", keywords: ["sort", "kind", "type"]),
            VeloCommand(id: "sort.git", title: "Sort by Git Status", subtitle: "Group modified/staged/untracked files first", category: "Sort", keywords: ["sort", "git"]),
            VeloCommand(id: "sort.toggleOrder", title: "Reverse Sort Direction", subtitle: "Toggle ascending / descending sort", category: "Sort", keywords: ["ascending", "descending"]),
            VeloCommand(id: "col.toggleGit", title: "Toggle Git Column", subtitle: "Show or hide Git status column", category: "Columns", keywords: ["column", "git"]),
            VeloCommand(id: "col.toggleLastUsed", title: "Toggle Last Used Column", subtitle: "Show or hide Spotlight Last Used column", category: "Columns", keywords: ["column", "last used"]),
            VeloCommand(id: "col.togglePermissions", title: "Toggle Permissions Column", subtitle: "Show or hide POSIX/BSD mode column", category: "Columns", keywords: ["column", "permissions", "chmod"]),
            VeloCommand(id: "col.toggleOwner", title: "Toggle Owner Column", subtitle: "Show or hide UID/GID owner column", category: "Columns", keywords: ["column", "owner"]),
            VeloCommand(id: "col.toggleTags", title: "Toggle Tags Column", subtitle: "Show or hide Finder tag badges", category: "Columns", keywords: ["column", "tags"]),
            VeloCommand(id: "col.toggleExt", title: "Toggle Extension Column", subtitle: "Show or hide file extension column", category: "Columns", keywords: ["column", "extension"]),
            VeloCommand(id: "view.toggleHidden", title: "Toggle Hidden Files", subtitle: "Show or hide dotfiles and hidden items", category: "View", shortcutHint: "⌘⇧.", keywords: ["hidden", "dotfiles"]),

            // File Operations & APFS I/O
            VeloCommand(id: "file.open", title: "Open Selected Item", subtitle: "Enter directory or launch file with default app", category: "File Operations", shortcutHint: "Return", keywords: ["open", "launch"]),
            VeloCommand(id: "file.openInEditor", title: "Open in Default Editor", subtitle: "Open file in configured code/text editor", category: "File Operations", keywords: ["editor", "edit"]),
            VeloCommand(id: "file.rename", title: "Inline Rename", subtitle: "Rename focused file or folder inline", category: "File Operations", shortcutHint: "cw", keywords: ["rename"]),
            VeloCommand(id: "file.batchRename", title: "Batch Rename (Regex + 2-Phase)...", subtitle: "Open regex batch renamer with APFS case/cycle safety", category: "File Operations", shortcutHint: "cb", keywords: ["batch", "rename", "regex"]),
            VeloCommand(id: "file.mkdir", title: "New Folder...", subtitle: "Create a new directory in active pane", category: "File Operations", shortcutHint: "F7 / ⌘⇧N", keywords: ["mkdir", "folder", "new"]),
            VeloCommand(id: "file.copy", title: "Copy / Yank Selected", subtitle: "Stage selected paths for APFS clonefile paste", category: "File Operations", shortcutHint: "⌘C / y", keywords: ["copy", "yank"]),
            VeloCommand(id: "file.cut", title: "Cut Selected", subtitle: "Stage selected paths for atomic move paste", category: "File Operations", shortcutHint: "⌘X / x", keywords: ["cut", "move"]),
            VeloCommand(id: "file.pasteClone", title: "Paste (APFS Clonefile / CoW)", subtitle: "Instant copy-on-write clone or BLAKE3-verified copy", category: "File Operations", shortcutHint: "⌘V / p", keywords: ["paste", "clonefile", "apfs"]),
            VeloCommand(id: "file.movePaste", title: "Move Items Here", subtitle: "Move staged items via renamex_np(RENAME_EXCL)", category: "File Operations", shortcutHint: "⌘⌥V", keywords: ["move", "paste"]),
            VeloCommand(id: "file.copyToOppositePane", title: "Clone / Copy to Opposite Pane", subtitle: "Copy selection to secondary pane using APFS clonefile", category: "File Operations", shortcutHint: "F5 / ;c", keywords: ["copy", "pane", "clone"]),
            VeloCommand(id: "file.moveToOppositePane", title: "Move to Opposite Pane", subtitle: "Move selection to secondary pane atomically", category: "File Operations", shortcutHint: "F6", keywords: ["move", "pane"]),
            VeloCommand(id: "file.swapAtomic", title: "Atomic Swap Two Selected Items", subtitle: "Exchange two items atomically via RENAME_SWAP", category: "File Operations", shortcutHint: ";s", keywords: ["swap", "atomic", "rename_swap"]),
            VeloCommand(id: "file.mergeFolders", title: "Merge / Conflict Matrix...", subtitle: "Analyze & resolve folder merge conflicts side-by-side", category: "File Operations", shortcutHint: ";m", keywords: ["merge", "conflict", "matrix"]),
            VeloCommand(id: "file.trash", title: "Move to Trash", subtitle: "Trash selected items with undo ledger support", category: "File Operations", shortcutHint: "⌘⌫ / dd / F8", keywords: ["trash", "delete"]),
            VeloCommand(id: "file.undo", title: "Undo Last File Operation", subtitle: "Revert last copy, move, swap, trash, or batch rename", category: "File Operations", shortcutHint: "⌘Z / u", keywords: ["undo", "revert"]),
            VeloCommand(id: "file.redo", title: "Redo File Operation", subtitle: "Re-apply last undone operation", category: "File Operations", shortcutHint: "⇧⌘Z / ⌃R", keywords: ["redo"]),

            // Forensics & Git
            VeloCommand(id: "forensics.copyPath", title: "Copy Full Path", subtitle: "Copy normalized POSIX path to clipboard", category: "Forensics", shortcutHint: "zp", keywords: ["copy", "path", "clipboard"]),
            VeloCommand(id: "forensics.copyBlake3", title: "Compute & Copy BLAKE3 Hash", subtitle: "Hash selected file with SIMD BLAKE3 and copy hex", category: "Forensics", shortcutHint: ";h", keywords: ["blake3", "hash", "checksum"]),
            VeloCommand(id: "forensics.copySha256", title: "Compute & Copy SHA-256 Hash", subtitle: "Hash selected file with SHA-256 and copy hex", category: "Forensics", keywords: ["sha256", "hash"]),
            VeloCommand(id: "forensics.openTerminalHere", title: "Open Terminal in Current Directory", subtitle: "Launch Terminal.app at active directory", category: "Forensics", keywords: ["terminal", "shell"]),
            VeloCommand(id: "forensics.revealInFinder", title: "Reveal in Finder", subtitle: "Highlight selected item in macOS Finder", category: "Forensics", keywords: ["finder", "reveal"]),
            VeloCommand(id: "git.inspectRepo", title: "Inspect Git Status", subtitle: "Refresh Git repository & file status badges", category: "Git", keywords: ["git", "repo", "status"]),

            // Config Presets & App Modals
            VeloCommand(id: "config.keymap.macos", title: "Switch Keymap: macOS Pro", subtitle: "Use native Finder/Xcode keybindings", category: "Keymap", keywords: ["keymap", "macos"]),
            VeloCommand(id: "config.keymap.vim", title: "Switch Keymap: Vim / Yazi Modal", subtitle: "Use hjkl, gg/G, v, y/x/p, ; leader chords", category: "Keymap", keywords: ["keymap", "vim", "yazi"]),
            VeloCommand(id: "config.keymap.commander", title: "Switch Keymap: Orthodox Commander", subtitle: "Use F5/F6/F7/F8 and Tab dual-pane bindings", category: "Keymap", keywords: ["keymap", "orthodox", "commander"]),
            VeloCommand(id: "config.density.compact", title: "Row Density: Compact (22pt)", subtitle: "High-density 22pt rows", category: "Appearance", keywords: ["density", "compact"]),
            VeloCommand(id: "config.density.default", title: "Row Density: Default (25pt)", subtitle: "Balanced 25pt rows", category: "Appearance", keywords: ["density", "default"]),
            VeloCommand(id: "config.density.relaxed", title: "Row Density: Relaxed (30pt)", subtitle: "Spacious 30pt rows", category: "Appearance", keywords: ["density", "relaxed"]),
            VeloCommand(id: "config.theme.system", title: "Theme: System Appearance", subtitle: "Follow macOS Light / Dark mode", category: "Appearance", keywords: ["theme", "system"]),
            VeloCommand(id: "config.theme.dark", title: "Theme: Dark", subtitle: "Force dark obsidian palette", category: "Appearance", keywords: ["theme", "dark"]),
            VeloCommand(id: "config.theme.light", title: "Theme: Light", subtitle: "Force crisp light palette", category: "Appearance", keywords: ["theme", "light"]),
            VeloCommand(id: "app.preferences", title: "Open Preferences Studio...", subtitle: "Edit config.toml, keymaps, theme, rules & custom actions", category: "Application", shortcutHint: "⌘,", keywords: ["preferences", "settings", "toml"]),
            VeloCommand(id: "app.commandPalette", title: "Command Palette", subtitle: "Fuzzy search all commands and custom actions", category: "Application", shortcutHint: "⌘K", keywords: ["palette", "commands"]),
            VeloCommand(id: "app.contentSearch", title: "Search File Contents (@)...", subtitle: "Multi-threaded mmap + NEON grep across directory", category: "Search", shortcutHint: "⌘⇧F", keywords: ["grep", "content", "search"]),
            VeloCommand(id: "app.fileJobs", title: "Show Background Jobs & Undo History", subtitle: "View active I/O throughput, pause/cancel, or undo/redo", category: "Application", keywords: ["jobs", "io", "undo"])
        ]
    }
}
