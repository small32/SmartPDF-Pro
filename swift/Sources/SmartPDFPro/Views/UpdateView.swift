import AppKit
import SwiftUI

struct UpdateView: View {
    @EnvironmentObject var store: DocumentStore
    @ObservedObject private var service = UpdateService.shared
    @ObservedObject private var preferences = Preferences.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("检查更新").font(.headline)
                Spacer()
                if let version = AppVersion.current {
                    Text("当前版本 v\(version)").foregroundColor(.secondary)
                }
            }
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
                .frame(height: 140)
                if service.isUpdateAvailable {
                    if service.installable != nil {
                        Text("发现新版本，可下载并验证").foregroundColor(.green)
                    } else {
                        Text("发现新版本，但缺少已签名的 Swift 安装包").foregroundColor(.orange)
                    }
                } else if !VersionCompare.isIgnored(release.tagName, by: preferences.ignoredVersion) {
                    Text("当前已是最新版本").foregroundColor(.secondary)
                }
            }

            if service.isDownloading {
                VStack(alignment: .leading, spacing: 6) {
                    if let progress = service.downloadProgress {
                        ProgressView(value: progress)
                        Text("正在下载更新… \(Int(progress * 100))%").font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ProgressView("正在获取发布者签名…")
                    }
                }
            }

            if service.isUpdateAvailable, let reason = installBlockReason {
                Text(reason).foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                if service.isDownloading {
                    Button("取消下载") { service.cancelDownload() }
                }
                if service.isUpdateAvailable, !service.isUpdateBusy, let installable = service.installable {
                    if service.stagedPackage != nil {
                        Button("安装并重新启动") { service.startInstall() }
                            .disabled(service.isUpdateBusy || installBlockReason != nil || !preferences.allowsOnlineInstall)
                            .keyboardShortcut(.defaultAction)
                    } else if preferences.allowsOnlineInstall {
                        Button("下载更新（\(String(format: "%.1f", Double(installable.archive.size) / 1_000_000)) MB）") {
                            service.downloadAndVerify(installable)
                        }
                    } else {
                        Text("设置中已关闭在线安装").foregroundColor(.secondary)
                    }
                }
                if service.isUpdateAvailable, service.release != nil {
                    Button(VersionCompare.isIgnored(service.release!.tagName, by: preferences.ignoredVersion)
                           ? "恢复此版本提醒" : "忽略此版本") {
                        toggleIgnoringCurrentRelease()
                    }
                }
                Button("前往发布页") {
                    if let release = service.release {
                        NSWorkspace.shared.open(release.htmlURL)
                    }
                }
                Button("重新检查") { Task { await service.check() } }
                    .disabled(service.isUpdateBusy)
                Button("关闭") { store.isUpdatePanelPresented = false }
                    .disabled(service.isInstalling)
            }
        }
        .padding(16)
        .frame(width: 540, height: 420)
        .disabled(service.isInstalling)
        .task { await service.check() }
    }

    /// 安装前置检查：未保存文档、打印任务、安装位置（与 Rust 版 app.rs 的 blocked 一致）。
    private var installBlockReason: String? {
        if service.isChecking { return "正在检查更新，请等待检查完成后再安装。" }
        if service.isInstalling { return "正在安装，请等待新版启动确认…" }
        if store.tabs.contains(where: \.isDirty) {
            return "有未保存的 PDF 修改，请先保存或关闭相应标签。"
        }
        if PrintingService.shared.isBusy {
            return "请先完成或取消打印任务。"
        }
        if let problem = service.installLocationProblem {
            return problem
        }
        return nil
    }

    private func toggleIgnoringCurrentRelease() {
        guard let tag = service.release?.tagName else { return }
        if VersionCompare.isIgnored(tag, by: preferences.ignoredVersion) {
            preferences.ignoredVersion = nil
            service.infoMessage = nil
            service.setAvailability(true)
        } else {
            preferences.ignoredVersion = VersionCompare.normalizedVersion(tag)
            service.setAvailability(false)
            store.isUpdatePanelPresented = false
        }
    }
}