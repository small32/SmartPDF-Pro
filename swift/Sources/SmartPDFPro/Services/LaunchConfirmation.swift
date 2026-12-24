import Foundation

/// 更新后新版启动确认：仅当应用被 UpdateInstaller 以 `SMARTPDF_UPDATE_CONFIRM=<version>` 拉起时生效。
/// `arm` 只登记待确认；必须等主界面窗口完成首帧绘制并回调 `firstFramePresented()` 后才向 stdout
/// 写入旧实例等待的 `SmartPDF-ready-<version>` 行，且整个进程最多发送一次。
@MainActor
final class LaunchConfirmation {
    static let shared = LaunchConfirmation()
    static let environmentKey = "SMARTPDF_UPDATE_CONFIRM"

    private(set) var pendingVersion: String?
    private(set) var didSignal = false
    var output: (String) -> Void = { line in
        FileHandle.standardOutput.write(Data(line.utf8))
    }
    /// 首帧就绪后执行的事务恢复回调；默认清理/登记崩溃遗留的更新事务。
    var onFirstFrame: (() -> Void)? = {
        UpdateInstaller.recoverInterruptedInstallations()
    }

    var isArmed: Bool { pendingVersion != nil && !didSignal }

    func arm(version: String? = ProcessInfo.processInfo.environment[LaunchConfirmation.environmentKey]) {
        guard !didSignal, pendingVersion == nil,
              let version, !version.isEmpty else { return }
        pendingVersion = version
    }

    /// 由主窗口的首帧探针调用。未登记版本、尚未绘制或已发送时均为无害空操作。
    func firstFramePresented() {
        guard let version = pendingVersion, !didSignal else { return }
        didSignal = true
        pendingVersion = nil
        output("SmartPDF-ready-\(version)\n")
        onFirstFrame?()
    }
}
