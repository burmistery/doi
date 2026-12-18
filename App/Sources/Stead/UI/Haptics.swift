import SwiftUI
import UIKit

// Тактильная отдача (настройка «Тактильная отдача» в «Профиле»).
// Читает @AppStorage-ключ «stead.haptics» (по умолчанию включена) и
// коротко откликается системным UIImpactFeedbackGenerator.

enum Haptics {
    @MainActor static func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    @MainActor static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}
