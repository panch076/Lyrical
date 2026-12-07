import SwiftUI

/// Full-screen audio visualizer: soft rounded bars that grow up and down from a
/// centre line, low notes in the middle and highs towards the edges, so it reads
/// as one symmetrical shape. Each bar eases towards its level on its own clock,
/// rising quickly and falling slowly, so the motion stays fluid at any refresh
/// rate. Paused or silent, it settles to a row of resting dots.
struct VisualizerView: View {
    @Environment(NowPlayingModel.self) private var model
    @State private var bars = VisualizerBars()

    var body: some View {
        let playing = model.isPlaying
        TimelineView(.animation) { context in
            Canvas { graphics, size in
                bars.step(at: context.date, playing: playing)
                bars.draw(in: &graphics, size: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Animation state, kept in a class so advancing it while drawing doesn't
/// cause another render.
final class VisualizerBars {
    /// Bars on each side of the centre.
    static let half = 16
    /// Seconds to cover ~63% of the way to a new level.
    private static let rise = 0.045
    private static let fall = 0.24

    private var values = [Double](repeating: 0, count: half)
    private var lastFrame: Date?

    func step(at date: Date, playing: Bool) {
        let dt = min(max(date.timeIntervalSince(lastFrame ?? date), 0), 0.1)
        lastFrame = date
        let (levels, live) = SpectrumAnalyzer.shared.currentLevels()
        let targets = live && playing ? Self.fold(levels) : [Double](repeating: 0, count: Self.half)
        for i in 0..<Self.half {
            let tau = targets[i] > values[i] ? Self.rise : Self.fall
            values[i] += (targets[i] - values[i]) * (1 - exp(-dt / tau))
        }
    }

    /// Folds the bands into `half` bars. Lows get one band each; highs are
    /// averaged over wider groups, roughly how loudness is heard.
    private static func fold(_ levels: [UInt8]) -> [Double] {
        guard !levels.isEmpty else { return [Double](repeating: 0, count: half) }
        let count = Double(levels.count)
        return (0..<half).map { bar in
            let from = Int(count * pow(Double(bar) / Double(half), 1.35))
            let to = max(from + 1, Int(count * pow(Double(bar + 1) / Double(half), 1.35)))
            let slice = levels[min(from, levels.count - 1)..<min(to, levels.count)]
            let mean = Double(slice.reduce(0) { $0 + Int($1) }) / Double(max(slice.count, 1))
            // Ease the curve so quiet passages still move and loud ones don't clip.
            return pow(mean / 255, 1.4)
        }
    }

    func draw(in graphics: inout GraphicsContext, size: CGSize) {
        let count = Self.half * 2
        let slot = size.width / CGFloat(count)
        let bar = max(2, slot * 0.56)
        let mid = size.height / 2
        graphics.addFilter(.shadow(color: .white.opacity(0.35), radius: 5))

        for i in 0..<count {
            // Mirror: the two centre bars are the lowest band.
            let band = i < Self.half ? Self.half - 1 - i : i - Self.half
            // A light blend with neighbours keeps the outline smooth.
            let left = values[max(band - 1, 0)]
            let right = values[min(band + 1, Self.half - 1)]
            let value = values[band] * 0.7 + (left + right) * 0.15
            let height = max(bar, CGFloat(value) * size.height * 0.96)
            let rect = CGRect(x: CGFloat(i) * slot + (slot - bar) / 2, y: mid - height / 2, width: bar, height: height)
            graphics.fill(Path(roundedRect: rect, cornerRadius: bar / 2),
                          with: .color(.white.opacity(0.55 + 0.4 * min(value * 1.6, 1))))
        }
    }
}
