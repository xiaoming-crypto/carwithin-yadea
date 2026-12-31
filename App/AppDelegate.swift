import UIKit
#if !targetEnvironment(macCatalyst)
import AppIntents

@available(iOS 16.0, *)
struct OpenCarWithinIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 CarWithin"
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        // Shortcuts brings the app forward. Projection follows its own settings.
        .result()
    }
}

@available(iOS 17.0, *)
struct StartCarWithinProjectionIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "启动 CarWithin 投屏"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        await AppDelegate.runBackgroundProjectionCommand("start")
        return .result()
    }
}

@available(iOS 16.0, *)
struct StopCarWithinProjectionIntent: AppIntent {
    static let title: LocalizedStringResource = "停止 CarWithin 投屏"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        await AppDelegate.runBackgroundProjectionCommand("stop")
        return .result()
    }
}

@available(iOS 16.0, *)
struct StartLocalCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "启动本机 CarPlay"
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.routeProjection(.start)
        return .result()
    }
}

@available(iOS 16.0, *)
struct StopCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "停止 CarPlay"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.routeProjection(.stop)
        return .result()
    }
}

@available(iOS 16.0, *)
struct ToggleHandlebarVolumeModeIntent: AppIntent {
    static let title: LocalizedStringResource = "切换音量键模式"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = AppDelegate.runVolumeModeCommand(.toggle)
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

@available(iOS 16.0, *)
struct SetCarPlayVolumeControlModeIntent: AppIntent {
    static let title: LocalizedStringResource = "切到 CarPlay 按键模式"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = AppDelegate.runVolumeModeCommand(.carPlayControl)
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

@available(iOS 16.0, *)
struct SetNativeVolumeModeIntent: AppIntent {
    static let title: LocalizedStringResource = "切到原车调音量模式"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = AppDelegate.runVolumeModeCommand(.nativeVolume)
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

@available(iOS 16.0, *)
struct CarWithinShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartLocalCarPlayIntent(), phrases: [
            "\(.applicationName) 启动本机 CarPlay"
        ], shortTitle: "启动本机 CarPlay", systemImageName: "play.fill")
        AppShortcut(intent: StopCarPlayIntent(), phrases: [
            "\(.applicationName) 停止 CarPlay"
        ], shortTitle: "停止 CarPlay", systemImageName: "stop.fill")
        AppShortcut(intent: ToggleHandlebarVolumeModeIntent(), phrases: [
            "\(.applicationName) 切换音量键模式"
        ], shortTitle: "切换音量键模式", systemImageName: "speaker.wave.2.circle")
    }
}
#endif

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    static let projectionCommandNotification = Notification.Name("CarWithin.ProjectionCommand")
    @MainActor static var pendingIntentCommand: String?
    @MainActor static var sharedReceiverController: ReceiverViewController?
    @MainActor private static var intentBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    @MainActor
    static func ensureReceiverController() -> ReceiverViewController {
        if let existing = sharedReceiverController {
            return existing
        }
        let controller = ReceiverViewController()
        controller.loadViewIfNeeded()
        sharedReceiverController = controller
        return controller
    }

    @MainActor
    private static func beginIntentBackgroundTask() {
        endIntentBackgroundTask()
        intentBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "CarWithin.IntentStart") {
            Task { @MainActor in
                endIntentBackgroundTask()
            }
        }
    }

    @MainActor
    private static func endIntentBackgroundTask() {
        guard intentBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(intentBackgroundTask)
        intentBackgroundTask = .invalid
    }

    @MainActor
    static func runBackgroundProjectionCommand(_ command: String) async {
        if command == "stop" {
            sharedReceiverController?.handleBackgroundProjectionCommand("stop")
            return
        }
        guard command == "start" else { return }
        let controller = ensureReceiverController()
        beginIntentBackgroundTask()
        defer { endIntentBackgroundTask() }
        controller.handleBackgroundProjectionCommand("start")
        if UIApplication.shared.applicationState != .active {
            for step in 0..<50 {
                if !controller.isProjectionRunningOrWaiting { break }
                if step > 0 && step % 5 == 0 {
                    controller.retryBackgroundKeepAliveIfNeeded()
                }
                if controller.isBackgroundProjectionEstablished { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    @MainActor
    static func runVolumeModeCommand(_ command: ReceiverViewController.VolumeModeCommand) -> String {
        ensureReceiverController().handleVolumeModeCommand(command, source: CWL("快捷指令"))
    }

    @MainActor
    static func dispatchProjectionCommand(_ command: String) {
        pendingIntentCommand = command
        NotificationCenter.default.post(
            name: projectionCommandNotification,
            object: nil,
            userInfo: ["command": command]
        )
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var receiverController: ReceiverViewController?
    private static var pendingProjection: ReceiverViewController.ProjectionCommand?

    static func routeProjection(_ command: ReceiverViewController.ProjectionCommand) {
        // An intent can execute while Shortcuts is bringing the single main scene forward.
        let receiver = UIApplication.shared.connectedScenes.compactMap {
            ($0.delegate as? SceneDelegate)?.receiverController
        }.first
        if let receiver {
            receiver.handleProjectionCommand(command)
        } else {
            // A background stop with no scene cancels a queued start; never replay it on a later launch.
            pendingProjection = command == .start ? .start : nil
        }
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = AppDelegate.ensureReceiverController()
        receiverController = controller
        let rootController: UIViewController
        if let existing = controller.navigationController {
            rootController = existing
        } else {
            let navigation = UINavigationController(rootViewController: controller)
            let appearance = UINavigationBarAppearance()
            appearance.configureWithDefaultBackground()
            appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
            navigation.navigationBar.standardAppearance = appearance
            navigation.navigationBar.scrollEdgeAppearance = appearance
            navigation.navigationBar.tintColor = .systemBlue
            rootController = navigation
        }
        window.rootViewController = rootController
        window.makeKeyAndVisible()
        self.window = window
        if let command = Self.pendingProjection {
            Self.pendingProjection = nil
            controller.handleProjectionCommand(command)
        }
        if let url = connectionOptions.urlContexts.first?.url { controller.handleProjectionURL(url) }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { receiverController?.handleProjectionURL(url) }
    }
}
