import Darwin
import Foundation

// MARK: - Config Enums & Rules

public enum KeymapProfile: String, Sendable, Codable, CaseIterable {
    case macosPro = "macos_pro"
    case vimYazi = "vim_yazi"
    case orthodoxCommander = "orthodox_commander"

    public var displayName: String {
        switch self {
        case .macosPro: return "macOS Pro"
        case .vimYazi: return "Vim / Yazi Modal"
        case .orthodoxCommander: return "Orthodox Commander"
        }
    }
}

public enum ReturnKeyAction: String, Sendable, Codable, CaseIterable {
    case open = "open"
    case rename = "rename"

    public var displayName: String {
        switch self {
        case .open: return "Open Item"
        case .rename: return "Inline Rename"
        }
    }
}

public enum RowDensity: String, Sendable, Codable, CaseIterable {
    case compact = "compact"
    case `default` = "default"
    case relaxed = "relaxed"

    public var rowHeight: CGFloat {
        switch self {
        case .compact: return 22
        case .default: return 25
        case .relaxed: return 30
        }
    }

    public var displayName: String {
        switch self {
        case .compact: return "Compact (22pt)"
        case .default: return "Default (25pt)"
        case .relaxed: return "Relaxed (30pt)"
        }
    }
}

public enum ThemeMode: String, Sendable, Codable, CaseIterable {
    case system = "system"
    case dark = "dark"
    case light = "light"
    case custom = "custom"

    public var displayName: String {
        switch self {
        case .system: return "System"
        case .dark: return "Dark"
        case .light: return "Light"
        case .custom: return "Custom"
        }
    }
}

public struct ThemeConfig: Sendable, Codable, Equatable {
    public var mode: ThemeMode
    public var accentHex: String
    public var bgHex: String
    public var fgHex: String
    public var selectionHex: String

    public init(
        mode: ThemeMode = .system,
        accentHex: String = "#0A84FF",
        bgHex: String = "#16181D",
        fgHex: String = "#ECEFF4",
        selectionHex: String = "#264F78"
    ) {
        self.mode = mode
        self.accentHex = accentHex
        self.bgHex = bgHex
        self.fgHex = fgHex
        self.selectionHex = selectionHex
    }
}

public struct KeybindingRule: Sendable, Codable, Equatable {
    public var chord: String
    public var action: String
    public var mode: String?

    public init(chord: String, action: String, mode: String? = nil) {
        self.chord = chord
        self.action = action
        self.mode = mode
    }
}

public struct CustomActionRule: Sendable, Codable, Equatable {
    public var name: String
    public var shortcut: String
    public var command: String
    public var arguments: [String]

    public init(name: String, shortcut: String, command: String, arguments: [String]) {
        self.name = name
        self.shortcut = shortcut
        self.command = command
        self.arguments = arguments
    }
}

public struct PreviewRule: Sendable, Codable, Equatable {
    public var extensions: [String]
    public var mode: String
    public var syntax: String?
    public var formatterCommand: String?

    public init(extensions: [String], mode: String, syntax: String? = nil, formatterCommand: String? = nil) {
        self.extensions = extensions
        self.mode = mode
        self.syntax = syntax
        self.formatterCommand = formatterCommand
    }
}

public struct SmartSearchPreset: Sendable, Codable, Equatable {
    public var name: String
    public var query: String
    public var icon: String?

    public init(name: String, query: String, icon: String? = nil) {
        self.name = name
        self.query = query
        self.icon = icon
    }
}

// MARK: - VeloConfig

public struct VeloConfig: Sendable, Codable, Equatable {
    public var keymapProfile: KeymapProfile
    public var returnKeyAction: ReturnKeyAction
    public var density: RowDensity
    public var showHidden: Bool
    public var autoPlayPreviewMedia: Bool
    public var previewWidth: Double
    public var theme: ThemeConfig
    public var customKeybindings: [KeybindingRule]
    public var customActions: [CustomActionRule]
    public var previewRules: [PreviewRule]
    public var savedSmartSearches: [SmartSearchPreset]

    public init(
        keymapProfile: KeymapProfile = .macosPro,
        returnKeyAction: ReturnKeyAction = .open,
        density: RowDensity = .default,
        showHidden: Bool = false,
        autoPlayPreviewMedia: Bool = true,
        previewWidth: Double = 420.0,
        theme: ThemeConfig = ThemeConfig(),
        customKeybindings: [KeybindingRule] = [],
        customActions: [CustomActionRule] = VeloConfig.defaultCustomActions,
        previewRules: [PreviewRule] = [],
        savedSmartSearches: [SmartSearchPreset] = VeloConfig.defaultSmartSearches
    ) {
        self.keymapProfile = keymapProfile
        self.returnKeyAction = returnKeyAction
        self.density = density
        self.showHidden = showHidden
        self.autoPlayPreviewMedia = autoPlayPreviewMedia
        self.previewWidth = previewWidth
        self.theme = theme
        self.customKeybindings = customKeybindings
        self.customActions = customActions
        self.previewRules = previewRules
        self.savedSmartSearches = savedSmartSearches
    }

    public static let defaultCustomActions: [CustomActionRule] = [
        CustomActionRule(
            name: "Open in Terminal",
            shortcut: "",
            command: "/usr/bin/open",
            arguments: ["-a", "Terminal", "$DIR"]
        ),
        CustomActionRule(
            name: "Git Status (Quick)",
            shortcut: "",
            command: "/usr/bin/git",
            arguments: ["-C", "$DIR", "status", "--short"]
        )
    ]

    public static let defaultSmartSearches: [SmartSearchPreset] = [
        SmartSearchPreset(name: "Modified Git", query: "git:modified", icon: "chevron.left.forwardslash.chevron.right"),
        SmartSearchPreset(name: "Large Files (>100MB)", query: "size:>100mb", icon: "externaldrive.fill"),
        SmartSearchPreset(name: "Swift Sources", query: "ext:swift", icon: "swift"),
        SmartSearchPreset(name: "Recent 7 Days", query: "mtime:<7d", icon: "clock.arrow.circlepath")
    ]

    // MARK: TOML Mapping

    public static func fromTOML(_ tomlString: String) throws -> VeloConfig {
        let root = try TOMLParser.parse(tomlString)
        return VeloConfig(tomlTable: root)
    }

    public init(tomlTable root: [String: TOMLValue]) {
        var cfg = VeloConfig()

        if let s = (root["keymap_profile"] ?? root["keymapProfile"])?.stringValue,
           let p = KeymapProfile(rawValue: s) {
            cfg.keymapProfile = p
        }
        if let s = (root["return_key_action"] ?? root["returnKeyAction"])?.stringValue,
           let r = ReturnKeyAction(rawValue: s) {
            cfg.returnKeyAction = r
        }
        if let s = root["density"]?.stringValue,
           let d = RowDensity(rawValue: s) {
            cfg.density = d
        }
        if let b = (root["show_hidden"] ?? root["showHidden"])?.boolValue {
            cfg.showHidden = b
        }
        if let b = (root["auto_play_preview_media"] ?? root["autoPlayPreviewMedia"])?.boolValue {
            cfg.autoPlayPreviewMedia = b
        }
        if let d = (root["preview_width"] ?? root["previewWidth"])?.doubleValue {
            cfg.previewWidth = max(240.0, min(900.0, d))
        }

        if let themeTbl = root["theme"]?.tableValue {
            var t = cfg.theme
            if let m = themeTbl["mode"]?.stringValue, let tm = ThemeMode(rawValue: m) {
                t.mode = tm
            }
            if let v = (themeTbl["accent_hex"] ?? themeTbl["accentHex"])?.stringValue { t.accentHex = v }
            if let v = (themeTbl["bg_hex"] ?? themeTbl["bgHex"])?.stringValue { t.bgHex = v }
            if let v = (themeTbl["fg_hex"] ?? themeTbl["fgHex"])?.stringValue { t.fgHex = v }
            if let v = (themeTbl["selection_hex"] ?? themeTbl["selectionHex"])?.stringValue { t.selectionHex = v }
            cfg.theme = t
        }

        if let kbArr = (root["custom_keybindings"] ?? root["customKeybindings"])?.arrayValue {
            cfg.customKeybindings = kbArr.compactMap { val in
                guard let tbl = val.tableValue,
                      let chord = tbl["chord"]?.stringValue,
                      let action = tbl["action"]?.stringValue else { return nil }
                return KeybindingRule(chord: chord, action: action, mode: tbl["mode"]?.stringValue)
            }
        }

        if let actArr = (root["custom_actions"] ?? root["customActions"])?.arrayValue {
            cfg.customActions = actArr.compactMap { val in
                guard let tbl = val.tableValue,
                      let name = tbl["name"]?.stringValue,
                      let cmd = tbl["command"]?.stringValue else { return nil }
                let shortcut = tbl["shortcut"]?.stringValue ?? ""
                let args = tbl["arguments"]?.stringArrayValue ?? []
                return CustomActionRule(name: name, shortcut: shortcut, command: cmd, arguments: args)
            }
        }

        if let prevArr = (root["preview_rules"] ?? root["previewRules"])?.arrayValue {
            cfg.previewRules = prevArr.compactMap { val in
                guard let tbl = val.tableValue else { return nil }
                let exts = tbl["extensions"]?.stringArrayValue ?? []
                let mode = tbl["mode"]?.stringValue ?? "native"
                let syntax = tbl["syntax"]?.stringValue
                let formatter = (tbl["formatter_command"] ?? tbl["formatterCommand"])?.stringValue
                return PreviewRule(extensions: exts, mode: mode, syntax: syntax, formatterCommand: formatter)
            }
        }

        if let searchArr = (root["saved_smart_searches"] ?? root["savedSmartSearches"])?.arrayValue {
            cfg.savedSmartSearches = searchArr.compactMap { val in
                guard let tbl = val.tableValue,
                      let name = tbl["name"]?.stringValue,
                      let query = tbl["query"]?.stringValue else { return nil }
                return SmartSearchPreset(name: name, query: query, icon: tbl["icon"]?.stringValue)
            }
        }

        self = cfg
    }

    public func toTOMLString() -> String {
        var root: [String: TOMLValue] = [
            "keymap_profile": .string(keymapProfile.rawValue),
            "return_key_action": .string(returnKeyAction.rawValue),
            "density": .string(density.rawValue),
            "show_hidden": .bool(showHidden),
            "auto_play_preview_media": .bool(autoPlayPreviewMedia),
            "preview_width": .double(previewWidth),
            "theme": .table([
                "mode": .string(theme.mode.rawValue),
                "accent_hex": .string(theme.accentHex),
                "bg_hex": .string(theme.bgHex),
                "fg_hex": .string(theme.fgHex),
                "selection_hex": .string(theme.selectionHex)
            ])
        ]

        if !customKeybindings.isEmpty {
            root["custom_keybindings"] = .array(customKeybindings.map { rule in
                var t: [String: TOMLValue] = [
                    "chord": .string(rule.chord),
                    "action": .string(rule.action)
                ]
                if let m = rule.mode { t["mode"] = .string(m) }
                return .table(t)
            })
        }

        if !customActions.isEmpty {
            root["custom_actions"] = .array(customActions.map { act in
                .table([
                    "name": .string(act.name),
                    "shortcut": .string(act.shortcut),
                    "command": .string(act.command),
                    "arguments": .array(act.arguments.map { .string($0) })
                ])
            })
        }

        if !previewRules.isEmpty {
            root["preview_rules"] = .array(previewRules.map { rule in
                var t: [String: TOMLValue] = [
                    "extensions": .array(rule.extensions.map { .string($0) }),
                    "mode": .string(rule.mode)
                ]
                if let s = rule.syntax { t["syntax"] = .string(s) }
                if let f = rule.formatterCommand { t["formatter_command"] = .string(f) }
                return .table(t)
            })
        }

        if !savedSmartSearches.isEmpty {
            root["saved_smart_searches"] = .array(savedSmartSearches.map { preset in
                var t: [String: TOMLValue] = [
                    "name": .string(preset.name),
                    "query": .string(preset.query)
                ]
                if let icon = preset.icon { t["icon"] = .string(icon) }
                return .table(t)
            })
        }

        return "# VeloFS Configuration\n" + TOMLParser.serialize(root)
    }
}

// MARK: - VeloConfigManager (@MainActor + kqueue hot-reload)

private final class ConfigWatcherHolder: @unchecked Sendable {
    var source: DispatchSourceFileSystemObject?
    deinit {
        source?.cancel()
    }
}

@MainActor
public final class VeloConfigManager {
    public static let shared = VeloConfigManager()

    public private(set) var config: VeloConfig
    public private(set) var lastLoadError: String?
    public let configDirectoryURL: URL
    public let configFileURL: URL

    private let watcherHolder = ConfigWatcherHolder()
    private var debounceTask: Task<Void, Never>?
    private var observers: [UUID: @MainActor (VeloConfig) -> Void] = [:]

    public init(configDirectoryURL: URL? = nil) {
        let dir = configDirectoryURL
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".config", isDirectory: true)
                .appendingPathComponent("velofs", isDirectory: true)
        self.configDirectoryURL = dir
        self.configFileURL = dir.appendingPathComponent("config.toml", isDirectory: false)
        self.config = VeloConfig()
        reloadFromDisk()
        startWatchingDirectory()
    }

    @discardableResult
    public func addObserver(_ handler: @escaping @MainActor (VeloConfig) -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    public func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    public func reloadFromDisk() {
        guard FileManager.default.fileExists(atPath: configFileURL.path) else {
            lastLoadError = nil
            return
        }
        do {
            let text = try String(contentsOf: configFileURL, encoding: .utf8)
            let parsed = try VeloConfig.fromTOML(text)
            lastLoadError = nil
            if parsed != config {
                config = parsed
                notifyObservers()
            }
        } catch {
            lastLoadError = error.localizedDescription
        }
    }

    public func save(_ newConfig: VeloConfig) throws {
        try FileManager.default.createDirectory(at: configDirectoryURL, withIntermediateDirectories: true)
        let content = newConfig.toTOMLString()
        try content.write(to: configFileURL, atomically: true, encoding: .utf8)
        lastLoadError = nil
        if newConfig != config {
            config = newConfig
            notifyObservers()
        }
        if watcherHolder.source == nil {
            startWatchingDirectory()
        }
    }

    public func ensureDefaultConfigFileExists() throws {
        if !FileManager.default.fileExists(atPath: configFileURL.path) {
            try save(config)
        }
    }

    private func notifyObservers() {
        let snapshot = config
        for handler in observers.values {
            handler(snapshot)
        }
    }

    private func startWatchingDirectory() {
        guard watcherHolder.source == nil else { return }
        if !FileManager.default.fileExists(atPath: configDirectoryURL.path) {
            try? FileManager.default.createDirectory(at: configDirectoryURL, withIntermediateDirectories: true)
        }
        let fd = open(configDirectoryURL.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: DispatchQueue.main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.scheduleDebouncedReload()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        watcherHolder.source = source
    }

    private func scheduleDebouncedReload() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            self?.reloadFromDisk()
        }
    }
}
