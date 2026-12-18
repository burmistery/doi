import SwiftUI
import UIKit

// Тактильная отдача (настройка «Тактильная отдача» в «Профиле»).
// Читает @AppStorage-ключ «stead.haptics» (по умолчанию включена) и
// коротко откликается системным UIImpactFeedbackGenerator.

enum Haptics {
    static var isEnabled: Bool {
        if UserDefaults.standard.object(forKey: "stead.haptics") == nil { return true }
        return UserDefaults.standard.bool(forKey: "stead.haptics")
    }

    @MainActor static func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        guard isEnabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    @MainActor static func success() {
        guard isEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}
