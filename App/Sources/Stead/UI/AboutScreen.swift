import SwiftUI
import SteadCore

/// Экран «О программе» (макет 5.23, подвал): версия и технические строки ядра.
struct AboutScreen: View {
    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                GlyphTile(glyph: .box, tint: .blue, size: .lg)
                    .padding(.top, 20)
                Text(SteadConfig.App.displayName)
                    .font(SteadFont.title)
                    .foregroundStyle(SteadColors.label)
                    .padding(.top, 12)
                Text("Версия \(version)")
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .padding(.top, 4)

                VStack(spacing: 0) {
                    KeyValueRow(key: "Ядро", value: "Docker Engine 27")
                    ListDivider()
                    KeyValueRow(key: "Гостевая система", value: "Alpine Linux 3.20")
                    ListDivider()
                    KeyValueRow(key: "Локальный API ядра", value: "127.0.0.1:\(SteadConfig.Ports.hostDocker)", mono: true)
                }
                .steadCard()
                .padding(.top, 24)

                Text("Приложения работают на этом iPhone: виртуальная машина с Docker поднимается локально, без внешнего сервера.")
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .multilineTextAlignment(.center)
                    .padding(.top, 16)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
        }
        .background(SteadColors.bg.opacity(0.001))
        .navigationTitle("О программе")
        .navigationBarTitleDisplayMode(.inline)
    }
}
