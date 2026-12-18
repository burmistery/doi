import SwiftUI
import UIKit

@main
struct SteadApp: App {
    @StateObject private var controller = EngineController()
    @State private var launched = false
    @State private var autoStartPending = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
                .onAppear {
                    guard !launched else { return }
                    launched = true
                    controller.startOnAppear()
                    // Как в макете: при открытии Stead Docker запускается сразу
                    // (экран «Запускаю Docker»), чтобы не искать кнопку в меню.
                    if controller.status.phase == .idle {
                        autoStartPending = true
                        controller.toggleVM()
                    }
                }
                .onChange(of: controller.status.phase) { _, phase in
                    // Первый холодный запуск готовит снимок и оставляет ВМ
                    // на паузе — продолжаем включение, чтобы Docker заработал.
                    guard autoStartPending else { return }
                    if phase == .ready || phase == .failed {
                        autoStartPending = false
                    } else if phase == .idle {
                        controller.toggleVM()
                    }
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
