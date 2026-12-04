import Darwin
import Foundation

/// 雅迪（Yadea）仪表投屏通道。
///
/// 控制面：TCP 8888，报文以 "YD<"（或仪表回包 "YDL"）开头，命令字节区分握手/启动/停止/校时，
/// 仪表还会从这条连接上行车把按键（0x1A）和状态、帧率应答；
/// 画面面：UDP 8889，一帧 JPEG 切成 ≤1434 字节的分片，每片带 20 字节头再套一层 "YD<" 报文。
/// 协议字段逐条取自官方「投屏·壁纸·皮肤」App，见 docs/YADEA-PROTOCOL.md。
final class YadeaConnection: @unchecked Sendable {
    enum WriteOutcome {
        case sent
        case congested
    }

    private let condition = NSCondition()
    private var control: TailingSocket?
    private var udp: Int32 = -1
    private var closed = false
    private var disconnectedError: Error?
    private var frames = 0
    private var consecutiveCongestions = 0
    private var consecutiveHeartbeatFailures = 0
    private var heartbeat: DispatchSourceTimer?
    private var packetBuffer: [UInt8] = []
    private let keyMap: YadeaKeyMap
    private let onKey: (YadeaKeyAction) -> Void
    private let log: (String) -> Void

    init(keyMap: YadeaKeyMap = YadeaKeyMap(), onKey: @escaping (YadeaKeyAction) -> Void = { _ in },
         log: @escaping (String) -> Void) {
        self.keyMap = keyMap
        self.onKey = onKey
        self.log = log
        self.packetBuffer.reserveCapacity(1500)
    }

    /// 同 /24 网段的默认网关（`x.y.z.1`）；保持独立实现，避免测试目标额外耦合 `PxcConnection`。
    static func ipv4Gateway(for localIP: String) -> String? {
        let parts = localIP.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4 else { return nil }
        return "\(octets[0]).\(octets[1]).\(octets[2]).1"
    }

    static func sameIPv4Slash24(_ lhs: String, _ rhs: String) -> Bool {
        let leftParts = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let rightParts = rhs.split(separator: ".", omittingEmptySubsequences: false)
        guard leftParts.count == 4, rightParts.count == 4 else { return false }
        let leftOctets = leftParts.compactMap { UInt8($0) }
        let rightOctets = rightParts.compactMap { UInt8($0) }
        guard leftOctets.count == 4, rightOctets.count == 4 else { return false }
        return leftOctets[0] == rightOctets[0] && leftOctets[1] == rightOctets[1] && leftOctets[2] == rightOctets[2]
    }

    /// 前台轻量探测雅迪仪表 TCP 8888 控制口是否可达，且要求处于同一 /24 网段（防止误连家庭路由器）。
    static func verifyInstrument(localIP: String, targetIP: String, port: UInt16 = YadeaProtocol.controlPort) -> Bool {
        guard !localIP.isEmpty else { return false }
        let target = targetIP.isEmpty ? (ipv4Gateway(for: localIP) ?? YadeaProtocol.defaultTarget) : targetIP
        guard sameIPv4Slash24(localIP, target) else { return false }
        do {
            let socket = try TailingSocket.create()
            defer { socket.close() }
            try socket.connect(localIP: localIP, remoteIP: target, port: port, timeout: 0.6)
            return true
        } catch {
            return false
        }
    }

    /// 返回仪表给出的完整画布参数（宽、高、格式、能力、最大 FPS）。
    func start(local: String, target: String) throws -> YadeaProtocol.Canvas {
        let host = target.isEmpty ? YadeaProtocol.defaultTarget : target
        do {
            let socket = try connect(local: local, target: host)
            condition.lock(); control = socket; condition.unlock()
            try socket.write(YadeaProtocol.frame(.time, YadeaProtocol.timePayload()))
            try socket.write(YadeaProtocol.frame(.start, YadeaProtocol.startPayload()))
            log("雅迪：已发送 0x10 启动请求，等待 0x20 画布参数")
            let canvas = try awaitCanvas(socket)
            try openUDP(local: local, target: host)
            startHeartbeat(socket)
            startReader(socket)
            log("雅迪：画布 \(canvas.width)×\(canvas.height)，格式=\(canvas.format)，能力=0x\(YadeaProtocol.hexByte(canvas.capability))，仪表最大 FPS=\(canvas.maxFPS)")
            let currentMap = YadeaKeyMap.load()
            if keyMap.isEmpty && currentMap.isEmpty {
                log("雅迪：按一下车把按键，这里会打出行令串，把它填进「仪表按键」里对应动作即可")
            }
            return canvas
        } catch {
            close(sendStop: false)
            throw error
        }
    }

    /// 发送一帧 JPEG，带分片微间隔与瞬时拥塞容错。
    @discardableResult
    func write(_ jpeg: Data, pacingBatch: Int = 8, pacingDelayMicros: UInt32 = 200) throws -> WriteOutcome {
        let descriptor: Int32 = condition.withLock {
            guard !closed, disconnectedError == nil else { return -1 }
            return udp
        }
        guard descriptor >= 0 else { throw disconnectedError ?? TailingError.closed }

        frames += 1
        let frameIndex = frames
        let crc = YadeaProtocol.crc16(jpeg)
        let timestampMillis = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970 * 1000))
        let total = jpeg.count
        var offset = 0
        var packetsInBatch = 0

        let outcome: WriteOutcome = try jpeg.withUnsafeBytes { rawJPEG in
            while offset < total {
                let size = min(YadeaProtocol.maximumChunk, total - offset)
                let slice = UnsafeRawBufferPointer(rebasing: rawJPEG[offset ..< (offset + size)])
                YadeaProtocol.writeDatagram(
                    into: &packetBuffer,
                    index: frameIndex,
                    offset: offset,
                    total: total,
                    crc: crc,
                    timestampMillis: timestampMillis,
                    chunk: slice
                )
                let sendStatus = try sendPacketBuffer(descriptor: descriptor)
                if sendStatus == .congested {
                    // 丢弃本帧剩余分片，避免半帧无谓占用链路；ENOBUFS 属于无线队列瞬时拥塞，交给外层退避而不拆断控制连接。
                    consecutiveCongestions += 1
                    if consecutiveCongestions == 1 || consecutiveCongestions % 10 == 0 {
                        log("雅迪：UDP 发送缓冲拥塞，暂丢当前帧并退避（连续 \(consecutiveCongestions) 次）")
                    }
                    return .congested
                }

                offset += size
                packetsInBatch += 1
                if pacingBatch > 0, pacingDelayMicros > 0, offset < total, packetsInBatch >= pacingBatch {
                    packetsInBatch = 0
                    Darwin.usleep(pacingDelayMicros)
                }
            }
            return .sent
        }

        if outcome == .sent {
            consecutiveCongestions = 0
            if frameIndex == 1 { log("雅迪：首帧已推送（\(total) 字节）") }
        }
        return outcome
    }

    func checkHealth() throws {
        condition.lock()
        let error = disconnectedError
        let isClosed = closed
        let descriptor = udp
        condition.unlock()
        if let error { throw error }
        guard !isClosed, descriptor >= 0 else { throw TailingError.closed }
    }

    func close(sendStop: Bool = true, sendNavEnd: Bool = true) {
        condition.lock()
        let alreadyClosed = closed
        closed = true
        let socket = control
        let descriptor = udp
        control = nil
        udp = -1
        condition.broadcast()
        condition.unlock()
        heartbeat?.cancel(); heartbeat = nil
        guard !alreadyClosed else { return }
        if let socket {
            if sendStop {
                if sendNavEnd {
                    // 和 1.0.5 的雅迪版一致：正常停止前先发 NAV_END 再发 0x13 停止，短超时避免卡住退出。
                    try? socket.write(YadeaProtocol.frame(.navEnd, YadeaProtocol.navEndPayload()), timeout: 0.4)
                    log("雅迪：已发送 NAV_END")
                    try? socket.write(YadeaProtocol.frame(.stop, YadeaProtocol.stopPayload()), timeout: 0.4)
                } else {
                    // 异常断开时尝试快速发送 0x13 清理仪表旧会话状态，缩短下次重连等待时间。
                    try? socket.write(YadeaProtocol.frame(.stop, YadeaProtocol.stopPayload()), timeout: 0.25)
                }
            }
            socket.close()
        }
        if descriptor >= 0 { _ = Darwin.close(descriptor) }
        log("雅迪：投屏会话已关闭")
    }

    // MARK: - 控制通道

    private func connect(local: String, target: String) throws -> TailingSocket {
        for attempt in 1...16 {
            let isClosed = condition.withLock { closed }
            if isClosed { throw TailingError.closed }
            let socket = try TailingSocket.create()
            do {
                log("雅迪：TCP \(local.isEmpty ? "本机" : local) → \(target):\(YadeaProtocol.controlPort) 第 \(attempt)/16 次")
                try socket.connect(localIP: local, remoteIP: target, port: YadeaProtocol.controlPort, timeout: 1.2)
                log("雅迪：控制通道已连接")
                return socket
            } catch {
                socket.close()
                guard attempt < 16 else { throw error }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        throw TailingError.timeout("雅迪 8888 控制端口未监听，请确认已加入 YD…ICM 热点并打开仪表投屏页面")
    }

    private func awaitCanvas(_ socket: TailingSocket) throws -> YadeaProtocol.Canvas {
        let deadline = Date().addingTimeInterval(4.0)
        var resentStart = false
        while true {
            if condition.withLock({ closed }) { throw TailingError.closed }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            do {
                let (command, payload) = try YadeaProtocol.readFrame(from: socket, headerTimeout: min(1.0, remaining))
                if command == YadeaProtocol.Command.started.rawValue {
                    return YadeaProtocol.canvas(payload)
                }
                if command == YadeaProtocol.Command.rejected.rawValue {
                    throw TailingError.protocolFailure("雅迪仪表否定响应 NRC=\(nrc(payload))")
                }
                handle(command: command, payload: payload)
            } catch {
                if isTimeout(error) {
                    if !resentStart && deadline.timeIntervalSinceNow < 2.2 {
                        resentStart = true
                        try? socket.write(YadeaProtocol.frame(.stop, YadeaProtocol.stopPayload()), timeout: 0.4)
                        Thread.sleep(forTimeInterval: 0.15)
                        try socket.write(YadeaProtocol.frame(.start, YadeaProtocol.startPayload()), timeout: 1.0)
                        log("雅迪：0x20 响应偏慢，已发送 0x13 清理并重发 0x10")
                    }
                    continue
                }
                throw error
            }
        }
        throw TailingError.timeout("雅迪 0x20 画布参数超时")
    }

    /// 握手之后控制通道也不能停读：车把按键、状态、帧率应答都从这条连接上来。
    private func startReader(_ socket: TailingSocket) {
        let thread = Thread { [weak self] in
            guard let self else { return }
            self.readLoop(socket)
        }
        thread.name = "CarWithin.yadea.reader"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func readLoop(_ socket: TailingSocket) {
        while !condition.withLock({ closed }) {
            do {
                let (command, payload) = try YadeaProtocol.readFrame(from: socket, headerTimeout: 2, bodyTimeout: 5)
                handle(command: command, payload: payload)
            } catch {
                if condition.withLock({ closed }) { break }
                if isTimeout(error) { continue }
                log("雅迪：控制通道断开（\(error.localizedDescription)）")
                markDisconnected(error)
                close(sendStop: false)
                break
            }
        }
    }

    private func handle(command: UInt8, payload: Data) {
        if command == YadeaProtocol.Command.started.rawValue {
            let canvas = YadeaProtocol.canvas(payload)
            log("雅迪：仪表回报画布 \(canvas.width)×\(canvas.height)，能力=0x\(YadeaProtocol.hexByte(canvas.capability))，最大 FPS=\(canvas.maxFPS)")
            return
        }
        if command == YadeaProtocol.Command.key.rawValue {
            let token = YadeaProtocol.token(command: command, payload: payload)
            let liveMap = YadeaKeyMap.load()
            let activeMap = liveMap.isEmpty ? keyMap : liveMap
            if let action = activeMap.action(forToken: token) {
                log("雅迪：车把按键 \(token) → \(action.title)")
                onKey(action)
            } else {
                log("雅迪：仪表上行 \(token)（未映射：把这串填进「仪表按键」里对应动作即可）")
            }
            return
        }
        if command == YadeaProtocol.Command.stopped.rawValue {
            log("雅迪：仪表确认停止投屏")
            return
        }
        if command == YadeaProtocol.Command.rejected.rawValue {
            log("雅迪：仪表否定响应 NRC=\(nrc(payload))")
            return
        }
        let body = payload.isEmpty ? "" : " " + YadeaProtocol.hex(payload)
        log("雅迪：控制报文 0x" + YadeaProtocol.hexByte(Int(command)) + body)
    }

    private func nrc(_ payload: Data) -> String {
        guard let first = payload.first else { return "??" }
        return "0x" + YadeaProtocol.hexByte(Int(first))
    }

    private func isTimeout(_ error: Error) -> Bool {
        guard let failure = error as? TailingError else { return false }
        if case .timeout(_) = failure { return true }
        return false
    }

    private func isHardClosed(_ error: Error) -> Bool {
        guard let failure = error as? TailingError else { return false }
        if case .closed = failure { return true }
        return false
    }

    private func markDisconnected(_ error: Error) {
        condition.lock()
        if disconnectedError == nil { disconnectedError = error }
        condition.broadcast()
        condition.unlock()
    }

    private func startHeartbeat(_ socket: TailingSocket) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "CarWithin.yadea.heartbeat"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard !self.condition.withLock({ self.closed }) else { return }
            do {
                try socket.write(YadeaProtocol.frame(.time, YadeaProtocol.timePayload()), timeout: 2)
                self.condition.withLock { self.consecutiveHeartbeatFailures = 0 }
            } catch {
                if self.condition.withLock({ self.closed }) { return }
                if self.isHardClosed(error) {
                    self.log("雅迪：控制心跳通道已关闭")
                    self.markDisconnected(error)
                    self.close(sendStop: false)
                    return
                }
                let failures = self.condition.withLock { () -> Int in
                    self.consecutiveHeartbeatFailures += 1
                    return self.consecutiveHeartbeatFailures
                }
                self.log("雅迪：心跳发送抖动（第 \(failures)/3 次）：\(error.localizedDescription)")
                if failures >= 3 {
                    self.markDisconnected(error)
                    self.close(sendStop: false)
                }
            }
        }
        timer.resume()
        heartbeat = timer
    }

    // MARK: - 画面通道

    private func openUDP(local: String, target: String) throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw TailingError.system("创建雅迪 UDP 套接字", errno) }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var sendBuf: Int32 = 512 * 1024
        if Darwin.setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &sendBuf, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            var fallbackBuf: Int32 = 256 * 1024
            _ = Darwin.setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &fallbackBuf, socklen_t(MemoryLayout<Int32>.size))
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        if !local.isEmpty {
            guard inet_pton(AF_INET, local, &address.sin_addr) == 1 else {
                _ = Darwin.close(descriptor)
                throw TailingError.protocolFailure("本机地址 \(local) 无效")
            }
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result != 0 {
                let code = errno
                _ = Darwin.close(descriptor)
                throw TailingError.system("绑定雅迪 UDP 本机地址", code)
            }
        }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = YadeaProtocol.videoPort.bigEndian
        guard inet_pton(AF_INET, target, &remote.sin_addr) == 1 else {
            _ = Darwin.close(descriptor)
            throw TailingError.protocolFailure("仪表地址 \(target) 无效")
        }
        let connected = withUnsafePointer(to: &remote) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            _ = Darwin.close(descriptor)
            throw TailingError.system("连接雅迪 \(target):\(YadeaProtocol.videoPort)", code)
        }
        condition.withLock { udp = descriptor }
        log("雅迪：画面通道 UDP → \(target):\(YadeaProtocol.videoPort)")
    }

    private func sendPacketBuffer(descriptor: Int32) throws -> WriteOutcome {
        let count = packetBuffer.count
        while true {
            let written = packetBuffer.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return Darwin.send(descriptor, base, count, 0)
            }
            if written == count { return .sent }
            let code = errno
            if code == EINTR { continue }
            if code == ENOBUFS || code == EAGAIN || code == EWOULDBLOCK {
                return .congested
            }
            let error = TailingError.system("雅迪画面分片发送", code)
            markDisconnected(error)
            close(sendStop: false)
            throw error
        }
    }
}
