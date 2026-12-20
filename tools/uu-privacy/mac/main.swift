// UU 隐私屏助手（macOS 被控端）
//
// 远程控制时由 Moonlight 悬浮球通过 Tailscale 发来 LOCK / UNLOCK：
//  - 被串流的显示器：伽马表压成全黑。伽马在显示输出时才生效，Sunshine 截到的画面不受影响。
//    （新版 macOS 的截屏不再理会 NSWindow.sharingType = .none，所以不能像 Windows 那样盖窗口。）
//  - 其他显示器（不在串流画面里）：盖一层黑色窗口，上面显示密码框。
//  - 本机物理键鼠（事件来源进程号为 0）全部拦截；Sunshine 注入的事件带着它的进程号，照常放行。
//  - 在本机键盘输入密码并回车解锁：默认校验当前 macOS 用户的登录密码；
//    若存在 ~/Library/Application Support/UUPrivacy/unlock.hash 则只认该口令。
//    被串流的显示器是黑的，每按一个键闪一下灰色，密码错误闪红色。
//  - 远程连接意外断开时保持锁定。助手退出时 macOS 会自动恢复伽马。
//
// 协议：TCP 47900，按行文本，只接受本机和 Tailscale（100.64.0.0/10）。
// 需要“辅助功能”权限（系统设置 → 隐私与安全性 → 辅助功能）。

import AppKit
import CommonCrypto
import CoreGraphics
import Foundation
import Network
import OpenDirectory

let kPort: UInt16 = 47900
let supportDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/UUPrivacy")
let hashURL = supportDir.appendingPathComponent("unlock.hash")
let logURL = supportDir.appendingPathComponent("log.txt")

func log(_ text: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss "
    let line = f.string(from: Date()) + text + "\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: logURL)
    }
}

// MARK: - Password

func hexBytes(_ hex: String) -> [UInt8] {
    var out = [UInt8]()
    var i = hex.startIndex
    while i < hex.endIndex, let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) {
        out.append(UInt8(hex[i..<j], radix: 16) ?? 0)
        i = j
    }
    return out
}

func checkHash(_ password: String, spec: String) -> Bool {
    let parts = spec.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "$").map(String.init)
    guard parts.count == 4, parts[0] == "pbkdf2-sha256", let rounds = UInt32(parts[1]) else {
        log("unlock.hash 格式不对")
        return false
    }
    let salt = hexBytes(parts[2])
    let expected = hexBytes(parts[3])
    var derived = [UInt8](repeating: 0, count: expected.count)
    let pw = Array(password.utf8)
    let rc = pw.withUnsafeBufferPointer { p in
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), UnsafeRawPointer(p.baseAddress!).assumingMemoryBound(to: Int8.self), pw.count,
                             salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                             &derived, derived.count)
    }
    guard rc == kCCSuccess else { return false }
    var diff: UInt8 = 0
    for (a, b) in zip(derived, expected) { diff |= a ^ b }
    return diff == 0 && !expected.isEmpty
}

func checkPassword(_ password: String) -> Bool {
    if let spec = try? String(contentsOf: hashURL, encoding: .utf8) {
        return checkHash(password, spec: spec)
    }
    do {
        let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
        let record = try node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
        try record.verifyPassword(password)
        return true
    } catch {
        return false
    }
}

// MARK: - Displays

// The display Sunshine streams: output_name in sunshine.conf, else the main display
func capturedDisplay() -> CGDirectDisplayID {
    let conf = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/sunshine/sunshine.conf")
    if let text = try? String(contentsOf: conf, encoding: .utf8) {
        for line in text.split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == "output_name", let id = UInt32(kv[1]) {
                return id
            }
        }
    }
    return CGMainDisplayID()
}

func setSolid(_ display: CGDirectDisplayID, _ r: Float, _ g: Float, _ b: Float) {
    let n = 256
    let rt = [CGGammaValue](repeating: r, count: n)
    let gt = [CGGammaValue](repeating: g, count: n)
    let bt = [CGGammaValue](repeating: b, count: n)
    CGSetDisplayTransferByTable(display, UInt32(n), rt, gt, bt)
}

final class PromptView: NSView {
    unowned let locker: Locker
    init(locker: Locker) {
        self.locker = locker
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        let cx = bounds.midX, cy = bounds.midY
        func text(_ s: String, size: CGFloat, color: NSColor, y: CGFloat, bold: Bool = false) {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size),
                .foregroundColor: color,
            ]
            let str = NSAttributedString(string: s, attributes: attrs)
            let sz = str.size()
            str.draw(at: NSPoint(x: cx - sz.width / 2, y: y - sz.height / 2))
        }
        let grey = NSColor(white: 0.55, alpha: 1)
        text("此电脑正在被远程控制", size: 26, color: NSColor(white: 0.92, alpha: 1), y: cy + 110, bold: true)
        let hint = FileManager.default.fileExists(atPath: hashURL.path)
            ? "本机键盘和鼠标已锁定。输入解锁密码，按回车解锁。"
            : "本机键盘和鼠标已锁定。输入 \(NSUserName()) 的登录密码，按回车解锁。"
        text(hint, size: 16, color: grey, y: cy + 62)

        let field = NSRect(x: cx - 170, y: cy - 4, width: 340, height: 48)
        let path = NSBezierPath(roundedRect: field, xRadius: 8, yRadius: 8)
        (locker.passwordLength > 0 ? NSColor(red: 0.18, green: 0.42, blue: 1, alpha: 1) : NSColor(white: 0.35, alpha: 1)).setStroke()
        path.lineWidth = 1.5
        path.stroke()
        if locker.passwordLength > 0 {
            text(String(repeating: "●", count: min(locker.passwordLength, 24)), size: 20, color: .white, y: field.midY)
        } else {
            text("在此键盘输入密码", size: 16, color: grey, y: field.midY)
        }
        if let status = locker.status {
            text(status, size: 16, color: locker.statusIsError ? NSColor(red: 1, green: 0.36, blue: 0.32, alpha: 1)
                                                               : NSColor(red: 0.18, green: 0.42, blue: 1, alpha: 1), y: cy - 52)
        }
    }
}

// MARK: - Locker

final class Locker {
    private(set) var locked = false
    private var curtains: [NSWindow] = []
    private var display: CGDirectDisplayID = 0
    private var keeper: Timer?
    private var password = ""
    private var verifying = false
    private var failures = 0
    private var cooldownUntil = Date.distantPast
    private var flashColor: (Float, Float, Float) = (0, 0, 0)
    private var flashUntil = Date.distantPast
    var status: String?
    var statusIsError = false
    var passwordLength: Int { password.count }
    var onChange: ((String) -> Void)?

    func lock() {
        guard !locked else { return }
        locked = true
        password = ""
        failures = 0
        status = nil
        display = capturedDisplay()
        setTap(true)
        applyGamma()
        for screen in NSScreen.screens {
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            if id == display { continue }
            let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.backgroundColor = .black
            w.isOpaque = true
            w.ignoresMouseEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.contentView = PromptView(locker: self)
            w.setFrame(screen.frame, display: true)
            w.orderFrontRegardless()
            curtains.append(w)
        }
        keeper = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.applyGamma()
            self?.curtains.forEach { $0.orderFrontRegardless() }
        }
        log("已锁定（被串流的显示器 \(display) 伽马压黑，其他显示器 \(curtains.count) 块盖黑屏）")
        onChange?("STATE LOCKED")
    }

    func unlock(local: Bool = false) {
        guard locked else { return }
        locked = false
        setTap(false)
        keeper?.invalidate()
        keeper = nil
        curtains.forEach { $0.orderOut(nil) }
        curtains.removeAll()
        password = ""
        CGDisplayRestoreColorSyncSettings()
        log(local ? "本机输入密码解锁" : "已解锁")
        onChange?("STATE UNLOCKED")
        if local { onChange?("EVENT LOCAL_UNLOCK") }
    }

    private func applyGamma() {
        guard locked else { return }
        if Date() < flashUntil {
            setSolid(display, flashColor.0, flashColor.1, flashColor.2)
        } else {
            setSolid(display, 0, 0, 0)
        }
    }

    private func flash(_ r: Float, _ g: Float, _ b: Float, _ seconds: Double) {
        flashColor = (r, g, b)
        flashUntil = Date().addingTimeInterval(seconds)
        applyGamma()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.01) { [weak self] in self?.applyGamma() }
    }

    private func repaint(status: String? = nil, error: Bool = false) {
        self.status = status
        self.statusIsError = error
        curtains.forEach { $0.contentView?.needsDisplay = true }
    }

    // Called on the main thread for every physical key-down while locked
    func localKey(keyCode: Int64, chars: String, flags: CGEventFlags) {
        guard locked, !verifying else { return }
        switch keyCode {
        case 36, 76:            // Return, Enter
            tryUnlock()
        case 51:                // Delete
            if !password.isEmpty { password.removeLast() }
            flash(0.12, 0.12, 0.12, 0.08)
            repaint(status: status, error: statusIsError)
        case 53:                // Escape
            password = ""
            flash(0.12, 0.12, 0.12, 0.25)
            repaint()
        default:
            if flags.contains(.maskCommand) || flags.contains(.maskControl) { return }
            let printable = chars.filter { !$0.isNewline && $0.asciiValue.map { $0 >= 32 && $0 != 127 } ?? true }
            guard !printable.isEmpty, password.count < 128 else { return }
            password += printable
            flash(0.2, 0.2, 0.2, 0.06)
            repaint(status: statusIsError ? nil : status)
        }
    }

    private func tryUnlock() {
        if Date() < cooldownUntil {
            flash(0.6, 0, 0, 0.4)
            repaint(status: "错误次数过多，请 \(Int(ceil(cooldownUntil.timeIntervalSinceNow))) 秒后再试", error: true)
            return
        }
        guard !password.isEmpty else { return }
        let attempt = password
        password = ""
        verifying = true
        flash(0, 0, 0.18, 30)
        repaint(status: "正在验证…")
        DispatchQueue.global().async {
            let ok = checkPassword(attempt)
            DispatchQueue.main.async {
                self.verifying = false
                self.flashUntil = .distantPast
                guard self.locked else { return }
                if ok {
                    self.unlock(local: true)
                } else {
                    self.failures += 1
                    log("本机密码错误（第 \(self.failures) 次）")
                    if self.failures % 5 == 0 {
                        self.cooldownUntil = Date().addingTimeInterval(30)
                        self.repaint(status: "密码错误次数过多，请 30 秒后再试", error: true)
                    } else {
                        self.repaint(status: "密码不正确", error: true)
                    }
                    self.flash(0.7, 0, 0, 0.6)
                }
            }
        }
    }
}

let locker = Locker()

// MARK: - Input tap

var eventTap: CFMachPort?

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if locker.locked, let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    // Physical input has no source process; Sunshine's injected events carry its pid
    guard locker.locked, event.getIntegerValueField(.eventSourceUnixProcessID) == 0 else {
        return Unmanaged.passUnretained(event)
    }
    if type == .keyDown {
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &buffer)
        let chars = String(utf16CodeUnits: buffer, count: length)
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        DispatchQueue.main.async { locker.localKey(keyCode: code, chars: chars, flags: flags) }
    }
    return nil
}

func installTap() -> Bool {
    var mask: CGEventMask = 0
    for t: CGEventType in [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseUp,
                           .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                           .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
                           .tabletPointer, .tabletProximity] {
        mask |= 1 << CGEventMask(t.rawValue)
    }
    // Gesture / magnify / swipe events from the trackpad (NSEvent types 29-31)
    mask |= (1 << 29) | (1 << 30) | (1 << 31)
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: mask, callback: tapCallback, userInfo: nil) else {
        return false
    }
    eventTap = tap
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    // 只在锁定期间启用：常驻的主动拦截会搅乱触控板手势（调度中心、App Exposé 等）
    CGEvent.tapEnable(tap: tap, enable: false)
    return true
}

func setTap(_ on: Bool) {
    if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: on) }
}

// MARK: - Network

final class Client {
    let conn: NWConnection
    var buffer = Data()
    init(_ conn: NWConnection) { self.conn = conn }
    func send(_ text: String) {
        conn.send(content: (text + "\n").data(using: .utf8), completion: .contentProcessed { _ in })
    }
}

var clients: [ObjectIdentifier: Client] = [:]

func allowed(_ endpoint: NWEndpoint) -> Bool {
    guard case let .hostPort(host, _) = endpoint else { return false }
    var text: String
    switch host {
    case .ipv4(let a): text = "\(a)"
    case .ipv6(let a): text = "\(a)"
    default: return false
    }
    if let pct = text.firstIndex(of: "%") { text = String(text[..<pct]) }
    if text.hasPrefix("::ffff:") { text = String(text.dropFirst(7)) }
    if text == "127.0.0.1" || text == "::1" { return true }
    let octets = text.split(separator: ".").compactMap { UInt8($0) }
    return octets.count == 4 && octets[0] == 100 && (octets[1] & 0xC0) == 64
}

func receive(_ client: Client, who: String) {
    client.conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, error in
        if let data = data { client.buffer.append(data) }
        while let nl = client.buffer.firstIndex(of: 10) {
            let line = String(decoding: client.buffer[client.buffer.startIndex..<nl], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            client.buffer.removeSubrange(client.buffer.startIndex...nl)
            switch line {
            case "PING": client.send("PONG")
            case "LOCK", "UNLOCK", "STATUS":
                if line == "LOCK" { locker.lock() }
                if line == "UNLOCK" { locker.unlock() }
                if line != "STATUS" { log("\(who) \(line)") }
                client.send(locker.locked ? "STATE LOCKED" : "STATE UNLOCKED")
            default: break
            }
        }
        if done || error != nil {
            clients.removeValue(forKey: ObjectIdentifier(client))
            client.conn.cancel()
            log("断开 \(who)")      // 断开时故意保持锁定
            return
        }
        receive(client, who: who)
    }
}

func startServer() throws {
    let params = NWParameters.tcp
    (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
    params.allowLocalEndpointReuse = true
    let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: kPort)!)
    listener.newConnectionHandler = { conn in
        let who = "\(conn.endpoint)"
        guard allowed(conn.endpoint) else {
            log("拒绝连接 \(who)")
            conn.cancel()
            return
        }
        log("连接 \(who)")
        let client = Client(conn)
        clients[ObjectIdentifier(client)] = client
        conn.start(queue: .main)
        receive(client, who: who)
    }
    listener.stateUpdateHandler = { state in
        if case .failed(let e) = state {
            log("监听失败: \(e)")
            exit(1)
        }
    }
    listener.start(queue: .main)
}

// MARK: - Main

try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

locker.onChange = { text in clients.values.forEach { $0.send(text) } }

let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
if !installTap() {
    log("没有“辅助功能”权限，无法拦截本机键鼠；请在 系统设置 → 隐私与安全性 → 辅助功能 里允许 uu-privacy，30 秒后重试")
    // launchd will restart us; give the user time to grant access
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(1) }
} else {
    do {
        try startServer()
        log("UU 隐私屏助手已启动，用户 \(NSUserName())，监听 TCP \(kPort)，辅助功能=\(trusted)")
    } catch {
        log("启动失败: \(error)")
        exit(1)
    }
    if CommandLine.arguments.contains("--test-lock") {
        locker.lock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { locker.unlock() }   // 测试用：20 秒后自动解锁
    }
}

signal(SIGTERM, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termSource.setEventHandler {
    locker.unlock()
    exit(0)
}
termSource.resume()

app.run()
