import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "BLUR", sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let launcher = Launcher()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.backgroundColor = .black
        window.rootViewController = launcher
        self.window = window
        window.makeKeyAndVisible()
    }


    func sceneDidBecomeActive(_ scene: UIScene) { launcher.activate() }
    func sceneWillResignActive(_ scene: UIScene) { launcher.deactivate() }
    func sceneDidDisconnect(_ scene: UIScene) { launcher.stop() }
}
