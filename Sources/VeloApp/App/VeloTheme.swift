import AppKit
import Foundation
import VeloCoreSwift

public struct VeloThemePalette: Sendable, Equatable {
    public let mode: ThemeMode
    public let isDark: Bool
    public let accent: NSColor
    public let background: NSColor
    public let surface: NSColor
    public let elevatedSurface: NSColor
    public let foreground: NSColor
    public let secondaryForeground: NSColor
    public let border: NSColor
    public let selection: NSColor

    @MainActor public static let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    @MainActor public static let monoSmall = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
    @MainActor public static let monoDigit = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    @MainActor public static let monoDigitSmall = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    @MainActor public static let uiFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)
    @MainActor public static let uiSemibold = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    @MainActor public static let uiSmall = NSFont.systemFont(ofSize: 11, weight: .regular)
    @MainActor public static let uiSmallBold = NSFont.systemFont(ofSize: 11, weight: .semibold)

    @MainActor
    public static func resolve(from config: ThemeConfig, effectiveAppearance: NSAppearance? = NSApp?.effectiveAppearance) -> VeloThemePalette {
        let accent = NSColor.veloHex(config.accentHex) ?? .controlAccentColor

        switch config.mode {
        case .system:
            let dark = effectiveAppearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return VeloThemePalette(
                mode: .system,
                isDark: dark,
                accent: accent,
                background: .windowBackgroundColor,
                surface: .controlBackgroundColor,
                elevatedSurface: .underPageBackgroundColor,
                foreground: .labelColor,
                secondaryForeground: .secondaryLabelColor,
                border: .separatorColor,
                selection: .selectedContentBackgroundColor
            )
        case .dark:
            return VeloThemePalette(
                mode: .dark,
                isDark: true,
                accent: accent,
                background: NSColor(srgbRed: 0.086, green: 0.094, blue: 0.114, alpha: 1),
                surface: NSColor(srgbRed: 0.114, green: 0.125, blue: 0.149, alpha: 1),
                elevatedSurface: NSColor(srgbRed: 0.145, green: 0.157, blue: 0.188, alpha: 1),
                foreground: NSColor(srgbRed: 0.925, green: 0.937, blue: 0.957, alpha: 1),
                secondaryForeground: NSColor(srgbRed: 0.612, green: 0.643, blue: 0.706, alpha: 1),
                border: NSColor(srgbRed: 0.212, green: 0.227, blue: 0.267, alpha: 1),
                selection: NSColor.veloHex(config.selectionHex) ?? accent.withAlphaComponent(0.28)
            )
        case .light:
            return VeloThemePalette(
                mode: .light,
                isDark: false,
                accent: accent,
                background: NSColor(srgbRed: 0.973, green: 0.976, blue: 0.984, alpha: 1),
                surface: NSColor.white,
                elevatedSurface: NSColor(srgbRed: 0.945, green: 0.953, blue: 0.965, alpha: 1),
                foreground: NSColor(srgbRed: 0.102, green: 0.114, blue: 0.137, alpha: 1),
                secondaryForeground: NSColor(srgbRed: 0.408, green: 0.439, blue: 0.494, alpha: 1),
                border: NSColor(srgbRed: 0.855, green: 0.871, blue: 0.898, alpha: 1),
                selection: accent.withAlphaComponent(0.18)
            )
        case .custom:
            let bg = NSColor.veloHex(config.bgHex) ?? NSColor(srgbRed: 0.086, green: 0.094, blue: 0.114, alpha: 1)
            let fg = NSColor.veloHex(config.fgHex) ?? .labelColor
            let sel = NSColor.veloHex(config.selectionHex) ?? accent.withAlphaComponent(0.30)
            let luma = bg.usingColorSpace(.sRGB)?.brightnessComponent ?? 0.2
            let dark = luma < 0.5
            let surf = dark ? bg.blended(withFraction: 0.06, of: .white) ?? bg : bg.blended(withFraction: 0.04, of: .black) ?? bg
            let elev = dark ? bg.blended(withFraction: 0.12, of: .white) ?? bg : bg.blended(withFraction: 0.08, of: .black) ?? bg
            let borderCol = dark ? bg.blended(withFraction: 0.18, of: .white) ?? .separatorColor : bg.blended(withFraction: 0.15, of: .black) ?? .separatorColor
            return VeloThemePalette(
                mode: .custom,
                isDark: dark,
                accent: accent,
                background: bg,
                surface: surf,
                elevatedSurface: elev,
                foreground: fg,
                secondaryForeground: fg.withAlphaComponent(0.65),
                border: borderCol,
                selection: sel
            )
        }
    }
}

public extension NSColor {
    static func veloHex(_ hex: String) -> NSColor? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6 || cleaned.count == 8,
              let val = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            let r = CGFloat((val >> 16) & 0xFF) / 255.0
            let g = CGFloat((val >> 8) & 0xFF) / 255.0
            let b = CGFloat(val & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        } else {
            let r = CGFloat((val >> 24) & 0xFF) / 255.0
            let g = CGFloat((val >> 16) & 0xFF) / 255.0
            let b = CGFloat((val >> 8) & 0xFF) / 255.0
            let a = CGFloat(val & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    var veloHexString: String {
        guard let c = usingColorSpace(.sRGB) else { return "#0A84FF" }
        let r = Int(round(c.redComponent * 255))
        let g = Int(round(c.greenComponent * 255))
        let b = Int(round(c.blueComponent * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

@MainActor
public final class VeloThemeManager {
    public static let shared = VeloThemeManager()

    public private(set) var palette: VeloThemePalette
    private var observers: [UUID: @MainActor (VeloThemePalette) -> Void] = [:]

    private init() {
        self.palette = VeloThemePalette.resolve(from: VeloConfigManager.shared.config.theme)
    }

    public func apply(config: ThemeConfig, to window: NSWindow? = nil) {
        switch config.mode {
        case .system:
            window?.appearance = nil
        case .dark:
            window?.appearance = NSAppearance(named: .darkAqua)
        case .light:
            window?.appearance = NSAppearance(named: .aqua)
        case .custom:
            let p = VeloThemePalette.resolve(from: config)
            window?.appearance = NSAppearance(named: p.isDark ? .darkAqua : .aqua)
        }
        self.palette = VeloThemePalette.resolve(from: config, effectiveAppearance: window?.effectiveAppearance ?? NSApp?.effectiveAppearance)
        let snap = self.palette
        for obs in observers.values {
            obs(snap)
        }
    }

    @discardableResult
    public func addObserver(_ handler: @escaping @MainActor (VeloThemePalette) -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    public func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }
}

public enum VeloPermissions {
    private static let dismissedKey = "VeloFS.FullDiskAccessBannerDismissed"

    /// Single non-nagging Full Disk Access probe. Never spawns system prompts automatically.
    public static func hasFullDiskAccess() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let protectedProbe = home.appendingPathComponent("Library/Safari/Bookmarks.plist").path
        if FileManager.default.fileExists(atPath: protectedProbe) {
            return FileManager.default.isReadableFile(atPath: protectedProbe)
        }
        let tccProbe = "/Library/Application Support/com.apple.TCC/TCC.db"
        if FileManager.default.fileExists(atPath: tccProbe) {
            return FileManager.default.isReadableFile(atPath: tccProbe)
        }
        return true
    }

    public static var shouldShowNonNaggingBanner: Bool {
        !hasFullDiskAccess() && !UserDefaults.standard.bool(forKey: dismissedKey)
    }

    public static func dismissBanner() {
        UserDefaults.standard.set(true, forKey: dismissedKey)
    }

    @MainActor
    public static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
