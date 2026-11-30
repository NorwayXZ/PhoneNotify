import Foundation
import Darwin

// MARK: - Serial bridge to ESP32
final class SerialBridge {
    var fd: Int32 = -1
    var source: DispatchSourceRead?
    var buffer = Data()
    var port: String?
    var onLine: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onClose: (() -> Void)?
    let q = DispatchQueue(label: "serial")

    func start() {
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.ensureOpen() }
        ensureOpen()
    }

    /// Remote boards pass their own fixed port here; the main bridge leaves it nil and uses findPort().
    var picker: (() -> String?)?
    var pingOnOpen = true

    /// Main PhoneNotify board: the one whose USB serial we learned before, else the first free port
    /// that is not an iPhone-remote board (those are listed in BoardRoles and held by PhoneHub).
    func findPort() -> String? {
        let ports = UsbPorts.list().filter { !BoardRoles.heldByHub.contains($0.path) && !BoardRoles.isRemote($0.serial) }
        if let main = BoardRoles.mainSerial, let p = ports.first(where: { $0.serial == main }) { return p.path }
        return ports.first?.path
    }

    func ensureOpen() {
        guard fd < 0 else { return }
        guard let p = picker?() ?? (picker == nil ? findPort() : nil) else { onState?("未检测到 ESP32（请插上 USB）"); return }
        let f = open(p, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard f >= 0 else { onState?("无法打开 \(p)"); return }
        var t = termios(); tcgetattr(f, &t); cfmakeraw(&t)
        cfsetspeed(&t, speed_t(B115200))
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)
        tcsetattr(f, TCSANOW, &t)
        // Native USB (TinyUSB CDC) only sends data while DTR is asserted; the CH343 COM port must have
        // DTR/RTS released or its auto-reset circuit holds the chip in reset / BOOT.
        if (UsbPorts.port(p)?.vendorID ?? 0) == UsbPorts.espressifVID {
            var dtr: Int32 = TIOCM_DTR; _ = ioctl(f, TIOCMBIS, &dtr)
            var rts: Int32 = TIOCM_RTS; _ = ioctl(f, TIOCMBIC, &rts)
        } else {
            var bits: Int32 = TIOCM_DTR | TIOCM_RTS; _ = ioctl(f, TIOCMBIC, &bits)
        }
        fd = f; port = p
        log("serial open \(p)")
        onState?("已连接 ESP32，等待 iPhone…")
        let src = DispatchSource.makeReadSource(fileDescriptor: f, queue: q)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { close(f) }
        source = src; src.resume()
        if pingOnOpen { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.send("PING") } }
    }

    func readAvailable() {
        var tmp = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &tmp, tmp.count)
        if n <= 0 {
            if n == 0 || (errno != EAGAIN && errno != EINTR) { DispatchQueue.main.async { self.closePort() } }
            return
        }
        buffer.append(contentsOf: tmp[0..<n])
        while let i = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<i]
            buffer.removeSubrange(buffer.startIndex...i)
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("{") { DispatchQueue.main.async { self.onLine?(line) } }
        }
    }

    func closePort() {
        guard fd >= 0 else { return }
        log("serial closed \(port ?? "")"); source?.cancel(); source = nil; fd = -1; buffer.removeAll()
        onClose?()
        onState?("ESP32 已断开，等待重新插入…")
    }

    func send(_ s: String) {
        guard fd >= 0 else { return }
        let d = Array((s + "\n").utf8)
        _ = d.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    }
}


// MARK: - Which board is which
/// Boards are told apart by their USB serial number, so swapping USB sockets never mixes them up.
enum BoardRoles {
    private static let ud = UserDefaults.standard
    /// USB serial of the main PhoneNotify board (learned when it first reports a status line).
    static var mainSerial: String? {
        get { ud.string(forKey: "mainBoardSerial") }
        set { ud.set(newValue, forKey: "mainBoardSerial") }
    }
    /// USB serials of iPhone-remote boards (they answer HELLO with role "remote").
    static var remoteSerials: [String] {
        get { ud.stringArray(forKey: "remoteBoardSerials") ?? [] }
        set { ud.set(newValue, forKey: "remoteBoardSerials") }
    }
    static func isRemote(_ serial: String) -> Bool { !serial.isEmpty && remoteSerials.contains(serial) }
    static func markRemote(_ serial: String) {
        guard !serial.isEmpty, !remoteSerials.contains(serial) else { return }
        remoteSerials.append(serial); log("board \(serial) is an iPhone remote")
        if mainSerial == serial { mainSerial = nil }
    }
    static func markMain(_ serial: String) {
        guard !serial.isEmpty, mainSerial != serial, !isRemote(serial) else { return }
        mainSerial = serial; log("main board serial \(serial)")
    }
    /// Ports currently open by PhoneHub (remote boards and ports being probed).
    static var heldByHub = Set<String>()
}
