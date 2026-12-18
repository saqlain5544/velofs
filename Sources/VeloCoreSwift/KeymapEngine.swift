import AppKit
import Foundation

public enum VeloInputMode: String, Sendable, CaseIterable {
    case normal = "NORMAL"
    case fuzzy = "FUZZY"
    case select = "SELECT"
    case rename = "RENAME"
}

public struct KeyChordHint: Sendable, Equatable {
    public let key: String
    public let label: String
    public let commandID: String

    public init(key: String, label: String, commandID: String) {
        self.key = key
        self.label = label
        self.commandID = commandID
    }
}

public enum KeyEventOutcome: Sendable, Equatable {
    case command(String)
    case modeChanged(VeloInputMode)
    case pendingChord(prefix: String, hints: [KeyChordHint])
    case enterFuzzy(initialQuery: String, globalScope: Bool)
    case enterRename
    case passThrough
}

public struct KeyStroke: Sendable, Equatable {
    public let key: String
    public let keyCode: UInt16
    public let command: Bool
    public let option: Bool
    public let control: Bool
    public let shift: Bool

    public init(
        key: String,
        keyCode: UInt16 = 0,
        command: Bool = false,
        option: Bool = false,
        control: Bool = false,
        shift: Bool = false
    ) {
        self.key = key
        self.keyCode = keyCode
        self.command = command
        self.option = option
        self.control = control
        self.shift = shift
    }

    @MainActor
    public init(event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let rawChars = event.charactersIgnoringModifiers ?? ""
        self.key = KeyStroke.normalizeKey(chars: rawChars, keyCode: event.keyCode)
        self.keyCode = event.keyCode
        self.command = mods.contains(.command)
        self.option = mods.contains(.option)
        self.control = mods.contains(.control)
        self.shift = mods.contains(.shift)
    }

    public var chordNotation: String {
        var parts: [String] = []
        if control { parts.append("Ctrl") }
        if option { parts.append("Opt") }
        if shift && key.count > 1 { parts.append("Shift") }
        if command { parts.append("Cmd") }
        parts.append(key)
        return parts.joined(separator: "-")
    }

    private static func normalizeKey(chars: String, keyCode: UInt16) -> String {
        switch keyCode {
        case 36, 76: return "Return"
        case 48: return "Tab"
        case 49: return "Space"
        case 51: return "Backspace"
        case 53: return "Escape"
        case 117: return "ForwardDelete"
        case 123: return "Left"
        case 124: return "Right"
        case 125: return "Down"
        case 126: return "Up"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 114: return "Insert"
        default:
            return chars
        }
    }
}

@MainActor
public final class KeymapEngine {
    public private(set) var profile: KeymapProfile
    public private(set) var returnKeyAction: ReturnKeyAction
    public private(set) var mode: VeloInputMode = .normal
    public private(set) var pendingPrefix: String = ""
    public private(set) var customKeybindings: [KeybindingRule] = []

    public var onModeChanged: ((VeloInputMode) -> Void)?
    public var onPendingHintsChanged: ((_ prefix: String, _ hints: [KeyChordHint]) -> Void)?

    private var chordTimerTask: Task<Void, Never>?
    private var chordResetTask: Task<Void, Never>?

    public init(config: VeloConfig = VeloConfig()) {
        self.profile = config.keymapProfile
        self.returnKeyAction = config.returnKeyAction
        self.customKeybindings = config.customKeybindings
    }

    public func applyConfig(_ config: VeloConfig) {
        self.profile = config.keymapProfile
        self.returnKeyAction = config.returnKeyAction
        self.customKeybindings = config.customKeybindings
        if profile != .vimYazi && mode == .select {
            setMode(.normal)
        }
    }

    public func setProfile(_ profile: KeymapProfile) {
        self.profile = profile
        clearPendingChord()
        if profile != .vimYazi && mode == .select {
            setMode(.normal)
        }
    }

    public func setMode(_ newMode: VeloInputMode) {
        guard mode != newMode else { return }
        mode = newMode
        clearPendingChord()
        onModeChanged?(newMode)
    }

    public func handle(event: NSEvent) -> KeyEventOutcome {
        handle(stroke: KeyStroke(event: event))
    }

    public func handle(stroke: KeyStroke) -> KeyEventOutcome {
        // 1. Custom keybindings take precedence when matching
        if let customMatch = matchCustomKeybinding(stroke: stroke) {
            clearPendingChord()
            return .command(customMatch)
        }

        // 2. Global Escape cancels pending chord or returns to NORMAL mode
        if stroke.key == "Escape" && !stroke.command && !stroke.control && !stroke.option {
            if !pendingPrefix.isEmpty {
                clearPendingChord()
                return .modeChanged(mode)
            }
            if mode != .normal {
                setMode(.normal)
                return .modeChanged(.normal)
            }
            return .command("selection.clearOrExit")
        }

        // 3. Mode-specific routing when in FUZZY or RENAME
        if mode == .fuzzy || mode == .rename {
            return .passThrough
        }

        // 4. Universal macOS Command shortcuts across all profiles
        if stroke.command {
            if let cmd = handleCommandShortcuts(stroke) {
                clearPendingChord()
                return cmd
            }
        }

        // 5. Profile-specific handling
        switch profile {
        case .macosPro:
            return handleMacOSPro(stroke)
        case .vimYazi:
            return handleVimYazi(stroke)
        case .orthodoxCommander:
            return handleOrthodoxCommander(stroke)
        }
    }

    // MARK: - Custom Bindings

    private func matchCustomKeybinding(stroke: KeyStroke) -> String? {
        guard !customKeybindings.isEmpty else { return nil }
        let notation = stroke.chordNotation.lowercased()
        let keyLower = stroke.key.lowercased()
        for rule in customKeybindings {
            if let ruleMode = rule.mode?.lowercased(), ruleMode != mode.rawValue.lowercased() {
                continue
            }
            let target = rule.chord.lowercased()
            if target == notation || (!stroke.command && !stroke.control && !stroke.option && target == keyLower) {
                return rule.action
            }
        }
        return nil
    }

    // MARK: - Universal Command Shortcuts

    private func handleCommandShortcuts(_ stroke: KeyStroke) -> KeyEventOutcome? {
        let k = stroke.key.lowercased()
        switch (k, stroke.shift, stroke.option) {
        case ("k", false, false): return .command("app.commandPalette")
        case ("l", false, false): return .command("nav.goToPath")
        case ("o", false, false): return .command("file.open")
        case ("down", false, false): return .command("file.open")
        case ("up", false, false): return .command("nav.up")
        case ("[", false, false): return .command("nav.back")
        case ("]", false, false): return .command("nav.forward")
        case ("t", false, false): return .command("tab.new")
        case ("w", false, false): return .command("tab.close")
        case ("d", false, false): return .command("pane.toggleDual")
        case ("1", false, false): return .command("layout.outline")
        case ("2", false, false): return .command("layout.miller")
        case ("3", false, false): return .command("layout.dualPane")
        case ("4", false, false): return .command("layout.grid")
        case ("p", false, true):  return .command("preview.toggle")
        case ("i", false, true):  return .command("inspector.toggle")
        case ("s", false, false) where stroke.control: return .command("sidebar.toggle")
        case ("f", true, false):  return .command("app.contentSearch")
        case ("f", false, false): return .enterFuzzy(initialQuery: "", globalScope: false)
        case (",", false, false): return .command("app.preferences")
        case ("z", false, false): return .command("file.undo")
        case ("z", true, false):  return .command("file.redo")
        case ("c", false, false): return .command("file.copy")
        case ("x", false, false): return .command("file.cut")
        case ("v", false, false): return .command("file.pasteClone")
        case ("v", false, true):  return .command("file.movePaste")
        case ("backspace", false, false): return .command("file.trash")
        case (".", true, false):  return .command("view.toggleHidden")
        default:
            return nil
        }
    }

    // MARK: - macOS Pro Profile

    private func handleMacOSPro(_ stroke: KeyStroke) -> KeyEventOutcome {
        if stroke.control && stroke.key == "Tab" {
            return .command(stroke.shift ? "tab.prev" : "tab.next")
        }
        if !stroke.command && !stroke.control && !stroke.option {
            switch stroke.key {
            case "Return":
                return returnKeyAction == .rename ? .enterRename : .command("file.open")
            case "Space":
                return .command("preview.zen")
            case "/":
                setMode(.fuzzy)
                return .enterFuzzy(initialQuery: "", globalScope: false)
            case "Tab":
                return .command("pane.switchFocus")
            default:
                break
            }
        }
        return .passThrough
    }

    // MARK: - Vim / Yazi Modal Profile

    private func handleVimYazi(_ stroke: KeyStroke) -> KeyEventOutcome {
        // Control chords in Vim/Yazi
        if stroke.control && !stroke.command && !stroke.option {
            switch stroke.key.lowercased() {
            case "d":
                clearPendingChord()
                return .command("nav.halfPageDown")
            case "u":
                clearPendingChord()
                return .command("nav.halfPageUp")
            case "r":
                clearPendingChord()
                return .command("file.redo")
            case "s":
                clearPendingChord()
                return .command("sidebar.toggle")
            case "tab":
                clearPendingChord()
                return .command(stroke.shift ? "tab.prev" : "tab.next")
            default:
                break
            }
        }

        guard !stroke.command && !stroke.control && !stroke.option else {
            return .passThrough
        }

        // Handle pending multi-key chords: g*, c*, z*, d*, ;*
        if !pendingPrefix.isEmpty {
            let prefix = pendingPrefix
            clearPendingChord()
            return resolveVimChord(prefix: prefix, nextKey: stroke.key)
        }

        // Single-key or chord-starter dispatch
        switch stroke.key {
        case "h", "Left":
            return .command("nav.up")
        case "j", "Down":
            return .command(mode == .select ? "nav.selectDown" : "nav.down")
        case "k", "Up":
            return .command(mode == .select ? "nav.selectUp" : "nav.upItem")
        case "l", "Right", "Return":
            return .command("file.open")
        case "G":
            return .command(mode == .select ? "nav.selectBottom" : "nav.bottom")
        case "v":
            let next: VeloInputMode = (mode == .select) ? .normal : .select
            setMode(next)
            return .modeChanged(next)
        case "y":
            if mode == .select { setMode(.normal) }
            return .command("file.copy")
        case "x":
            if mode == .select { setMode(.normal) }
            return .command("file.cut")
        case "p":
            return .command("file.pasteClone")
        case "u":
            return .command("file.undo")
        case "/":
            setMode(.fuzzy)
            return .enterFuzzy(initialQuery: "", globalScope: false)
        case "f":
            setMode(.fuzzy)
            return .enterFuzzy(initialQuery: "", globalScope: true)
        case "Space":
            return .command("preview.toggle")
        case "Tab":
            return .command("pane.switchFocus")
        case "g", "c", "z", "d", ";":
            beginPendingChord(prefix: stroke.key)
            return .pendingChord(prefix: stroke.key, hints: hintsForPrefix(stroke.key))
        default:
            return .passThrough
        }
    }

    private func resolveVimChord(prefix: String, nextKey: String) -> KeyEventOutcome {
        switch (prefix, nextKey) {
        case ("g", "g"):
            return .command(mode == .select ? "nav.selectTop" : "nav.top")
        case ("g", "h"):
            return .command("nav.home")
        case ("g", "r"):
            return .command("nav.root")
        case ("c", "w"):
            setMode(.rename)
            return .enterRename
        case ("c", "b"):
            return .command("file.batchRename")
        case ("z", "p"):
            return .command("forensics.copyPath")
        case ("z", "h"):
            return .command("view.toggleHidden")
        case ("d", "d"):
            if mode == .select { setMode(.normal) }
            return .command("file.trash")
        case (";", "c"):
            return .command("file.copyToOppositePane")
        case (";", "m"):
            return .command("file.mergeFolders")
        case (";", "s"):
            return .command("file.swapAtomic")
        case (";", "h"):
            return .command("forensics.copyBlake3")
        case (";", "p"):
            return .command("preview.toggle")
        case (";", "i"):
            return .command("inspector.toggle")
        case (";", "d"):
            return .command("pane.toggleDual")
        case (";", "t"):
            return .command("tab.new")
        case (";", "k"):
            return .command("app.commandPalette")
        default:
            return .passThrough
        }
    }

    private func hintsForPrefix(_ prefix: String) -> [KeyChordHint] {
        switch prefix {
        case "g":
            return [
                KeyChordHint(key: "g", label: "Top", commandID: "nav.top"),
                KeyChordHint(key: "h", label: "Home", commandID: "nav.home"),
                KeyChordHint(key: "r", label: "Root /", commandID: "nav.root")
            ]
        case "c":
            return [
                KeyChordHint(key: "w", label: "Inline Rename", commandID: "file.rename"),
                KeyChordHint(key: "b", label: "Batch Rename", commandID: "file.batchRename")
            ]
        case "z":
            return [
                KeyChordHint(key: "p", label: "Copy Full Path", commandID: "forensics.copyPath"),
                KeyChordHint(key: "h", label: "Toggle Hidden", commandID: "view.toggleHidden")
            ]
        case "d":
            return [
                KeyChordHint(key: "d", label: "Move to Trash", commandID: "file.trash")
            ]
        case ";":
            return [
                KeyChordHint(key: "c", label: "Clone/Copy -> Pane 2", commandID: "file.copyToOppositePane"),
                KeyChordHint(key: "m", label: "Merge Conflict Matrix", commandID: "file.mergeFolders"),
                KeyChordHint(key: "s", label: "Atomic Swap", commandID: "file.swapAtomic"),
                KeyChordHint(key: "h", label: "Copy BLAKE3", commandID: "forensics.copyBlake3"),
                KeyChordHint(key: "p", label: "Toggle Preview", commandID: "preview.toggle"),
                KeyChordHint(key: "i", label: "Toggle Inspector", commandID: "inspector.toggle"),
                KeyChordHint(key: "d", label: "Dual Pane", commandID: "pane.toggleDual"),
                KeyChordHint(key: "t", label: "New Tab", commandID: "tab.new")
            ]
        default:
            return []
        }
    }

    // MARK: - Orthodox Commander Profile

    private func handleOrthodoxCommander(_ stroke: KeyStroke) -> KeyEventOutcome {
        if stroke.control && stroke.key == "Tab" {
            return .command(stroke.shift ? "tab.prev" : "tab.next")
        }
        guard !stroke.command && !stroke.control && !stroke.option else {
            return .passThrough
        }
        switch stroke.key {
        case "F5":
            return .command("file.copyToOppositePane")
        case "F6":
            return .command("file.moveToOppositePane")
        case "F7":
            return .command("file.mkdir")
        case "F8", "ForwardDelete":
            return .command("file.trash")
        case "Tab":
            return .command("pane.switchFocus")
        case "Insert", "Space":
            return .command("nav.toggleSelectAndAdvance")
        case "Return":
            return returnKeyAction == .rename ? .enterRename : .command("file.open")
        case "/":
            setMode(.fuzzy)
            return .enterFuzzy(initialQuery: "", globalScope: false)
        default:
            return .passThrough
        }
    }

    // MARK: - 200ms Pending Chord Timer (which-key)

    private func beginPendingChord(prefix: String) {
        chordTimerTask?.cancel()
        chordResetTask?.cancel()
        pendingPrefix = prefix

        let hints = hintsForPrefix(prefix)
        chordTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, self.pendingPrefix == prefix else { return }
            self.onPendingHintsChanged?(prefix, hints)
        }
        // Auto-expire dangling chord after 2.5s so user never gets stuck
        chordResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled, let self, self.pendingPrefix == prefix else { return }
            self.clearPendingChord()
        }
    }

    private func clearPendingChord() {
        chordTimerTask?.cancel()
        chordResetTask?.cancel()
        chordTimerTask = nil
        chordResetTask = nil
        if !pendingPrefix.isEmpty {
            pendingPrefix = ""
            onPendingHintsChanged?("", [])
        }
    }
}
