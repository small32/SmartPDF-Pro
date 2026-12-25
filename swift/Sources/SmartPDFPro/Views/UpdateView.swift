import AppKit
import SwiftUI

struct UpdateView: View {
    @EnvironmentObject var store: DocumentStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var service: UpdateService
    @ObservedObject private var preferences: Preferences

    @MainActor init(service: UpdateService) {
        self.service = service
        preferences = service.preferences
    }
    @ObservedObject private var printing = PrintingService.shared
    private final class Confirmation: ObservableObject {
        @Published var pending: InstallableUpdate?
    }
    @StateObject private var confirmation = Confirmation()

    private var title: String {
        if service.isInstalling { return "正在安装更新" }
        if service.isChecking { return "正在检查更新…" }
        if service.isDownloading { return service.downloadProgress == 1 ? "正在校验更新包…" : "正在下载更新" }
        if service.stagedPackage != nil { return "更新已就绪" }
        if service.isUpdateAvailable { return "发现新版本" }
        if service.errorMessage != nil { return "检查更新失败" }
        return service.release == nil ? "软件更新" : "当前已是最新版本"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.title2.bold())
                    Text("SmartPDF Pro  \(AppVersion.current ?? "未知")").foregroundColor(.secondary)
                    if !service.isUpdateBusy, let asset = service.installable?.archive {
                        Text("Apple Silicon · \(size(Int64(asset.size)))").font(.caption).foregroundColor(.secondary)
                    }
                }
                Spacer()
                if service.isChecking || service.isInstalling { ProgressView().controlSize(.small) }
            }
            if !service.isChecking, let release = service.release {
                Divider()
                Text(release.name ?? release.tagName).font(.headline).lineLimit(2)
                ScrollView {
                    Text(verbatim: release.body ?? "暂无版本说明")
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 125)
            }
            if service.isDownloading {
                ProgressView(value: service.downloadProgress)
                HStack {
                    if let progress = service.downloadProgress {
                        Text("\(Int(progress * 100))%")
                    }
                    if let asset = service.installable?.archive {
                        Text("\(size(service.transferredBytes)) / \(size(Int64(asset.size)))")
                    }
                    Spacer()
                    if service.bytesPerSecond > 0, service.downloadProgress != 1 {
                        Text("\(size(Int64(service.bytesPerSecond)))/秒")
                    }
                }
                .font(.caption).monospacedDigit().foregroundColor(.secondary)
            }
            if let error = service.errorMessage {
                Text(error).foregroundColor(.red).textSelection(.enabled)
            } else if let info = service.infoMessage {
                Text(info).foregroundColor(.secondary)
            }
            if service.isUpdateAvailable && !service.isUpdateBusy {
                if service.installable == nil {
                    Text("没有可验证的 Apple Silicon 安装包，请前往发布页查看。").foregroundColor(.orange)
                } else if !preferences.allowsOnlineInstall {
                    Text("应用内安装已关闭，可在设置中开启或前往发布页下载。").foregroundColor(.secondary)
                } else if let reason = installBlockReason {
                    Text(reason).foregroundColor(.orange)
                }
            }
            Divider()
            HStack {
                if let release = service.release {
                    if release.htmlURL.scheme == "https", release.htmlURL.host == "github.com",
                       release.htmlURL.path.hasPrefix("/small32/SmartPDF-Pro/releases/") {
                        Link("发布页", destination: release.htmlURL)
                    }
                    if service.isUpdateAvailable && !service.isUpdateBusy {
                        let ignored = VersionCompare.isIgnored(release.tagName, by: preferences.ignoredVersion)
                        Button(ignored ? "恢复提醒" : "忽略此版本") {
                            preferences.ignoredVersion = ignored ? nil : VersionCompare.normalizedVersion(release.tagName)
                            if !ignored { dismiss() }
                        }
                    }
                }
                Spacer()
                Button(service.isUpdateBusy ? "转入后台" : service.stagedPackage != nil ? "稍后安装" : "关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if service.isDownloading {
                    Button("取消下载") { service.cancelDownload() }
                } else if !service.isUpdateBusy {
                    Button("重新检查") { Task { await service.check() } }
                    if service.isUpdateAvailable, preferences.allowsOnlineInstall, let update = service.installable {
                        if service.stagedPackage != nil {
                            Button("安装并重新启动") { service.startInstall() }
                                .disabled(installBlockReason != nil).keyboardShortcut(.defaultAction)
                        } else {
                            Button(service.errorMessage == nil ? "下载更新" : "重新下载") {
                                if update.requiresChecksumConfirmation { confirmation.pending = update }
                                else { service.downloadAndVerify(update) }
                            }
                            .keyboardShortcut(.defaultAction)
                        }
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 610)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(service.isInstalling)
        .interactiveDismissDisabled(service.isInstalling)
        .alert("下载没有独立签名的更新包？", isPresented: Binding(get: { confirmation.pending != nil }, set: { if !$0 { confirmation.pending = nil } }), presenting: confirmation.pending) { update in
            Button("取消", role: .cancel) {}
            Button("继续下载") {
                confirmation.pending = nil
                service.downloadAndVerify(update, confirmChecksumOnly: true)
            }
        } message: { update in
            Text("\(update.archive.name) 将与 GitHub 发布记录和校验文件核对 SHA-256。校验和可以检查文件完整性，但不能独立证明发布者身份。仅在信任该发布来源时继续。")
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var installBlockReason: String? {
        if store.tabs.contains(where: \.isDirty) { return "请先保存或关闭有未保存修改的文档。" }
        if printing.isBusy { return "请先完成或取消打印任务。" }
        return service.installLocationProblem
    }
}
