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
        LaunchConfirmation.shared.scheduleParentCleanupOnce()
    }
    /// 仅在首帧确认后清理滞留父进程；首帧未到时旧安装器需要按 45 秒超时自行回滚，
    /// 提前结束旧安装器会破坏原子替换与备份恢复。
    var parentCleanupAction: () -> Void = { UpdateInstaller.scheduleLingeringParentCleanup() }
    private var didScheduleParentCleanup = false

    var isArmed: Bool { pendingVersion != nil && !didSignal }

    /// 握手版本号只能包含 ASCII 数字与点分版本号，防止环境变量注入额外的确认行。
    nonisolated static func isValidVersion(_ version: String) -> Bool {
        let pattern = #"^[0-9]+(\.[0-9]+)*$"#
        return version.range(of: pattern, options: .regularExpression) != nil
    }

    func arm(version: String? = ProcessInfo.processInfo.environment[LaunchConfirmation.environmentKey]) {
        guard !didSignal, pendingVersion == nil,
              let version, Self.isValidVersion(version) else { return }
        pendingVersion = version
    }

    func scheduleParentCleanupOnce() {
        guard didSignal, !didScheduleParentCleanup else { return }
        didScheduleParentCleanup = true
        parentCleanupAction()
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
