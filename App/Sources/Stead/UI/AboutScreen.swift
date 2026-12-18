import SwiftUI
import SteadCore

/// Экран «О программе» (макет `s-about`): название и версия, строки Docker и
/// гостевой системы, товарные знаки. Локальный API в интерфейсе не показываем.
struct AboutScreen: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(SteadConfig.App.displayName)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(SteadColors.label)
                    Text("Версия \(AppInfo.version)")
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .steadCard()
                .padding(.top, 12)

                VStack(spacing: 0) {
                    KeyValueRow(key: "Docker", value: "Docker Engine 27")
                    ListDivider()
                    KeyValueRow(key: "Гостевая система", value: AppInfo.guestOS)
                    ListDivider()
                    KeyValueRow(key: "Версия программы", value: AppInfo.version)
                    ListDivider()
                    KeyValueRow(key: "Устройство", value: "iPhone")
                }
                .steadCard()
                .padding(.top, 12)

                Text("Stead запускает контейнеры в локальной виртуальной машине на устройстве. Docker Engine и Docker — товарные знаки Docker, Inc.")
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 24)
        }
        .background(SteadColors.bg)
        .navigationTitle("О программе")
        .navigationBarTitleDisplayMode(.inline)
    }
}
