import SwiftUI
import UIKit

// Экран «Иконка приложения» (макет `s-appicon`, требования §1.17):
// смена иконки нативно через UIApplication.setAlternateIconName.
// Варианты: основная (nil) и первая версия знака (SteadFirst) — PNG в
// App/Resources и CFBundleAlternateIcons в Info.plist.

struct AppIconOption: Identifiable, Equatable {
    let id: String
    let alternateName: String?
    let title: String
    let previewBase: String
    var requiresFirstEdition: Bool = false

    static let all: [AppIconOption] = [
        AppIconOption(id: "standard", alternateName: nil, title: "Основная", previewBase: "AppIcon60x60"),
        AppIconOption(id: "first", alternateName: "SteadFirst", title: "первая версия", previewBase: "SteadFirst60x60", requiresFirstEdition: true),
    ]

    static func image(base: String) -> UIImage? {
        if let image = UIImage(named: base) { return image }
        if let image = UIImage(named: base + "@3x") { return image }
        if let image = UIImage(named: base + "@2x") { return image }
        return nil
    }

    @MainActor static var supportsAlternateIcons: Bool {
        UIApplication.shared.supportsAlternateIcons
    }

    @MainActor static var currentAlternateName: String? {
        UIApplication.shared.alternateIconName
    }

    static func option(forAlternate name: String?) -> AppIconOption {
        all.first(where: { $0.alternateName == name }) ?? all[0]
    }
}

struct AppIconScreen: View {
    @EnvironmentObject private var controller: EngineController
    @State private var selectedID: String = AppIconOption.option(forAlternate: AppIconOption.currentAlternateName).id
    @State private var errorText: String?
    @State private var busy = false

    private var options: [AppIconOption] {
        AppIconOption.all.filter { !$0.requiresFirstEdition || controller.hasFirstVersion }
    }

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        ZStack {
            SteadBackground()
            ScrollView {
                VStack(spacing: 16) {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(options) { option in
                            Button {
                                select(option)
                            } label: {
                                iconCell(option)
                            }
                            .buttonStyle(.plain)
                            .disabled(busy)
                        }
                    }
                    if let errorText {
                        Text(errorText)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Иконка приложения")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            selectedID = AppIconOption.option(forAlternate: AppIconOption.currentAlternateName).id
        }
    }

    private func iconCell(_ option: AppIconOption) -> some View {
        VStack(spacing: 9) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let image = AppIconOption.image(base: option.previewBase) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        IconFallbackGlyph()
                    }
                }
                .frame(width: 92, height: 92)
                .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                        .strokeBorder(selectedID == option.id ? SteadColors.blue : Color.white.opacity(0.12), lineWidth: selectedID == option.id ? 2.5 : 1)
                )
                .frame(maxWidth: .infinity)
                if selectedID == option.id {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.white, SteadColors.blue)
                        .offset(x: -42, y: 4)
                }
            }
            Text(option.title)
                .font(.system(size: 13.5, weight: selectedID == option.id ? .semibold : .regular))
                .foregroundStyle(selectedID == option.id ? SteadColors.label : SteadColors.label2)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .steadCard()
    }

    private func select(_ option: AppIconOption) {
        guard selectedID != option.id, !busy else { return }
        guard AppIconOption.supportsAlternateIcons else {
            errorText = "Смена иконки недоступна в этой сборке."
            return
        }
        busy = true
        errorText = nil
        Haptics.tap()
        let previous = selectedID
        selectedID = option.id
        UIApplication.shared.setAlternateIconName(option.alternateName) { error in
            DispatchQueue.main.async {
                busy = false
                if let error {
                    selectedID = previous
                    errorText = error.localizedDescription
                }
            }
        }
    }
}

private struct IconFallbackGlyph: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: 0x0ea5e9), Color(hex: 0x2563eb), Color(hex: 0x1e1b4b)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: Glyph.box.systemName)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}
