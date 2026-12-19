import SwiftUI

// Общие элементы интерфейса из макета: плитки, заголовки секций, карточки,
// строки, кнопки, точки состояния, тост.

struct GlyphTile: View {
    enum Size { case sm, md, lg }

    let glyph: Glyph
    let tint: GlyphTint
    var size: Size = .md
    /// Ссылка на образ: если у него есть логотип с Docker Hub — показываем его.
    var image: String? = nil

    @StateObject private var icons = RemoteIconStore.shared

    var body: some View {
        let side: CGFloat = size == .sm ? 34 : (size == .lg ? 68 : 44)
        let radius: CGFloat = size == .sm ? 10 : (size == .lg ? 19 : 12)
        let iconSide: CGFloat = size == .sm ? 18 : (size == .lg ? 36 : 24)
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(tint.gradient)
            .frame(width: side, height: side)
            .overlay {
                if let image, let ui = icons.image(for: image) {
                    Image(uiImage: ui)
                        .resizable()
                        .scaledToFit()
                        .padding(side * 0.12)
                } else {
                    Image(systemName: glyph.systemName)
                        .font(.system(size: iconSide * 0.78, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.35), radius: 6, x: 0, y: 5)
            .onAppear {
                if let image { icons.load(image) }
            }
    }
}

struct SectionLabel: View {
    let text: String
    var second = false

    var body: some View {
        Text(loc(text).uppercased())
            .font(SteadFont.section)
            .tracking(0.8)
            .foregroundStyle(second ? SteadColors.seclSecond : SteadColors.secl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 20)
            .padding(.bottom, 9)
            .padding(.horizontal, 4)
    }
}

/// Заголовок секции для списковых экранов (не сетка приложений).
struct PlainSectionLabel: View {
    let text: String

    var body: some View {
        Text(loc(text))
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(SteadColors.label2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 18)
            .padding(.bottom, 7)
            .padding(.horizontal, 6)
    }
}

struct CardBackground: ViewModifier {
    var radius: CGFloat = SteadMetrics.cardRadius

    func body(content: Content) -> some View {
        content
            .background(SteadColors.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
    }
}

extension View {
    func steadCard(radius: CGFloat = SteadMetrics.cardRadius) -> some View {
        modifier(CardBackground(radius: radius))
    }
}

/// Liquid glass навигационных элементов (таб-бар, капсула ядра, «+»):
/// матовое стекло с бликом сверху, светлой кромкой и мягкой тенью — как
/// `.tabbar`/`.iconbtn.accent` макета.
struct GlassBackground: ViewModifier {
    var radius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    private var dark: Bool { colorScheme == .dark }

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(.ultraThinMaterial)
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(dark ? 0.16 : 0.55),
                                    Color.white.opacity(dark ? 0.04 : 0.22),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color.white.opacity(dark ? 0.22 : 0.6),
                                    Color.clear,
                                ],
                                center: .topLeading,
                                startRadius: 0,
                                endRadius: radius * 4.5
                            )
                        )
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(dark ? 0.5 : 0.85),
                                Color.white.opacity(dark ? 0.1 : 0.35),
                                Color.white.opacity(dark ? 0.22 : 0.5),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.7
                    )
            }
            .shadow(color: .black.opacity(dark ? 0.55 : 0.18), radius: 22, y: 13)
            .shadow(color: .black.opacity(dark ? 0.25 : 0.08), radius: 6, y: 3)
    }
}

extension View {
    func glassPill(radius: CGFloat) -> some View {
        modifier(GlassBackground(radius: radius))
    }
}

struct StatusDot: View {
    enum State { case off, ok, busy, error }

    let state: State
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .strokeBorder(halo.opacity(0.15), lineWidth: 3)
                    .frame(width: size + 6, height: size + 6)
            )
    }

    private var color: Color {
        switch state {
        case .off: return SteadColors.label3
        case .ok: return SteadColors.green
        case .busy: return SteadColors.orange
        case .error: return SteadColors.red
        }
    }

    private var halo: Color { color }
}

// MARK: - Кнопки

struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = SteadColors.blue

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(tint.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(SteadColors.label)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(SteadColors.bg3.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(SteadColors.blue.opacity(configuration.isPressed ? 0.6 : 1))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
    }
}

/// Маленькая «мягкая» кнопка в строке карточки (как «Создать» в библиотеке).
struct SoftSmallButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(SteadColors.blue)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(SteadColors.blue.opacity(configuration.isPressed ? 0.25 : 0.16), in: Capsule())
    }
}

// MARK: - Поля ввода

struct SteadTextFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(SteadFont.body)
            .foregroundStyle(SteadColors.label)
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension View {
    func steadField() -> some View { modifier(SteadTextFieldStyle()) }
}

struct SearchField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: Glyph.search.systemName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(SteadColors.label2)
            TextField(loc(placeholder), text: $text)
                .font(.system(size: 16))
                .foregroundStyle(SteadColors.label)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: Glyph.x.systemName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SteadColors.label3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc("Очистить поиск"))
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
        )
    }
}

// MARK: - Строки списков

/// Строка списка: иконка-плитка, две строки текста, необязательный трейлинг.
struct TiledRow<Trailing: View>: View {
    let glyph: Glyph
    let tint: GlyphTint
    let title: String
    let subtitle: String
    var chevron = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            GlyphTile(glyph: glyph, tint: tint, size: .sm)
            VStack(alignment: .leading, spacing: 2) {
                Text(loc(title))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(loc(subtitle))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing()
            if chevron {
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }
}

/// Простая строка «ключ — значение» в карточке.
struct KeyValueRow: View {
    let key: String
    let value: String
    var mono = false
    var chevron = false

    var body: some View {
        HStack(spacing: 12) {
            Text(loc(key))
                .font(SteadFont.body)
                .foregroundStyle(SteadColors.label2)
            Spacer(minLength: 12)
            Text(loc(value))
                .font(mono ? SteadFont.mono : SteadFont.body)
                .foregroundStyle(SteadColors.label)
                .multilineTextAlignment(.trailing)
            if chevron {
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }
}

/// Разделяет строки в карточке-списке.
struct ListDivider: View {
    var body: some View {
        Rectangle()
            .fill(SteadColors.sep.opacity(0.6))
            .frame(height: 0.5)
            .padding(.leading, 14)
    }
}

// MARK: - Тост

struct ToastView: View {
    let text: String

    var body: some View {
        Text(loc(text))
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(SteadColors.label)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
            .padding(.bottom, 90)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Заголовок экрана

struct LargeHeader<Trailing: View>: View {
    let title: String
    var compact = false
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(loc(title))
                    .font(compact ? SteadFont.appsTitle : SteadFont.largeTitle)
                    .tracking(-0.6)
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(loc(subtitle))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

extension LargeHeader where Trailing == EmptyView {
    init(title: String, compact: Bool = false) {
        self.init(title: title, compact: compact, subtitle: nil) { EmptyView() }
    }
}

/// Круглая кнопка-иконка.
struct IconButton: View {
    let glyph: Glyph
    var accent = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            let shape = Image(systemName: glyph.systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(accent ? SteadColors.label : SteadColors.label2)
                .frame(width: accent ? 40 : 36, height: accent ? 40 : 36)
            if accent {
                shape.glassPill(radius: 20)
            } else {
                shape
            }
        }
        .buttonStyle(.plain)
    }
}
