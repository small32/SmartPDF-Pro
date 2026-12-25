import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject private var preferences = Preferences.shared
    @ObservedObject private var updates = UpdateService.shared

    private final class Presentation: ObservableObject {
        @Published var showingUpdate = false
    }
    @StateObject private var presentation = Presentation()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(label: Text("软件更新").font(.headline)) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("当前版本：\(AppVersion.current ?? "未知")")
                        Spacer()
                        Button("检查更新…") {
                            presentation.showingUpdate = true
                            Task { await UpdateService.shared.check() }
                        }
                        .disabled(updates.isInstalling)
                    }
                    .sheet(isPresented: $presentation.showingUpdate) { UpdateView(service: .shared) }
                    Toggle("启动时检查更新", isOn: $preferences.checksForUpdatesAtLaunch)
                    Toggle("允许在应用内下载和安装更新", isOn: $preferences.allowsOnlineInstall)
                    if let ignored = preferences.ignoredVersion, !ignored.isEmpty {
                        HStack {
                            Text("已忽略版本 v\(ignored)").foregroundColor(.secondary)
                            Button("恢复提醒") { preferences.ignoredVersion = nil }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox(label: Text("界面").font(.headline)) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("界面字体", selection: fontSelection) {
                        Text("系统默认").tag("")
                        ForEach(NSFontManager.shared.availableFontFamilies.sorted(), id: \.self) { family in
                            Text(family).tag(family)
                        }
                    }
                    if let family = preferences.uiFontFamily, !family.isEmpty,
                       preferences.resolvedUIFontName == nil {
                        Text("该字体无法渲染，界面使用系统默认字体。").foregroundColor(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
            Spacer()
        }
        .padding(20)
        .frame(width: 420, height: 320)
    }

    private var fontSelection: Binding<String> {
        Binding(
            get: { preferences.uiFontFamily ?? "" },
            set: { preferences.uiFontFamily = $0.isEmpty ? nil : $0 }
        )
    }
}