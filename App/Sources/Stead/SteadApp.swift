import SwiftUI
import UIKit

@main
struct SteadApp: App {
    @StateObject private var controller = EngineController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
                .preferredColorScheme(.dark)
                .onAppear { controller.startOnAppear() }
                .onChange(of: controller.keepsScreenAwake, initial: true) { _, awake in
                    UIApplication.shared.isIdleTimerDisabled = awake
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                controller.enterBackground()
            case .active:
                controller.enterForeground()
            default:
                break
            }
        }
    }
}
