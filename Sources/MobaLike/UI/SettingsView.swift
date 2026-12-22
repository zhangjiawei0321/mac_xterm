import SwiftUI

/// 设置页：终端外观、日志输出格式、宏栏等
struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("displayTimestamp") private var displayTimestamp = false
    @AppStorage("logTimestamped") private var logTimestamped = false
    @State private var bgKey: String = UserDefaults.standard.string(forKey: "terminalBackground") ?? "default"
    @State private var logCacheText = ""
    @State private var scrollbackText = ""

    private var scrollbackLines: Int { TerminalAppearance.scrollbackLines }

    var body: some View {
        Form {
            Section("终端外观") {
                Picker("背景颜色", selection: $bgKey) {
                    ForEach(TerminalAppearance.options, id: \.key) { preset in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color(nsColor: preset.bg))
                                .frame(width: 12, height: 12)
                                .overlay(Circle().stroke(Color.secondary.opacity(0.4), lineWidth: 1))
                            Text(preset.title)
                        }
                        .tag(preset.key)
                    }
                }
                .onChange(of: bgKey) { _, newKey in
                    UserDefaults.standard.set(newKey, forKey: "terminalBackground")
                    NotificationCenter.default.post(name: .terminalAppearanceChanged, object: nil)
                }
                Text("切换后对已打开的会话即时生效。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("终端回看") {
                HStack(spacing: 8) {
                    Text("回看行数")
                        .foregroundColor(.secondary)
                    NativeDigitField(text: $scrollbackText) { commitScrollback() }
                        .frame(width: 80)
                    Stepper("", value: Binding(
                        get: { scrollbackLines },
                        set: { setScrollbackLines($0) }
                    ), in: 500...200_000, step: 1_000)
                    .labelsHidden()
                    Text("行")
                        .foregroundColor(.secondary)
                }
                Text("终端最多保留多少行历史供向上回看（滚出屏幕的内容也能找回）。串口日志刷得快，默认 10000 行；设大更省心（行数越多占用内存越多）。修改后对新打开的会话生效，已打开的会话可重新打开或重启本应用。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("时间戳格式") {
                Toggle("显示会话日志时加入时间戳", isOn: $displayTimestamp)
                Toggle("保存日志时加入时间戳", isOn: $logTimestamped)
                Text("时间戳格式：yyyy-MM-dd HH:mm:ss.SSS\n「显示」为逐行实时前缀（当前串口会话生效，SSH/本地需后续自建接收才支持）；「保存」为导出时按会话起止时间近似标注。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("日志") {
                HStack(spacing: 8) {
                    Text("缓存上限")
                        .foregroundColor(.secondary)
                    NativeDigitField(text: $logCacheText) { commitLogCache() }
                        .frame(width: 70)
                    Stepper("", value: Binding(
                        get: { model.logCacheMB },
                        set: { model.logCacheMB = $0; logCacheText = String($0) }
                    ), in: 0...4096, step: 5)
                    .labelsHidden()
                    Text("MB")
                        .foregroundColor(.secondary)
                }
                Text("此上限只在「保存当前日志（保存之前的日志）」那一刻生效：若日志超过上限，点保存时会询问「全部保存 / 只保存最近 N MB / 取消」。设为 0 表示不限制。它不影响屏幕打印（打印不限量、不弹窗），也不限制「保存接下来的日志」（实时记录完整写入文件，与上限无关）。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("宏") {
                Picker("宏栏位置", selection: $model.macroBarPosition) {
                    ForEach(MacroBarPosition.allCases) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                Text("底部为横向条，左/右侧为纵向面板。切换即时生效。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("会话栏") {
                Text("会话栏宽度可在主界面左侧分隔线上左右拖动调整（会自动记住）。右键会话可重命名/删除/新建，悬停可查看会话信息。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 440)
        .navigationTitle("设置")
        .onAppear {
            logCacheText = String(model.logCacheMB)
            scrollbackText = String(scrollbackLines)
        }
    }

    /// 缓存上限提交：只在回车 / 失焦时写出（避免逐键触发 UserDefaults 写入导致卡顿）
    private func commitLogCache() {
        model.logCacheMB = Int(logCacheText) ?? 0
    }

    /// 回看行数提交：限制 500…200000 行，并通知已打开的终端应用
    private func commitScrollback() {
        setScrollbackLines(Int(scrollbackText) ?? 10_000)
    }

    private func setScrollbackLines(_ n: Int) {
        let clamped = min(max(n, 500), 200_000)
        UserDefaults.standard.set(clamped, forKey: "terminalScrollbackLines")
        scrollbackText = String(clamped)
        NotificationCenter.default.post(name: .terminalScrollbackChanged, object: nil)
    }
}
