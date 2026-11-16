import SwiftUI
import UIKit

public final class CellBridgeAppDelegate: NSObject, UIApplicationDelegate {
    public func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BridgeAppState.shared.bootstrap()
        return true
    }

    public func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        APNsPushManager.shared.didRegisterForRemoteNotifications(deviceToken: deviceToken)
    }
}

@main
public struct CellBridgeApp: App {
    @UIApplicationDelegateAdaptor(CellBridgeAppDelegate.self) private var appDelegate
    @State private var appState = BridgeAppState.shared

    public init() {}

    public var body: some Scene {
        WindowGroup {
            RootTabView(state: appState)
        }
    }
}
