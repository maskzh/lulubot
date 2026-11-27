import AppKit
import BotDockCore
import SwiftUI

/// 权限引导窗口：首次启动或功能被权限挡住时展示，状态实时刷新
struct PermissionGuideView: View {
    let permissions: PermissionCenter
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
            Text("允许 BotDock 看懂你的屏幕")
                .font(.title2.weight(.semibold))
            Text("权限只在你呼出 BotDock 时使用，采集的内容只保存在本机。")
                .foregroundStyle(.secondary)

            Form {
                Section {
                    ForEach(SystemPermission.allCases) { permission in
                        PermissionRow(permission: permission, permissions: permissions)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text(permissions.isGranted(.accessibility) ? "核心权限已就绪" : "至少需要「辅助功能」才能读取选中内容")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("完成", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
        }
        .padding(.top, 24)
        .padding(.bottom, 20)
        .frame(width: 540)
        .onAppear { permissions.beginMonitoring() }
        .onDisappear { permissions.endMonitoring() }
    }
}

/// 单项权限行：已授权显示勾，未授权显示「授权」，需重启时显示「重新启动」
struct PermissionRow: View {
    let permission: SystemPermission
    let permissions: PermissionCenter

    var body: some View {
        LabeledContent {
            switch permissions.state(permission) {
            case .granted:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .imageScale(.large)
            case .needsRelaunch:
                Button("重新启动") { permissions.relaunch() }
                    .buttonStyle(.borderedProminent)
            case .notGranted:
                HStack(spacing: 6) {
                    if permission == .accessibility || permissions.requested.contains(permission) {
                        Button("重置") { permissions.resetAndRequest(permission) }
                            .help("系统设置里已打开但仍未生效时，清除旧签名授权记录后重新授权")
                    }
                    if permission.isEssential {
                        Button("授权") { permissions.request(permission) }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("授权") { permissions.request(permission) }
                    }
                }
            }
        } label: {
            Label {
                Text(permission.title)
                if permissions.requested.contains(permission), permissions.state(permission) == .notGranted {
                    Text("已在系统设置中打开却未生效？点「重置」后重新打开开关")
                } else {
                    Text(permission.isEssential ? permission.purpose : "\(permission.purpose) · 可选")
                }
            } icon: {
                Image(systemName: permission.systemImage)
            }
        }
    }
}
