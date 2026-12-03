import JavaScriptCore
import SwiftUI

private final class MotionBundleAnchor: NSObject {}

enum InterfaceMotion: String, CaseIterable {
    case panel, selection, feedback

    func animation(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        if #available(macOS 14, iOS 17, *), let samples = Self.curves[rawValue] {
            return Animation(AnimeCurve(duration: duration, samples: samples))
        }
        // Older macOS versions have no CustomAnimation.
        return .timingCurve(0.2, 0.67, 0.25, 1, duration: duration)
    }

    static var panelTransition: AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .identity)
    }

    private var duration: TimeInterval {
        switch self {
        case .panel: 0.26
        case .selection: 0.20
        case .feedback: 0.13
        }
    }

    private static let curves: [String: [Double]] = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        // An AUv3 view loads resources from its extension, not the DAW.
        let bundle = Bundle(for: MotionBundleAnchor.self)
        #endif
        guard let url = bundle.url(forResource: "anime.umd.min", withExtension: "js",
                                   subdirectory: "AnimeMotionResources"),
              let script = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        return sampleCurves(script)
    }()

    // Sample the Anime.js object animations once. SwiftUI interpolates the samples
    // on subsequent frames, so the JS runtime never participates in input or audio.
    static func sampleCurves(_ script: String) -> [String: [Double]] {
        guard let context = JSContext() else { return [:] }
        // JavaScriptCore has no browser clock or timers. These animations
        // use manual seek with autoplay disabled and never schedule a tick.
        context.evaluateScript("""
            globalThis.performance = {now: () => 0};
            globalThis.setTimeout = () => 0;
            globalThis.clearTimeout = () => {};
            """)
        context.evaluateScript(script)
        guard context.exception == nil else { return [:] }
        let result = context.evaluateScript("""
            (() => {
                const profiles = {panel: 'out(3)', selection: 'inOut(2)', feedback: 'out(4)'};
                const curves = {};
                for (const [name, ease] of Object.entries(profiles)) {
                    const target = {progress: 0};
                    const animation = anime.animate(target, {
                        progress: 1, ease, duration: 1000, autoplay: false
                    });
                    curves[name] = Array.from({length: 61}, (_, i) => {
                        animation.seek(1000 * i / 60);
                        return target.progress;
                    });
                    animation.cancel();
                }
                return curves;
            })()
            """)?.toDictionary() as? [String: [Double]]
        return (result ?? [:]).filter { _, samples in
            samples.count == 61 && samples.first == 0 && samples.last == 1 && samples.allSatisfy {
                $0.isFinite && (0...1).contains($0)
            }
        }
    }
}

@available(macOS 14, iOS 17, *)
private struct AnimeCurve: CustomAnimation {
    let duration: TimeInterval
    let samples: [Double]

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard time < duration else { return nil }
        let position = max(0, time) / duration * Double(samples.count - 1)
        let index = min(Int(position), samples.count - 2)
        let progress = samples[index] + (samples[index + 1] - samples[index]) * (position - Double(index))
        var result = value
        result.scale(by: progress)
        return result
    }
}
