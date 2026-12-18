import SwiftUI
import UIKit

@main
struct SteadApp: App {
    @StateObject private var controller = EngineController()
    @State private var launched = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
                .onAppear {
                    guard !launched else { return }
                    launched = true
                    controller.startOnAppear()
                    // Если золотого снапшота ещё нет — снимаем его в фоне
                    // и сразу выключаем ВМ. Docker при входе не запускается:
                    // ядро стартует только по кнопке или при запуске контейнера.
                    controller.prepareGoldenInBackgroundIfNeeded()
                }
                .onChange(of: controller.keepsScreenAwake, initial: true) { _, awake in
                    UIApplication.shared.isIdleTimerDisabled = awake
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    controller.memoryWarning()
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
