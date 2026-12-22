import AppKit
import SwiftTerm

/// 串口会话：TerminalView + 串口桥接
@MainActor
final class SerialViewController: TermSessionController, TerminalViewDelegate {
    let session: SessionConfig
    var terminal: TerminalView!
    private var port: SerialPort?
    /// 是否在终端显示时给每行加时间戳（设置项）
    private var displayTimestamp: Bool { UserDefaults.standard.bool(forKey: "displayTimestamp") }
    /// 行状态：是否处于行首（跨数据块连续）
    private var timestampState = TerminalTextDecorator.TimestampPrefixState()
    /// 装饰器跨块尾部
    private var decoratorPending: [UInt8] = []

    init(session: SessionConfig) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let tv = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        tv.terminalDelegate = self
        self.view = tv
        self.terminal = tv
        TerminalAppearance.applyScrollback(to: tv)
        SessionRegistry.shared.register(self)
        applyAppearance()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        startSession()
        focusTerminal()
    }

    func startSession() {
        guard port == nil else { return }
        sessionStart = Date()
        // 拔插 USB 串口后设备路径可能变化（如 wchusbserial10 → wchusbserial20）：
        // 优先用配置的路径，若已不存在则自动找回同款设备，避免重连一直打不开。
        let devicePath = SerialPort.resolveDevicePath(session.serial.device)
        guard let devicePath else {
            terminal?.feed(text: "【错误】找不到串口设备 \(session.serial.device)（可能已被拔出或改名为其它设备）。\n请重新插好设备后按 R 重连。\r\n")
            markTerminated()
            return
        }
        if devicePath != session.serial.device {
            terminal?.feed(text: "（原设备 \(session.serial.device) 不存在，已改用 \(devicePath)）\r\n")
        }
        let sp = SerialPort()
        do {
            try sp.open(path: devicePath,
                        baudRate: session.serial.baudRate,
                        dataBits: session.serial.dataBits,
                        parity: session.serial.parity,
                        stopBits: session.serial.stopBits,
                        flowControl: session.serial.flowControl)
        } catch {
            let busy: Bool
            if let se = error as? SerialError {
                switch se {
                case .portBusy, .alreadyInApp: busy = true
                default: busy = false
                }
            } else {
                busy = false
            }
            let msg = busy
                ? "【占用提醒】\(error.localizedDescription)\r\n"
                : "【错误】\(error.localizedDescription)\n\n请选择正确的串口设备后再连接。\r\n"
            terminal?.feed(text: msg)
            markTerminated()
            return
        }
        port = sp
        sp.onDisconnect = { [weak self] in
            DispatchQueue.main.async { self?.handlePortDisconnected() }
        }
        sp.startReading { [weak self] data in
            // 串口读线程不可直接喂终端/SwiftTerm（非线程安全），转主线程处理
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var out = TerminalTextDecorator.decorate(data, pending: &self.decoratorPending,
                                                         colorizeIP: true, tailKeep: 32)
                if self.displayTimestamp {
                    if self.timestampSwitchChangedToOn(true) {
                        self.timestampState = TerminalTextDecorator.TimestampPrefixState()
                    }
                    out = TerminalTextDecorator.prefixLines(out, state: &self.timestampState)
                } else {
                    _ = self.timestampSwitchChangedToOn(false)
                }
                if !out.isEmpty {
                    self.terminal.feed(byteArray: Array(out)[...])
                    self.afterFeed(out)
                }
            }
        }
        onStateChange?(true)
        terminal.feed(text: "已连接到 \(devicePath)（\(session.serial.baudRate) 波特）\r\n")
    }

    /// 串口设备意外断开（拔出/掉线）：提示 + 标记断开，支持按 R 重连
    private func handlePortDisconnected() {
        guard isOpen else { return }
        let tail = TerminalTextDecorator.flush(pending: &decoratorPending, colorizeIP: true)
        if !tail.isEmpty { terminal?.feed(byteArray: Array(tail)[...]) }
        port?.close()
        port = nil
        if let t = terminal {
            t.feed(text: "\r\n（串口已断开，请重新插好设备后按 R 重新连接）\r\n")
        }
        markTerminated()
    }

    // MARK: TerminalViewDelegate

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: TerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    /// 用户输入 -> 串口
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        port?.write(Data(data))
    }

    func scrolled(source: TerminalView, position: Double) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }

    func bell(source: TerminalView) {
        NSSound.beep()
    }

    func clipboardCopy(source: TerminalView, content: Data) {}

    func clipboardRead(source: TerminalView) -> Data? { return nil }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    override func closeSession() {
        guard isOpen else { return }
        port?.close()
        port = nil
        super.closeSession()
    }

    // MARK: - 会话菜单动作

    override func sendInput(_ text: String) {
        guard !text.isEmpty else { return }
        port?.write(Data(text.utf8))
    }

    override func clearLog() {
        guard let t = terminal else { return }
        t.getTerminal().clearScrollback()
        t.feed(text: "\u{1b}[2J\u{1b}[H")
    }

    override func exportLogData(timestamped: Bool) -> Data? {
        guard let t = terminal else { return nil }
        let data = t.getTerminal().getBufferAsData(kind: .active)
        return timestamped ? LogExport.timestamped(data, start: sessionStart) : data
    }

    override var logDefaultName: String {
        let dev = (session.serial.device as NSString).lastPathComponent
        return "\(dev.isEmpty ? "串口" : dev).log"
    }

    override func copySelection() {
        terminal?.copy(self)
    }

    override func copyAll() {
        guard let t = terminal else { return }
        copyBufferToPasteboard(t.getTerminal().getBufferAsData(kind: .active))
    }

    override var hasSelection: Bool {
        guard let t = terminal else { return false }
        return !t.selection.getSelectedText().isEmpty
    }

    override func searchLineHits(_ query: String) -> [TerminalSearchHit] {
        guard let t = terminal else { return [] }
        return TerminalSearch.hits(in: t, query: query)
    }

    override func jumpToSearchLine(_ query: String, hitIndex: Int, row: Int) {
        _ = query; _ = hitIndex
        guard let t = terminal else { return }
        t.scrollTo(row: row)
        if let sel = t.selection as SelectionService? {
            sel.select(row: row)
        }
    }

    override func applyAppearance() {
        guard let t = terminal else { return }
        TerminalAppearance.apply(to: t)
    }

    override func applyScrollback() {
        guard let t = terminal else { return }
        TerminalAppearance.applyScrollback(to: t)
    }
}
