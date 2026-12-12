import AVFoundation
import AudioToolbox
import Foundation
import Darwin
import simd

final class SharedSynthParameters {
    private var raw = SynthParameters()
    private let lock = NSLock()

    func set(_ edit: (inout SynthParameters) -> Void) {
        lock.lock()
        edit(&raw)
        lock.unlock()
    }

    func snapshot() -> SynthParameters {
        lock.lock()
        defer { lock.unlock() }
        return raw
    }

    @discardableResult func trySet(_ edit: (inout SynthParameters) -> Void) -> Bool {
        guard lock.try() else { return false };defer { lock.unlock() }
        edit(&raw);return true
    }

    func trySnapshot() -> SynthParameters? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return raw
    }
}

private struct HeldMIDIKeys {
    private var lower: UInt64 = 0
    private var upper: UInt64 = 0
    func contains(_ note: Int) -> Bool {
        let bit = UInt64(1) << (note & 63)
        return (note < 64 ? lower : upper) & bit != 0
    }
    mutating func insert(_ note: Int) {
        if note < 64 { lower |= UInt64(1) << note }
        else { upper |= UInt64(1) << (note-64) }
    }
    mutating func remove(_ note: Int) {
        if note < 64 { lower &= ~(UInt64(1) << note) }
        else { upper &= ~(UInt64(1) << (note-64)) }
    }
    mutating func removeAll() { lower = 0; upper = 0 }
    func min() -> Int? {
        if lower != 0 { return lower.trailingZeroBitCount }
        if upper != 0 { return upper.trailingZeroBitCount+64 }
        return nil
    }
}

private struct PendingNoteEvent {
    var note = 0
    var on = false
    var velocity: Float = 1
}

// Component values below are restrained behavioral approximations, not measured
// tolerances of a particular instrument. No additional patch controls are introduced.
private struct AnalogWander {
    private var random: UInt32
    private var start: Float = 0
    private var end: Float = 0
    private var position: Double = 0
    private var duration: Double = 1
    let minimumDuration: Double
    let durationRange: Double
    private(set) var value: Float = 0

    init(seed: UInt32, minimum: Double, range: Double) {
        random = seed; minimumDuration = minimum; durationRange = range
        start = next(); end = next()
        duration = minimum + Double((next()+1)*0.5)*range
        value = start
    }
    private mutating func next() -> Float {
        random = 1664525 &* random &+ 1013904223
        return Float(random >> 8) / 8388607.5 - 1
    }
    mutating func advance(seconds: Double) -> Float {
        position += seconds
        while position >= duration {
            position -= duration; start = end; end = next()
            duration = minimumDuration + Double((next()+1)*0.5)*durationRange
        }
        let t = Float(position/duration)
        // Quintic interpolation has zero slope and curvature at segment boundaries.
        let blend = t*t*t*(t*(t*6-15)+10)
        value = start + (end-start)*blend
        return value
    }
}

private struct VoiceCard {
    let pitchBias: Float, scaleError: Float
    let filterOctaves: Float, resonanceGain: Float, amplifierGain: Float
    let pulseA: Float, pulseB: Float
    let filterTimes: SIMD3<Float>, amplifierTimes: SIMD3<Float>
    let filterSustain: Float, amplifierSustain: Float
    var fastA: AnalogWander, slowA: AnalogWander
    var fastB: AnalogWander, slowB: AnalogWander
    var thermal: AnalogWander
    private(set) var rawPitch: Float = 0
    private(set) var cents: Float = 0
    private(set) var filterDrift: Float = 0
    private(set) var thermalOffset: Float = 0
    private var tuneCorrection: Float = 0
    private var targetTune: Float = 0

    init(index: Int) {
        var seed = UInt32(index+1) &* 0x9E3779B9
        func next() -> Float {
            seed = 1664525 &* seed &+ 1013904223
            return Float(seed >> 8) / 8388607.5 - 1
        }
        // Consume the same random draws so filter/envelope/VCA identities stay fixed.
        pitchBias = (next()+next())*0.05
        scaleError = (next()+next())*0.0125
        filterOctaves = next()*0.035; resonanceGain = 1+next()*0.012
        amplifierGain = 1+next()*0.014
        pulseA = next()*AnalogOscillatorShape.pulseTrim; pulseB = next()*AnalogOscillatorShape.pulseTrim
        filterTimes = SIMD3(1+next()*0.045,1+next()*0.045,1+next()*0.045)
        amplifierTimes = SIMD3(1+next()*0.045,1+next()*0.045,1+next()*0.045)
        filterSustain = next()*0.008; amplifierSustain = next()*0.008
        fastA = AnalogWander(seed:seed &+ 11,minimum:3,range:4)
        slowA = AnalogWander(seed:seed &+ 29,minimum:7,range:12)
        fastB = AnalogWander(seed:seed &+ 67,minimum:3.5,range:4)
        slowB = AnalogWander(seed:seed &+ 101,minimum:8,range:13)
        thermal = AnalogWander(seed:seed &+ 151,minimum:11,range:19)
        advance(seconds:0,tuneCoefficient:0)
    }
    mutating func advance(seconds: Double, tuneCoefficient: Float) {
        let heat = thermal.advance(seconds:seconds)
        // Couple incidental A/B tuning within a card. Even a tiny independent
        // frequency error integrates into deep beating on long equal-level notes.
        // Preserve per-card motion and free-running phases; explicit Fine and
        // modulation still change the oscillator frequencies independently.
        let fast = (fastA.advance(seconds:seconds)+fastB.advance(seconds:seconds))*0.02
        let slow = (slowA.advance(seconds:seconds)+slowB.advance(seconds:seconds))*0.04
        rawPitch = pitchBias + fast + slow + heat*0.45
        tuneCorrection += (targetTune-tuneCorrection)*tuneCoefficient
        cents = rawPitch-tuneCorrection
        filterDrift = heat*0.006
        thermalOffset = heat
    }
    mutating func tune() {
        // Capture current temperature bias; do not restart the random trajectories
        // or oscillator phases. Slewing the correction avoids an instantaneous jump.
        targetTune = rawPitch
    }
}

// Behavioral attack curvature; normalize the RC rate so the knob still measures
// time to the comparator threshold, not the unreachable charging target.
private enum EnvelopeShape {
    static let attackTarget: Double = 1.26
    static let attackRate = Float(log(attackTarget / (attackTarget - 1)))
    // Effective charge asymptote relative to the 2050's +10 V comparator.
    static let ssmAttackTarget = 1.3
    static let ssmAttackRate = Float(log(ssmAttackTarget / (ssmAttackTarget - 1)))
    static let rev2FilterAttackTarget: Double = 4
    static let rev2FilterAttackRate = Float(log(4.0 / 3.0))
}

private struct EnvelopeCoefficients {
    var attack: Float, decay: Float, release: Float, sustain: Float, sustainSlew: Float
    var attackTarget: Double
    init(attack: Float, decay: Float, sustain: Float, release: Float, sr: Float, rev2Filter: Bool = false, ssm: Bool = false) {
        attackTarget = ssm ? EnvelopeShape.ssmAttackTarget
            : (rev2Filter ? EnvelopeShape.rev2FilterAttackTarget : EnvelopeShape.attackTarget)
        let attackRate = ssm ? EnvelopeShape.ssmAttackRate
            : (rev2Filter ? EnvelopeShape.rev2FilterAttackRate : EnvelopeShape.attackRate)
        self.attack = -expm1f(-attackRate / max(1,attack*sr))
        self.decay = -expm1f(-4.60517 / max(1,decay*sr))
        self.release = -expm1f(-9.21034 / max(1,release*sr))
        self.sustain = min(1,max(0,sustain))
        sustainSlew = -expm1f(-1/(0.005*sr))
    }
    // Control-voltage edits slew at host rate. Envelope integration itself
    // remains at the oversampled rate and retains its existing time mapping.
    mutating func approach(_ target: Self,coefficient: Float) {
        attack += (target.attack-attack)*coefficient
        decay += (target.decay-decay)*coefficient
        release += (target.release-release)*coefficient
        sustain += (target.sustain-sustain)*coefficient
        sustainSlew=target.sustainSlew
        if attackTarget != target.attackTarget {
            let difference = target.attackTarget - attackTarget
            attackTarget = abs(difference) < 0.00001
                ? target.attackTarget : attackTarget + difference * Double(coefficient)
        }
    }
}

private struct AnalogEnvelope {
    enum Stage { case attack, decay, sustain, release }
    var stage: Stage = .release
    // Long time constants at 352.8/384 kHz lose timing accuracy when the
    // capacitor is accumulated in Float. Only the DSP output is converted.
    private var voltage: Double = 0
    var level: Float { Float(voltage) }
    mutating func trigger() { stage = .attack } // Charge from the current capacitor level.
    mutating func advance(gate: Bool, attack: Float, decay: Float, sustain: Float, release: Float, sr: Float) {
        advance(gate:gate,coefficients:EnvelopeCoefficients(attack:attack,decay:decay,sustain:sustain,release:release,sr:sr))
    }
    mutating func advance(gate: Bool, coefficients c: EnvelopeCoefficients) {
        if !gate { stage = .release }
        switch stage {
        case .attack:
            voltage += (c.attackTarget-voltage)*Double(c.attack)
            if voltage >= 1 { voltage = 1; stage = .decay }
        case .decay:
            voltage += (Double(c.sustain)-voltage)*Double(c.decay)
            if abs(voltage-Double(c.sustain)) < 0.0001 { voltage = Double(c.sustain); stage = .sustain }
        case .sustain: voltage += (Double(c.sustain)-voltage)*Double(c.sustainSlew)
        case .release:
            voltage -= voltage*Double(c.release)
            if voltage < 0.00001 { voltage = 0 }
        }
    }
}

// Four trapezoidal one-pole stages with a bounded nonlinear feedback loop.
// An original ladder-inspired color; no measured hardware matching is implied.
struct LadderColorFilter {
    private var state = SIMD4<Float>.zero
    private var previous: Float = 0
    mutating func process(_ input: Float,cutoff: Float,resonance: Float,drive: Float,
                          feedback: Float,slope: Float,sampleRate: Float, sharedTangent: Float? = nil) -> Float {
        let g = sharedTangent ?? tanf(.pi*min(sampleRate*0.2,max(5,cutoff))/sampleRate)
        return process(input, tangent: g, resonance: resonance, drive: drive, feedback: feedback, slope: slope)
    }

    @inline(__always) mutating func process(_ input: Float, tangent g: Float, resonance: Float, drive: Float,
                                            feedback: Float, slope: Float) -> Float {
        let G=g/(1+g), G2=G*G, G3=G2*G, G4=G2*G2
        let memory=(G3*state.x+G2*state.y+G*state.z+state.w)/(1+g)
        let k=ExpressionParameters.unit(resonance)*3.8
        let gain=1+ExpressionParameters.unit(drive)*5
        let source=tanhf((input+previous*ExpressionParameters.unit(feedback)*0.7)*gain)*0.65
        var u=(source-k*memory)/(1+k*G4)
        for _ in 0..<3 {
            let t=tanhf(source-k*(G4*u+memory))
            let next=u-(u-t)/(1+k*G4*(1-t*t))
            if next == u { break }
            u=next
        }
        var taps=SIMD4<Float>.zero
        for i in 0..<4 {
            let delta=(u-state[i])*G
            u=state[i]+delta
            state[i]=u+delta
            taps[i]=u
        }
        previous=tanhf(taps.w)
        let position=ExpressionParameters.unit(slope)*3
        let lower=min(2,Int(position)),fraction=position-Float(lower)
        let output=taps[lower]*(1-fraction)+taps[lower+1]*fraction
        return tanhf(output*(1+ExpressionParameters.unit(drive)*2))
    }
}

// Behavioral gain staging, kept separate so input overload and VCA envelope
// level do not share one generic waveshaper. Constants await hardware calibration.
enum AnalogSignalPath {
    // A small differential-pair bias gives unequal positive/negative headroom.
    // Remove its idle current and normalize its incremental gain at zero input.
    private static let mixerBias: Float = -0.03
    private static let mixerIdle = tanhf(mixerBias)
    private static let mixerGain = 0.65/(0.48*(1-mixerIdle*mixerIdle))
    @inline(__always) static func mixer(_ input: Float) -> Float {
        (tanhf(input*0.48+mixerBias)-mixerIdle)*mixerGain
    }
    @inline(__always) static func amplifier(_ input: Float,envelope: Float,gain: Float) -> Float {
        // The envelope controls current before output-stage saturation. Quiet
        // attacks/releases therefore retain more headroom than a full-level tone.
        if envelope == 0 { return 0 }
        let current=input*envelope*gain
        // Differential-pair current limit with the previous small-signal
        // gain and third-order coefficient: 0.35² × 2/3.
        return current / sqrtf(1 + 0.08166667 * current * current)
    }

    // SSM2020 in linear-control mode: the differential input cell limits
    // signal current before the unipolar control current scales it.
    @inline(__always) static func ssmAmplifier(_ input: Float, envelope: Float, gain: Float) -> Float {
        if envelope == 0 { return 0 }
        return (input / sqrtf(1 + 0.12 * input * input)) * envelope * gain
    }
}

private struct CurtisFilter {
    private var capacitors = SIMD4<Float>.zero
    private var previousCurrent = SIMD4<Float>.zero
    var twoPoleOutput: Float { capacitors.y }
    private let currentCurvature: SIMD4<Float>
    private let resonanceCompensation: Float

    init(rev2: Bool = false) {
        // Behavioral SSM-style voicing. Stronger limiting in the summing
        // stage, with more headroom in the downstream integrators.
        currentCurvature = rev2 ? SIMD4(3.24, 0.81, 0.81, 0.81) : SIMD4(repeating: 1.96)
        resonanceCompensation = rev2 ? 0.16 : 0
    }

    mutating func process(_ input: Float, cutoff: Float, resonance: Float, sampleRate: Float, sharedTangent: Float? = nil, circuit: VoiceCircuit? = nil) -> Float {
        let g = sharedTangent ?? tanf(.pi*min(sampleRate*0.4,max(5,cutoff))/sampleRate)
        return process(input, tangent: g, resonance: resonance, circuit: circuit)
    }

    @inline(__always) mutating func process(_ input: Float, tangent g: Float, resonance: Float, circuit: VoiceCircuit? = nil) -> Float {
        let k = min(4.5,max(0,resonance)*4.4)
        let cem = circuit == .cem
        let drive = AnalogSignalPath.mixer(input) * (1 + (cem ? 0 : resonanceCompensation) * k)
        // SSM2040 uses four identical transconductance stages and an
        // external feedback path. Values are normalized model coefficients.
        let curvature = circuit == nil ? currentCurvature : SIMD4<Float>(repeating: cem ? 1.96 : 1.44)
        // Separate voltage-controlled feedback cell. Its normalized current limit
        // is a model coefficient. The slope is part of the implicit Jacobian.
        let feedbackCurvature: Float = 0.36
        let limitedFeedback = cem && k > 0
        // Hold the cutoff CV over each integration interval. Both endpoint
        // currents use the same coefficient, including after a sudden CV step.
        // Store voltage and unscaled current separately so the previous cutoff
        // cannot inject its larger integration step into the next interval.
        let history = capacitors + g * previousCurrent
        let G = g / (1 + g), G2 = G * G
        let memory = history * (1 - G)
        let feedback=((memory.x*G+memory.y)*G+memory.z)*G+memory.w
        let u=(drive-k*feedback)/(1+k*G2*G2)
        var y=SIMD4<Float>.zero
        y.x=u*G+memory.x
        y.y=y.x*G+memory.y
        y.z=y.y*G+memory.z
        y.w=y.z*G+memory.w
        for _ in 0..<(g > 0.5 ? 4 : 3) {
            let gain = limitedFeedback ? 1 / sqrtf(1 + feedbackCurvature * y.w * y.w) : 1
            let feedbackSlope = limitedFeedback ? k * gain * gain * gain : k
            let voltage=SIMD4(drive-k*y.w*gain,y.x,y.y,y.z)-y
            let inverse=1/(1+curvature*voltage*voltage).squareRoot()
            let current = voltage * inverse
            let derivative = inverse * inverse * inverse
            let residual = y - history - g * current
            let slope = g * derivative
            let inverseDenominator=1/(1+slope)
            let B=slope*inverseDenominator, C = -residual*inverseDenominator
            // Eliminate the lower-bidiagonal Jacobian plus its feedback corner.
            let tail=(C.y*B.z+C.z)*B.w+C.w
            var delta=SIMD4<Float>.zero
            delta.x=(C.x-feedbackSlope*B.x*tail)/(1+feedbackSlope*B.x*B.y*B.z*B.w)
            delta.y=B.y*delta.x+C.y
            delta.z=B.z*delta.y+C.z
            delta.w=B.w*delta.z+C.w
            y += delta
            if max(max(abs(delta.x), abs(delta.y)), max(abs(delta.z), abs(delta.w))) < 0.00002 {
                // Reuse the Jacobian to recover the current at the accepted
                // voltage. The remaining error is quadratic in the correction.
                let voltageChange = SIMD4(-feedbackSlope * delta.w, delta.x, delta.y, delta.z) - delta
                previousCurrent = current + derivative * voltageChange
                capacitors = y
                return y.w
            }
        }
        capacitors = y
        let gain = limitedFeedback ? 1 / sqrtf(1 + feedbackCurvature * y.w * y.w) : 1
        let voltage = SIMD4(drive - k * y.w * gain, y.x, y.y, y.z) - y
        previousCurrent = voltage / (1 + curvature * voltage * voltage).squareRoot()
        return y.w
    }
}

// Entire oscillator/modulation/filter/VCA path runs oversampled. A windowed-sinc
// FIR removes ultrasonic energy BEFORE returning to the host's sample rate.
private struct VoiceDecimator {
    let factor: Int
    private let coefficients: [Float]
    private var history: [Float]
    private var cursor = 0
    init(factor: Int) {
        self.factor = factor
        let count = factor == 1 ? 1 : factor*64+1
        let center = (count-1)/2
        let cutoff = 0.45/Double(factor)
        var taps = [Float](repeating:0,count:count)
        for i in 0..<count {
            let x = Double(i-center)
            let sinc = x == 0 ? 2*cutoff : sin(2*Double.pi*cutoff*x)/(Double.pi*x)
            let angle = 2*Double.pi*Double(i)/Double(max(1,count-1))
            let window = 0.42-0.5*cos(angle)+0.08*cos(2*angle)
            taps[i] = Float(sinc*window)
        }
        if factor == 1 { taps[0] = 1 }
        let sum = taps.reduce(0,+)
        coefficients = taps.map { $0/sum }
        history = [Float](repeating:0,count:count*2)
    }
    mutating func reset() {
        for i in history.indices { history[i]=0 };cursor=0
    }
    mutating func push(_ input: Float) {
        history[cursor] = input; history[cursor+coefficients.count] = input
        cursor += 1
        if cursor == coefficients.count { cursor = 0 }
    }
    func output() -> Float {
        let count = coefficients.count, half = count/2
        return history.withUnsafeBufferPointer { history in
            coefficients.withUnsafeBufferPointer { coefficients in
                let samples = history.baseAddress!.advanced(by: cursor)
                let taps = coefficients.baseAddress!
                var result = taps[half] * samples[half]
                for i in 0..<half {
                    result += taps[i] * (samples[i] + samples[count-1-i])
                }
                return result
            }
        }
    }
}

private struct PitchGlide {
    // A Double capacitor voltage prevents slow glides from stalling at Float
    // precision when evaluated at 192 kHz (especially in the upper octaves).
    private var voltage: Double = log2(261.63)
    private var lastTarget: Float = 0
    private var destination: Double = 0
    mutating func reset(_ hz: Float) { voltage = log2(Double(hz)) }
    mutating func advance(target: Float, coefficient: Double, enabled: Bool) -> Float {
        if target != lastTarget { lastTarget = target; destination = log2(Double(target)) }
        guard enabled else { voltage = destination; return target }
        voltage += (destination-voltage)*coefficient
        return Float(exp2(voltage))
    }
}

/// A moving pulse edge traverses phase at oscillatorStep - widthStep.
/// Using oscillator frequency alone under-corrects fast/reversing PWM edges.
enum PWMPulse {
    @inline(__always) static func blep(_ phase: Float,_ step: Float) -> Float {
        guard step>0 else { return 0 }
        if phase<step { let t=phase/step; return 2*t-t*t-1 }
        if phase>1-step { let t=(phase-1)/step; return t*t+2*t+1 }
        return 0
    }
    @inline(__always) static func heldCorrection(phase: Double,step: Float,baselineStep: Float,width: Float,widthStep: Float,
                               mix: Float,history: inout SyncEdgeOscillator,originalPulse: Float? = nil) -> Float {
        let end=phase/(2 * Double.pi)
        var start=end-Double(step); start -= floor(start)
        let held=history.sample(start:start,step:Double(step),resetFraction:nil,width:width,
                                saw:false,pulse:true,widthStep:widthStep,widthJump:true)
        let original=originalPulse ?? sample(phase:Float(phase)/(2 * .pi),width:width,step:baselineStep,widthStep:widthStep)
        return (held-original)*mix
    }
    @inline(__always) static func sample(phase: Float,width: Float,step: Float,widthStep: Float) -> Float {
        let pw=min(0.99,max(0.01,width))
        let wrapped = phase - pw + 1
        // Normalized phase and clamped duty put this inside [0, 2).
        // Subtract the period only at the wrap; the BLEP still sees the
        // same rounded phase and relative edge speed as before.
        let shifted = wrapped >= 1 ? wrapped - 1 : wrapped
        let relativeStep=min(0.5,abs(step-widthStep))
        return (phase<pw ? 1:-1)+blep(phase,step)-blep(shifted,relativeStep)
    }
}

// The CEM3340 integrates alternating currents into a timing capacitor.
// Phase represents its charge/discharge cycle. The saw buffer folds the
// falling half back into an ascending ramp. Outputs are normalized at the mixer.
enum CEM3340 {
    @inline(__always) static func triangle(phase: Float) -> Float {
        1 - abs(4 * phase - 2)
    }
}

// The SSM2030 charges a saw capacitor and uses a one-shot discharge.
// Its pseudo-triangle is a separate folded output with rounded corners.
enum SSM2030 {
    @inline(__always) static func triangle(phase: Float) -> Float {
        let fold = 1 - abs(4 * phase - 2)
        return fold * (1.18 - 0.18 * fold * fold)
    }
}

@inline(__always) private func oscillatorSaw(_ ramp: Float, circuit: VoiceCircuit?) -> Float {
    circuit == nil ? AnalogOscillatorShape.saw(ramp: ramp) : ramp
}

/// Two-sample polynomial BLEP at the actual fractional wrap/reset time.
/// Both ordinary waveform edges and partial-cycle hard-sync edges are corrected.
struct SyncEdgeOscillator {
    private var previous: Float=0
    // Specialized held-pulse path, optionally summed with saw, without a reset.
    // Edge order/arithmetic match the general solver without unused reset logic.
    @inline(__always) private mutating func heldWaveform(start: Double,step: Double,width: Float,widthStep: Float,saw: Bool,circuit: VoiceCircuit?) -> Float {
        let pw=Double(min(0.99,max(0.01,width))),prior=pw-Double(widthStep)
        let t=start-floor(start)
        let startSaw: Float=saw ? oscillatorSaw(Float(2*t-1), circuit: circuit):0
        let jump: Float=(startSaw+(t<prior+Double(widthStep) ? 1:-1))-(startSaw+(t<prior ? 1:-1))
        var before: Float=jump*0.5,after: Float=0
        func edge(_ jump: Float,_ time: Double) {
            let t=Float(min(1,max(0,time)))
            before += jump*0.5*(1-t)*(1-t)
            after -= jump*0.5*t*t
        }
        let end=start+step
        if step>0 {
            if end>=1 { edge((saw ? -2:0)+2,(1-start)/step) }
            let q=start-pw,finish=q+step
            if q<0 && finish>=0 { edge(-2,(0-q)/step) }
            if q<1 && finish>=1 { edge(-2,(1-q)/step) }
        }
        let result=previous+before
        let endPhase=end-floor(end)
        previous=(saw ? oscillatorSaw(Float(2*endPhase-1), circuit: circuit):0)+(endPhase<pw ? 1:-1)+after
        return result
    }
    mutating func sample(start: Double,step: Double,resetFraction: Double?,width: Float,saw: Bool,pulse: Bool,widthStep: Float = 0,widthJump: Bool = false,circuit: VoiceCircuit? = nil) -> Float {
        if widthJump && pulse && resetFraction == nil {
            return heldWaveform(start:start,step:step,width:width,widthStep:widthStep,saw:saw,circuit:circuit)
        }
        let pw=Double(min(0.99,max(0.01,width)))
        var before: Float=0, after: Float=0
        var priorWidth=pw-Double(widthStep)
        var widthMotion=Double(widthStep)
        func value(_ phase: Double,_ time: Double = 1) -> Float {
            let t=phase-floor(phase),boundary=priorWidth+widthMotion*time
            return (saw ? oscillatorSaw(Float(2*t-1), circuit: circuit):0)+(pulse ? (t<boundary ? 1:-1):0)
        }
        func edge(_ jump: Float,_ time: Double) {
            let t=Float(min(1,max(0,time)))
            before += jump*0.5*(1-t)*(1-t)
            after -= jump*0.5*t*t
        }
        func segment(_ phase: Double,_ duration: Double,_ offset: Double) {
            guard step>0 && duration>0 else { return }
            let end=phase+step*duration
            if end>=1 {
                edge((saw ? -2:0)+(pulse ? 2:0),offset+(1-phase)/step)
            }
            if pulse {
                let relative=step-widthMotion
                let q=phase-(priorWidth+widthMotion*offset)
                let finish=q+relative*duration
                for boundary in 0...1 {
                    let crossing=Double(boundary)
                    if relative>0 && q<crossing && finish>=crossing {
                        edge(-2,offset+(crossing-q)/relative)
                    } else if relative<0 && q>=crossing && finish<crossing {
                        edge(2,offset+(crossing-q)/relative)
                    }
                }
            }
        }
        if widthJump && pulse {
            let jump=value(start,1)-value(start,0)
            priorWidth=pw; widthMotion=0
            edge(jump,0)
        }
        let end: Double
        if let fraction=resetFraction {
            let time=1-fraction
            segment(start,time,0)
            let resetPhase=start+step*time
            edge(value(0,time)-value(resetPhase,time),time)
            segment(0,fraction,time)
            end=step*fraction
        } else {
            segment(start,1,0)
            end=start+step
        }
        let result=previous+before
        previous=value(end)+after
        return result
    }
}

private struct FixedPitchControls: Equatable {
    let ratioA: Float
    let ratioB: Float
    let tuningRatio: Float
    let fineB: Float
    let lowFrequencyB: Float
    let trackB: Bool
    let trackFilter: Bool
}

private struct VoiceState {
    var note: Int = 60
    var active = false
    var held = false
    var samplePosition: Double = 0
    var age: UInt64 = 0
    var velocity: Float = 1
    var velocityGain: Float = 1
    var onsetProgress: Float = 1
    var fixedPitchTarget: Float?
    var fixedPitch = SIMD2<Float>(repeating: 261.63)
    var cachedHzA: Float = 261.63
    var cachedHzB: Float = 261.63
    var cachedKeyboardTrack: Float = 0
    var targetHz: Float = 261.63
    var glideHz: Float = 261.63
    var glide = PitchGlide()
    var subPhase: Double = 0
    var noisePulseA = SyncEdgeOscillator()
    var noiseSyncA = SyncEdgeOscillator()
    var noiseSourceB = SyncEdgeOscillator()
    var noisePulseB = SyncEdgeOscillator()
    var previousAdvanceB: Float?
    var previousWidthA: Float?
    var previousWidthB: Float?
    var phaseA: Double
    var phaseB: Double
    var card: VoiceCard
    var filterEnvelope = AnalogEnvelope()
    var ampEnvelope = AnalogEnvelope()
    var filterCoefficients = EnvelopeCoefficients(attack:0.01,decay:0.1,sustain:0.8,release:0.1,sr:192000)
    var ampCoefficients = EnvelopeCoefficients(attack:0.01,decay:0.1,sustain:0.8,release:0.1,sr:192000)
    var syncOscillator = SyncEdgeOscillator()
    var filterCoefficientTarget = EnvelopeCoefficients(attack:0.01,decay:0.1,sustain:0.8,release:0.1,sr:192000)
    var ampCoefficientTarget = EnvelopeCoefficients(attack:0.01,decay:0.1,sustain:0.8,release:0.1,sr:192000)
    var filter = CurtisFilter(rev2: true)
    var coefficientsInitialized = false
    var ladderFilter = LadderColorFilter()
    var dcInput: Float = 0, dcOutput: Float = 0
    init(index: Int) {
        card = VoiceCard(index:index)
        // Independent power-on phases; note gates never reset them.
        phaseA = Double(index+1)*0.75487766*2 * .pi
        phaseA.formTruncatingRemainder(dividingBy:2 * .pi)
        phaseB = Double(index+1)*0.56984029*2 * .pi
        phaseB.formTruncatingRemainder(dividingBy:2 * .pi)
    }
}

/// Converts normalized cutoff CV directly to prewarped integrator coefficients.
private struct CutoffCoefficientTable {
    private static let resolution = 2048
    private let values: [Float]
    private let rate: Float

    init(rate: Float) {
        self.rate = rate
        values = (0...Self.resolution).map { index in
            let hz = 20 * powf(1000, Float(index) / Float(Self.resolution))
            return tanf(.pi * min(rate * 0.2, hz) / rate)
        }
    }

    @inline(__always) func coefficients(_ normalized: Float) -> SIMD2<Float> {
        // At unusually low internal rates the ladder cap intersects the
        // knob range. Use the exact transfer at that rate to retain its knee.
        if rate < 100_000 {
            let hz = 20 * powf(1000, normalized)
            return SIMD2(tanf(.pi * min(rate * 0.4, hz) / rate), tanf(.pi * min(rate * 0.2, hz) / rate))
        }
        let position = normalized * Float(Self.resolution)
        let index = Int(position)
        let a = values[index]
        return SIMD2(repeating: a + (values[index + 1] - a) * (position - Float(index)))
    }
}

/// Fixed for one render-resource lifetime, including when AU events split a buffer.
private struct RenderRates {
    let host: Float
    let oversampling: Int
    let internalRate: Float
    let controlSlew, tuneSlew, dcPole, onsetStep, velocitySlew, retirementRelease: Float
    let noiseGain: Float
    let pinkPoles, pinkGains: SIMD3<Float>

    init(host: Float) {
        self.host = host
        oversampling = host <= 48_000 ? 8 : (host <= 96_000 ? 4 : 2)
        let sr = host * Float(oversampling)
        internalRate = sr
        controlSlew = -expm1f(-1 / (host * 0.004))
        tuneSlew = -expm1f(-1 / (host * 0.06))
        dcPole = expf(-2 * .pi * 5 / sr)
        onsetStep = 1 / (sr * 0.001)
        velocitySlew = -expm1f(-1 / (sr * 0.001))
        retirementRelease = -expm1f(-9.21034 / max(1, 0.005 * sr))
        noiseGain = sqrtf(sr / 48_000)
        let poles = SIMD3<Float>(0.99765, 0.963, 0.57)
        pinkPoles = SIMD3(powf(poles.x, 48_000 / sr), powf(poles.y, 48_000 / sr), powf(poles.z, 48_000 / sr))
        pinkGains = SIMD3<Float>(0.099046, 0.2965164, 1.0526913) * (1 - pinkPoles) / (1 - poles)
    }
}

/// Render-thread state. Ignore isolated deadline spikes, then recover more
/// slowly than we shed voices so a busy device does not cycle through limits.
private struct PolyphonyBudget {
    var limit = ExpressionParameters.minimumVoices
    private var overloaded = 0.0
    private var overloadedBuffers = 0
    private var spare = 0.0
    private var cooldown = 0.0
    private var shortBufferPressure = 0.0

    mutating func observe(elapsed: Double, duration: Double, demanding: Bool) {
        cooldown = max(0, cooldown - duration)
        let load = elapsed / duration
        // A sub-millisecond buffer leaves little room for the output graph.
        // Preserve evidence across short recoveries between bursts instead of
        // waiting for consecutive misses. A single late render still decays.
        let shortBuffer = duration < 0.001
        if shortBuffer && limit > ExpressionParameters.minimumVoices {
            if load >= 0.75 {
                shortBufferPressure += duration * min(4, (load - 0.7) * 8)
            } else {
                shortBufferPressure = max(0, shortBufferPressure - duration * 0.12)
            }
        } else {
            shortBufferPressure = 0
        }
        if load >= 0.9 {
            overloaded += duration
            overloadedBuffers += 1
        } else {
            overloaded = 0
            overloadedBuffers = 0
        }

        let sustainedOverload = overloaded >= 0.012 && overloadedBuffers >= 3
        if (sustainedOverload || shortBufferPressure >= 0.008), limit > ExpressionParameters.minimumVoices {
            limit -= 1
            shortBufferPressure = 0
            overloaded = 0
            overloadedBuffers = 0
            spare = 0
            cooldown = 3
        } else {
            let canRecover = demanding && cooldown == 0 && load < (shortBuffer ? 0.58 : 0.65)
            spare = canRecover ? spare + duration : 0
            if spare >= 0.12, limit < ExpressionParameters.maximumVoices {
                limit += 1
                spare = 0
            }
        }
    }
}

class ProphetLikeAudioUnit: AUAudioUnit {
    let effectStorage: SharedEffects
    private var effectsDSP: EffectsRackDSP?

    private let outputBus: AUAudioUnitBus
    private var outputBusArray: AUAudioUnitBusArray!
    private var inputBusArray: AUAudioUnitBusArray!
    let parameterStorage: SharedSynthParameters
    private var renderParameters = SynthParameters()

    private var twoPoleMix: Float = 0
    private var rates = RenderRates(host: 48_000)
    private var cutoffTable = CutoffCoefficientTable(rate: 384_000)
    private var voices = (0..<ExpressionParameters.maximumVoices).map { VoiceState(index: $0) }
    private var voiceLimit = ExpressionParameters.minimumVoices
    private var polyphony = PolyphonyBudget()

    // Read from the render thread after a callback for device diagnostics.
    var renderVoiceLimit: Int { voiceLimit }

    func recordRenderTime(since start: UInt64, frames: UInt32) {
        guard !isRenderingOffline, frames > 0, renderParameters.expression.enabled else { return }
        let elapsed = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) * 1e-9
        let demanding = voices.prefix(voiceLimit).allSatisfy(\.active)
        polyphony.observe(elapsed: elapsed, duration: Double(frames) / Double(rates.host), demanding: demanding)
    }
    private var decimator = VoiceDecimator(factor:4)
    private var smoothedControls = SIMD8<Float>.zero
    private var smoothedPolyMod = SIMD2<Float>.zero
    private var smoothedWheelMix: Float = 0
    private var controlsInitialized = false
    private var fixedPitchControls: FixedPitchControls?
    private var mixGain: Float = 0.18
    private var spectralOscillator = SpectralOscillatorBank()
    private var spectralBlend: Float = 0
    private var ageCounter: UInt64 = 0
    private var rrCursor: Int = 0

    private var lastAutoTuneTrigger: UInt32 = 0
    private var expressionPhase: Float = 0
    private var expressionAmounts = SIMD3<Float>.zero
    private var oscillatorAmounts = SIMD2<Float>.zero
    private var colorAmounts = SIMD4<Float>(0,0,0,1)
    private var lfoPhase: Double = 0
    private var pink = SIMD3<Float>(repeating: 0)
    private var referencePhase: Float = 0
    private var heldKeys = HeldMIDIKeys()
    // Fixed MIDI range: remember held-key dynamics for unison priority fallback.
    private var heldVelocities = [Float](repeating:1,count:128)
    private var lastUnison = false
    private let eventLock = NSLock()
    // UI writes under the mutex. Audio only attempts the lock and otherwise
    // continues with the previous state; event storage never grows in render.
    private var pendingEvents = [PendingNoteEvent](repeating:PendingNoteEvent(),count:256)
    private var renderEvents = [PendingNoteEvent](repeating:PendingNoteEvent(),count:256)
    private var pendingEventCount = 0
    private var pendingEventOverflow = false
    private var rngState: UInt32 = 0x1234ABCD

    convenience override init(componentDescription: AudioComponentDescription,
                              options: AudioComponentInstantiationOptions = []) throws {
        try self.init(componentDescription: componentDescription, options: options,
                      parameters: SharedSynthParameters(), effects: SharedEffects())
    }

    init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = [],
         parameters: SharedSynthParameters, effects: SharedEffects) throws {
        self.parameterStorage = parameters
        self.effectStorage = effects
        outputBus=try AUAudioUnitBus(format:AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!)
        try super.init(componentDescription:componentDescription,options:options)
        outputBusArray=AUAudioUnitBusArray(audioUnit:self,busType:.output,busses:[outputBus])
        inputBusArray=AUAudioUnitBusArray(audioUnit:self,busType:.input,busses:[])
    }
    // Only the AUv3 render thread uses these entry points/override; no queue lock.
    var renderParameterOverride: SynthParameters?
    // AUv3 allocation/reset: the host serializes these calls with rendering.
    // Reset clears preallocated history without building new DSP/storage.
    func resetHostPerformance(clearQueue:Bool = true) {
        if clearQueue { eventLock.lock();pendingEventCount=0;pendingEventOverflow=false;eventLock.unlock() }
        heldKeys.removeAll();lastUnison=false;rrCursor=0;ageCounter=0
        voiceLimit = ExpressionParameters.minimumVoices
        polyphony = PolyphonyBudget()
        oscillatorAmounts = .zero
        for i in heldVelocities.indices { heldVelocities[i]=1 }
        for i in voices.indices { voices[i]=VoiceState(index:i) }
        decimator.reset();effectsDSP?.reset();controlsInitialized=false
        lfoPhase=0;pink = .zero;referencePhase=0;expressionPhase=0
        rngState=0x1234ABCD;renderParameterOverride=nil
        spectralOscillator.reset()
        spectralBlend = 0
    }
    func hostNoteOn(_ note: Int, velocity: Float, parameters: SynthParameters) {
        updateVoiceMode(parameters)
        handleNoteOn(note, velocity: velocity, parameters: parameters)
    }

    func hostNoteOff(_ note: Int, parameters: SynthParameters) {
        updateVoiceMode(parameters)
        handleNoteOff(note, parameters: parameters)
    }

    private func updateVoiceMode(_ parameters: SynthParameters) {
        let available = isRenderingOffline ? ExpressionParameters.maximumVoices : polyphony.limit
        let limit = parameters.expression.enabled ? available : ExpressionParameters.minimumVoices
        let previousLimit = voiceLimit
        let changedLimit = limit != voiceLimit
        let changedUnison = parameters.unisonMode != lastUnison
        guard changedLimit || changedUnison else { return }

        voiceLimit = limit
        rrCursor %= limit
        lastUnison = parameters.unisonMode
        // Retire the extra slots on a short release so a mode change cannot cut
        // off an audible waveform at a block boundary.
        for index in limit..<voices.count { voices[index].held = false }

        if changedUnison || parameters.unisonMode {
            for index in 0..<limit { voices[index].held = false }
            let notes = heldKeys
            heldKeys.removeAll()
            for note in 0..<128 where notes.contains(note) {
                handleNoteOn(note, velocity: heldVelocities[note], parameters: parameters)
            }
        } else if limit > previousLimit {
            var remaining = min(limit - previousLimit, voices.prefix(limit).reduce(0) { $0 + ($1.active ? 0 : 1) })
            guard remaining > 0 else { return }
            for note in 0..<128 where heldKeys.contains(note) {
                if voices.prefix(limit).contains(where: { $0.held && $0.note == note }) { continue }
                handleNoteOn(note, velocity: heldVelocities[note], parameters: parameters)
                remaining -= 1
                if remaining == 0 { break }
            }
        }
    }

    override var outputBusses: AUAudioUnitBusArray { outputBusArray }
    override var inputBusses: AUAudioUnitBusArray { inputBusArray }
    override var latency: TimeInterval { 32 / Double(rates.host) }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        rates = RenderRates(host: Float(outputBus.format.sampleRate))
        cutoffTable = CutoffCoefficientTable(rate: rates.internalRate)
        polyphony = PolyphonyBudget()
        renderParameters = parameterStorage.snapshot()
        effectsDSP = EffectsRackDSP(sampleRate:rates.host)
        decimator = VoiceDecimator(factor:rates.oversampling)
        controlsInitialized = false
        spectralOscillator.reset()
        spectralBlend = 0
        oscillatorAmounts = .zero
        // A new device rate starts a new sample timeline; do not interpret the
        // previous resource lifetime's pulse width as an audio-rate movement.
        for i in voices.indices {
            voices[i].previousWidthA=nil; voices[i].previousWidthB=nil; voices[i].previousAdvanceB=nil
            voices[i].noisePulseA=SyncEdgeOscillator(); voices[i].noiseSyncA=SyncEdgeOscillator()
            voices[i].noiseSourceB=SyncEdgeOscillator(); voices[i].noisePulseB=SyncEdgeOscillator()
        }
    }

    override func deallocateRenderResources() {
        effectsDSP = nil
        super.deallocateRenderResources()
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        return { [weak self] flags, _, frameCount, _, outputData, _, _ in
            guard let self, let rack = self.effectsDSP else { return kAudioUnitErr_Uninitialized }
            let isStandalone = self.renderParameterOverride == nil
            let start = isStandalone ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0
            defer { if isStandalone { self.recordRenderTime(since: start, frames: frameCount) } }
            if let override=self.renderParameterOverride { self.renderParameters=override }
            else if let latest = self.parameterStorage.trySnapshot() { self.renderParameters = latest }
            let p = self.renderParameters
            let circuit = p.voiceCircuit
            let ssm = circuit == .ssm
            rack.prepare(from: self.effectStorage)
            var eventCount = 0
            var eventOverflow = false
            if self.eventLock.try() {
                eventOverflow = self.pendingEventOverflow
                if !eventOverflow {
                    eventCount = self.pendingEventCount
                    for index in 0..<eventCount { self.renderEvents[index] = self.pendingEvents[index] }
                }
                self.pendingEventCount = 0
                self.pendingEventOverflow = false
                self.eventLock.unlock()
            }
            if eventOverflow {
                // Never strand a held note if a producer floods the bounded queue.
                self.heldKeys.removeAll()
                for index in self.voices.indices { self.voices[index].held = false }
            }
            self.updateVoiceMode(p)
            for index in 0..<eventCount {
                let event = self.renderEvents[index]
                if event.on { self.handleNoteOn(event.note, velocity: event.velocity, parameters:p) }
                else { self.handleNoteOff(event.note, parameters:p) }
            }

            if p.autoTuneTrigger != self.lastAutoTuneTrigger {
                self.lastAutoTuneTrigger = p.autoTuneTrigger
                for i in self.voices.indices {
                    self.voices[i].card.tune()
                }
            }

            let rates = self.rates
            let cutoffTable = self.cutoffTable
            let hostRate = rates.host
            let sr = rates.internalRate
            let sampleRegion = p.sampleLoop.map { SampleRegion($0, rate: sr) }
            let cutoffNormRange: Float = log2f(1000)
            let expressionTarget = p.expression.amounts
            let colorTarget = p.expression.colorAmounts
            let expressionStep = 2 * Float.pi * p.expression.rateHz / hostRate
            let oscBLowFrequency = p.oscBLowFreqMode ? 0.4 * powf(75, p.oscBFrequency / 48) : 0
            let controlTarget = SIMD8(p.cutoffNorm,p.resonance,p.oscALevel,p.oscBLevel,p.noiseLevel,p.oscAPulseWidth,p.oscBPulseWidth,p.filterEnvAmount)
            let initializeControls = !self.controlsInitialized
            let twoPoleTarget: Float = p.mainFilterSlope == .db12 ? 1 : 0
            if initializeControls { self.twoPoleMix = twoPoleTarget }
            let polyTarget=SIMD2(p.polyModFilterEnv,p.polyModOscB)
            if initializeControls {
                self.smoothedControls=controlTarget; self.smoothedPolyMod=polyTarget
                self.smoothedWheelMix=p.wheelSourceMix
                self.controlsInitialized=true
            }
            let oscillatorTarget = p.expression.enabled
                ? SIMD2(ExpressionParameters.unit(p.expression.oscillatorColor), ExpressionParameters.unit(p.expression.mixerDrive))
                : .zero
            let spectralTarget = p.expression.enabled ? ExpressionParameters.unit(p.spectral?.blend ?? 0) : 0
            let spectralBalance = ExpressionParameters.unit(p.spectral?.balance ?? 0.5) * 2 - 1
            if initializeControls { self.spectralBlend = spectralTarget }
            if let settings = p.spectral, spectralTarget > 0 {
                self.spectralOscillator.prepare(rate: sr, oversampling: rates.oversampling, settings: settings)
            }
            let ratioA = powf(2,(p.oscAFrequency.rounded()-24)/12)
            let ratioB = powf(2,(p.oscBFrequency.rounded()-24)/12)
            let globalTune = p.masterTuneSemitones+p.pitchWheel*7
            let tuningRatio = powf(2,globalTune/12)
            let needsGlide=p.unisonMode && p.glideTime>0
            let pitchControls: FixedPitchControls? = needsGlide ? nil : FixedPitchControls(
                ratioA: ratioA, ratioB: ratioB, tuningRatio: tuningRatio, fineB: p.oscBFineCents,
                lowFrequencyB: oscBLowFrequency, trackB: p.oscBKeyboardTrack, trackFilter: p.filterKeyboardTrack)
            let refreshFixedPitch = initializeControls || pitchControls != self.fixedPitchControls
            self.fixedPitchControls = pitchControls
            let glideCoefficient = -expm1(-1/(Double(sr)*Double(max(0.001,p.glideTime))))
            // Keep the original five oscillators free-running. Extra voices
            // only cost DSP while sounding, including their retirement tails.
            var processingMask: UInt32 = 0b11111
            for index in ExpressionParameters.minimumVoices..<self.voices.count {
                if self.voices[index].active { processingMask |= 1 << index }
                else {
                    self.voices[index].coefficientsInitialized = false
                    self.voices[index].fixedPitchTarget = nil
                }
            }
            let targetMixGain = 0.18 * sqrtf(8 / Float(max(8, processingMask.nonzeroBitCount)))
            if initializeControls { self.mixGain = targetMixGain }
            for vi in self.voices.indices where processingMask & (1 << vi) != 0 {
                let card = self.voices[vi].card
                if !needsGlide && (refreshFixedPitch || self.voices[vi].fixedPitchTarget != self.voices[vi].targetHz) {
                    self.voices[vi].fixedPitchTarget = self.voices[vi].targetHz
                    // Keyboard scaling and panel tuning stay fixed for the
                    // segment. The two VCOs share the card's thermal drift.
                    let hz = self.voices[vi].targetHz * tuningRatio
                    self.voices[vi].glideHz = self.voices[vi].glide.advance(
                        target: hz, coefficient: glideCoefficient, enabled: false)
                    let a = hz * ratioA
                    let trackB = p.oscBKeyboardTrack ? hz : 261.6256 * tuningRatio
                    let b = p.oscBLowFreqMode ? oscBLowFrequency * (trackB / 261.6256) : trackB * ratioB
                    let scaleA = card.scaleError * log2f(max(0.01, a) / 261.6256)
                    let scaleB = card.scaleError * log2f(max(0.01, b) / 261.6256)
                    self.voices[vi].fixedPitch = SIMD2(a * exp2f(scaleA / 1200),
                                                       b * exp2f((p.oscBFineCents + scaleB) / 1200))
                    self.voices[vi].cachedKeyboardTrack = p.filterKeyboardTrack
                        ? log2f(max(0.001, hz / 261.6256)) / cutoffNormRange : 0
                }
                self.voices[vi].filterCoefficientTarget = EnvelopeCoefficients(
                    attack:p.envAAttack*card.filterTimes.x,decay:p.envADecay*card.filterTimes.y,
                    sustain:p.envASustain+card.filterSustain*p.envASustain*(1-p.envASustain),
                    release:p.releaseEnabled ? p.envARelease*card.filterTimes.z : 0.005,sr:sr,rev2Filter:true,ssm:ssm)
                self.voices[vi].ampCoefficientTarget = EnvelopeCoefficients(
                    attack:p.envBAttack*card.amplifierTimes.x,decay:p.envBDecay*card.amplifierTimes.y,
                    sustain:p.envBSustain+card.amplifierSustain*p.envBSustain*(1-p.envBSustain),
                    release:p.releaseEnabled ? p.envBRelease*card.amplifierTimes.z : 0.005,sr:sr,ssm:ssm)
                if initializeControls || !self.voices[vi].coefficientsInitialized {
                    self.voices[vi].coefficientsInitialized = true
                    self.voices[vi].filterCoefficients=self.voices[vi].filterCoefficientTarget
                    self.voices[vi].ampCoefficients=self.voices[vi].ampCoefficientTarget
                }
                // RELEASE off remains an immediate fast-release command.
                if vi >= self.voiceLimit {
                    self.voices[vi].filterCoefficientTarget.release = rates.retirementRelease
                    self.voices[vi].ampCoefficientTarget.release = rates.retirementRelease
                }
                if !p.releaseEnabled || vi >= self.voiceLimit {
                    self.voices[vi].filterCoefficients.release=self.voices[vi].filterCoefficientTarget.release
                    self.voices[vi].ampCoefficients.release=self.voices[vi].ampCoefficientTarget.release
                }
            }
            let lfoStep = (2.0 * Double.pi * Double(max(0.04, min(20, p.lfoRateHz)))) / Double(sr)

            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            guard buffers.count >= 2 else { return noErr }
            guard let left = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            guard let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            // A host may reuse the flags from a previous silent render.
            flags.pointee.remove(.unitRenderAction_OutputIsSilence)

            self.voices.withUnsafeMutableBufferPointer { voiceBuffer in
                for i in 0..<Int(frameCount) {
                    if self.spectralBlend != spectralTarget {
                        self.spectralBlend += (spectralTarget - self.spectralBlend) * rates.controlSlew
                        if abs(spectralTarget - self.spectralBlend) < 0.00001 {
                            self.spectralBlend = spectralTarget
                        }
                    }
                    if self.twoPoleMix != twoPoleTarget {
                        self.twoPoleMix += (twoPoleTarget - self.twoPoleMix) * rates.controlSlew
                        if abs(twoPoleTarget - self.twoPoleMix) < 0.00001 { self.twoPoleMix = twoPoleTarget }
                    }
                    self.mixGain += (targetMixGain - self.mixGain) * rates.controlSlew
                    self.smoothedControls += (controlTarget-self.smoothedControls)*rates.controlSlew
                    self.smoothedPolyMod += (polyTarget-self.smoothedPolyMod)*rates.controlSlew
                    self.smoothedWheelMix += (p.wheelSourceMix-self.smoothedWheelMix)*rates.controlSlew
                    let controls = self.smoothedControls
                    let noiseAmount=min(1,max(0,self.smoothedWheelMix*p.modWheel))
                    let noisePWMMix: Float = noiseAmount>0.000001 ? noiseAmount:0
                    self.expressionAmounts += (expressionTarget-self.expressionAmounts)*rates.controlSlew
                    self.expressionPhase += expressionStep
                    if self.expressionPhase >= 2 * .pi {
                        self.expressionPhase.formTruncatingRemainder(dividingBy: 2 * .pi)
                    }
                    if self.oscillatorAmounts != oscillatorTarget {
                        self.oscillatorAmounts += (oscillatorTarget-self.oscillatorAmounts)*rates.controlSlew
                        if oscillatorTarget == .zero && max(self.oscillatorAmounts.x,self.oscillatorAmounts.y)<0.000001 {
                            self.oscillatorAmounts = .zero
                        }
                    }
                    let oscillatorColor = self.oscillatorAmounts.x
                    let mixerDrive = self.oscillatorAmounts.y
                    self.colorAmounts += (colorTarget-self.colorAmounts)*rates.controlSlew
                    let expressionWave=(self.expressionAmounts.y == 0 && self.expressionAmounts.z == 0) ? 0:sinf(self.expressionPhase)
                    let motion = expressionWave*self.expressionAmounts.y*0.16
                    var hostVoices = processingMask
                    while hostVoices != 0 {
                        let vi = hostVoices.trailingZeroBitCount
                        hostVoices &= hostVoices - 1
                        voiceBuffer[vi].filterCoefficients.approach(voiceBuffer[vi].filterCoefficientTarget,coefficient:rates.controlSlew)
                        voiceBuffer[vi].ampCoefficients.approach(voiceBuffer[vi].ampCoefficientTarget,coefficient:rates.controlSlew)
                        voiceBuffer[vi].card.advance(seconds:1/Double(hostRate),tuneCoefficient:rates.tuneSlew)
                        if !needsGlide {
                            let drift = exp2f(voiceBuffer[vi].card.cents / 1200)
                            let pitch = voiceBuffer[vi].fixedPitch * drift
                            voiceBuffer[vi].cachedHzA = pitch.x
                            voiceBuffer[vi].cachedHzB = pitch.y
                        }
                    }
                    for _ in 0..<rates.oversampling {
                        self.lfoPhase += lfoStep
                        if self.lfoPhase > 2.0 * .pi {
                            self.lfoPhase -= 2.0 * .pi
                        }
                        let lfo = (p.lfoSaw ? self.evalLFO(phase: Float(self.lfoPhase), waveform: 1) : 0)
                            + (p.lfoTriangle ? self.evalLFO(phase: Float(self.lfoPhase), waveform: 0) : 0)
                            + (p.lfoSquare ? self.evalLFO(phase: Float(self.lfoPhase), waveform: 2) : 0)
                        let white = self.randBipolar()*rates.noiseGain
                        // Three-pole pinking filter. The mixer retains the white source.
                        self.pink = self.pink*rates.pinkPoles + SIMD3(repeating:white)*rates.pinkGains
                        let pinkNoise = (self.pink.x + self.pink.y + self.pink.z + white * 0.1848) * 0.2
                        let wheel = (lfo * (1-self.smoothedWheelMix) + pinkNoise * self.smoothedWheelMix) * p.modWheel

                        // The wheel voltage is shared by every voice on this sub-sample.
                        let wheelPitchRatio = p.lfoToOscA || p.lfoToOscB ? exp2f(wheel * 2) : 1
                        var outL: Float = 0

                        var internalVoices = processingMask
                        while internalVoices != 0 {
                            let vi = internalVoices.trailingZeroBitCount
                            internalVoices &= internalVoices - 1
                            voiceBuffer[vi].filterEnvelope.advance(gate:voiceBuffer[vi].held,coefficients:voiceBuffer[vi].filterCoefficients)
                            voiceBuffer[vi].ampEnvelope.advance(gate:voiceBuffer[vi].held,coefficients:voiceBuffer[vi].ampCoefficients)
                            if !voiceBuffer[vi].held && voiceBuffer[vi].ampEnvelope.level == 0 { voiceBuffer[vi].active = false }
                            let card = voiceBuffer[vi].card
                            var hzB=voiceBuffer[vi].cachedHzB
                            if needsGlide {
                                voiceBuffer[vi].glideHz = voiceBuffer[vi].glide.advance(
                                    target: voiceBuffer[vi].targetHz * tuningRatio, coefficient: glideCoefficient, enabled: true)
                                let trackB=p.oscBKeyboardTrack ? voiceBuffer[vi].glideHz:261.6256*tuningRatio
                                let baseB=p.oscBLowFreqMode ? oscBLowFrequency*(trackB/261.6256):trackB*ratioB
                                hzB=baseB*powf(2,(p.oscBFineCents+card.cents+card.scaleError*log2f(max(0.01,baseB)/261.6256))/1200)
                            }
                            if p.lfoToOscB { hzB *= wheelPitchRatio }
                            let pwB = min(0.99,max(0.01,controls[6]+card.pulseB + (p.lfoToPWB ? wheel*0.49 : 0)))
                            let widthStepB=pwB-(voiceBuffer[vi].previousWidthB ?? pwB)
                            voiceBuffer[vi].previousWidthB=pwB
                            var poly = self.smoothedPolyMod.x * voiceBuffer[vi].filterEnvelope.level
                            if self.smoothedPolyMod.y != 0 {
                                var sourcePulseB: Float=0
                                var sourceB = self.oscillator(phase:voiceBuffer[vi].phaseB, saw:p.oscBSaw, triangle:p.oscBTriangle, pulse:p.oscBPulse, width:pwB, step:min(0.45,hzB/sr),widthStep:widthStepB,pulseSample:&sourcePulseB,circuit:circuit)
                                if noisePWMMix>0 && p.lfoToPWB && p.oscBPulse && self.smoothedPolyMod.y>0.000001 {
                                    let currentStep=min(0.45,hzB/sr)
                                    sourceB += PWMPulse.heldCorrection(phase:voiceBuffer[vi].phaseB,
                                        step:voiceBuffer[vi].previousAdvanceB ?? currentStep,baselineStep:currentStep,
                                        width:pwB,widthStep:widthStepB,mix:noisePWMMix,history:&voiceBuffer[vi].noiseSourceB,originalPulse:sourcePulseB)
                                }
                                poly += self.smoothedPolyMod.y * sourceB
                            }
                            var hzA=voiceBuffer[vi].cachedHzA
                            if needsGlide {
                                let baseA=voiceBuffer[vi].glideHz*ratioA
                                hzA=baseA*powf(2,(card.cents+card.scaleError*log2f(max(0.01,baseA)/261.6256))/1200)
                            }
                            if p.polyModToFreqA { hzA *= exp2f(poly*4) }
                            if p.lfoToOscA { hzA *= wheelPitchRatio }

                            hzA = min(sr * 0.45, max(0.01, hzA))
                            hzB = min(sr * 0.45, max(0.01, hzB))
                            let stepA = hzA / sr
                            let stepB = hzB / sr
                            voiceBuffer[vi].previousAdvanceB = stepB
                            let startPhaseA = p.oscSync ? voiceBuffer[vi].phaseA / (2 * .pi) : 0
                            var syncFraction: Double?
                            let advanceA = (2.0 * .pi * Double(hzA)) / Double(sr)
                            let advanceB = (2.0 * .pi * Double(hzB)) / Double(sr)
                            voiceBuffer[vi].phaseA += advanceA
                            voiceBuffer[vi].phaseB += advanceB
                            // B is the master; preserve the fractional time since its wrap.
                            if p.oscSync && voiceBuffer[vi].phaseB >= 2.0 * .pi {
                                let fraction = (voiceBuffer[vi].phaseB - 2.0 * .pi) / advanceB
                                syncFraction=fraction
                                voiceBuffer[vi].phaseA = fraction * advanceA
                            }
                            if voiceBuffer[vi].phaseA >= 2.0 * .pi {
                                voiceBuffer[vi].phaseA -= 2.0 * .pi
                            }
                            if voiceBuffer[vi].phaseB >= 2.0 * .pi {
                                voiceBuffer[vi].phaseB -= 2.0 * .pi
                            }

                            let pwA = min(0.99,max(0.01,controls[5]+card.pulseA + (p.lfoToPWA ? wheel*0.49 : 0) + (p.polyModToPWA ? poly*0.49 : 0)))
                            let widthStepA=pwA-(voiceBuffer[vi].previousWidthA ?? pwA)
                            voiceBuffer[vi].previousWidthA=pwA
                            let correctedA=p.oscSync ? voiceBuffer[vi].syncOscillator.sample(start:startPhaseA,step:Double(stepA),
                                resetFraction:syncFraction,width:pwA,saw:p.oscASaw,pulse:p.oscAPulse,widthStep:widthStepA,circuit:circuit) : 0
                            var pulseA: Float=0,pulseB: Float=0
                            var oscA = p.oscSync ? correctedA : self.oscillator(phase:voiceBuffer[vi].phaseA, saw:p.oscASaw, triangle:false, pulse:p.oscAPulse, width:pwA, step:stepA,widthStep:widthStepA,pulseSample:&pulseA,circuit:circuit)
                            var oscB = self.oscillator(phase:voiceBuffer[vi].phaseB, saw:p.oscBSaw, triangle:p.oscBTriangle, pulse:p.oscBPulse, width:pwB, step:stepB,widthStep:widthStepB,pulseSample:&pulseB,circuit:circuit)
                            if noisePWMMix>0 && p.lfoToPWA && p.oscAPulse {
                                if p.oscSync {
                                    let held=voiceBuffer[vi].noiseSyncA.sample(start:startPhaseA,step:Double(stepA),
                                        resetFraction:syncFraction,width:pwA,saw:p.oscASaw,pulse:true,
                                        widthStep:widthStepA,widthJump:true,circuit:circuit)
                                    oscA += (held-correctedA)*noisePWMMix
                                } else {
                                    oscA += PWMPulse.heldCorrection(phase:voiceBuffer[vi].phaseA,step:stepA,baselineStep:stepA,
                                        width:pwA,widthStep:widthStepA,mix:noisePWMMix,history:&voiceBuffer[vi].noisePulseA,originalPulse:pulseA)
                                }
                            }
                            if noisePWMMix>0 && p.lfoToPWB && p.oscBPulse {
                                oscB += PWMPulse.heldCorrection(phase:voiceBuffer[vi].phaseB,step:stepB,baselineStep:stepB,
                                    width:pwB,widthStep:widthStepB,mix:noisePWMMix,history:&voiceBuffer[vi].noisePulseB,originalPulse:pulseB)
                            }
                            if self.spectralBlend > 0 && voiceBuffer[vi].active {
                                let depth = min(1, max(0, 0.8
                                    + (p.lfoToPWA ? wheel * 0.5 : 0)
                                    + (p.polyModToPWA ? poly * 0.5 : 0)))
                                let spectral = self.spectralOscillator.sample(slot: vi, trigger: voiceBuffer[vi].age,
                                    phase: voiceBuffer[vi].phaseA / (2 * .pi), increment: hzA / sr,
                                    depth: depth, balance: spectralBalance, synced: syncFraction != nil)
                                let signal = spectral / sqrtf(1 + 0.65 * spectral * spectral)
                                oscA += (signal - oscA) * self.spectralBlend
                            }
                            voiceBuffer[vi].subPhase += Double.pi * Double(min(sr*0.45,voiceBuffer[vi].glideHz)) / Double(sr)
                            if voiceBuffer[vi].subPhase >= 2.0 * .pi {
                                voiceBuffer[vi].subPhase -= 2.0 * .pi
                            }
                            let sub: Float = self.expressionAmounts.x == 0 ? 0:sinf(Float(voiceBuffer[vi].subPhase))*self.expressionAmounts.x*0.6
                            if oscillatorColor > 0 {
                                let color = oscillatorColor
                                let commonGain = 1 + color*card.thermalOffset*0.012
                                // Apply asymmetry to the corrected audio waves. Poly-Mod
                                // and the hard-sync and PWM edge solvers keep their inputs.
                                oscA = (oscA + color*(0.075 + card.pulseA*8)*oscA*oscA)*commonGain
                                oscB = (oscB + color*(0.060 + card.pulseB*8)*oscB*oscB)*commonGain
                            }
                            var mix = oscA*controls[2] + oscB*controls[3] + white*controls[4] + sub
                            if let sampleRegion, voiceBuffer[vi].active {
                                let pitch = voiceBuffer[vi].glideHz
                                mix += sampleRegion.sample(position: &voiceBuffer[vi].samplePosition, hz: pitch)
                            }
                            if mixerDrive > 0 {
                                // Smooth compression with unity slope at zero.
                                mix /= sqrtf(1 + mixerDrive*0.18*mix*mix)
                            }
                            let kbTrack = needsGlide ? (p.filterKeyboardTrack ? log2f(max(0.001,voiceBuffer[vi].glideHz/261.6256))/log2f(1000):0) : voiceBuffer[vi].cachedKeyboardTrack
                            let wheelFilter = p.lfoToFilter ? wheel*0.5 : 0
                            let envFilter = controls[7]*voiceBuffer[vi].filterEnvelope.level + (p.polyModToFilter ? poly*0.5 : 0)
                            var cutoffNorm = controls[0] + kbTrack + wheelFilter + envFilter + motion + (card.filterOctaves+card.filterDrift)/cutoffNormRange
                            cutoffNorm = min(0.99, max(0.001, cutoffNorm))
                            let coefficients = cutoffTable.coefficients(cutoffNorm)
                            let resonance = controls[1] * card.resonanceGain
                            let filterInput = mix + white * 0.0000001
                            var filtered = voiceBuffer[vi].filter.process(filterInput, tangent: coefficients.x, resonance: resonance, circuit: circuit)
                            // Both taps use the same four-stage feedback and
                            // capacitor state, including during slope changes.
                            if self.twoPoleMix > 0 {
                                let twoPole = voiceBuffer[vi].filter.twoPoleOutput
                                filtered = self.twoPoleMix == 1 ? twoPole : filtered + (twoPole - filtered) * self.twoPoleMix
                            }
                            if self.colorAmounts.x > 0.000001 {
                                let color = voiceBuffer[vi].ladderFilter.process(filterInput, tangent: coefficients.y,
                                    resonance: resonance, drive: self.colorAmounts.y,
                                    feedback: self.colorAmounts.z, slope: self.colorAmounts.w)
                                filtered += (color-filtered)*self.colorAmounts.x
                            }
                            // AC coupling removes pulse-width DC before the final VCA.
                            let coupled = filtered-voiceBuffer[vi].dcInput+rates.dcPole*voiceBuffer[vi].dcOutput
                            voiceBuffer[vi].dcInput = filtered; voiceBuffer[vi].dcOutput = coupled
                            let envelope = voiceBuffer[vi].ampEnvelope.level
                            let voiceOut = ssm
                                ? AnalogSignalPath.ssmAmplifier(coupled, envelope: envelope, gain: card.amplifierGain)
                                : AnalogSignalPath.amplifier(coupled, envelope: envelope, gain: card.amplifierGain)
                            // Slew changes on a reused voice; first attacks keep their exact gain.
                            if voiceBuffer[vi].velocityGain != voiceBuffer[vi].velocity {
                                let delta=voiceBuffer[vi].velocity-voiceBuffer[vi].velocityGain
                                voiceBuffer[vi].velocityGain = abs(delta)<0.000001 ? voiceBuffer[vi].velocity:
                                    voiceBuffer[vi].velocityGain+delta*rates.velocitySlew
                            }
                            var gain = voiceBuffer[vi].velocityGain
                            let onset = voiceBuffer[vi].onsetProgress
                            if onset < 1 {
                                // Start continuously at zero even with a very fast VCA attack.
                                gain *= onset*onset*(3-2*onset)
                                voiceBuffer[vi].onsetProgress = min(1,onset+rates.onsetStep)
                            }
                            outL += voiceOut*gain
                        }
                        self.decimator.push(outL*self.mixGain)
                    }
                    var mono = self.decimator.output()
                    self.referencePhase += 2 * .pi * 440 / hostRate
                    if self.referencePhase >= 2 * .pi {
                        self.referencePhase.formTruncatingRemainder(dividingBy: 2 * .pi)
                    }
                    if p.referenceA440 {
                        let reference = sinf(self.referencePhase)*0.35
                        mono += reference*0.18
                    }

                    // Linear pan preserves the mono sum and avoids a loudness jump.
                    let pan = expressionWave*self.expressionAmounts.z
                    let processed=rack.process(SIMD2(mono*(1-pan),mono*(1+pan)))
                    let volume=min(1,max(0,p.masterVolume))
                    left[i]=processed.x*volume
                    right[i]=processed.y*volume
                }
            }
            self.effectStorage.reportLoop(state:rack.loopState,seconds:rack.loopSeconds)
            return noErr
        }
    }

    // UI events are consumed on the render thread; the UI never mutates voices.
    func noteOn(_ midi: Int, velocity: Float) {
        guard velocity.isFinite else { return }
        if velocity<=0 { noteOff(midi);return }
        enqueue(midi,on:true,velocity:min(1,velocity))
    }
    func noteOff(_ midi: Int) { enqueue(midi, on: false) }
    private func enqueue(_ midi: Int, on: Bool, velocity: Float = 1) {
        guard (0...127).contains(midi) else { return }
        eventLock.lock()
        if pendingEventCount < pendingEvents.count && !pendingEventOverflow {
            pendingEvents[pendingEventCount] = PendingNoteEvent(note:midi,on:on,velocity:velocity)
            pendingEventCount += 1
        } else { pendingEventOverflow = true }
        eventLock.unlock()
    }

    private func handleNoteOn(_ midi: Int, velocity: Float, parameters p: SynthParameters) {
        let previousLowest = heldKeys.min()
        heldKeys.insert(midi)
        heldVelocities[midi]=velocity
        let hz = 440.0 * powf(2.0, Float(midi - 69) / 12.0)
        if p.unisonMode {
            guard let lowest = heldKeys.min(), lowest != previousLowest || midi==lowest else { return }
            noteOnUnison(midi: lowest, hz: 440*powf(2,Float(lowest-69)/12), velocity: heldVelocities[lowest])
            return
        }

        ageCounter &+= 1

        var slot: Int? = nil
        for offset in 0..<voiceLimit {
            let idx = (rrCursor + offset) % voiceLimit
            if !voices[idx].active {
                slot = idx
                rrCursor = (idx + 1) % voiceLimit
                break
            }
        }
        if slot == nil { slot = (0..<voiceLimit).min { voices[$0].age < voices[$1].age } }
        guard let idx = slot else { return }
        let wasActive = voices[idx].active

        voices[idx].note = midi
        voices[idx].active = true
        voices[idx].held = true
        voices[idx].filterEnvelope.trigger()
        voices[idx].ampEnvelope.trigger()
        voices[idx].samplePosition = 0
        voices[idx].age = ageCounter
        voices[idx].velocity = min(1.0, max(0.0, velocity))
        voices[idx].targetHz = hz
        if !wasActive {
            voices[idx].onsetProgress = 0
            voices[idx].velocityGain=voices[idx].velocity
            voices[idx].glideHz = hz; voices[idx].glide.reset(hz)
            voices[idx].fixedPitchTarget = nil
        }
    }

    private func handleNoteOff(_ midi: Int, parameters p: SynthParameters) {
        let previousLowest = heldKeys.min()
        heldKeys.remove(midi)
        heldVelocities[midi]=1
        if p.unisonMode {
            if let lowest = heldKeys.min() {
                if lowest != previousLowest { noteOnUnison(midi: lowest, hz: 440*powf(2,Float(lowest-69)/12), velocity: heldVelocities[lowest]) }
            } else {
                for i in voices.indices where voices[i].active { voices[i].held = false }
            }
            return
        }
        for i in voices.indices where voices[i].active && voices[i].note == midi {
            voices[i].held = false
        }
    }

    private func oscillator(phase: Double, saw: Bool, triangle: Bool, pulse: Bool, width: Float, step: Float,
                            widthStep: Float = 0,pulseSample: inout Float,circuit: VoiceCircuit?) -> Float {
        let phase = Float(phase)
        let a=saw ? evalOsc(phase:phase,waveform:0,pulseWidth:width,step:step,circuit:circuit):0
        let b=triangle ? evalOsc(phase:phase,waveform:1,pulseWidth:width,step:step,circuit:circuit):0
        pulseSample=pulse ? evalOsc(phase:phase,waveform:2,pulseWidth:width,step:step,widthStep:widthStep):0
        return a+b+pulseSample
    }

    private func evalOsc(phase: Float, waveform: Int, pulseWidth: Float, step: Float, widthStep: Float = 0,circuit: VoiceCircuit? = nil) -> Float {
        switch waveform {
        case 1:
            let n = phase / (2.0 * .pi)
            switch circuit {
            case .cem: return CEM3340.triangle(phase: n)
            case .ssm: return SSM2030.triangle(phase: n)
            case nil: return AnalogOscillatorShape.triangle(phase: n)
            }
        case 2:
            return PWMPulse.sample(phase:phase/(2 * .pi),width:pulseWidth,step:step,widthStep:widthStep)
        default:
            let ramp = phase / .pi - 1
            let saw = oscillatorSaw(ramp, circuit: circuit)
            return saw - polyBLEP(phase / (2 * .pi), step)
        }
    }

    private func evalLFO(phase: Float, waveform: Int) -> Float {
        switch waveform {
        case 1: return ((phase / (2.0 * .pi)) * 2.0) - 1.0
        case 2: return phase < .pi ? 1.0 : -1.0
        default:
            let n = phase / (2.0 * .pi)
            return n < 0.5 ? ((n * 4.0) - 1.0) : (3.0 - (n * 4.0))
        }
    }

    private func polyBLEP(_ phase: Float, _ step: Float) -> Float {
        guard step > 0 else { return 0 }
        if phase < step {
            let t = phase / step
            return 2 * t - t * t - 1
        }
        if phase > 1 - step {
            let t = (phase - 1) / step
            return t * t + 2 * t + 1
        }
        return 0
    }

    private func randBipolar() -> Float {
        rngState = 1664525 &* rngState &+ 1013904223
        let u = Float(rngState & 0x00FFFFFF) / Float(0x00FFFFFF)
        return (u * 2.0) - 1.0
    }

    private func noteOnUnison(midi: Int, hz: Float, velocity: Float) {
        for i in 0..<voiceLimit {
            ageCounter &+= 1
            let wasActive = voices[i].active
            voices[i].note = midi
            voices[i].active = true
            voices[i].held = true
            voices[i].filterEnvelope.trigger()
            voices[i].ampEnvelope.trigger()
            voices[i].samplePosition = 0
            voices[i].age = ageCounter
            voices[i].velocity = min(1.0, max(0.0, velocity))
            voices[i].targetHz = hz
            if !wasActive {
                voices[i].onsetProgress = 0
                voices[i].velocityGain=voices[i].velocity
                voices[i].glideHz = voices[i].targetHz; voices[i].glide.reset(hz)
                voices[i].fixedPitchTarget = nil
            }
        }
    }
}

// Swift port of Spectral-Dynamics-Synthesis NativeEngine spectrum/voice/oscillator.
// The original 32 complex partials, five timbres and three sidebands run with
// the instrument's existing frequency, sync, envelopes and filter.
private struct SpectralOscillatorBank {
    private static let count = 32
    private static let tableSize = 2048
    private static let circle = (0...tableSize).map { index in
        let angle = 2 * Double.pi * Double(index) / Double(tableSize)
        return SIMD2(Float(cos(angle)), Float(sin(angle)))
    }
    private static let gradients = (1...count).map { sinf(Float($0) * 2.17) }
    private static let profiles: [(modulation: Float, ratio: Double, articulation: Float, interaction: Float)] = [
        (0.16, 0.271_828, 0, 0.08), (0.24, 0.5, 0, 0.14),
        (0.65, 0.271_828, 0, 0.55), (1, 2.0.squareRoot(), 1, 0.25),
        (0.8, 0.618_034, -1, 1.35)
    ]

    private struct Partial {
        var state = SIMD2<Float>.zero
        var output = SIMD2<Float>.zero
        var step = SIMD2<Float>.zero
    }

    private struct Slot {
        var partials = Array(repeating: Partial(), count: SpectralOscillatorBank.count)
        var trigger: UInt64 = 0
        var remaining = 0
        var age: Float = 0
        var motionPhase: Float = 0
        var modulationPhase = 0.0
        var modulationRatio = 0.0
        var sidebands = SIMD4<Float>.zero
        var sidebandSteps = SIMD4<Float>.zero

        mutating func reset() {
            for index in partials.indices { partials[index] = Partial() }
            trigger = 0
            remaining = 0
            age = 0
            motionPhase = 0
            modulationPhase = 0
            modulationRatio = 0
            sidebands = .zero
            sidebandSteps = .zero
        }
    }

    private let circle = Self.circle
    private let gradients = Self.gradients
    private var slots = (0..<ExpressionParameters.maximumVoices).map { _ in Slot() }
    private var source = Array(repeating: SIMD2<Float>.zero, count: count)
    private var controls: SpectralOscillatorSettings?
    private var rate: Float = 0
    private var interval = 32
    private var spread: Float = 0
    private var upward: Float = 0
    private var downward: Float = 0
    private var coupling: Float = 0
    private var motion: Float = 0
    private var ratio = 0.0
    private var articulation: Float = 0
    private var weights = SIMD4<Float>.zero

    mutating func reset() {
        for index in slots.indices { slots[index].reset() }
    }

    mutating func prepare(rate: Float, oversampling: Int, settings: SpectralOscillatorSettings) {
        let interval = 32 * oversampling
        if self.rate != rate || self.interval != interval {
            reset()
        } else if controls == settings {
            return
        }

        self.rate = rate
        self.interval = interval
        controls = settings
        let position = ExpressionParameters.unit(settings.timbre) * 4
        let left = Int(position)
        let right = min(left + 1, 4)
        let blend = position - Float(left)
        let lhs = Self.profiles[left]
        let rhs = Self.profiles[right]
        func mix(_ a: Float, _ b: Float) -> Float { a + (b - a) * blend }
        let interaction = mix(lhs.interaction, rhs.interaction)
        let tilt = ExpressionParameters.unit(settings.tilt)
        let transport = (ExpressionParameters.unit(settings.flow) * 2 - 1) * 16
        spread = ExpressionParameters.unit(settings.diffusion) * 18 * interaction
        upward = max(transport, 0) * interaction
        downward = max(-transport, 0) * interaction
        coupling = ExpressionParameters.unit(settings.coupling) * 24 * interaction
        motion = ExpressionParameters.unit(settings.motion) * (0.4 + interaction)
        ratio = lhs.ratio + (rhs.ratio - lhs.ratio) * Double(blend)
        articulation = mix(lhs.articulation, rhs.articulation)
        weights = Self.besselWeights(ExpressionParameters.unit(settings.modulation) * mix(lhs.modulation, rhs.modulation) * 2.5)

        for index in source.indices {
            let a = Self.drive(left, harmonic: index + 1, tilt: tilt)
            let b = Self.drive(right, harmonic: index + 1, tilt: tilt)
            source[index] = (a + (b - a) * blend) * 18
        }
    }

    private static func drive(_ profile: Int, harmonic: Int, tilt: Float) -> SIMD2<Float> {
        let n = Float(harmonic)
        switch profile {
        case 0: return SIMD2(harmonic == 1 ? 1.2 : 0, 0)
        case 1: return SIMD2(0, harmonic.isMultiple(of: 2) ? 0 : -0.95 / powf(n, 1.75 - tilt))
        case 2: return SIMD2(0, -0.72 / powf(n, 1.65 - tilt))
        case 3:
            let amplitude: Float
            switch harmonic {
            case 1: amplitude = 0.62
            case 2: amplitude = 0.18
            case 3: amplitude = 0.9
            case 5: amplitude = 0.67
            case 8: amplitude = 0.43
            case 13: amplitude = 0.24
            default: amplitude = 0
            }
            let phase = n * 1.37
            return SIMD2(cosf(phase), sinf(phase)) * (amplitude * (0.65 + tilt * 0.8))
        default:
            let distance = (n - (3 + 12 * tilt)) / 3.2
            let amplitude = (harmonic == 1 ? Float(0.44) : 0.02) + expf(-distance * distance) * 0.48
            let phase = 0.22 * n * n
            return SIMD2(cosf(phase), sinf(phase)) * amplitude
        }
    }

    private static func besselWeights(_ index: Float) -> SIMD4<Float> {
        let half = index * 0.5
        var initial: Float = 1
        var result = SIMD4<Float>.zero
        for order in 0...3 {
            if order > 0 { initial *= half / Float(order) }
            var term = initial
            var sum = initial
            for k in 1...8 {
                term *= -half * half / Float(k * (k + order))
                sum += term
            }
            result[order] = sum
        }
        return result
    }

    private mutating func update(_ index: Int) {
        let dt = Float(interval) / rate
        let inverseInterval = 1 / Float(interval)
        let motion = motion
        let gradients = gradients
        let source = source
        let spread = spread, upward = upward, downward = downward
        let coupling = coupling, articulation = articulation
        let ratio = ratio, weights = weights

        slots.withUnsafeMutableBufferPointer { slots in
            slots[index].age = min(60, slots[index].age + dt)
            let age = slots[index].age
            let metallicDecay = expf(-age * 3.8)
            let bloom = 1 - expf(-age * 1.8)
            slots[index].modulationRatio = ratio
            slots[index].motionPhase += dt * (0.15 + motion * 2.3)
            slots[index].motionPhase.formTruncatingRemainder(dividingBy: 1)
            let phaseMotion = motion * 25 * sinf(2 * .pi * slots[index].motionPhase)
            slots[index].sidebandSteps = (weights - slots[index].sidebands) * inverseInterval

            slots[index].partials.withUnsafeMutableBufferPointer { partials in
                // Retain the old lower neighbor while walking the preallocated bins.
                var lower = partials[0].state
                for bin in partials.indices {
                    let current = partials[bin].state
                    let upper = bin + 1 < partials.count ? partials[bin + 1].state : current
                    let laplacian = lower + upper - current * 2
                    let drift = (lower - current) * upward + (upper - current) * downward
                    let phase = SIMD2(-current.y, current.x) * (phaseMotion * gradients[bin])
                    let interaction = SIMD2(-laplacian.y, laplacian.x) * coupling
                    let damping = current * (10 + 35 * (current.x * current.x + current.y * current.y))
                    let upperWeight = Float(bin) / Float(bin + 2)
                    let metal = max(articulation, 0) * upperWeight * (1 - metallicDecay) * 0.92
                    let bloomLoss = max(-articulation, 0) * upperWeight * (1 - bloom) * 0.95
                    let drive = source[bin] * (1 - metal - bloomLoss)
                    let next = current + (drive + laplacian * spread + drift + phase + interaction - damping) * dt
                    let bounded = next * (1.2 / max(1.2, sqrtf(next.x * next.x + next.y * next.y)))
                    partials[bin].state = bounded
                    partials[bin].step = (bounded - partials[bin].output) * inverseInterval
                    lower = current
                }
            }
        }
    }

    @inline(__always) private static func rotate(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> SIMD2<Float> {
        SIMD2(a.x * b.x - a.y * b.y, a.y * b.x + a.x * b.y)
    }

    @inline(__always) private static func lookup(_ circle: [SIMD2<Float>], phase: Double) -> SIMD2<Float> {
        let position = phase * Double(tableSize)
        let index = min(Int(position), tableSize - 1)
        return circle[index] + (circle[index + 1] - circle[index]) * Float(position - Double(index))
    }

    mutating func sample(slot index: Int, trigger: UInt64, phase: Double, increment: Float,
                         depth: Float, balance: Float, synced: Bool) -> Float {
        if slots[index].trigger != trigger {
            slots[index].trigger = trigger
            slots[index].age = 0
        }
        if slots[index].remaining == 0 {
            update(index)
            slots[index].remaining = interval
        }
        slots[index].remaining -= 1

        let circle = circle
        let fundamental = Self.lookup(circle, phase: phase)
        var rotor = fundamental
        var carrier = SIMD2<Float>.zero
        let ratio = slots[index].modulationRatio
        let budget = 0.46 / Double(increment) - 3 * ratio
        slots[index].partials.withUnsafeMutableBufferPointer { partials in
            for bin in partials.indices {
                partials[bin].output += partials[bin].step
                let weight = Float(min(1, max(0, (budget - Double(bin) - 1) * 2)))
                carrier += Self.rotate(partials[bin].output, rotor) * weight
                rotor = Self.rotate(rotor, fundamental)
            }
        }

        let previousPhase = slots[index].modulationPhase
        let modPhase = synced ? phase * ratio : previousPhase + Double(increment) * ratio
        let wrapped = modPhase - floor(modPhase)
        slots[index].modulationPhase = wrapped
        slots[index].sidebands += slots[index].sidebandSteps
        let sidebands = slots[index].sidebands
        var modulation = SIMD2(sidebands[0], 0)
        for order in 1...3 {
            let sidePhase = wrapped * Double(order)
            let side = Self.lookup(circle, phase: sidePhase - floor(sidePhase))
            let upper = sidebands[order] * (1 + balance)
            let lower = sidebands[order] * (1 - balance) * (order.isMultiple(of: 2) ? 1 : -1)
            modulation += SIMD2(side.x * (upper + lower), side.y * (upper - lower))
        }
        return carrier.x + (Self.rotate(carrier, modulation).x - carrier.x) * depth
    }
}
