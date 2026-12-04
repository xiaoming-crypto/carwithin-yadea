import Foundation

private enum SmokeError: Error {
    case failed(String)
}

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() {
        throw SmokeError.failed(message)
    }
}

@main
struct YadeaProtocolSmoke {
    static func main() throws {
        try testFrameAndChecksum()
        try testCRC16Modbus()
        try testDatagramAndBufferReuse()
        try testCanvasParsing()
        try testPresets()
        try testKeyMap()
        try testGatewayAndSubnetProbe()
        try testLoopbackHandshakeAndYDLVariant()
        print("PASS yadea: framing, magic variants (YD</YDL), CRC16, datagram buffer reuse, presets, keymap, subnet probe, loopback handshake")
    }

    static func testFrameAndChecksum() throws {
        let f = YadeaProtocol.frame(.start, YadeaProtocol.startPayload())
        try expect(Array(f.prefix(3)) == [0x59, 0x44, 0x3C], "YD< magic header")
        try expect(f.suffix(2) == Data([0x4B, 0x4A]), "KJ footer")
        // payload = 8 bytes, total = 16 bytes
        try expect(YadeaProtocol.readUInt32(f, 3) == 16, "total length field")
        try expect(f[7] == YadeaProtocol.Command.start.rawValue, "command byte")
        try expect(YadeaProtocol.readUInt32(f, 8) == 8, "payload length field")
        var sum: UInt8 = 0
        for i in 2 ..< (f.count - 3) {
            sum = sum &+ f[i]
        }
        try expect(f[f.count - 3] == sum, "checksum byte")
    }

    static func testCRC16Modbus() throws {
        let standard = Data("123456789".utf8)
        try expect(YadeaProtocol.crc16(standard) == 0x4B37, "CRC16/MODBUS vector 123456789")
    }

    static func testDatagramAndBufferReuse() throws {
        let jpeg = Data([0xFF, 0xD8, 0x11, 0x22, 0x33, 0x44, 0xFF, 0xD9])
        let crc = YadeaProtocol.crc16(jpeg)
        let stamp: UInt32 = 0x12345678
        let expected = YadeaProtocol.datagram(index: 7, offset: 0, total: jpeg.count, crc: crc, chunk: jpeg, timestampMillis: stamp)

        var reused: [UInt8] = []
        jpeg.withUnsafeBytes { raw in
            YadeaProtocol.writeDatagram(into: &reused, index: 7, offset: 0, total: jpeg.count, crc: crc, timestampMillis: stamp, chunk: raw)
        }
        try expect(Data(reused) == expected, "writeDatagram matches Data-allocating datagram")
        try expect(expected[12] == UInt8(crc & 0xFF) && expected[13] == UInt8((crc >> 8) & 0xFF), "CRC16 little-endian in 0x12 header")
    }

    static func testCanvasParsing() throws {
        let valid = Data([0x03, 0x20, 0x01, 0xE0, 0x01, 0x00, 0x05, 0x0F])
        let c1 = YadeaProtocol.canvas(valid)
        try expect(c1 == YadeaProtocol.Canvas(width: 800, height: 480, format: 1, capability: 5, maxFPS: 15), "800x480@15 canvas")

        let outOfBounds = Data([0x00, 0x10, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00])
        let c2 = YadeaProtocol.canvas(outOfBounds)
        try expect(c2.width == 960 && c2.height == 368 && c2.maxFPS == 1, "canvas out-of-bounds fallback")
    }

    static func testPresets() throws {
        try expect(YadeaFPSPreset.auto.resolvedFPS(dashboardMaxFPS: 12) == 12, "auto FPS uses dashboard maxFPS")
        try expect(YadeaFPSPreset.auto.resolvedFPS(dashboardMaxFPS: 30) == 20, "auto FPS clamps at 20")
        try expect(YadeaFPSPreset.auto.resolvedFPS(dashboardMaxFPS: 0) == 10, "auto FPS fallback 10")
        try expect(YadeaFPSPreset.fps6.resolvedFPS(dashboardMaxFPS: 15) == 6, "explicit 6 FPS")
        try expect(YadeaQualityPreset.smooth.targetBytes < YadeaQualityPreset.balanced.targetBytes, "quality target ordering")
        try expect(YadeaQualityPreset.balanced.targetBytes <= YadeaProtocol.maximumJPEGBytes, "quality limit within protocol max")
    }

    static func testKeyMap() throws {
        let map = YadeaKeyMap(raw: [
            YadeaKeyAction.up.rawValue: "1a 01",
            YadeaKeyAction.back.rawValue: "1A05FF"
        ])
        try expect(map.action(forToken: "1A 01 00") == .up, "prefix hex matching")
        try expect(map.action(forToken: "1A 05 FF") == .back, "exact hex matching")
        try expect(map.action(forToken: "1A 99 00") == nil, "unmapped token returns nil")
    }

    static func testGatewayAndSubnetProbe() throws {
        try expect(YadeaConnection.ipv4Gateway(for: "192.168.7.2") == "192.168.7.1", "gateway derivation")
        try expect(YadeaConnection.ipv4Gateway(for: "bad.ip") == nil, "invalid ip gateway")
        try expect(YadeaConnection.sameIPv4Slash24("192.168.7.2", "192.168.7.1"), "same /24 subnet")
        try expect(!YadeaConnection.sameIPv4Slash24("192.168.1.2", "192.168.7.1"), "different /24 subnet")
        try expect(!YadeaConnection.verifyInstrument(localIP: "192.168.1.2", targetIP: "192.168.7.1"), "reject cross-subnet probe")

        let listener = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
        let port = try listener.localPort
        let acceptDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { acceptDone.signal() }
            if let peer = try? listener.accept(remoteIP: "127.0.0.1") {
                peer.close()
            }
        }
        try expect(YadeaConnection.verifyInstrument(localIP: "127.0.0.1", targetIP: "127.0.0.1", port: port), "listening probe succeeds")
        _ = acceptDone.wait(timeout: .now() + 2)
        listener.close()
        try expect(!YadeaConnection.verifyInstrument(localIP: "127.0.0.1", targetIP: "127.0.0.1", port: port), "closed port probe fails")
    }

    static func testLoopbackHandshakeAndYDLVariant() throws {
        // 用本地回环验证 "YDL" 变体帧解析与 Canvas 解析
        let listener = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
        defer { listener.close() }
        let port = try listener.localPort

        let serverDone = DispatchSemaphore(value: 0)
        var serverReceivedStart = false
        DispatchQueue.global().async {
            defer { serverDone.signal() }
            guard let peer = try? listener.accept(remoteIP: "127.0.0.1") else { return }
            defer { peer.close() }
            if let (cmd1, _) = try? YadeaProtocol.readFrame(from: peer, headerTimeout: 2),
               let (cmd2, _) = try? YadeaProtocol.readFrame(from: peer, headerTimeout: 2),
               cmd1 == YadeaProtocol.Command.time.rawValue,
               cmd2 == YadeaProtocol.Command.start.rawValue {
                serverReceivedStart = true
                // 构造 "YDL" (59 44 4C) 魔术字回包，测试 magicVariants
                var reply = YadeaProtocol.frame(.started, Data([0x03, 0x20, 0x01, 0xE0, 0x01, 0x00, 0x01, 0x0A]))
                reply[2] = 0x4C
                try? peer.write(reply)
            }
        }

        let client = try TailingSocket.create()
        defer { client.close() }
        try client.connect(localIP: "127.0.0.1", remoteIP: "127.0.0.1", port: port, timeout: 2)
        try client.write(YadeaProtocol.frame(.time, YadeaProtocol.timePayload()))
        try client.write(YadeaProtocol.frame(.start, YadeaProtocol.startPayload()))
        let (cmd, payload) = try YadeaProtocol.readFrame(from: client, headerTimeout: 2)
        _ = serverDone.wait(timeout: .now() + 2)
        try expect(serverReceivedStart, "server received 0x1F and 0x10")
        try expect(cmd == YadeaProtocol.Command.started.rawValue, "client parsed YDL 0x20 response")
        let canvas = YadeaProtocol.canvas(payload)
        try expect(canvas.width == 800 && canvas.height == 480 && canvas.maxFPS == 10, "loopback canvas values")
    }
}
