import UIKit
import SwiftUI

@objc class AppDelegate: UIResponder, UIApplicationDelegate {
        
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? ) -> Bool {
        // Guest background downloads route back to their guest
        // from here (2.0.0.10).
        BackgroundSessionRouter.shared.install()
        application.shortcutItems = nil
        UserDefaults.standard.removeObject(forKey: "LCNeedToAcquireJIT")
        
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            // Fix launching app if user opens JIT waiting dialog and kills the app. Won't trigger normally.
            if DataManager.shared.model.isJITModalOpen && !UserDefaults.standard.bool(forKey: "LCKeepSelectedWhenQuit"){
                UserDefaults.standard.removeObject(forKey: "selected")
                UserDefaults.standard.removeObject(forKey: "selectedContainer")
            }
        }
        
        // Sign modules copied in manually (Files app) since the
        // last run, off the launch path.
        Task {
            await LCUtils.autoSignScanTweaks(reason: "launch")
            // Point-of-use signing for the two modules
            // LiveProcess guests load, past the scan's
            // attempt cap (2.0.0.21); then the warm-up
            // helper loads a module the appex accepts.
            await LCUtils.ensureLiveProcessModulesSigned()
            // DDI files only (2.0.0.50): the tunnel
            // warm-up waits for its first use, so a
            // cold start that opens no JIT guest
            // never raises the Local Network prompt.
            ZCJITModule.prefetchDDI()
        }

        // allow new scene pop up as a new fullscreen window
        method_exchangeImplementations(
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.requestSceneSessionActivation(_ :userActivity:options:errorHandler:)))!,
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.hook_requestSceneSessionActivation(_:userActivity:options:errorHandler:)))!)

        // remove symbol caches if user upgraded iOS
        if let lastIOSBuildVersion = LCUtils.appGroupUserDefault.string(forKey: "LCLastIOSBuildVersion"),
           let currentVersion = UIDevice.current.buildVersion,
           lastIOSBuildVersion == currentVersion {
            
        } else {
            LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
            LCUtils.appGroupUserDefault.setValue(UIDevice.current.buildVersion, forKey: "LCLastIOSBuildVersion")
        }
        
        return true
    }
    
    /// 屏幕锁定 (2.0.0.114): the desktop is upright
    /// portrait while the master switch is on, an app
    /// in front follows the system unless it is picked
    /// to stay portrait. The root is SwiftUI's hosting
    /// controller, so the mask is answered here, for
    /// every window, by the window in front.
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ScreenOrientationLock.supportedOrientations
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        BackgroundSessionRouter.shared.handleEvents(sessionID: identifier, completionHandler: completionHandler)
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    
}

class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject { // Make SceneDelegate conform ObservableObject
    var window: UIWindow?
    /// Which way the scene shows its interface, which an iPad's Home button
    /// follows: see HomeButtonEdge.
    @Published private(set) var interfaceOrientation = UIInterfaceOrientation.portrait
    private var geometryObservation: NSKeyValueObservation?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        self.window = (scene as? UIWindowScene)?.keyWindow
        // Native launch (2.0.0.50): the launch
        // storyboard keeps its icon, so iOS plays
        // its own launch zoom; there is no in-app
        // animation layer. The window wears the
        // storyboard's field colour, so the desktop's
        // first frame replaces the launch screen
        // without a colour cut.
        self.window?.backgroundColor = UIColor(named: "ZCLaunchBackground")
            ?? (self.window?.traitCollection.userInterfaceStyle == .dark
                ? .black
                : UIColor(red: 0.902, green: 0.294, blue: 0.682, alpha: 1))
        // Turning an iPad all the way round leaves the window's size as it
        // was, so its geometry tells which way it now shows.
        geometryObservation = (scene as? UIWindowScene)?.observe(\.effectiveGeometry, options: [.initial, .new]) { [weak self] scene, _ in
            let orientation = scene.effectiveGeometry.interfaceOrientation
            DispatchQueue.main.async {
                if self?.interfaceOrientation != orientation {
                    self?.interfaceOrientation = orientation
                }
            }
        }
    }

    func sceneWillResignActive(_ scene: UIScene) {
        // Arm snapshot-ignore as soon as any scene
        // resigns active (2.0.0.134, Jonny: 冷启动
        // 偶尔蹦快照，最后一次 app 界面/快捷栏):
        // sceneDidEnterBackground alone misses kills
        // from the foreground (update install, crash,
        // jetsam) and guest-scene-front backgrounding,
        // so iOS replayed the last guest/quick-bar
        // snapshot on cold start, occasionally.
        UIApplication.shared.ignoreSnapshotOnNextApplicationLaunch()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        // Re-arm on every activation too, so a
        // foreground kill after this point still
        // cold-starts on the launch screen.
        UIApplication.shared.ignoreSnapshotOnNextApplicationLaunch()
        // 屏幕常亮 follows the window in front (2.0.0.58):
        // back on the desktop, the screen sleeps again.
        // 屏幕锁定 re-decides with it (2.0.0.114): back
        // from a classic guest, the desktop turns
        // upright again.
        KeepScreenAwake.refresh()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        // Cold start must land on the desktop
        // (2.0.0.120, Jonny: 冷启动偶现设置残留
        // 界面): if the app is killed while
        // Settings/a guest covers the screen, iOS
        // would replay that snapshot on next
        // launch. Ignore it; launch screen shows.
        UIApplication.shared.ignoreSnapshotOnNextApplicationLaunch()
    }

}


@objc extension UIApplication {
    
    func hook_requestSceneSessionActivation(
        _ sceneSession: UISceneSession?,
        userActivity: NSUserActivity?,
        options: UIScene.ActivationRequestOptions?,
        errorHandler: ((any Error) -> Void)? = nil
    ) {
        // Full screen when the window in front is. With several scenes no
        // window may be key, such as while a restored app window reopens the
        // main one at launch, and then the options go through as they are.
        let scenes = connectedScenes.compactMap { $0 as? UIWindowScene }
        let frontScene = scenes.first { $0.activationState == .foregroundActive && $0.keyWindow != nil }
            ?? scenes.first { $0.keyWindow != nil }
        var newOptions = options
        if let frontScene, let frontWindow = frontScene.keyWindow {
            let fullScreenOptions = options ?? UIScene.ActivationRequestOptions()
            fullScreenOptions._setRequestFullscreen(frontWindow.bounds == frontScene.screen.bounds)
            newOptions = fullScreenOptions
        }
        self.hook_requestSceneSessionActivation(sceneSession, userActivity: userActivity, options: newOptions, errorHandler: errorHandler)
    }
    
}
