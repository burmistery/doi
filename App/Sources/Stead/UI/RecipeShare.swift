import SwiftUI
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SteadCore

// Текст рецепта приложения для «Поделиться» (§2.15 требований): только текст,
// никаких файлов. До появления генератора в SteadCore строка собирается в UI
// из данных приложения. Секреты из переменных окружения вырезаются.

enum RecipeText {

    static func make(for item: AppItem) -> String {
        let recipe: ContainerRecipe
        if let local = item.local {
            recipe = ContainerRecipe(container: local)
        } else {
            let safeName = item.displayName
                .lowercased()
                .map { "abcdefghijklmnopqrstuvwxyz0123456789-_".contains($0) ? $0 : "-" }
            var name = String(safeName)
            while name.hasPrefix("-") { name.removeFirst() }
            if name.isEmpty { name = "app" }
            recipe = ContainerRecipe(containers: [
                RecipeContainer(name: name, image: item.image)
            ])
        }
        if let text = try? recipe.encodeCompact() { return text }
        if let text = try? recipe.encode(to: .standard) { return text }
        return item.image
    }
}

/// QR-код рецепта (макет `s-qr`): генерируется нативно через CoreImage.
struct QRShareSheet: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    let title: String
    let text: String
    var containerRow: ContainerRow? = nil

    private var local: LocalContainer? {
        guard let row = containerRow, let id = row.localID else { return nil }
        return controller.localContainers.first { $0.id == id }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if let local, !local.lanAccess, let row = containerRow {
                        VStack(spacing: 10) {
                            Text("Доступ только с этого iPhone")
                                .font(SteadFont.sub)
                                .foregroundStyle(SteadColors.label)
                                .multilineTextAlignment(.center)
                            Button("Разрешить доступ с других устройств") {
                                controller.setContainerLanAccess(row, enabled: true)
                            }
                            .buttonStyle(SecondaryButtonStyle())
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity)
                        .steadCard()
                    }
                    if containerRow == nil {
                        Text("Покажите код другому устройству — Stead распознает рецепт.")
                            .font(SteadFont.sub)
                            .foregroundStyle(SteadColors.label2)
                            .multilineTextAlignment(.center)
                    }
                    if let image = Self.qrImage(from: text) {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .padding(18)
                            .frame(maxWidth: 280)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .padding(.top, 4)
                    }
                    Text(text)
                        .font(SteadFont.mono)
                        .foregroundStyle(SteadColors.label)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity)
                        .steadCard()
                    ShareLink(item: text) {
                        Label("Отправить текст…", systemImage: Glyph.share.systemName)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .navigationTitle(title.isEmpty ? "QR-код" : title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }

    static func qrImage(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
