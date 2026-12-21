import AppKit
import SwiftUI

struct UpdateView: View {
    @EnvironmentObject var store: DocumentStore
    @StateObject private var service = UpdateService()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("检查更新").font(.headline)
            if service.isChecking {
                ProgressView("正在检查 GitHub Releases…")
            } else if let error = service.errorMessage {
                Text(error)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let info = service.infoMessage {
                Text(info)
                    .foregroundColor(.green)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let release = service.release {
                Text("最新版本：\(release.tagName)").font(.title3)
                if let name = release.name, !name.isEmpty {
                    Text(name).foregroundColor(.secondary)
                }
                ScrollView {
                    Text(release.body ?? "无更新说明")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 160)
                HStack {
                    Button("前往发布页") {
                        NSWorkspace.shared.open(release.htmlURL)
                    }
                    if service.isUpdateAvailable {
                        if service.installable != nil {
                            Text("发现新版本，可下载并验证").foregroundColor(.green)
                        } else {
                            Text("发现新版本，但缺少已签名的安装包").foregroundColor(.orange)
                        }
                    } else {
                        Text("当前已是最新版本").foregroundColor(.secondary)
                    }
                }
            }
            if service.isDownloading {
                ProgressView("正在下载并验证发布者签名…")
            }
            HStack {
                Spacer()
                if let installable = service.installable, !service.isDownloading {
                    Button("下载并验证") {
                        Task { await service.downloadAndVerify(installable) }
                    }
                }
                Button("重新检查") { Task { await service.check() } }
                Button("关闭") { store.isUpdatePanelPresented = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 520, height: 380)
        .task { await service.check() }
    }
}
