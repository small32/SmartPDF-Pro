import SwiftUI

@main
struct SmartPDFProApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = DocumentStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 900, minHeight: 620)
                .onAppear { appDelegate.store = store }
        }
        .commands {
            AppCommands(store: store)
        }
    }
}
