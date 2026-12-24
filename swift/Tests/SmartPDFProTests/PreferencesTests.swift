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
}