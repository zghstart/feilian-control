import SwiftUI
import AppKit
import Combine
import ServiceManagement
import Darwin

final class FeiLianControlAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--register-login-item") {
            if SMAppService.mainApp.status == .enabled {
                exit(0)
            }
            do {
                try SMAppService.mainApp.register()
                exit(SMAppService.mainApp.status == .enabled ? 0 : 2)
            } catch {
                FileHandle.standardError.write(Data("无法注册登录项：\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        guard CommandLine.arguments.contains("--unregister-login-item") else { return }
        if SMAppService.mainApp.status == .notRegistered {
            exit(0)
        }
        SMAppService.mainApp.unregister { error in
            if let error {
                FileHandle.standardError.write(Data("无法注销登录项：\(error.localizedDescription)\n".utf8))
                exit(1)
            }
            exit(0)
        }
    }
}

@main
struct FeiLianControlApp: App {
    @NSApplicationDelegateAdaptor private var delegate: FeiLianControlAppDelegate
    @StateObject private var model = ControlModel()

    var body: some Scene {
        MenuBarExtra {
            ControlPanelView(model: model)
        } label: {
            Image(systemName: model.statusIcon)
                .accessibilityLabel(Text(model.statusText))
        }
        .menuBarExtraStyle(.window)
    }
}

enum ControlState: Equatable {
    case checking
    case running
    case uiOnly
    case stopped
    case unavailable
    case operating(String)

    var text: String {
        switch self {
        case .checking: return "检查中…"
        case .running: return "后台运行中"
        case .uiOnly: return "仅界面运行"
        case .stopped: return "已停用"
        case .unavailable: return "助手不可用"
        case .operating(let text): return text
        }
    }

    var subtitle: String {
        switch self {
        case .checking: return "正在读取飞连状态"
        case .running: return "飞连后台服务正在采集和上报"
        case .uiOnly: return "界面已退出，后台服务仍在运行"
        case .stopped: return "飞连后台服务已停止"
        case .unavailable: return "请运行故障诊断检查安装"
        case .operating(let text): return text
        }
    }

    var icon: String {
        switch self {
        case .checking: return "shield"
        case .running: return "shield.fill"
        case .uiOnly: return "shield.lefthalf.filled"
        case .stopped: return "shield.slash.fill"
        case .unavailable: return "exclamationmark.triangle.fill"
        case .operating: return "arrow.triangle.2.circlepath"
        }
    }

    var tint: Color {
        switch self {
        case .checking: return .secondary
        case .running: return .orange
        case .uiOnly: return .yellow
        case .stopped: return .green
        case .unavailable: return .red
        case .operating: return .accentColor
        }
    }

    var isBusy: Bool {
        if case .operating = self { return true }
        return false
    }
}

final class ControlModel: ObservableObject {
    @Published private(set) var state: ControlState = .checking
    @Published private(set) var authMode = "none"
    @Published private(set) var launchAtLogin = false

    var statusText: String { state.text }
    var statusIcon: String { state.icon }
    var isBusy: Bool { state.isBusy }

    var authModeText: String {
        switch authMode {
        case "touchid": return "Touch ID"
        case "invalid": return "配置无效"
        default: return "一键（不验证）"
        }
    }

    private struct Snapshot {
        let uiRunning: Bool
        let backgroundRunning: Bool
        let helperAvailable: Bool
        let authMode: String
    }

    private var timer: Timer?
    private var refreshing = false
    private var refreshAfterCurrent = false

    init() {
        guard !CommandLine.arguments.contains("--unregister-login-item") else { return }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        refresh()
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = 1
        self.timer = timer
    }

    deinit {
        timer?.invalidate()
    }

    func refresh() {
        guard !isBusy else { return }
        guard !refreshing else {
            refreshAfterCurrent = true
            return
        }
        refreshing = true
        DispatchQueue.global(qos: .utility).async {
            let snapshot = Self.readSnapshot()
            DispatchQueue.main.async {
                self.refreshing = false
                self.authMode = snapshot.authMode
                self.launchAtLogin = SMAppService.mainApp.status == .enabled
                guard !self.isBusy else { return }

                if !snapshot.helperAvailable {
                    self.state = .unavailable
                } else if snapshot.backgroundRunning {
                    self.state = .running
                } else if snapshot.uiRunning {
                    self.state = .uiOnly
                } else {
                    self.state = .stopped
                }

                if self.refreshAfterCurrent {
                    self.refreshAfterCurrent = false
                    self.refresh()
                }
            }
        }
    }

    func run(_ command: String) {
        guard !isBusy else { return }
        let progressText: String
        switch command {
        case "stop": progressText = "正在停用飞连…"
        case "start": progressText = "正在恢复飞连…"
        default: progressText = "正在退出飞连界面…"
        }
        state = .operating(progressText)

        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.runCommand("/usr/local/bin/feilianctl", [command])
            DispatchQueue.main.async {
                self.state = .checking
                self.refresh()

                guard result.status != 0 else { return }
                let output = result.output.isEmpty
                    ? "命令退出码：\(result.status)"
                    : result.output
                self.showTextWindow(
                    title: "操作失败",
                    message: output + "\n\n可点击“故障诊断”检查安装和助手连接。"
                )
            }
        }
    }

    func showStatus() {
        showCommandOutput(title: "飞连详细状态", command: "status")
    }

    func showDoctor() {
        showCommandOutput(title: "飞连控制诊断", command: "doctor")
    }

    func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            if SMAppService.mainApp.status == .requiresApproval {
                showAlert(
                    title: "需要允许后台登录项",
                    message: "请在“系统设置 → 通用 → 登录项与扩展”中允许“飞连控制”。"
                )
            }
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            showAlert(title: "无法更改登录时自动启动", message: error.localizedDescription)
        }
    }

    func showAuthInfo() {
        let targetMode: String
        let title: String
        let description: String

        if authMode == "touchid" {
            targetMode = "none"
            title = "验证方式：Touch ID"
            description = "每次停用 / 恢复都会要求 Touch ID。\n\n切换到一键模式（不验证）："
        } else {
            targetMode = "touchid"
            title = authMode == "invalid" ? "验证方式配置无效" : "验证方式：一键（不验证）"
            description = authMode == "invalid"
                ? "AUTH_MODE 仅支持 none 或 touchid。可重置为 Touch ID："
                : "停用 / 恢复不会弹 Touch ID。\n\n切换回 Touch ID："
        }
        let command = "sudo sh -c 'echo AUTH_MODE=\(targetMode) > /Library/PrivilegedHelperTools/feilian-control/auth.conf'"

        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "\(description)\n\(command)"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "复制切换命令")
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
    }

    func showAbout() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        showAlert(
            title: "飞连控制 \(version)",
            message: "非官方开源工具，用于停用和恢复飞连客户端。\n\n停用不会卸载飞连或删除其配置。"
        )
    }

    private func showCommandOutput(title: String, command: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.runCommand("/usr/local/bin/feilianctl", [command])
            DispatchQueue.main.async {
                let output = result.output.isEmpty
                    ? "命令未返回内容（退出码 \(result.status)）。"
                    : result.output
                self.showTextWindow(title: title, message: output)
            }
        }
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func showTextWindow(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.alertStyle = .informational

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 320))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.string = message
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scroll.contentSize.width,
            height: .greatestFiniteMagnitude
        )
        scroll.documentView = textView
        alert.accessoryView = scroll
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private static func readSnapshot() -> Snapshot {
        let result = runCommand(
            "/Library/PrivilegedHelperTools/feilian-control/status.sh",
            ["--snapshot"]
        )
        var fields: [String: String] = [:]
        for line in result.output.split(separator: "\n") {
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 {
                fields[pair[0]] = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard result.status == 0 else {
            return Snapshot(
                uiRunning: false,
                backgroundRunning: false,
                helperAvailable: false,
                authMode: "invalid"
            )
        }
        return Snapshot(
            uiRunning: fields["ui_running"] == "true",
            backgroundRunning: fields["background_running"] == "true",
            helperAvailable: fields["helper_available"] == "true",
            authMode: fields["auth_mode"] ?? "invalid"
        )
    }

    private static func runCommand(
        _ path: String,
        _ args: [String]
    ) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (
                process.terminationStatus,
                String(decoding: data, as: UTF8.self)
            )
        } catch {
            return (1, "\(path): \(error.localizedDescription)\n")
        }
    }
}

struct ControlPanelView: View {
    @ObservedObject var model: ControlModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            statusCard
            primaryAction
            secondaryActions
            Divider()
            settings
            Divider()
            footer
        }
        .padding(16)
        .frame(width: 320)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("飞连控制")
                    .font(.headline)
                Text("FeiLian Control")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusPill
        }
    }

    private var statusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(model.state.tint)
                .frame(width: 7, height: 7)
            Text(model.state.text)
                .font(.caption.weight(.medium))
                .foregroundStyle(model.state.tint)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(model.state.tint.opacity(0.12), in: Capsule())
    }

    private var statusCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(model.state.tint.opacity(0.14))
                    .frame(width: 42, height: 42)
                Image(systemName: model.state.icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(model.state.tint)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(model.state.text)
                    .font(.system(size: 15, weight: .semibold))
                Text(model.state.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var primaryAction: some View {
        Group {
            if model.isBusy {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(model.state.text)
                        .font(.system(size: 13, weight: .medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else if model.state == .stopped {
                Button {
                    model.run("start")
                } label: {
                    Label("恢复飞连", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)
            } else {
                Button {
                    model.run("stop")
                } label: {
                    Label("停用飞连（全部后台）", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
            }
        }
    }

    private var secondaryActions: some View {
        HStack(spacing: 8) {
            Button {
                model.run("stop-ui")
            } label: {
                Label("仅退出界面", systemImage: "xmark.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(model.isBusy)

            Button {
                model.refresh()
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(model.isBusy)
        }
        .controlSize(.regular)
    }

    private var settings: some View {
        VStack(spacing: 8) {
            HStack {
                Label("验证方式", systemImage: "lock.shield")
                    .font(.callout)
                Spacer()
                Button(model.authModeText) {
                    model.showAuthInfo()
                }
                .buttonStyle(.link)
                .font(.callout)
            }
            HStack {
                Label("登录时自动启动", systemImage: "power")
                    .font(.callout)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { _ in model.toggleLaunchAtLogin() }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button("状态详情") { model.showStatus() }
                .buttonStyle(.link)
            Text("·").foregroundStyle(.tertiary)
            Button("故障诊断") { model.showDoctor() }
                .buttonStyle(.link)
            Text("·").foregroundStyle(.tertiary)
            Button("关于") { model.showAbout() }
                .buttonStyle(.link)
            Spacer()
            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("退出菜单栏")
        }
        .font(.caption)
    }
}
