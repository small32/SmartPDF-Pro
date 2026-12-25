import AppKit
import Foundation

/// UserDefaults 持久化的应用偏好：更新行为与界面字体。
final class Preferences: ObservableObject {
    static let shared = Preferences()

    static let customScaleRange: ClosedRange<CGFloat> = 0.25...6.0
    static let zoomPresets: [CGFloat] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    static let sidebarWidthRange: ClosedRange<CGFloat> = 124...450
    static let defaultSidebarWidth: CGFloat = 150

    private enum Keys {
        static let checkAtLaunch = "updates.checkAtLaunch"
        static let allowOnlineInstall = "updates.allowOnlineInstall"
        static let ignoredVersion = "updates.ignoredVersion"
        static let uiFontFamily = "appearance.uiFontFamily"
        static let viewMode = "view.viewMode"
        static let zoomMode = "view.zoomMode"
        static let customScale = "view.customScale"
        static let sidebarWidth = "view.sidebarWidth"
    }

    @Published var checksForUpdatesAtLaunch: Bool {
        didSet { defaults.set(checksForUpdatesAtLaunch, forKey: Keys.checkAtLaunch) }
    }
    @Published var allowsOnlineInstall: Bool {
        didSet { defaults.set(allowsOnlineInstall, forKey: Keys.allowOnlineInstall) }
    }
    @Published var ignoredVersion: String? {
        didSet {
            if let ignoredVersion {
                defaults.set(ignoredVersion, forKey: Keys.ignoredVersion)
            } else {
                defaults.removeObject(forKey: Keys.ignoredVersion)
            }
        }
    }
    @Published var uiFontFamily: String? {
        didSet {
            if let uiFontFamily {
                defaults.set(uiFontFamily, forKey: Keys.uiFontFamily)
            } else {
                defaults.removeObject(forKey: Keys.uiFontFamily)
            }
        }
    }
    @Published var viewMode: ViewMode {
        didSet { defaults.set(viewMode.rawValue, forKey: Keys.viewMode) }
    }
    @Published var zoomMode: ZoomMode {
        didSet { defaults.set(zoomMode.rawValue, forKey: Keys.zoomMode) }
    }
    @Published var customScale: CGFloat {
        didSet { defaults.set(Double(customScale), forKey: Keys.customScale) }
    }
    @Published var sidebarWidth: CGFloat {
        didSet { defaults.set(Double(sidebarWidth), forKey: Keys.sidebarWidth) }
    }

    private let defaults: UserDefaults

    /// 把任意输入归一化为菜单允许的缩放倍数；非有限值/越界值就近处理，非法值回到 100%。
    static func normalizeScale(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 1.0 }
        return min(max(value, customScaleRange.lowerBound), customScaleRange.upperBound)
    }

    static func normalizeSidebarWidth(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return defaultSidebarWidth }
        return min(max(value, sidebarWidthRange.lowerBound), sidebarWidthRange.upperBound)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.checkAtLaunch: true,
            Keys.allowOnlineInstall: true,
            Keys.viewMode: ViewMode.continuous.rawValue,
            Keys.zoomMode: ZoomMode.fitWidth.rawValue,
            Keys.customScale: 1.0,
            Keys.sidebarWidth: Double(Self.defaultSidebarWidth),
        ])
        checksForUpdatesAtLaunch = defaults.bool(forKey: Keys.checkAtLaunch)
        allowsOnlineInstall = defaults.bool(forKey: Keys.allowOnlineInstall)
        ignoredVersion = defaults.string(forKey: Keys.ignoredVersion)
        uiFontFamily = defaults.string(forKey: Keys.uiFontFamily)
        viewMode = ViewMode(rawValue: defaults.string(forKey: Keys.viewMode) ?? "") ?? .continuous
        zoomMode = ZoomMode(rawValue: defaults.string(forKey: Keys.zoomMode) ?? "") ?? .fitWidth
        let storedScale = defaults.object(forKey: Keys.customScale) as? Double ?? 1.0
        let normalizedScale = CGFloat(storedScale).isFinite ? Self.normalizeScale(CGFloat(storedScale)) : 1.0
        customScale = normalizedScale >= Self.customScaleRange.lowerBound && normalizedScale <= Self.customScaleRange.upperBound
            ? normalizedScale : 1.0
        let storedSidebarWidth = defaults.object(forKey: Keys.sidebarWidth) as? Double ?? Double(Self.defaultSidebarWidth)
        sidebarWidth = storedSidebarWidth.isFinite
            ? Self.normalizeSidebarWidth(CGFloat(storedSidebarWidth)) : Self.defaultSidebarWidth
    }

    /// 套用当前持久化视图模式/缩放；侧栏宽度仅首次套用，切换标签时不覆盖已打开文档的独立宽度。
    func applyViewSettings(to tab: DocumentTab) {
        tab.viewMode = viewMode
        tab.zoomMode = zoomMode
        if !tab.didInitializeSidebarWidth {
            tab.sidebarWidth = sidebarWidth
            tab.didInitializeSidebarWidth = true
        }
        if zoomMode == .custom {
            tab.scale = Self.normalizeScale(customScale)
        }
    }

    /// 仅用户拖动分隔条时保存全局侧栏宽度；已打开文档仍保留各自宽度。
    func saveSidebarWidth(_ width: CGFloat) {
        let normalized = Self.normalizeSidebarWidth(width)
        guard abs(sidebarWidth - normalized) > 0.5 else { return }
        sidebarWidth = normalized
    }

    /// 菜单/工具栏修改当前文档时同步保存，后续新文档及下次启动沿用。
    func saveViewSettings(from tab: DocumentTab) {
        viewMode = tab.viewMode
        zoomMode = tab.zoomMode
        if tab.zoomMode == .custom || tab.scale.isFinite {
            customScale = Self.normalizeScale(tab.scale)
        }
    }

    /// 恢复默认视图：连续显示、适应宽度、100% 预设。
    func resetViewSettings(to tab: DocumentTab? = nil) {
        viewMode = .continuous
        zoomMode = .fitWidth
        customScale = 1.0
        if let tab {
            applyViewSettings(to: tab)
            tab.invalidate()
        }
    }

    /// 设置的字体族解析为可渲染的具体字体名；nil 表示使用系统默认。
    var resolvedUIFontName: String? {
        Self.resolveFontName(forFamily: uiFontFamily)
    }

    static func resolveFontName(forFamily family: String?) -> String? {
        guard let family = family?.trimmingCharacters(in: .whitespacesAndNewlines),
              !family.isEmpty else {
            return nil
        }
        let size = NSFont.systemFontSize
        if NSFont(name: family, size: size) != nil {
            return family
        }
        let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
        if let name = font?.fontName, NSFont(name: name, size: size) != nil {
            return name
        }
        return nil
    }
}