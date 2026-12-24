import AppKit
import Foundation

/// UserDefaults 持久化的应用偏好：更新行为与界面字体。
final class Preferences: ObservableObject {
    static let shared = Preferences()

    private enum Keys {
        static let checkAtLaunch = "updates.checkAtLaunch"
        static let allowOnlineInstall = "updates.allowOnlineInstall"
        static let ignoredVersion = "updates.ignoredVersion"
        static let uiFontFamily = "appearance.uiFontFamily"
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

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.checkAtLaunch: true,
            Keys.allowOnlineInstall: true,
        ])
        checksForUpdatesAtLaunch = defaults.bool(forKey: Keys.checkAtLaunch)
        allowsOnlineInstall = defaults.bool(forKey: Keys.allowOnlineInstall)
        ignoredVersion = defaults.string(forKey: Keys.ignoredVersion)
        uiFontFamily = defaults.string(forKey: Keys.uiFontFamily)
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