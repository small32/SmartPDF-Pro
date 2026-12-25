import SwiftUI

@main
struct SmartPDFProApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = DocumentStore()
    @ObservedObject private var preferences = Preferences.shared

    private var uiFont: Font {
        if let name = preferences.resolvedUIFontName {
            return .custom(name, size: 13)
        }
        return .body
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(preferences)
                .font(uiFont)
                .frame(minWidth: 900, minHeight: 620)
                .background(LaunchConfirmationProbe())
                .onAppear {
                    appDelegate.store = store
                    if let tab = store.activeTab {
                        preferences.applyViewSettings(to: tab)
                    }
                }
                .onChange(of: store.activeTabID) { _ in
                    if let tab = store.activeTab {
                        preferences.applyViewSettings(to: tab)
                    }
                }
        }
        .commands {
            AppCommands(store: store)
        }
        Settings {
            SettingsView()
                .environmentObject(store)
                .font(uiFont)
        }
    }
}
