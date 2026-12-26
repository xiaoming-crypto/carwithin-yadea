import AVFoundation
import CoreLocation
import MediaPlayer
import UIKit

@MainActor
final class SpeedVolumeController: NSObject, CLLocationManagerDelegate {
    private enum Keys {
        static let enabled = "speedVolume.enabled"
        static let lowSpeedKmh = "speedVolume.lowSpeedKmh"
        static let lowVolumePercent = "speedVolume.lowVolumePercent"
        static let highVolumePercent = "speedVolume.highVolumePercent"
    }

    static let lowSpeedOptions: [Int] = [5, 10, 15, 20]
    static let lowVolumeOptions: [Int] = [10, 15, 20, 25, 30, 40]
    static let highVolumeOptions: [Int] = [50, 60, 70, 80, 90, 100]

    var onLog: ((String) -> Void)?
    var onVolumeWillChange: ((Float) -> Void)?
    var onStatusChanged: (() -> Void)?

    private let defaults = UserDefaults.standard
    private let audio = AVAudioSession.sharedInstance()
    private let locationManager = CLLocationManager()
    private var engine = SpeedVolumeEngine()
    private var active = false
    private var wantsActive = false
    private weak var volumeHost: UIView?
    private var volumeView: MPVolumeView?
    private var pendingVerifyID = UUID()
    private var rampGeneration = UUID()
    private var lastAppliedRouteUID: String?
    private var pendingDeferredAction: SpeedVolumeAction?
    private var lastSampleUptime: TimeInterval = 0
    private var lastStatusNotifyAt: TimeInterval = 0
    private var lastReportedSpeedInt: Int?
    private var loggedMissingPermission = false

    override init() {
        super.init()
        locationManager.delegate = self
    }

    var settings: SpeedVolumeSettings {
        get {
            let enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
            let lowSpeed = defaults.object(forKey: Keys.lowSpeedKmh) as? Int ?? 10
            let lowVolume = defaults.object(forKey: Keys.lowVolumePercent) as? Int ?? 20
            let highVolume = defaults.object(forKey: Keys.highVolumePercent) as? Int ?? 70
            return SpeedVolumeSettings(
                enabled: enabled,
                lowSpeedKmh: Double(lowSpeed),
                lowVolumePercent: lowVolume,
                highVolumePercent: highVolume
            )
        }
        set {
            defaults.set(newValue.enabled, forKey: Keys.enabled)
            defaults.set(Int(newValue.lowSpeedKmh.rounded()), forKey: Keys.lowSpeedKmh)
            defaults.set(newValue.lowVolumePercent, forKey: Keys.lowVolumePercent)
            defaults.set(newValue.highVolumePercent, forKey: Keys.highVolumePercent)
        }
    }

    var authorizationStatus: CLAuthorizationStatus {
        locationManager.authorizationStatus
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    var shortBadge: String {
        let current = settings
        guard current.enabled else { return CWL("自动音量 关") }
        if active, let kmh = engine.smoothedSpeedKmh {
            let target = engine.band == .low ? current.lowVolumePercent : (engine.band == .high ? current.highVolumePercent : nil)
            if let target {
                return "\(Int(kmh.rounded())) km/h → \(target)%"
            }
            return "\(Int(kmh.rounded())) km/h"
        }
        return CWL("自动音量 ≤{1}→{2}%/{3}%", [String(Int(current.lowSpeedKmh)), String(current.lowVolumePercent), String(current.highVolumePercent)])
    }

    var statusSummary: String {
        let current = settings
        guard current.enabled else { return CWL("已关闭") }
        guard isAuthorized else {
            return authorizationStatus == .notDetermined
                ? CWL("未授予地理定位权限（开启后自动请求）")
                : CWL("定位权限被拒绝，请在系统设置中开启")
        }
        guard active else {
            return CWL("待机（投屏启动后生效：≤{1} km/h → {2}%，回升 → {3}%）", [
                String(Int(current.lowSpeedKmh)),
                String(current.lowVolumePercent),
                String(current.highVolumePercent)
            ])
        }
        if let kmh = engine.smoothedSpeedKmh {
            let speedText = "\(Int(kmh.rounded())) km/h"
            switch engine.band {
            case .low:
                return CWL("低速 {1}（目标音量 {2}%）", [speedText, String(current.lowVolumePercent)])
            case .high:
                return CWL("骑行 {1}（目标音量 {2}%）", [speedText, String(current.highVolumePercent)])
            case .unknown:
                return CWL("运行中：{1}（检测中）", [speedText])
            }
        }
        return CWL("运行中，等待有效 GPS 车速…")
    }

    func requestPermissionIfNeeded() {
        switch authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        default:
            break
        }
    }

    func requestAlwaysAuthorization() {
        locationManager.requestAlwaysAuthorization()
    }

    func start(host: UIView) {
        let current = settings
        guard current.enabled else {
            stop()
            return
        }
        wantsActive = true
        volumeHost = host
        ensureVolumeView(on: host)
        configureLocationManager()

        guard isAuthorized else {
            if authorizationStatus == .notDetermined, UIApplication.shared.applicationState == .active {
                locationManager.requestWhenInUseAuthorization()
            }
            if !loggedMissingPermission {
                loggedMissingPermission = true
                onLog?(CWL("按车速自动调音量：等待地理定位权限，请在设置 → 声音中允许定位"))
            }
            onStatusChanged?()
            return
        }

        beginLocationUpdates(settings: current)
    }

    func stop() {
        let wasActive = active
        wantsActive = false
        active = false
        loggedMissingPermission = false
        pendingVerifyID = UUID()
        rampGeneration = UUID()
        lastAppliedRouteUID = nil
        pendingDeferredAction = nil
        lastSampleUptime = 0
        lastReportedSpeedInt = nil
        lastStatusNotifyAt = 0
        engine.reset()
        locationManager.stopUpdatingLocation()
        volumeView?.removeFromSuperview()
        volumeView = nil
        volumeHost = nil
        if wasActive {
            onLog?(CWL("按车速自动调音量已停止"))
        }
        onStatusChanged?()
    }

    func reapplyAfterSettingsChange(running: Bool, host: UIView) {
        engine.reset()
        reapplyReset()
        lastReportedSpeedInt = nil
        if running && settings.enabled {
            if active {
                let current = settings
                onLog?(CWL("按车速自动调音量规则已更新：≤{1} km/h → {2}%，≥{3} km/h → {4}%", [
                    String(Int(current.lowSpeedKmh)),
                    String(current.lowVolumePercent),
                    String(Int(current.highSpeedKmh)),
                    String(current.highVolumePercent)
                ]))
                onStatusChanged?()
            } else {
                start(host: host)
            }
        } else {
            stop()
        }
    }

    private func beginLocationUpdates(settings current: SpeedVolumeSettings) {
        guard !active else { return }
        active = true
        loggedMissingPermission = false
        engine.reset()
        rampGeneration = UUID()
        pendingDeferredAction = nil
        lastSampleUptime = 0
        lastReportedSpeedInt = nil
        locationManager.startUpdatingLocation()
        onLog?(CWL("按车速自动调音量已开启：≤{1} km/h → {2}%，≥{3} km/h → {4}%", [
            String(Int(current.lowSpeedKmh)),
            String(current.lowVolumePercent),
            String(Int(current.highSpeedKmh)),
            String(current.highVolumePercent)
        ]))
        onStatusChanged?()
    }

    private func configureLocationManager() {
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        #if os(iOS) && !targetEnvironment(macCatalyst)
        locationManager.activityType = .automotiveNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        if modes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
        }
        #endif
    }

    private func ensureVolumeView(on host: UIView) {
        if let existing = volumeView, existing.superview === host { return }
        volumeView?.removeFromSuperview()
        let view = MPVolumeView(frame: CGRect(x: -300, y: -300, width: 120, height: 30))
        view.showsRouteButton = false
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        host.addSubview(view)
        volumeView = view
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            self?.handleAuthorizationChanged()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            self?.handleLocations(locations)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self, self.active else { return }
            self.onLog?(CWL("车速定位读取异常：{1}", [message]))
        }
    }

    private func handleAuthorizationChanged() {
        if wantsActive, settings.enabled, isAuthorized, !active {
            if let host = volumeHost { ensureVolumeView(on: host) }
            configureLocationManager()
            beginLocationUpdates(settings: settings)
        } else {
            onStatusChanged?()
        }
    }

    private func reapplyReset() {
        rampGeneration = UUID()
        pendingDeferredAction = nil
        lastSampleUptime = 0
    }

    private var isVoiceCallOrHFPActive: Bool {
        audio.category == .playAndRecord
            || audio.mode == .voiceChat
            || audio.currentRoute.outputs.contains { $0.portType == .bluetoothHFP }
    }

    func handleAudioRouteChanged() {
        guard active, settings.enabled, !isVoiceCallOrHFPActive else { return }
        if let deferred = pendingDeferredAction {
            pendingDeferredAction = nil
            applyVolume(deferred, settings: settings)
            return
        }
        guard engine.band != .unknown else { return }
        let currentUID = audio.currentRoute.outputs.first?.uid
        guard let currentUID, currentUID != lastAppliedRouteUID else { return }
        let current = settings
        let targetVolume = engine.band == .low ? current.lowVolume : current.highVolume
        let targetPercent = engine.band == .low ? current.lowVolumePercent : current.highVolumePercent
        let speedKmh = engine.smoothedSpeedKmh ?? 0
        let action = SpeedVolumeAction(
            band: engine.band,
            targetVolume: targetVolume,
            targetPercent: targetPercent,
            speedKmh: speedKmh
        )
        onLog?(CWL("声音路由切换，已同步当前车速目标音量 {1}%", [String(targetPercent)]))
        applyVolume(action, settings: current)
    }

    private func handleLocations(_ locations: [CLLocation]) {
        guard active else { return }
        let current = settings
        guard current.enabled else {
            stop()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let nowDate = Date()
        var triggeredAction: SpeedVolumeAction?
        let previousSpeedMissing = engine.smoothedSpeedKmh == nil

        for location in locations {
            let age = max(0, nowDate.timeIntervalSince(location.timestamp))
            let candidateUptime = now - age
            let sampleNow = max(lastSampleUptime, candidateUptime)
            lastSampleUptime = sampleNow
            if let action = engine.ingest(
                speedMetersPerSecond: location.speed,
                speedAccuracy: location.speedAccuracy,
                horizontalAccuracy: location.horizontalAccuracy,
                sampleAgeSeconds: age,
                now: sampleNow,
                settings: current
            ) {
                triggeredAction = action
            }
        }

        if let action = triggeredAction {
            applyVolume(action, settings: current)
            lastReportedSpeedInt = Int(action.speedKmh.rounded())
            lastStatusNotifyAt = now
            onStatusChanged?()
            return
        }

        if let kmh = engine.smoothedSpeedKmh {
            let speedInt = Int(kmh.rounded())
            if previousSpeedMissing || (speedInt != lastReportedSpeedInt && (now - lastStatusNotifyAt) >= 1.5) {
                lastReportedSpeedInt = speedInt
                lastStatusNotifyAt = now
                onStatusChanged?()
            }
        }
    }

    private func applyVolume(_ action: SpeedVolumeAction, settings current: SpeedVolumeSettings) {
        if isVoiceCallOrHFPActive {
            pendingDeferredAction = action
            onLog?(CWL("通话/语音路由进行中，已延后调整媒体音量至 {1}%", [String(action.targetPercent)]))
            return
        }
        pendingDeferredAction = nil
        lastAppliedRouteUID = audio.currentRoute.outputs.first?.uid

        let target = action.targetVolume
        let startVolume = audio.outputVolume
        let generation = UUID()
        rampGeneration = generation
        let writeID = UUID()
        pendingVerifyID = writeID

        let speedText = "\(Int(action.speedKmh.rounded())) km/h"
        if action.band == .low {
            onLog?(CWL("车速 {1}（≤ {2} km/h），媒体音量已自动调至 {3}%", [
                speedText, String(Int(current.lowSpeedKmh)), String(action.targetPercent)
            ]))
        } else {
            onLog?(CWL("车速 {1}（≥ {2} km/h），媒体音量已自动调至 {3}%", [
                speedText, String(Int(current.highSpeedKmh)), String(action.targetPercent)
            ]))
        }

        let delta = target - startVolume
        let steps: [Float]
        if abs(delta) >= 0.18 {
            steps = [startVolume + delta * 0.35, startVolume + delta * 0.70, target]
        } else {
            steps = [target]
        }

        for (index, rawStep) in steps.enumerated() {
            let step = min(max(rawStep, 0), 1)
            let isFinal = index == steps.count - 1
            let delay = TimeInterval(index) * 0.11
            let execute = { [weak self] in
                guard let self, self.active, self.rampGeneration == generation, !self.isVoiceCallOrHFPActive else { return }
                self.onVolumeWillChange?(step)
                let appliedDirect = tds_set_system_volume(step)
                if !appliedDirect {
                    self.writeThroughVolumeView(step)
                }
                if isFinal {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                        guard let self, self.active, self.pendingVerifyID == writeID, !self.isVoiceCallOrHFPActive else { return }
                        if abs(self.audio.outputVolume - target) >= 0.035 {
                            self.writeThroughVolumeView(target)
                        }
                    }
                }
            }
            if delay == 0 {
                execute()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: execute)
            }
        }
    }

    private func writeThroughVolumeView(_ target: Float) {
        guard let volumeView, let slider = findSlider(in: volumeView) else { return }
        slider.setValue(target, animated: false)
        slider.sendActions(for: .touchUpInside)
    }

    private func findSlider(in view: UIView) -> UISlider? {
        (view as? UISlider) ?? view.subviews.lazy.compactMap { self.findSlider(in: $0) }.first
    }
}
