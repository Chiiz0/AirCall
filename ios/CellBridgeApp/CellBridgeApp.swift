import SwiftUI
import UIKit

public final class CellBridgeAppDelegate: NSObject, UIApplicationDelegate {
    public func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BridgeAppState.shared.bootstrap()
        #if DEBUG
        if ProcessInfo.processInfo.environment["AIRCALL_DIAGNOSE_QUALITY"] == "1" {
            DispatchQueue.global(qos: .utility).async { LocalBridgeStore.shared.printRecentQuality() }
        }
        // Compare the same relay receipt before/after reconnect without logging private data.
        if let id = ProcessInfo.processInfo.environment["AIRCALL_DIAGNOSE_SMS"], UUID(uuidString: id) != nil {
            for delay in [0, 4] {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(delay)) {
                    let store = LocalBridgeStore.shared
                    print("SMS check +\(delay)s inbound=\(store.inboundState(id)) unread=\(store.unreadInboundCount())")
                }
            }
        }
        #endif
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
    @Environment(\.scenePhase) private var scenePhase
    @State private var appState = BridgeAppState.shared

    public init() {}

    public var body: some Scene {
        WindowGroup {
            RootTabView(state: appState)
                .onOpenURL { url in
                    appState.handlePairingDeepLink(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        ContactResolver.shared.requestAccessAndReload {
                            Task { @MainActor in
                                appState.notifyContactsReloaded()
                            }
                        }
                        if !appState.isDemoMode {
                            appState.reloadMessagesFromSQLite()
                            APNsPushManager.shared.removeDeliveredSMS()
                            appState.reloadCallsFromSQLite()
                            appState.wsClient.ensureConnectedNow()
                        }
                    }
                }
        }
    }
}
