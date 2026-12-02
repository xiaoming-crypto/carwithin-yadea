import CoreImage
import Foundation
import ImageIO
import VideoToolbox

final class MotorcycleOutput {
    private let queue: DispatchQueue
    private var session: Session?

    init(name: String = "cfmoto") {
        queue = DispatchQueue(label: "CarWithin.\(name)", qos: .userInitiated)
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, device: UUID?, profile: MotorcycleProfile,
               eryaVideoPort: UInt16 = 11111, eryaControlPort: UInt16 = 11113,
               yadeaScale: Double = 1, yadeaVertical: Double = 0,
               yadeaKeyMap: YadeaKeyMap = YadeaKeyMap(),
               yadeaFPSPreset: YadeaFPSPreset = .auto,
               yadeaQualityPreset: YadeaQualityPreset = .balanced,
               yadeaAutoReconnect: Bool = true,
               onControl: @escaping (CarPlayControl) -> Void = { _ in },
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           device: device, profile: profile, eryaVideoPort: eryaVideoPort, eryaControlPort: eryaControlPort,
                           yadeaScale: yadeaScale, yadeaVertical: yadeaVertical, yadeaKeyMap: yadeaKeyMap,
                           yadeaFPSPreset: yadeaFPSPreset, yadeaQualityPreset: yadeaQualityPreset,
                           yadeaAutoReconnect: yadeaAutoReconnect, onControl: onControl,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let profile: MotorcycleProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private var encodeWidth: Int
        private var encodeHeight: Int
        private let erya: EryaConnection?
        private let eryaVideoPort: UInt16
        private let eryaControlPort: UInt16
        private let yunmo: YunmoConnection?
        private let thinker: ThinkerRideConnection?
        private let shouqu: ShouquConnection?
        private var activeYadea: YadeaConnection?
        private let yadeaScale: Double
        private let yadeaVertical: Double
        private let yadeaKeyMap: YadeaKeyMap
        private let yadeaFPSPreset: YadeaFPSPreset
        private let yadeaQualityPreset: YadeaQualityPreset
        private let yadeaAutoReconnect: Bool
        private let onControl: (CarPlayControl) -> Void
        private let localAddress: String
        private let targetAddress: String
        private let device: UUID?
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private lazy var yadeaCompositor = CIContext(options: [.cacheIntermediates: false])
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var status = ""

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, device: UUID?,
             profile: MotorcycleProfile, eryaVideoPort: UInt16, eryaControlPort: UInt16,
             yadeaScale: Double, yadeaVertical: Double, yadeaKeyMap: YadeaKeyMap,
             yadeaFPSPreset: YadeaFPSPreset, yadeaQualityPreset: YadeaQualityPreset,
             yadeaAutoReconnect: Bool, onControl: @escaping (CarPlayControl) -> Void,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.eryaVideoPort = eryaVideoPort; self.eryaControlPort = eryaControlPort
            self.erya = profile.transport == .erya ? EryaConnection(log: onLog) : nil
            self.profile = profile
            self.encodeWidth = profile.width
            self.encodeHeight = profile.height
            self.yadeaScale = yadeaScale
            self.yadeaVertical = yadeaVertical
            self.yadeaKeyMap = yadeaKeyMap
            self.yadeaFPSPreset = yadeaFPSPreset
            self.yadeaQualityPreset = yadeaQualityPreset
            self.yadeaAutoReconnect = yadeaAutoReconnect
            self.onControl = onControl
            self.localAddress = localAddress; self.targetAddress = targetAddress; self.device = device
            self.yunmo = profile.transport == .yunmo ? YunmoConnection(kove625X: profile == .kove625X, log: onLog) : nil
            self.thinker = profile.transport == .thinkerRide ? ThinkerRideConnection(profile: profile, log: onLog) : nil
            self.shouqu = profile.transport == .shouqu ? ShouquConnection(local: localAddress, target: targetAddress, log: onLog) : nil
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        func start() {
            report("正在连接\(profile.title)仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                if profile.transport == .yadea {
                    runYadeaLoop()
                    queue.async { [self] in close() }
                    return
                }
                do {
                    let size: (Int, Int)
                    if let erya { size = try erya.start(local: localAddress, target: targetAddress, videoPort: eryaVideoPort, controlPort: eryaControlPort) }
                    else if let shouqu { size = try shouqu.start() }
                    else if let yunmo { size = try yunmo.start(local: localAddress, target: targetAddress) }
                    else if let thinker, let device { size = try thinker.start(local: localAddress, target: targetAddress, device: device) }
                    else { throw ConfigurationError(CWL("请先扫描并选择仪表蓝牙。")) }
                    guard active else { return }
                    encodeWidth = size.0; encodeHeight = size.1
                    report("仪表已连接，等待 CarPlay 画面…")
                    var first = true
                    var nextFrame = ProcessInfo.processInfo.systemUptime
                    while active {
                        try erya?.checkHealth(); try yunmo?.checkHealth(); try thinker?.checkHealth(); try shouqu?.checkHealth()
                        let ready = queue.sync { latest != nil }
                        if !ready { Thread.sleep(forTimeInterval: 0.05); continue }
                        let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                        if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); continue }
                        nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(profile.fps)
                        guard active else { break }
                        if yunmo != nil || shouqu != nil || erya != nil {
                            try yunmo?.waitWritable(); try erya?.waitWritable()
                            let jpeg: Data? = try queue.sync {
                                guard active, let image = latest else { return nil }
                                let fitted = try fittedImage(image)
                                let qualities: [Double] = shouqu == nil ? [0.6] : [0.65, 0.5, 0.35, 0.2]
                                for quality in qualities {
                                    if let data = compositor.jpegRepresentation(of: CIImage(cvPixelBuffer: fitted),
                                        colorSpace: CGColorSpaceCreateDeviceRGB(), options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]),
                                       shouqu == nil || data.count <= ShouquProtocol.maximumJPEGBytes { return data }
                                }
                                return nil
                            }
                            guard let jpeg else { continue }
                            try erya?.send(jpeg); try yunmo?.send(jpeg); try shouqu?.send(jpeg)
                            report("正在投屏 · \(encodeWidth)×\(encodeHeight) · JPEG · \(profile.fps) FPS")
                            continue
                        }
                        let result = queue.sync { () -> H264EncodedFrame? in
                            guard active, let image = latest else { return nil }
                            return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                        }
                        guard let result else {
                            // 仪表已经拉帧，这里保留请求，等一帧可编码画面用关键帧补上。
                            var recovered: H264EncodedFrame?
                            for _ in 0..<20 where active && recovered == nil {
                                Thread.sleep(forTimeInterval: 0.05)
                                recovered = queue.sync {
                                    guard let image = latest else { return nil }
                                    return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                }
                            }
                            guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                            try thinker?.send(recovered.data)
                            first = false
                            report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                            continue
                        }
                        try thinker?.send(result.data)
                        first = false
                        report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                    }
                } catch {
                    if active {
                        onLog("\(profile.title)输出失败：\(error.localizedDescription)")
                        report("\(profile.title)连接失败：\(error.localizedDescription)")
                    }
                }
                erya?.close(); yunmo?.close(); thinker?.close(); shouqu?.close()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel() {
            let yadea = lock.withLock { () -> YadeaConnection? in
                cancelled = true
                let current = activeYadea
                activeYadea = nil
                return current
            }
            erya?.close(); yunmo?.close(); thinker?.close(); shouqu?.close()
            yadea?.close(sendStop: true)
        }

        private func runYadeaLoop() {
            var reconnectAttempt = 0
            var reusableBuffer: CVPixelBuffer?
            while active {
                let conn = YadeaConnection(
                    keyMap: yadeaKeyMap,
                    onKey: { [onControl] action in onControl(action.control) },
                    log: onLog
                )
                lock.withLock { activeYadea = conn }
                do {
                    let resolvedLocal = ReceiverConfiguration.wifiIPv4Address() ?? localAddress
                    let resolvedTarget = targetAddress.isEmpty
                        ? (PxcConnection.gateway(for: resolvedLocal) ?? YadeaProtocol.defaultTarget)
                        : targetAddress
                    let canvas = try conn.start(local: resolvedLocal, target: resolvedTarget)
                    guard active else {
                        conn.close(sendStop: true)
                        break
                    }
                    encodeWidth = canvas.width
                    encodeHeight = canvas.height
                    let effectiveFPS = yadeaFPSPreset.resolvedFPS(dashboardMaxFPS: canvas.maxFPS)
                    let frameInterval = 1.0 / Double(effectiveFPS)
                    if reconnectAttempt > 0 {
                        onLog("雅迪：第 \(reconnectAttempt) 次自动重连成功（\(resolvedLocal.isEmpty ? "本机" : resolvedLocal) → \(resolvedTarget)）")
                        reconnectAttempt = 0
                    }
                    report("仪表已连接，等待 CarPlay 画面…")

                    var nextFrame = ProcessInfo.processInfo.systemUptime
                    var congestionLevel = 0
                    var cleanFrames = 0

                    while active {
                        try conn.checkHealth()
                        let image: CVPixelBuffer? = queue.sync { latest }
                        guard let image else {
                            Thread.sleep(forTimeInterval: 0.03)
                            continue
                        }
                        let now = ProcessInfo.processInfo.systemUptime
                        let remaining = nextFrame - now
                        if remaining > 0 {
                            Thread.sleep(forTimeInterval: min(remaining, 0.008))
                            continue
                        }
                        nextFrame = max(now, nextFrame + frameInterval)
                        guard active else { break }

                        guard let jpeg = try encodeYadeaJPEG(from: image, buffer: &reusableBuffer, congestionLevel: congestionLevel) else {
                            continue
                        }
                        let outcome = try conn.write(
                            jpeg,
                            pacingBatch: yadeaQualityPreset.pacingBatch,
                            pacingDelayMicros: yadeaQualityPreset.pacingDelayMicros
                        )
                        switch outcome {
                        case .congested:
                            cleanFrames = 0
                            if congestionLevel < 2 {
                                congestionLevel += 1
                                onLog("雅迪：检测到传输拥塞，自动下调压图档位（\(congestionLevel)）")
                            }
                        case .sent:
                            cleanFrames += 1
                            if congestionLevel > 0, cleanFrames >= 30 {
                                congestionLevel -= 1
                                cleanFrames = 0
                                onLog("雅迪：链路恢复平稳，回升压图档位（\(congestionLevel)）")
                            }
                        }
                        report("正在投屏 · \(encodeWidth)×\(encodeHeight) · JPEG · \(effectiveFPS) FPS · \(yadeaQualityPreset.title)")
                    }
                    lock.withLock {
                        if activeYadea === conn { activeYadea = nil }
                    }
                    conn.close(sendStop: true)
                    break
                } catch {
                    lock.withLock {
                        if activeYadea === conn { activeYadea = nil }
                    }
                    conn.close(sendStop: false)
                    guard active else { break }
                    guard yadeaAutoReconnect else {
                        onLog("\(profile.title)输出失败：\(error.localizedDescription)")
                        report("\(profile.title)连接失败：\(error.localizedDescription)")
                        break
                    }
                    reconnectAttempt += 1
                    let backoffSeconds = [1, 2, 3, 5][min(reconnectAttempt - 1, 3)]
                    onLog("雅迪连接中断（\(error.localizedDescription)），\(backoffSeconds) 秒后自动重连（第 \(reconnectAttempt) 次）")
                    report("雅迪连接中断，\(backoffSeconds)s 后自动重连（第 \(reconnectAttempt) 次）…")
                    let deadline = ProcessInfo.processInfo.systemUptime + Double(backoffSeconds)
                    while active && ProcessInfo.processInfo.systemUptime < deadline {
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                }
            }
        }

        private func encodeYadeaJPEG(from image: CVPixelBuffer, buffer: inout CVPixelBuffer?, congestionLevel: Int) throws -> Data? {
            let width = encodeWidth
            let height = encodeHeight
            if let existing = buffer,
               CVPixelBufferGetWidth(existing) == width,
               CVPixelBufferGetHeight(existing) == height {
                // 复用已分配的像素缓冲
            } else {
                var created: CVPixelBuffer?
                let status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_32BGRA,
                    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                    &created
                )
                guard status == kCVReturnSuccess, let created else {
                    throw ConfigurationError("无法分配\(profile.title)缩放画面（\(status)）")
                }
                buffer = created
            }
            guard let targetBuffer = buffer else { return nil }

            let source = CIImage(cvPixelBuffer: image)
            // 雅迪 5 寸按「铺满整块面板」发送：取能盖住画布的倍数，再乘输出设置里的缩放滑块。
            let base = max(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scale = base * CGFloat(yadeaScale)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let centerY = (CGFloat(height) - scaled.extent.height) / 2
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: centerY + CGFloat(height) * CGFloat(yadeaVertical)
            ))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let rgb = CGColorSpaceCreateDeviceRGB()
            yadeaCompositor.render(
                positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                to: targetBuffer,
                bounds: bounds,
                colorSpace: rgb
            )

            let outputImage = CIImage(cvPixelBuffer: targetBuffer)
            let qualities = yadeaQualityPreset.qualities
            let startIndex = min(congestionLevel, max(0, qualities.count - 1))
            let budgetScale: Double = congestionLevel == 0 ? 1.0 : (congestionLevel == 1 ? 0.75 : 0.55)
            let targetLimit = min(YadeaProtocol.maximumJPEGBytes, Int(Double(yadeaQualityPreset.targetBytes) * budgetScale))

            var fallbackData: Data?
            for index in startIndex ..< qualities.count {
                if let data = yadeaCompositor.jpegRepresentation(
                    of: outputImage,
                    colorSpace: rgb,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: qualities[index]]
                ) {
                    if data.count <= targetLimit { return data }
                    if data.count <= YadeaProtocol.maximumJPEGBytes { fallbackData = data }
                }
            }
            return fallbackData
        }

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { waitingForIDR = true }
                    } else { picture.append(unit) }
                }
                if waitingForIDR {
                    guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                    guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                        requestKeyframe()
                        return
                    }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in
                            guard let self else { return }
                            self.lock.withLock { self.decoded = image }
                        }, failure: { [weak self] error in
                            guard let self else { return }
                            self.lock.withLock { self.decodeError = error }
                        })
                    waitingForIDR = false
                }
                guard let decoder, !picture.isEmpty else { return }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image { latest = image }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                logCodecFailure("解码", error)
                requestKeyframe()
            }
        }

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                              fps: profile.fps, bitrate: profile.width * profile.height * 3) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                try encoder.encode(try fittedImage(image), presentationTime: stamp,
                                   forceKeyframe: forceKeyframe || now - lastKeyframe >= 1)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                let frame = try result?.get()
                if frame?.isKeyframe == true { lastKeyframe = now }
                return frame
            } catch H264EncoderError.frameDropped {
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lock.withLock { encoded = nil }
                logCodecFailure("编码", error)
                return nil
            }
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = encodeWidth, height = encodeHeight
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError("无法分配\(profile.title)缩放画面（\(status)）")
            }
            let source = CIImage(cvPixelBuffer: image)
            let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog("\(profile.title)\(stage)恢复：\(error.localizedDescription)") }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            let yadea = lock.withLock { () -> YadeaConnection? in
                let current = activeYadea
                activeYadea = nil
                return current
            }
            erya?.close(); yunmo?.close(); thinker?.close(); shouqu?.close()
            yadea?.close(sendStop: true)
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
        }
    }
}
