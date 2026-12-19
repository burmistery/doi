import SwiftUI

/// Внешний вид группы-папки (общий для блока в сетке и окна группы):
/// цвет обводки/тени и «шляпка» папки как в macOS. Модель `LocalGroup`
/// цвета не хранит, поэтому он стабильно выбирается из палитры макета
/// по имени группы.
enum GroupAppearance {
    static let palette: [GlyphTint] = [.pink, .purple, .orange, .teal, .blue, .green, .indigo]

    static func tint(for name: String) -> GlyphTint {
        var hash: UInt64 = 1469598103934665603
        for byte in name.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

/// Силуэт папки macOS: «шляпка» (язычок) сверху слева с диагональным срезом
/// справа и тело с прямым верхним левым углом и скруглёнными остальными.
/// Прямоугольник `rect` включает и язычок: он занимает `tabHeight` сверху,
/// тело — остальную высоту.
struct FolderBlockShape: Shape {
    var tabHeight: CGFloat = 10
    var tabFraction: CGFloat = 0.54
    var bodyRadius: CGFloat = 20

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let tab = tabHeight
        let tabW = max(tab * 1.8, w * tabFraction)
        let r = min(tab * 0.6, bodyRadius)
        let br = bodyRadius
        let bodyTop = tab
        let bodyBottom = h
        var p = Path()

        // Левая кромка тела, закруглённый верхний левый угол язычка,
        // верх язычка и его диагональный срез к телу.
        p.move(to: CGPoint(x: 0, y: bodyBottom - br))
        p.addLine(to: CGPoint(x: 0, y: r))
        p.addQuadCurve(
            to: CGPoint(x: r, y: 0),
            control: CGPoint(x: 0, y: 0)
        )
        p.addLine(to: CGPoint(x: tabW - tab, y: 0))
        p.addLine(to: CGPoint(x: tabW, y: bodyTop))
        // Верх тела и закруглённый верхний правый угол.
        p.addLine(to: CGPoint(x: w - br, y: bodyTop))
        p.addQuadCurve(
            to: CGPoint(x: w, y: bodyTop + br),
            control: CGPoint(x: w, y: bodyTop)
        )
        // Правая кромка и нижние углы.
        p.addLine(to: CGPoint(x: w, y: bodyBottom - br))
        p.addQuadCurve(
            to: CGPoint(x: w - br, y: bodyBottom),
            control: CGPoint(x: w, y: bodyBottom)
        )
        p.addLine(to: CGPoint(x: br, y: bodyBottom))
        p.addQuadCurve(
            to: CGPoint(x: 0, y: bodyBottom - br),
            control: CGPoint(x: 0, y: bodyBottom)
        )
        p.closeSubpath()
        return p
    }
}
