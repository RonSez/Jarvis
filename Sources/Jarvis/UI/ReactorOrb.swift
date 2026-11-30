import JarvisCore
import SwiftUI

/// Three concentric glowing rings whose motion shows what Jarvis is doing.
/// Idle breathes slowly, listening pulses faster (and grows with `level`, 0…1), thinking spins an
/// arc, speaking ripples outward. Frame rate is capped (15 fps idle, 30 fps otherwise) to keep an
/// always-on menu-bar app cheap; `paused` freezes it entirely.
struct ReactorOrb: View {
    let state: JarvisState
    var level: Double? = nil
    var paused = false

    var body: some View {
        TimelineView(.animation(minimumInterval: state == .idle ? 1.0 / 15 : 1.0 / 30, paused: paused)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                draw(in: &context, size: size, t: t)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityLabel("Jarvis is \(String(describing: state))")
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, t: Double) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let maxRadius = min(size.width, size.height) / 2 * 0.74
        let line = max(1, maxRadius * 0.06)
        context.addFilter(.shadow(color: Theme.accent.opacity(0.9), radius: maxRadius * 0.12))

        func ring(_ radius: CGFloat, _ opacity: Double, width: CGFloat? = nil, trim: (Double, Double)? = nil, angle: Double = 0) {
            var path = Path()
            if let (from, to) = trim {
                path.addArc(center: center, radius: radius,
                            startAngle: .radians(angle + from * 2 * .pi), endAngle: .radians(angle + to * 2 * .pi),
                            clockwise: false)
            } else {
                path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            }
            context.stroke(path, with: .color(Theme.accent.opacity(opacity)),
                           style: StrokeStyle(lineWidth: width ?? line, lineCap: .round))
        }

        let fractions: [CGFloat] = [1.0, 0.68, 0.36]
        switch state {
        case .idle:
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 4)
            let scale = 0.94 + 0.06 * breath
            for (i, f) in fractions.enumerated() {
                ring(maxRadius * f * scale, 0.45 + 0.35 * breath - Double(i) * 0.08)
            }
        case .listening:
            let pulse = 0.5 + 0.5 * sin(t * 2 * .pi / 0.8)
            let boost = 0.2 * min(max(level ?? 0, 0), 1)
            let scale = 0.8 + 0.08 * pulse + boost
            for (i, f) in fractions.enumerated() {
                ring(maxRadius * f * scale, 0.75 + 0.25 * pulse - Double(i) * 0.1)
            }
        case .thinking:
            for (i, f) in fractions.enumerated() {
                ring(maxRadius * f, 0.35 - Double(i) * 0.05)
            }
            let angle = t * 2 * .pi / 1.2
            ring(maxRadius, 1, width: line * 1.6, trim: (0, 0.22), angle: angle)
            ring(maxRadius * 0.68, 0.8, width: line * 1.3, trim: (0, 0.18), angle: -angle * 1.4)
        case .speaking:
            ring(maxRadius * 0.36, 0.9)
            let period = 1.4
            for i in 0..<3 {
                let phase = (t / period + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                ring(maxRadius * (0.36 + 0.64 * phase), 1 - phase)
            }
        }
    }
}
