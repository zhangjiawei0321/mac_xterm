import Foundation
import Darwin

enum SerialError: LocalizedError {
    case cannotOpen(String, Int32)
    case configure(String)
    case readFailure(String)
    case portBusy(String, Int32)
    case alreadyInApp

    var errorDescription: String? {
        switch self {
        case .cannotOpen(let msg, let code):
            return "无法打开串口设备：\(msg) (errno=\(code))"
        case .configure(let msg):
            return "串口参数配置失败：\(msg)"
        case .readFailure(let msg):
            return "串口读取失败：\(msg)"
        case .portBusy(let msg, let code):
            return "串口正被其他程序占用（\(msg)，errno=\(code)）。请先在占用它的工具（如 screen / cu / minicom / 其它串口软件）里关闭，再重新连接。"
        case .alreadyInApp:
            return "该串口已经在 NblityTerm 中打开了，请先关闭已有的该串口会话。"
        }
    }
}

/// 极简串口封装：POSIX open/termios/poll
final class SerialPort {
    private var fd: Int32 = -1
    private var path = ""
    private var stopReading = false
    private var readThread: Thread?
    private var onData: ((Data) -> Void)?
    private let lock = NSLock()
    /// 设备意外断开（拔出/掉线，非主动关闭）时回调
    var onDisconnect: (() -> Void)?

    var isOpen: Bool { lock.withLock { fd >= 0 } }

    /// 打开并配置串口
    func open(path: String,
              baudRate: Int,
              dataBits: Int,
              parity: Parity,
              stopBits: Int,
              flowControl: FlowControl) throws {
        close()

        // 用 O_NONBLOCK 打开（避免阻塞），随后用非阻塞 flock 检测端口是否被其他程序占用。
        // 不能用 O_EXLOCK：它会让 open() 在端口被占时无限阻塞，导致整个 App 卡死。
        let newFd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard newFd >= 0 else {
            throw SerialError.cannotOpen(String(cString: strerror(errno)), errno)
        }

        // 非阻塞独占记录锁：端口正被 screen/cu/minicom 等持有锁时立即失败，而不是阻塞卡死
        // （不能用 O_EXLOCK：它会让 open() 在端口被占时无限阻塞，导致整个 App 卡死）
        var fl = flock()
        fl.l_type = Int16(F_WRLCK)
        fl.l_whence = Int16(SEEK_SET)
        fl.l_start = 0
        fl.l_len = 0
        if fcntl(newFd, F_SETLK, &fl) == -1 {
            let e = errno
            Darwin.close(newFd)
            throw SerialError.portBusy(String(cString: strerror(e)), e)
        }

        guard SerialPort.claim(path) else {
            Darwin.close(newFd)
            throw SerialError.alreadyInApp
        }

        var t = termios()
        guard tcgetattr(newFd, &t) == 0 else {
            let e = errno
            Darwin.close(newFd)
            SerialPort.release(path)
            throw SerialError.configure(String(cString: strerror(e)))
        }

        cfmakeraw(&t)
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)

        // 数据位
        t.c_cflag &= ~tcflag_t(CSIZE)
        switch dataBits {
        case 5: t.c_cflag |= tcflag_t(CS5)
        case 6: t.c_cflag |= tcflag_t(CS6)
        case 7: t.c_cflag |= tcflag_t(CS7)
        default: t.c_cflag |= tcflag_t(CS8)
        }

        // 校验位
        t.c_cflag &= ~tcflag_t(PARENB | PARODD)
        switch parity {
        case .even: t.c_cflag |= tcflag_t(PARENB)
        case .odd: t.c_cflag |= tcflag_t(PARENB | PARODD)
        case .none: break
        }

        // 停止位
        t.c_cflag &= ~tcflag_t(CSTOPB)
        if stopBits == 2 { t.c_cflag |= tcflag_t(CSTOPB) }

        // 流控
        t.c_cflag &= ~tcflag_t(CRTSCTS)
        t.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
        switch flowControl {
        case .hardware: t.c_cflag |= tcflag_t(CRTSCTS)
        case .software: t.c_iflag |= tcflag_t(IXON | IXOFF)
        case .none: break
        }

        guard cfsetspeed(&t, baudFlag(for: baudRate)) == 0 else {
            let e = errno
            Darwin.close(newFd)
            SerialPort.release(path)
            throw SerialError.configure(String(cString: strerror(e)))
        }

        guard tcsetattr(newFd, TCSANOW, &t) == 0 else {
            let e = errno
            Darwin.close(newFd)
            SerialPort.release(path)
            throw SerialError.configure(String(cString: strerror(e)))
        }
        tcflush(newFd, TCIOFLUSH)

        fd = newFd
        self.path = path
    }

    /// 后台线程持续读取，回调在主线程外调用（feed 是线程安全的）
    func startReading(_ onData: @escaping (Data) -> Void) {
        stopReading = false
        self.onData = onData
        let t = Thread { [weak self] in self?.readLoop() }
        readThread = t
        t.start()
    }

    /// 写入串口（持有锁写，确保与 close 关 fd 互斥，避免写已关闭/复用的 fd）
    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.withLock {
            guard fd >= 0 else { return }
            data.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
                var offset = 0
                while offset < data.count {
                    let n = Darwin.write(fd, ptr.advanced(by: offset), data.count - offset)
                    if n > 0 { offset += n }
                    else { break }  // EAGAIN（无流控时满缓冲）则丢弃本次
                }
            }
        }
    }

    func close() {
        lock.withLock { stopReading = true }
        waitForReadLoopExit()          // 等读线程退出，避免还卡在 poll/read 上就把 fd 关了
        lock.withLock {
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }
        if !path.isEmpty {
            SerialPort.release(path)
            path = ""
        }
        onData = nil
    }

    /// 等待读取线程自然退出（读循环每次 poll 至多 200ms，这里最多等约 1s）
    private func waitForReadLoopExit() {
        guard let t = readThread, t.isExecuting else { readThread = nil; return }
        var loops = 0
        while t.isExecuting && loops < 100 {
            Thread.sleep(forTimeInterval: 0.01)
            loops += 1
        }
        readThread = nil
    }

    // MARK: - 本 App 内占用登记：同一串口只允许一个会话打开

    private static let occupiedLock = NSLock()
    private static var occupied = Set<String>()

    /// 登记占用；已被本 App 其他会话占用时返回 false
    static func claim(_ path: String) -> Bool {
        occupiedLock.lock()
        defer { occupiedLock.unlock() }
        guard !occupied.contains(path) else { return false }
        occupied.insert(path)
        return true
    }

    static func release(_ path: String) {
        occupiedLock.lock()
        defer { occupiedLock.unlock() }
        occupied.remove(path)
    }

    // MARK: - private

    private func readLoop() {
        var buf = [UInt8](repeating: 0, count: 4096)
        while !lock.withLock({ stopReading }) {
            let currentFd = lock.withLock { fd }      // 每次迭代在锁内取 fd 快照（fd<0 即已关闭）
            guard currentFd >= 0 else { break }
            let currentPath = lock.withLock { path }
            var pfd = pollfd()
            pfd.fd = currentFd
            pfd.events = Int16(POLLIN)
            pfd.revents = 0
            let ret = poll(&pfd, 1, 200)   // 200ms 超时，保证能及时看到 stopReading
            if ret < 0 || lock.withLock({ stopReading }) { break }
            if ret == 0 {
                // 超时：顺便检查设备节点是否还在（USB 拔出后 poll 有时不报错）
                if !currentPath.isEmpty, !FileManager.default.fileExists(atPath: currentPath) { break }
                continue
            }
            if ret > 0 {
                let errMask = Int16(POLLHUP) | Int16(POLLERR) | Int16(POLLNVAL)
                if (pfd.revents & errMask) != 0 { break }   // 设备拔出/掉线
                if (pfd.revents & Int16(POLLIN)) != 0 {
                    let n = read(currentFd, &buf, buf.count)
                    if n > 0 {
                        onData?(Data(bytes: buf, count: n))
                    } else if n < 0 {
                        break   // 读取失败（如设备拔出）
                    } else {
                        break   // 读到 EOF（0 字节）：USB 串口被拔掉时常见，视为断开
                    }
                }
            }
        }
        // 非主动关闭导致的退出 = 设备意外断开
        if lock.withLock({ !stopReading }) {
            onDisconnect?()
        }
    }

    /// macOS 的 termios 直接以数值作为波特率（B115200==115200 等），
    /// 因此这里直接透传任意数字即可支持 921600 及各种自定义波特率。
    private func baudFlag(for baud: Int) -> speed_t {
        speed_t(max(baud, 1))
    }

    /// 枚举系统可用串口 /dev/cu.*
    static func listDevices() -> [String] {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: "/dev") else { return [] }
        return items.filter { $0.hasPrefix("cu.") }.sorted().map { "/dev/\($0)" }
    }

    /// 是否为系统虚拟/非 USB 串口（过滤掉蓝牙、Wi-Fi 调试口等，避免误选）
    private static func isVirtualPort(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        let virtualPrefixes = ["cu.bluetooth", "cu.wlan", "cu.debug", "cu.console", "cu.serial"]
        return virtualPrefixes.contains(where: { name.hasPrefix($0) })
    }

    /// 解析实际要打开的串口设备路径：
    /// - 原路径存在 → 直接用；
    /// - 拔插 USB 串口后 macOS 可能重新命名设备（如 cu.wchusbserial10 → cu.wchusbserial20），
    ///   这时按「同一前缀（去掉尾部数字）」找回，或只剩唯一 USB 串口时直接用它；
    /// - 找不到可用设备 → 返回 nil。
    static func resolveDevicePath(_ preferred: String) -> String? {
        guard !preferred.isEmpty else { return nil }
        if FileManager.default.fileExists(atPath: preferred) { return preferred }

        let candidates = listDevices().filter { !isVirtualPort($0) }
        guard !candidates.isEmpty else { return nil }

        // 去掉尾部数字得到前缀，按前缀匹配（wchusbserial10 → wchusbserial）
        func prefix(_ path: String) -> String {
            let name = (path as NSString).lastPathComponent
            var s = name
            while let last = s.last, last.isNumber { s.removeLast() }
            return s
        }
        let wanted = prefix(preferred)
        if let match = candidates.first(where: { prefix($0) == wanted && wanted != "cu." }) {
            return match
        }
        // 退而求其次：只剩一个真实串口时直接用它
        if candidates.count == 1 { return candidates[0] }
        return nil
    }
}

extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
