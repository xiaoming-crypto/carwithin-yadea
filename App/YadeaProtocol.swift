import Foundation

/// 雅迪仪表投屏报文格式（逆向自官方「投屏·壁纸·皮肤」App）。
///
/// 外层（TCP 8888 与 UDP 8889 通用）：
///   "YD<" | 总长(4, 大端, = payload + 8) | 命令(1) | 载荷长(4, 大端) | 载荷 | 校验(1) | 'K'(0x4B) | 'J'(0x4A)
///   校验 = 从第 3 字节（跳过 "YD<"）累加到载荷末尾，取低 8 位。
enum YadeaProtocol {
    static let controlPort: UInt16 = 8888
    static let videoPort: UInt16 = 8889
    static let defaultTarget = "192.168.7.1"
    /// 单包最大载荷，官方 App 在 0x10 启动命令里报的就是这个值。
    static let maximumChunk = 1434
    /// 官方 App 的 JPEG 上限（60→35 质量阶梯压到这个体积内）。
    static let maximumJPEGBytes = 245_760
    static let magic: [UInt8] = [0x59, 0x44, 0x3C]
    /// 实测有的仪表（YD...ICM 热点那批）回包用的是 "YDL"（59 44 4C），1.0.5 只比对前两字节所以能过。
    static let magicVariants: [[UInt8]] = [[0x59, 0x44, 0x3C], [0x59, 0x44, 0x4C]]

    enum Command: UInt8 {
        case start = 0x10      // 请求投屏，载荷带分片大小 1434
        case navEnd = 0x11     // 结束导航（CarWithin 1.0.5 的雅迪版在停投前会先发这条）
        case frame = 0x12      // UDP 画面分片
        case stop = 0x13       // 停止投屏
        case key = 0x1A        // 仪表上行：车把按键原始字节，例如 1A 01 00
        case time = 0x1F       // 校时 / 心跳，每秒一次
        case started = 0x20    // 仪表回报画布参数
        case stopped = 0x23    // 停止确认
        case rejected = 0xF1   // 否定响应，载荷首字节为 NRC
    }

    struct Canvas: Equatable {
        var width: Int
        var height: Int
        var format: Int
        var capability: Int
        var maxFPS: Int
    }

    // MARK: - 组包

    static func frame(_ command: Command, _ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 15)
        out.append(contentsOf: magic)
        appendUInt32(&out, UInt32(payload.count + 8))
        out.append(command.rawValue)
        appendUInt32(&out, UInt32(payload.count))
        out.append(payload)
        var checksum: UInt8 = 0
        if out.count > 2 {
            for index in 2 ..< out.count { checksum = checksum &+ out[index] }
        }
        out.append(checksum)
        out.append(0x4B)
        out.append(0x4A)
        return out
    }

    static func startPayload() -> Data {
        Data([0x05, 0x9A, 0xF0, 0x00, 0x00, 0x00, 0x05, 0x9A])
    }

    static func stopPayload() -> Data {
        Data([0x02, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    }

    /// NAV_END 的载荷官方没有公开，1.0.5 的雅迪版发这条时也只带命令字。
    /// 仪表如果回 0xF1 否定响应，只记日志，不阻塞收尾。
    static func navEndPayload() -> Data {
        Data()
    }

    /// 两位大写十六进制，避免用 String(format:) 传 Int 时的位宽问题。
    static func hexByte(_ value: Int) -> String {
        let text = String(max(0, value), radix: 16, uppercase: true)
        return text.count >= 2 ? text : String(repeating: "0", count: 2 - text.count) + text
    }

    /// 上行令牌，和 1.0.5 版日志里的写法一致：命令字 + 载荷，每个字节两位大写十六进制。
    static func token(command: UInt8, payload: Data) -> String {
        ([command] + [UInt8](payload)).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    static func timePayload(now: Date = Date()) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        return Data([
            UInt8(max(0, (parts.year ?? 2000) - 2000)),
            UInt8(parts.month ?? 1),
            UInt8(parts.day ?? 1),
            UInt8(parts.hour ?? 0),
            UInt8(parts.minute ?? 0),
            UInt8(parts.second ?? 0),
            0xFF, 0xFF,
        ])
    }

    /// 一帧 JPEG 的一个分片：20 字节帧头 + 数据，再套一层 0x12 报文。
    static func datagram(index: Int, offset: Int, total: Int, crc: UInt16, chunk: Data,
                         timestampMillis: UInt32 = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970 * 1000))) -> Data {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(chunk.count + 35)
        chunk.withUnsafeBytes { raw in
            writeDatagram(into: &buffer, index: index, offset: offset, total: total,
                          crc: crc, timestampMillis: timestampMillis, chunk: raw)
        }
        return Data(buffer)
    }

    /// 复用缓冲区组装单片 0x12 UDP 报文，避免逐片堆内存分配。
    static func writeDatagram(into buffer: inout [UInt8], index: Int, offset: Int, total: Int,
                              crc: UInt16, timestampMillis: UInt32, chunk: UnsafeRawBufferPointer) {
        let payloadLength = 20 + chunk.count
        let frameTotal = UInt32(payloadLength + 8)
        let payloadLengthU32 = UInt32(payloadLength)
        let chunkLengthU16 = UInt16(chunk.count)
        let indexU32 = UInt32(truncatingIfNeeded: index)
        let totalU32 = UInt32(truncatingIfNeeded: total)
        let offsetU32 = UInt32(truncatingIfNeeded: offset)

        buffer.removeAll(keepingCapacity: true)
        if buffer.capacity < payloadLength + 15 {
            buffer.reserveCapacity(payloadLength + 15)
        }

        // 外层头
        buffer.append(contentsOf: magic)
        appendUInt32(&buffer, frameTotal)
        buffer.append(Command.frame.rawValue)
        appendUInt32(&buffer, payloadLengthU32)

        // 20 字节分片头
        buffer.append(UInt8(crc & 0xFF))
        buffer.append(UInt8((crc >> 8) & 0xFF))
        appendUInt16(&buffer, chunkLengthU16)
        appendUInt32(&buffer, indexU32)
        appendUInt32(&buffer, totalU32)
        appendUInt32(&buffer, offsetU32)
        appendUInt32(&buffer, timestampMillis)

        // JPEG 分片负载
        if !chunk.isEmpty {
            buffer.append(contentsOf: chunk)
        }

        var checksum: UInt8 = 0
        for i in 2 ..< buffer.count {
            checksum = checksum &+ buffer[i]
        }
        buffer.append(checksum)
        buffer.append(0x4B)
        buffer.append(0x4A)
    }

    /// CRC16/MODBUS：初值 0xFFFF、多项式 0xA001，覆盖整帧 JPEG（所有分片共用同一个值）。
    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0 ..< 8 {
                if crc & 1 != 0 { crc = (crc >> 1) ^ 0xA001 } else { crc >>= 1 }
            }
        }
        return crc
    }

    // MARK: - 解包

    static func readFrame(from socket: TailingSocket, headerTimeout: TimeInterval, bodyTimeout: TimeInterval = 5) throws -> (UInt8, Data) {
        let header = try socket.readExactly(3, timeout: headerTimeout)
        guard header.count == 3, magicVariants.contains(Array(header)) else {
            throw TailingError.protocolFailure("雅迪报文头不匹配：\(hex(header))")
        }
        let lengthField = try socket.readExactly(4, timeout: bodyTimeout)
        guard lengthField.count == 4 else { throw TailingError.timeout("雅迪报文长度字段不完整") }
        let total = Int(readUInt32(lengthField, 0))
        guard total >= 8, total < 2_000_000 else {
            throw TailingError.protocolFailure("雅迪报文长度异常：\(total)")
        }
        let body = try socket.readExactly(total, timeout: bodyTimeout)
        guard body.count == total else { throw TailingError.timeout("雅迪报文不完整") }
        let base = body.startIndex
        let command = body[base]
        let payloadLength = Int(readUInt32(body, 1))
        guard payloadLength >= 0, 5 + payloadLength <= body.count else {
            throw TailingError.protocolFailure("雅迪载荷长度异常：\(payloadLength)")
        }
        let payload = body.subdata(in: (base + 5) ..< (base + 5 + payloadLength))
        return (command, payload)
    }

    /// 0x20 载荷：宽(2) 高(2) 格式(1) 保留(1) 能力(1) 最大FPS(1)。
    static func canvas(_ payload: Data) -> Canvas {
        guard payload.count >= 8 else {
            return Canvas(width: 960, height: 368, format: 0, capability: 0, maxFPS: 1)
        }
        let base = payload.startIndex
        let rawWidth = Int(readUInt16(payload, 0))
        let rawHeight = Int(readUInt16(payload, 2))
        let width = (320 ... 4096).contains(rawWidth) ? rawWidth : 960
        let height = (160 ... 2160).contains(rawHeight) ? rawHeight : 368
        return Canvas(width: width, height: height,
                      format: Int(payload[base + 4]),
                      capability: Int(payload[base + 6]),
                      maxFPS: max(1, Int(payload[base + 7])))
    }

    // MARK: - 基础读写

    private static func appendUInt16(_ buffer: inout [UInt8], _ value: UInt16) {
        buffer.append(UInt8((value >> 8) & 0xFF))
        buffer.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32(_ buffer: inout [UInt8], _ value: UInt32) {
        buffer.append(UInt8((value >> 24) & 0xFF))
        buffer.append(UInt8((value >> 16) & 0xFF))
        buffer.append(UInt8((value >> 8) & 0xFF))
        buffer.append(UInt8(value & 0xFF))
    }

    static func readUInt16(_ data: Data, _ offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        guard base + 1 < data.endIndex else { return 0 }
        return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
    }

    static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        guard base + 3 < data.endIndex else { return 0 }
        return (UInt32(data[base]) << 24) | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8) | UInt32(data[base + 3])
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

/// 雅迪仪表目标帧率预设。
enum YadeaFPSPreset: String, CaseIterable {
    case auto
    case fps6
    case fps8
    case fps10
    case fps15
    case fps20

    static let storageKey = "yadeaFPSPreset"

    var title: String {
        switch self {
        case .auto: return CWL("自动（按仪表上限）")
        case .fps6: return CWL("6 FPS（极稳）")
        case .fps8: return "8 FPS"
        case .fps10: return CWL("10 FPS（标准）")
        case .fps15: return CWL("15 FPS（流畅）")
        case .fps20: return CWL("20 FPS（高刷）")
        }
    }

    /// 根据 0x20 仪表回报的 maxFPS 计算实际推流帧率。
    func resolvedFPS(dashboardMaxFPS: Int) -> Int {
        switch self {
        case .auto:
            return dashboardMaxFPS > 0 ? min(max(dashboardMaxFPS, 5), 20) : 10
        case .fps6: return 6
        case .fps8: return 8
        case .fps10: return 10
        case .fps15: return 15
        case .fps20: return 20
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> YadeaFPSPreset {
        guard let raw = defaults.string(forKey: storageKey),
              let preset = YadeaFPSPreset(rawValue: raw) else {
            return .auto
        }
        return preset
    }
}

/// 雅迪 JPEG 压缩体积与 UDP 发包节奏档位，用于在画质与抗丢包卡顿之间权衡。
enum YadeaQualityPreset: String, CaseIterable {
    case smooth
    case balanced
    case clear
    case high

    static let storageKey = "yadeaQualityPreset"

    var title: String {
        switch self {
        case .smooth: return CWL("流畅（小体积防卡）")
        case .balanced: return CWL("均衡（推荐）")
        case .clear: return CWL("清晰")
        case .high: return CWL("高画质")
        }
    }

    /// 质量阶梯（从高到低尝试直到低于目标体积）。
    var qualities: [Double] {
        switch self {
        case .smooth: return [0.45, 0.35, 0.25, 0.18]
        case .balanced: return [0.55, 0.45, 0.35, 0.25, 0.18]
        case .clear: return [0.65, 0.55, 0.45, 0.32, 0.22]
        case .high: return [0.75, 0.60, 0.45, 0.30]
        }
    }

    /// 单帧期望 JPEG 上限，越小分片越少、仪表丢包率越低。
    var targetBytes: Int {
        switch self {
        case .smooth: return 55_000
        case .balanced: return 85_000
        case .clear: return 130_000
        case .high: return 200_000
        }
    }

    /// 每连续发送多少个 UDP 分片插入一次微间隔（微秒），避免洪泛打满仪表接收缓冲。
    var pacingBatch: Int {
        switch self {
        case .smooth: return 6
        case .balanced: return 8
        case .clear: return 8
        case .high: return 10
        }
    }

    var pacingDelayMicros: UInt32 {
        switch self {
        case .smooth: return 250
        case .balanced: return 200
        case .clear: return 150
        case .high: return 100
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> YadeaQualityPreset {
        guard let raw = defaults.string(forKey: storageKey),
              let preset = YadeaQualityPreset(rawValue: raw) else {
            return .balanced
        }
        return preset
    }
}
