import AppKit
import Foundation
import Testing
@testable import SmartPDFPro

@Suite("偏好持久化")
struct PreferencesPersistenceTests {
    private func freshSuite(_ name: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func defaultsEnableUpdateChecksAndOnlineInstall() {
        let name = "smartpdf.tests.defaults.\(UUID().uuidString)"
        let defaults = freshSuite(name)
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.checksForUpdatesAtLaunch)
        #expect(preferences.allowsOnlineInstall)
        #expect(preferences.ignoredVersion == nil)
        #expect(preferences.uiFontFamily == nil)
    }

    @Test func changesPersistAcrossInstances() {
        let name = "smartpdf.tests.persist.\(UUID().uuidString)"
        let defaults = freshSuite(name)
        defer { defaults.removePersistentDomain(forName: name) }
        let first = Preferences(defaults: defaults)
        first.checksForUpdatesAtLaunch = false
        first.allowsOnlineInstall = false
        first.ignoredVersion = "0.7.0"
        first.uiFontFamily = "Helvetica"

        let second = Preferences(defaults: defaults)
        #expect(!second.checksForUpdatesAtLaunch)
        #expect(!second.allowsOnlineInstall)
        #expect(second.ignoredVersion == "0.7.0")
        #expect(second.uiFontFamily == "Helvetica")
    }

    @Test func clearingIgnoredVersionRemovesKey() {
        let name = "smartpdf.tests.clear.\(UUID().uuidString)"
        let defaults = freshSuite(name)
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.ignoredVersion = "0.7.0"
        #expect(defaults.string(forKey: "updates.ignoredVersion") == "0.7.0")
        preferences.ignoredVersion = nil
        #expect(defaults.string(forKey: "updates.ignoredVersion") == nil)
        #expect(preferences.ignoredVersion == nil)
    }

    @Test func clearingFontFamilyRemovesKey() {
        let name = "smartpdf.tests.font.\(UUID().uuidString)"
        let defaults = freshSuite(name)
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.uiFontFamily = "Helvetica"
        #expect(defaults.string(forKey: "appearance.uiFontFamily") == "Helvetica")
        preferences.uiFontFamily = nil
        #expect(defaults.string(forKey: "appearance.uiFontFamily") == nil)
    }

    @Test func fontResolutionFallsBackToNil() {
        #expect(Preferences.resolveFontName(forFamily: nil) == nil)
        #expect(Preferences.resolveFontName(forFamily: "   ") == nil)
        #expect(Preferences.resolveFontName(forFamily: "NoSuchFontFamily-9z7q") == nil)
        #expect(Preferences.resolveFontName(forFamily: "Helvetica") != nil)
    }

    @Test func viewSettingsPersistAcrossRelaunchAndApplyToNewTabs() {
        let name = "smartpdf.tests.view.\(UUID().uuidString)"
        let defaults = freshSuite(name)
        defer { defaults.removePersistentDomain(forName: name) }
        let first = Preferences(defaults: defaults)
        #expect(first.viewMode == .continuous && first.zoomMode == .fitWidth && first.customScale == 1.0)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ViewPrefs-\(UUID()).pdf")
        let tab = DocumentService.shared.makeTab(for: url, preferences: first)
        tab.viewMode = .single
        tab.zoomMode = .custom
        tab.scale = 1.5
        first.saveViewSettings(from: tab)

        let relaunched = Preferences(defaults: defaults)
        #expect(relaunched.viewMode == .single)
        #expect(relaunched.zoomMode == .custom)
        #expect(relaunched.customScale == 1.5)
        let fresh = DocumentService.shared.makeTab(for: url, preferences: relaunched)
        #expect(fresh.viewMode == .single && fresh.zoomMode == .custom && fresh.scale == 1.5)

        fresh.zoomMode = .custom
        fresh.scale = 18
        relaunched.saveViewSettings(from: fresh)
        let clamped = Preferences(defaults: defaults)
        #expect(clamped.customScale == 6.0)
        #expect(clamped.zoomMode == .custom)
        #expect(clamped.viewMode == .single)

        relaunched.resetViewSettings(to: fresh)
        #expect(relaunched.viewMode == .continuous && relaunched.zoomMode == .fitWidth && relaunched.customScale == 1.0)
        #expect(fresh.viewMode == .continuous && fresh.zoomMode == .fitWidth)
    }

    @Test func invalidStoredViewSettingsFallBackSafely() {
        let name = "smartpdf.tests.view.invalid.\(UUID().uuidString)"
        let defaults = freshSuite(name)
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("broken", forKey: "view.viewMode")
        defaults.set("broken", forKey: "view.zoomMode")
        defaults.set(Double.infinity, forKey: "view.customScale")
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.viewMode == .continuous)
        #expect(preferences.zoomMode == .fitWidth)
        #expect(preferences.customScale == 1.0)
        #expect(Preferences.normalizeScale(.nan) == 1.0)
        #expect(Preferences.normalizeScale(0.01) == 0.25)
        #expect(Preferences.normalizeScale(99) == 6.0)
    }

    @Test func menuZoomBindingUpdatesSavedPreset() {
        let name = "smartpdf.tests.menuview.\(UUID().uuidString)"
        let defaults = freshSuite(name)
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.zoomMode = .custom
        preferences.customScale = 1.25
        preferences.viewMode = .single
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/view-menu.pdf"), kind: .pdf)
        preferences.applyViewSettings(to: tab)
        #expect(tab.zoomMode == .custom && tab.scale == 1.25 && tab.viewMode == .single)
        tab.zoomMode = .fitWidth
        preferences.saveViewSettings(from: tab)
        #expect(Preferences(defaults: defaults).zoomMode == .fitWidth)
        #expect(preferences.customScale == 1.25)
    }
}