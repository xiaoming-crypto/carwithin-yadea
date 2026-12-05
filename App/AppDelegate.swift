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
        if let url = connectionOptions.urlContexts.first?.url { controller.handleProjectionURL(url) }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { receiverController?.handleProjectionURL(url) }
    }
}
