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

    // Read on the receiver queue. Recovery pauses input between instrument pairs.
    var koveInputEpoch: UInt64? { session?.koveInputEpoch }

    func start(localAddress: String, targetAddress: String, device: UUID?, profile: MotorcycleProfile,
               eryaVideoPort: UInt16 = 11111, eryaControlPort: UInt16 = 11113,
               yadeaScale: Double = 1, yadeaVertical: Double = 0,
               yadeaFPSPreset: YadeaFPSPreset = .auto,
               yadeaQualityPreset: YadeaQualityPreset = .balanced,
               yadeaAutoReconnect: Bool = true,
               onYadeaReconnected: ((String) -> Void)? = nil,
               koveContext: (() -> Kove450RRRecovery.Availability)? = nil,
               kovePolicy: Kove450RRRecovery.Policy = .init(),
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void, progress: ((ProjectionJournal.Event) -> Void)? = nil,
               resuming: Bool = false, interrupted: (() -> Void)? = nil) {
        let previous = resuming ? session : nil
        stop(koveReason: "source/output replaced")
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           device: device, profile: profile, eryaVideoPort: eryaVideoPort, eryaControlPort: eryaControlPort,
                           yadeaScale: yadeaScale, yadeaVertical: yadeaVertical,
                           yadeaFPSPreset: yadeaFPSPreset, yadeaQualityPreset: yadeaQualityPreset,
                           yadeaAutoReconnect: yadeaAutoReconnect,
                           onYadeaReconnected: onYadeaReconnected,
                           koveContext: koveContext, kovePolicy: kovePolicy, onState: onState, onLog: onLog, requestKeyframe: requestKeyframe)
        if let previous {
            // A source can send SPS/PPS only once. Retain only those parameters,
            // never a decoded image, across a retry of this same source.
            queue.async { next.parameters = previous.parameters }
        }
        next.interrupted = interrupted
        next.progress = progress
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { session?.rejectKoveCodec(); return }
        session?.append(data, keyframe: keyframe)
    }

    func stop(koveReason: String = "receiver stopped") {
        guard let previous = session else { return }
        session = nil
        previous.cancel(koveReason: koveReason)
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
        private var rejectedSourceCodec = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        var interrupted: (() -> Void)?
        var progress: ((ProjectionJournal.Event) -> Void)?
        private var encodeWidth: Int
        private var encodeHeight: Int
        private let erya: EryaConnection?
        private let kove450RR: Kove450RRRecovery?
        // Captured at admission. A queued picture from an earlier instrument pair cannot cross the handshake.
        private var instrumentEpoch: UInt64 = 0
        var koveInputEpoch: UInt64? {
            lock.withLock {
                guard kove450RR != nil, !cancelled, acceptingFrames, pausedParameters == nil else { return nil }
                return instrumentEpoch
            }
        }
        // Protected by lock. While non-nil, input contributes at most one SPS/PPS pair and never queues a picture.
        private var pausedParameters: VideoParameterSets?
        private let eryaVideoPort: UInt16
        private let eryaControlPort: UInt16
        private let niu: NiuConnection?
        private let yunmo: YunmoConnection?
        private let thinker: ThinkerRideConnection?
        private let shouqu: ShouquConnection?
        private var activeYadea: YadeaConnection?
        private let yadeaScale: Double
        private let yadeaVertical: Double
        private let yadeaFPSPreset: YadeaFPSPreset
        private let yadeaQualityPreset: YadeaQualityPreset
        private let yadeaAutoReconnect: Bool
        private let onYadeaReconnected: ((String) -> Void)?
        private let localAddress: String
        private let targetAddress: String
        private let device: UUID?
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private var latestSequence: UInt64 = 0
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        // 必须使用 CPU 软件渲染：iOS 在锁屏/后台禁止 GPU/Metal 渲染，否则进程会被系统直接终止。
        private lazy var yadeaCompositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var status = ""
        // Protected by lock; only the KOVE path attaches this revision to encoded frames.
        private var pictureRevision: UInt64 = 0
        private var statusRevision: UInt64?

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, device: UUID?,
             profile: MotorcycleProfile, eryaVideoPort: UInt16, eryaControlPort: UInt16,
             yadeaScale: Double, yadeaVertical: Double,
             yadeaFPSPreset: YadeaFPSPreset, yadeaQualityPreset: YadeaQualityPreset,
             yadeaAutoReconnect: Bool,
             onYadeaReconnected: ((String) -> Void)?,
             koveContext: (() -> Kove450RRRecovery.Availability)?, kovePolicy: Kove450RRRecovery.Policy, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.eryaVideoPort = eryaVideoPort; self.eryaControlPort = eryaControlPort
            self.erya = profile.transport == .erya ? EryaConnection(ityH264: profile == .kove650, log: onLog) : nil
            self.kove450RR = profile.transport == .kove450RRH264 ? Kove450RRRecovery(local: localAddress,
                target: targetAddress, videoPort: eryaVideoPort, controlPort: eryaControlPort,
                policy: kovePolicy, context: koveContext, log: onLog) : nil
            self.profile = profile
            self.encodeWidth = profile.width
            self.encodeHeight = profile.height
            self.yadeaScale = yadeaScale
            self.yadeaVertical = yadeaVertical
            self.yadeaFPSPreset = yadeaFPSPreset
            self.yadeaQualityPreset = yadeaQualityPreset
            self.yadeaAutoReconnect = yadeaAutoReconnect
            self.onYadeaReconnected = onYadeaReconnected
            self.localAddress = localAddress; self.targetAddress = targetAddress; self.device = device
            self.niu = profile == .niuNX ? NiuConnection() : nil
            self.yunmo = profile.transport == .yunmo ? YunmoConnection(kove625X: profile == .kove625X, sym: profile == .symHusky150 || profile == .symCruisym250, log: onLog) : nil
            self.thinker = profile.transport == .thinkerRide ? ThinkerRideConnection(profile: profile, log: onLog) : nil
            self.shouqu = profile.transport == .shouqu ? ShouquConnection(local: localAddress, target: targetAddress, videoSize: profile.shouquVideoSize, jpeg5: profile == .shouqu5JPEG, pushVideo: profile == .shouqu62, log: onLog) : nil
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
                    else if let kove450RR { size = try kove450RR.start() }
                    else if let shouqu { size = try shouqu.start() }
                    else if let niu { size = try niu.start(local: localAddress, target: targetAddress) }
                    else if let yunmo { size = try yunmo.start(local: localAddress, target: targetAddress) }
                    else if let thinker, let device { size = try thinker.start(local: localAddress, target: targetAddress, device: device) }
                    else { throw ConfigurationError(CWL("请先扫描并选择仪表蓝牙。")) }
                    guard active else { return }
                    progress?(.negotiated)
                    queue.sync { encodeWidth = size.0; encodeHeight = size.1 }
                    report("仪表已连接，等待 CarPlay 画面…")
                    let ityH264 = profile == .kove650
                    let sendFPS = ityH264 ? 25 : profile.fps
                    var first = true
                    var nextFrame = ProcessInfo.processInfo.systemUptime
                    while active {
                        try niu?.checkHealth(); try erya?.checkHealth(); try yunmo?.checkHealth(); try thinker?.checkHealth(); try shouqu?.checkHealth()
                        try kove450RR?.checkHealth(suspendInput: { setKoveInputPaused(true) },
                            resumeInput: { setKoveInputPaused(false) }, requestKeyframe: requestKeyframe,
                            state: { report($0) })
                        let ready = queue.sync { latest != nil }
                        if !ready {
                            if let kove450RR, !kove450RR.waitingForRecoveryPicture { report(CWL("仪表已连接，等待有效 CarPlay 关键帧…")) }
                            Thread.sleep(forTimeInterval: 0.05); continue
                        }
                        let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                        if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); continue }
                        nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(sendFPS)
                        guard active else { break }
                        if yunmo != nil || (shouqu != nil && profile.shouquVideoSize == nil) || (erya != nil && !ityH264) {
                            try yunmo?.waitWritable(); try erya?.waitWritable()
                            let jpeg: Data? = try queue.sync {
                                guard active, let image = latest else { return nil }
                                let fitted = try fittedImage(image)
                                let qualities: [Double] = shouqu == nil ? [profile == .symCruisym250 ? 0.9 : profile == .symHusky150 ? 0.8 : 0.6] : [0.65, 0.5, 0.35, 0.2]
                                for quality in qualities {
                                    if let data = compositor.jpegRepresentation(of: CIImage(cvPixelBuffer: fitted),
                                        colorSpace: CGColorSpaceCreateDeviceRGB(), options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]),
                                       shouqu == nil || data.count <= ShouquProtocol.maximumJPEGBytes { return data }
                                }
                                return nil
                            }
                            guard let jpeg else { continue }
                            if first { progress?(.encoded) }
                            try erya?.send(jpeg); try yunmo?.send(jpeg); try shouqu?.send(jpeg)
                            if first { progress?(.sent); first = false }
                            report("正在投屏 · \(encodeWidth)×\(encodeHeight) · JPEG · \(profile.fps) FPS")
                            continue
                        }
                        if profile == .shouqu5 { try shouqu?.waitForVideoSlot() }
                        var revision: UInt64?
                        let result = queue.sync { () -> H264EncodedFrame? in
                            guard active, let image = latest else { return nil }
                            if kove450RR != nil { revision = lock.withLock { pictureRevision } }
                            return autoreleasepool {
                                encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first || kove450RR?.needsOpeningPicture == true)
                            }
                        }
                        guard let result else {
                            if let kove450RR {
                                if kove450RR.waitingForRecoveryPicture { continue }
                                let hasPicture = queue.sync { latest != nil }
                                report(hasPicture ? CWL("仪表已连接，等待编码器输出…") : CWL("仪表已连接，等待有效 CarPlay 关键帧…"))
                                continue
                            }
                            // 仪表已经拉帧，这里保留请求，等一帧可编码画面用关键帧补上。
                            var recovered: H264EncodedFrame?
                            for _ in 0..<20 where active && recovered == nil {
                                Thread.sleep(forTimeInterval: 0.05)
                                recovered = queue.sync {
                                    guard let image = latest else { return nil }
                                    return autoreleasepool { encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true) }
                                }
                            }
                            guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                            if first { progress?(.encoded) }
                            if let erya { try erya.sendH264(recovered.data) }
                            else { try thinker?.send(recovered.data) }
                            try shouqu?.sendVideo(recovered.data)
                            try niu?.send(recovered.data)
                            if first { progress?(.sent) }
                            first = false
                            report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                            continue
                        }
                        if first { progress?(.encoded) }
                        if let revision, let kove450RR {
                            let ms = CMTimeConvertScale(result.presentationTime, timescale: 1000, method: .roundTowardZero).value
                            let sent = try kove450RR.send(result.data, milliseconds: UInt32(truncatingIfNeeded: ms)) {
                                lock.withLock { !cancelled && pictureRevision == revision }
                            }
                            guard sent else { continue }
                        }
                        if let erya { try erya.sendH264(result.data) }
                        else { try thinker?.send(result.data) }
                        try shouqu?.sendVideo(result.data)
                        try niu?.send(result.data)
                        if first { progress?(.sent) }
                        first = false
                        report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264", revision: revision)
                    }
                } catch {
                    if kove450RR != nil { lock.withLock { acceptingFrames = false } }
                    if active {
                        progress?(.disconnected)
                        if (error as? TailingError)?.isTransportInterruption == true { interrupted?() }
                        onLog("\(profile.title)输出失败：\(error.localizedDescription)")
                        if error is Kove450RRRecovery.Exhausted { report(error.localizedDescription) }
                        else { report("\(profile.title)连接失败：\(error.localizedDescription)") }
                    }
                }
                erya?.close(); kove450RR?.close(); niu?.close(); yunmo?.close(); thinker?.close(); shouqu?.close()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel(koveReason: String) {
            let yadea = lock.withLock { () -> YadeaConnection? in
                cancelled = true
                let current = activeYadea
                activeYadea = nil
                return current
            }
            erya?.close(); kove450RR?.close(reason: koveReason); niu?.close(); yunmo?.close(); thinker?.close(); shouqu?.close()
            yadea?.close(sendStop: true)
        }

        private func setKoveInputPaused(_ paused: Bool) {
            queue.sync {
                lock.withLock {
                    if let pausedParameters { parameters = pausedParameters }
                    pausedParameters = paused ? parameters : nil
                    instrumentEpoch &+= 1
                    skipping = false
                }
                decoder?.invalidate(); decoder = nil
                encoder?.invalidate(); encoder = nil
                waitingForIDR = true
                discardKovePicture()
                // Keep only the active source's SPS/PPS. A forceKeyFrame reply can be an IDR
                // without another configuration record. During backoff only sets are consumed.
            }
        }

        func rejectKoveCodec() {
            guard kove450RR != nil else { return }
            let epoch: UInt64? = lock.withLock {
                guard !cancelled, acceptingFrames, !rejectedSourceCodec else { return nil }
                rejectedSourceCodec = true
                if pausedParameters != nil {
                    pausedParameters = VideoParameterSets(codec: .h264)
                    return nil
                }
                return instrumentEpoch
            }
            guard let epoch else { return }
            queue.async { [self] in
                guard lock.withLock({ !cancelled && epoch == instrumentEpoch }) else { return }
                decoder?.invalidate(); decoder = nil
                parameters = VideoParameterSets(codec: .h264); waitingForIDR = true
                discardKovePicture()
                report(CWL("视频源格式已改变，等待 H.264 关键帧。"))
                requestKeyframe()
            }
        }

        // Decode failure or parameter replacement invalidates the cached picture.
        // Inactivity alone does not: static/low-frame-rate pages remain valid.
        private func discardKovePicture() {
            guard kove450RR != nil else { return }
            latest = nil; lastKeyframe = -.infinity
            lock.withLock {
                pictureRevision &+= 1
                decoded = nil; decodeError = nil; encoded = nil
            }
        }

        private func runYadeaLoop() {
            var reconnectAttempt = 0
            var reusableBuffer: CVPixelBuffer?
            var waitingForYadeaWiFi = false
            while active {
                let liveLocal = ReceiverConfiguration.wifiIPv4Address() ?? ""
                let effectiveLocal = !liveLocal.isEmpty ? liveLocal : (reconnectAttempt == 0 && !waitingForYadeaWiFi ? localAddress : "")
                let effectiveTarget = targetAddress.isEmpty
                    ? (YadeaConnection.ipv4Gateway(for: effectiveLocal) ?? YadeaProtocol.defaultTarget)
                    : targetAddress
                let wifiReady = !effectiveLocal.isEmpty && (targetAddress.isEmpty || YadeaConnection.sameIPv4Slash24(effectiveLocal, effectiveTarget))
                if !wifiReady {
                    if !waitingForYadeaWiFi {
                        waitingForYadeaWiFi = true
                        onLog("雅迪：未检测到同网段雅迪热点，后台静默等待重新连上仪表 Wi-Fi…")
                    }
                    report("等待重新加入雅迪 Wi-Fi…")
                    let waitDeadline = ProcessInfo.processInfo.systemUptime + 2.0
                    while active && ProcessInfo.processInfo.systemUptime < waitDeadline {
                        Thread.sleep(forTimeInterval: 0.25)
                    }
                    continue
                }
                let returnedFromStandby = waitingForYadeaWiFi
                if returnedFromStandby {
                    waitingForYadeaWiFi = false
                    reconnectAttempt = 0
                    onLog("雅迪：检测到已连上雅迪 Wi-Fi（\(effectiveLocal)），自动连接仪表")
                }

                let conn = YadeaConnection(log: onLog)
                lock.withLock { activeYadea = conn }
                do {
                    let canvas = try conn.start(local: effectiveLocal, target: effectiveTarget)
                    guard active else {
                        conn.close(sendStop: true)
                        break
                    }
                    encodeWidth = canvas.width
                    encodeHeight = canvas.height
                    let effectiveFPS = yadeaFPSPreset.resolvedFPS(dashboardMaxFPS: canvas.maxFPS)
                    if reconnectAttempt > 0 {
                        onLog("雅迪：第 \(reconnectAttempt) 次自动重连成功（\(effectiveLocal.isEmpty ? "本机" : effectiveLocal) → \(effectiveTarget)）")
                        reconnectAttempt = 0
                        requestKeyframe()
                        onYadeaReconnected?(effectiveLocal)
                    } else if returnedFromStandby {
                        requestKeyframe()
                        onYadeaReconnected?(effectiveLocal)
                    }
                    report("仪表已连接，等待 CarPlay 画面…")

                    var nextFrame = ProcessInfo.processInfo.systemUptime
                    var congestionLevel = 0
                    var cleanFrames = 0
                    var consecutiveDrops = 0
                    var lastEncodedSequence: UInt64 = 0
                    var lastEncodedCongestionLevel = -1
                    var cachedJPEG: Data?
                    var lastSentAt: TimeInterval = 0

                    while active {
                        try conn.checkHealth()
                        let (image, seq): (CVPixelBuffer?, UInt64) = queue.sync { (latest, latestSequence) }
                        guard let image else {
                            Thread.sleep(forTimeInterval: 0.03)
                            continue
                        }
                        let dynamicFPS: Int
                        if congestionLevel >= 3 {
                            dynamicFPS = min(effectiveFPS, 4)
                        } else if congestionLevel == 2 {
                            dynamicFPS = min(effectiveFPS, 6)
                        } else if congestionLevel == 1 {
                            dynamicFPS = min(effectiveFPS, 8)
                        } else {
                            dynamicFPS = effectiveFPS
                        }
                        let dynamicInterval = 1.0 / Double(max(1, dynamicFPS))
                        let now = ProcessInfo.processInfo.systemUptime
                        let needsReencode = (seq != lastEncodedSequence) || (cachedJPEG == nil) || (congestionLevel > lastEncodedCongestionLevel)

                        if !needsReencode {
                            let keepaliveInterval = congestionLevel > 0 ? 0.8 : 0.5
                            if now - lastSentAt < keepaliveInterval {
                                Thread.sleep(forTimeInterval: 0.025)
                                continue
                            }
                        } else {
                            let remaining = nextFrame - now
                            if remaining > 0 {
                                Thread.sleep(forTimeInterval: min(remaining, 0.008))
                                continue
                            }
                        }
                        guard active else { break }

                        var sendOutcome: YadeaConnection.WriteOutcome?
                        try autoreleasepool {
                            if needsReencode {
                                if let encodedData = try encodeYadeaJPEG(from: image, buffer: &reusableBuffer, congestionLevel: congestionLevel) {
                                    cachedJPEG = encodedData
                                    lastEncodedSequence = seq
                                    lastEncodedCongestionLevel = congestionLevel
                                }
                            }
                            guard let jpeg = cachedJPEG else { return }
                            let pacingFactor = 1.0 + Double(congestionLevel) * 0.5
                            let pacingDelay = UInt32(Double(yadeaQualityPreset.pacingDelayMicros) * pacingFactor)
                            sendOutcome = try conn.write(
                                jpeg,
                                pacingBatch: yadeaQualityPreset.pacingBatch,
                                pacingDelayMicros: pacingDelay
                            )
                        }

                        if let outcome = sendOutcome {
                            switch outcome {
                            case .congested:
                                cleanFrames = 0
                                consecutiveDrops += 1
                                if congestionLevel < 3 {
                                    congestionLevel += 1
                                    onLog("雅迪：检测到传输拥塞，自动下调压图档位（\(congestionLevel)）")
                                }
                                let cooldown = min(0.45, 0.12 * Double(consecutiveDrops))
                                let cooldownDeadline = ProcessInfo.processInfo.systemUptime + cooldown
                                while active && ProcessInfo.processInfo.systemUptime < cooldownDeadline {
                                    try conn.checkHealth()
                                    Thread.sleep(forTimeInterval: 0.03)
                                }
                                nextFrame = ProcessInfo.processInfo.systemUptime + dynamicInterval
                            case .sent:
                                let done = ProcessInfo.processInfo.systemUptime
                                lastSentAt = done
                                nextFrame = done + dynamicInterval
                                consecutiveDrops = 0
                                cleanFrames += 1
                                if congestionLevel > 0, cleanFrames >= 180 {
                                    congestionLevel -= 1
                                    cleanFrames = 0
                                    onLog("雅迪：链路恢复平稳，回升压图档位（\(congestionLevel)）")
                                }
                            }
                            report("正在投屏 · \(encodeWidth)×\(encodeHeight) · JPEG · \(dynamicFPS) FPS · \(yadeaQualityPreset.title)")
                        }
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
                    let isHardClosed: Bool
                    if case TailingError.closed? = (error as? TailingError) {
                        isHardClosed = true
                    } else {
                        isHardClosed = false
                    }
                    conn.close(sendStop: !isHardClosed, sendNavEnd: false)
                    guard active else { break }
                    guard yadeaAutoReconnect else {
                        onLog("\(profile.title)输出失败：\(error.localizedDescription)")
                        report("\(profile.title)连接失败：\(error.localizedDescription)")
                        break
                    }
                    reconnectAttempt += 1
                    let backoffTable: [Double] = [0.5, 1.0, 1.5, 2.0, 3.0]
                    let backoffSeconds = backoffTable[min(reconnectAttempt - 1, backoffTable.count - 1)]
                    let backoffLabel = backoffSeconds.truncatingRemainder(dividingBy: 1) == 0
                        ? String(Int(backoffSeconds))
                        : String(format: "%.1f", backoffSeconds)
                    onLog("雅迪连接中断（\(error.localizedDescription)），\(backoffLabel) 秒后自动重连（第 \(reconnectAttempt) 次）")
                    report("雅迪连接中断，\(backoffLabel)s 后自动重连（第 \(reconnectAttempt) 次）…")
                    let deadline = ProcessInfo.processInfo.systemUptime + backoffSeconds
                    while active && ProcessInfo.processInfo.systemUptime < deadline {
                        Thread.sleep(forTimeInterval: 0.05)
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
                    nil,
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
            let budgetScale: Double
            switch congestionLevel {
            case 0: budgetScale = 1.0
            case 1: budgetScale = 0.75
            case 2: budgetScale = 0.55
            default: budgetScale = 0.40
            }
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
            if congestionLevel >= 2,
               let lowData = yadeaCompositor.jpegRepresentation(
                   of: outputImage,
                   colorSpace: rgb,
                   options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.12]
               ),
               lowData.count <= YadeaProtocol.maximumJPEGBytes {
                return lowData
            }
            return fallbackData
        }

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, paused, needsKeyframe, epoch) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false, false, instrumentEpoch) }
                if pausedParameters != nil {
                    rejectedSourceCodec = false
                    return (false, true, false, instrumentEpoch)
                }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, false, request, instrumentEpoch)
                }
                guard !skipping || keyframe else { return (false, false, false, instrumentEpoch) }
                skipping = false
                rejectedSourceCodec = false
                queued += 1
                return (true, false, false, instrumentEpoch)
            }
            if paused {
                // A configuration record can arrive only once before the requested source IDR.
                // Inspect it on the serial input thread without retaining compressed pictures for later.
                guard data.count <= 8 * 1024 * 1024, let units = try? AnnexB.units(in: data) else { return }
                lock.withLock {
                    guard !cancelled, epoch == instrumentEpoch else { return }
                    for unit in units where VideoCodec.h264.parameterSet(unit) != nil {
                        guard unit.count <= Int(UInt16.max) else {
                            pausedParameters = VideoParameterSets(codec: .h264)
                            return
                        }
                        pausedParameters?.absorb(unit)
                    }
                }
                return
            }
            if needsKeyframe {
                // Once a reference picture is dropped, the old image is no longer
                // a valid substitute for the incoming sequence. The queue is bounded.
                if kove450RR != nil {
                    queue.async { [self] in
                        guard lock.withLock({ !cancelled && epoch == instrumentEpoch }) else { return }
                        waitingForIDR = true; discardKovePicture()
                    }
                }
                requestKeyframe()
            }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames && epoch == instrumentEpoch }) else { return }
                autoreleasepool { decode(data, keyframe: keyframe) }
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { waitingForIDR = true; discardKovePicture() }
                    } else { picture.append(unit) }
                }
                if waitingForIDR {
                    guard parameters.isComplete, keyframe, !picture.isEmpty else {
                        if kove450RR != nil { requestKeyframe() }
                        return
                    }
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
                lock.withLock { decoded = nil; decodeError = nil }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image { latest = image; latestSequence &+= 1 }
                else if kove450RR != nil, picture.contains(where: { (1...5).contains($0[0] & 31) }) {
                    // The decoder completed a picture AU without producing an image.
                    // Parameter-only or metadata-only units may legitimately do that.
                    throw ConfigurationError(CWL("解码器未输出当前画面"))
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                discardKovePicture()
                logCodecFailure("解码", error)
                requestKeyframe()
            }
        }

        private var shouquSQBitrate: Int?
        private var shouquSQLargestFrame = 0
        private var shouquSQNextFrameReport: TimeInterval?

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            guard profile.shouquVideoSize != nil else {
                return encodeFrame(image, at: now, forceKeyframe: forceKeyframe)
            }
            var forceIDR = forceKeyframe
            for _ in 0..<4 {
                guard let frame = encodeFrame(image, at: now, forceKeyframe: forceIDR) else { return nil }
                shouquSQLargestFrame = max(shouquSQLargestFrame, frame.data.count)
                if let deadline = shouquSQNextFrameReport {
                    if now >= deadline {
                        onLog("\(profile.title) H.264：最近窗口最大单元 \(shouquSQLargestFrame) 字节，目标码率 \(shouquSQBitrate ?? profile.width * profile.height * 3) bps")
                        shouquSQLargestFrame = 0
                        shouquSQNextFrameReport = now + 5
                    }
                } else {
                    shouquSQNextFrameReport = now + 5
                }
                if frame.data.count <= ShouquProtocol.maximumSQVideoBytes { return frame }

                // A rejected access unit may be a reference. Restart the encoder so
                // the next transmitted picture starts a new, self-contained GOP.
                encoder?.invalidate()
                encoder = nil
                let previous = shouquSQBitrate ?? profile.width * profile.height * 3
                let reduced = max(150_000, previous * 72 / 100)
                onLog("\(profile.title) H.264：单元 \(frame.data.count) 字节超限，目标码率 \(previous) → \(reduced) bps")
                guard reduced < previous else { return nil }
                shouquSQBitrate = reduced
                forceIDR = true
            }
            return nil
        }

        private func encodeFrame(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                              fps: profile == .kove650 ? 25 : profile.fps,
                                              bitrate: niu != nil ? 1_200_000 : shouquSQBitrate ?? (kove450RR != nil ? Kove450RRProtocol.encoderBitrate : profile.width * profile.height * 3),
                                              profileLevel: kove450RR != nil ? kVTProfileLevel_H264_Main_3_0 : kVTProfileLevel_H264_Baseline_AutoLevel) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                lock.withLock { encoded = nil }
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

        private func report(_ message: String, revision: UInt64? = nil) {
            let changed = lock.withLock {
                guard !cancelled, revision == nil || revision == pictureRevision,
                      message != status || revision != statusRevision else { return false }
                status = message; statusRevision = revision
                return true
            }
            guard changed else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lock.withLock({
                    !self.cancelled && self.status == message && self.statusRevision == revision &&
                        (revision == nil || revision == self.pictureRevision)
                }) else { return }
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
            erya?.close(); kove450RR?.close(); niu?.close(); yunmo?.close(); thinker?.close(); shouqu?.close()
            yadea?.close(sendStop: true)
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
            latestSequence = 0
        }
    }
}
