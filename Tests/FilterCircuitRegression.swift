// Concatenate after Rev3Parameters, EffectsGraph, EffectsDSP and ProphetCore.
// This checks the circuit equations and acoustic behavior, not solver steps.
extension CurtisFilter {
    fileprivate var circuitCapacitors: SIMD4<Float> { capacitors }
}
func checkCircuitResidual(rev2: Bool) {
    var normal: Float=0, extreme: Float=0
    let curvature = rev2 ? SIMD4<Float>(3.24, 0.81, 0.81, 0.81) : SIMD4(repeating: 1.96)
    let compensation: Float = rev2 ? 0.16 : 0
    for sr: Float in [88200,192000,384000] {
        for cutoffRatio: Float in [0.0003,0.01,0.1,0.4] {
            for resonance: Float in [0,0.7,1,1.2] {
                var filter=CurtisFilter(rev2: rev2)
                let k=min(4.5,resonance*4.4)
                var previousCurrent = SIMD4<Float>.zero
                for n in 0..<2048 {
                    let ratio = n % 257 < 100 ? cutoffRatio : cutoffRatio * 0.001
                    let cutoff=max(5,sr*ratio),g=tanf(.pi*cutoff/sr)
                    let input:Float=n%513 == 0 ? 8 : 2*sinf(Float(n)*0.09)
                    let before=filter.circuitCapacitors
                    let output=filter.process(input,cutoff:cutoff,resonance:resonance,sampleRate:sr)
                    precondition(output.isFinite && abs(output)<4,"Circuit must remain bounded during overload and high resonance")
                    let y = filter.circuitCapacitors
                    let v=SIMD4(AnalogSignalPath.mixer(input)*(1+compensation*k)-k*y.w,y.x,y.y,y.z)-y
                    let current=v/(1+curvature*v*v).squareRoot()
                    let r = y - before - g * (previousCurrent + current)
                    previousCurrent = current
                    let error=max(max(abs(r.x),abs(r.y)),max(abs(r.z),abs(r.w)))
                    if cutoffRatio<=0.1 { normal=max(normal,error) } else { extreme=max(extreme,error) }
                }
            }
        }
    }
    print("OTA/capacitor equation residual: audio band \(normal), extreme cutoff \(extreme)")
    precondition(normal<0.00001 && extreme<0.00003,"Trapezoidal circuit solve must converge under modulation and overload")
}
func circuitGain(sr:Float,frequency:Float,cutoff:Float,resonance:Float,amplitude:Float,rev2:Bool=false,slope:MainFilterSlope = .db24)->Float {
    var filter = CurtisFilter(rev2: rev2)
    var inPhase = 0.0, quadrature = 0.0
    for n in 0..<Int(sr*0.3) {
        let phase = 2 * Double.pi * Double(frequency) * Double(n) / Double(sr)
        let sine = sin(phase)
        let input = amplitude * Float(sine)
        let fourth = filter.process(input,cutoff:cutoff,resonance:resonance,sampleRate:sr)
        let out = slope == .db12 ? filter.twoPoleOutput : fourth
        if n >= Int(sr * 0.1) {
            inPhase += Double(out) * sine
            quadrature += Double(out) * cos(phase)
        }
    }
    // Project onto the stimulus frequency to exclude DC and harmonic distortion.
    return Float(2 * hypot(inPhase, quadrature) / (Double(sr) * 0.2)) / amplitude
}
func checkCircuitResponse() {
    var gains=[Float]()
    for sr:Float in [192000,384000,768000] {
        let low=circuitGain(sr:sr,frequency:20,cutoff:1000,resonance:0,amplitude:0.001)
        let resonant=circuitGain(sr:sr,frequency:20,cutoff:1000,resonance:0.7,amplitude:0.001)
        let slope=20*log10f(circuitGain(sr:sr,frequency:4000,cutoff:1000,resonance:0,amplitude:0.001)/circuitGain(sr:sr,frequency:2000,cutoff:1000,resonance:0,amplitude:0.001))
        precondition(abs(low-0.65)<0.005)
        precondition(abs(resonant/low-1/(1+0.7*4.4))<0.005,"Feedback must retain natural bass loss")
        precondition(slope < -21 && slope > -24)
        gains.append(circuitGain(sr:sr,frequency:500,cutoff:1200,resonance:0.7,amplitude:1.4))
        print("Circuit \(sr) Hz: low gain \(low), bass ratio \(resonant/low), slope \(slope), driven gain \(gains.last!)")
    }
    precondition(gains.max()!/gains.min()!<1.01,"Driven circuit response must converge with sample rate")
    let quiet=circuitGain(sr:192000,frequency:100,cutoff:1000,resonance:0,amplitude:0.001)
    let hot=circuitGain(sr:192000,frequency:100,cutoff:1000,resonance:0,amplitude:4)
    precondition(hot<quiet*0.8 && hot>quiet*0.2)
    precondition(AnalogSignalPath.mixer(0)==0)
    var previous:Float = -2
    for n in -10000...10000 {
        let value=AnalogSignalPath.mixer(Float(n)*0.01)
        precondition(value>=previous && abs(value)<1.5)
        previous=value
    }
    print("Biased input: zero idle output, monotonic overload, driven gain \(hot)/\(quiet) passed")
}
checkCircuitResidual(rev2: false)
checkCircuitResidual(rev2: true)
checkCircuitResponse()

let rev2Bass = circuitGain(sr:384000,frequency:20,cutoff:1000,resonance:0.7,amplitude:0.001,rev2:true)
let rev3Bass = circuitGain(sr:384000,frequency:20,cutoff:1000,resonance:0.7,amplitude:0.001)
precondition((1.45...1.55).contains(rev2Bass/rev3Bass), "Rev.2 voicing should retain more low end with resonance")

for sr: Float in [352_800, 384_000] {
    let attack: Float = 0.1
    let coefficients = EnvelopeCoefficients(attack: attack, decay: 0.1, sustain: 0.5,
                                            release: 0.1, sr: sr, rev2Filter: true)
    var envelope = AnalogEnvelope()
    envelope.trigger()
    let midpoint = Int(sr * attack / 2)
    for _ in 0..<midpoint { envelope.advance(gate: true, coefficients: coefficients) }
    precondition((0.53...0.54).contains(envelope.level), "Earlier filter envelope attack should approach a linear ramp")
    for _ in 0..<midpoint { envelope.advance(gate: true, coefficients: coefficients) }
    precondition(envelope.level > 0.999, "Filter attack must preserve its time setting")
}
print("Rev.2 filter bass retention and near-linear filter attack passed")

for rate: Float in [96_000, 176_400, 192_000, 352_800, 384_000, 768_000] {
    let table = CutoffCoefficientTable(rate: rate)
    var maximumRelativeError: Float = 0
    for index in 10...9900 {
        let normalized = Float(index) / 10_000
        let hz = 20 * powf(1000, normalized)
        let expected = SIMD2(tanf(.pi * min(rate * 0.4, hz) / rate), tanf(.pi * min(rate * 0.2, hz) / rate))
        let error = simd_abs((table.coefficients(normalized) - expected) / expected)
        maximumRelativeError = max(maximumRelativeError, max(error.x, error.y))
    }
    precondition(maximumRelativeError < 0.00002, "Cutoff mapping must retain prewarp accuracy")
    print("Cutoff coefficient table at \(rate) Hz: relative error \(maximumRelativeError)")
}

for slope in MainFilterSlope.allCases {
    let lower = circuitGain(sr:384000,frequency:8000,cutoff:1000,resonance:0,amplitude:0.001,rev2:true,slope:slope)
    let upper = circuitGain(sr:384000,frequency:16000,cutoff:1000,resonance:0,amplitude:0.001,rev2:true,slope:slope)
    let rolloff = 20 * log10f(lower / upper)
    precondition(abs(rolloff - Float(slope.rawValue)) < 0.5, "Selected low-pass tap must match its stated slope")
    print("Main filter tap \(slope.rawValue) dB/oct: measured \(rolloff) dB/oct")
}

var twelvePolePatch = SynthParameters()
twelvePolePatch.mainFilterSlope = .db12
twelvePolePatch.voiceCircuit = .cem
let encodedProgram = try JSONEncoder().encode(Rev3Program(twelvePolePatch))
let recalledProgram = try JSONDecoder().decode(Rev3Program.self, from: encodedProgram)
precondition(recalledProgram.applying(to: SynthParameters())?.mainFilterSlope == .db12)
precondition(recalledProgram.applying(to: SynthParameters())?.voiceCircuit == .cem)
let legacyProgram = try JSONEncoder().encode(Rev3Program(SynthParameters()))
let legacyRecall = try JSONDecoder().decode(Rev3Program.self, from: legacyProgram)
precondition(legacyRecall.applying(to: twelvePolePatch)?.mainFilterSlope == nil)
precondition(legacyRecall.applying(to: twelvePolePatch)?.voiceCircuit == nil)

precondition([0, 0.25, 0.5, 0.75, 1].map(CEM3340.triangle) == [-1, 0, 1, 0, -1])
for rate: Float in [176400, 192000] {
    var filter = CurtisFilter(rev2: true)
    var energy: Float = 0
    for index in 0..<12000 {
        let input = 2 * sinf(Float(index) * 0.11)
        let cutoff: Float = index.isMultiple(of: 257) ? rate * 0.4 : 2800
        let output = filter.process(input, cutoff: cutoff, resonance: 1, sampleRate: rate, circuit: .cem)
        precondition(output.isFinite && abs(output) < 4 && filter.twoPoleOutput.isFinite)
        energy += output * output
    }
    precondition(energy > 0.01)
}
print("CEM capacitor waveform, high-resonance filter and program recall passed")

private func checkSSMCircuit() throws {
    precondition(abs(SSM2030.triangle(phase: 0.5) - 1) < 0.000001)
    precondition(SSM2030.triangle(phase: 0.125) < -0.5)
    var ssmEnvelope = AnalogEnvelope()
    let ssmCoefficients = EnvelopeCoefficients(attack: 0.05, decay: 0.1, sustain: 0.5, release: 0.2, sr: 48000, ssm: true)
    ssmEnvelope.trigger()
    var attackFrames = 0
    while ssmEnvelope.stage == .attack && attackFrames < 2500 {
        ssmEnvelope.advance(gate: true, coefficients: ssmCoefficients)
        attackFrames += 1
    }
    precondition(abs(attackFrames - 2400) <= 1, "The comparator must preserve the SSM envelope attack setting")
    let ssmVCA = AnalogSignalPath.ssmAmplifier(2, envelope: 1, gain: 1)
    precondition(ssmVCA < 2 && ssmVCA > 1)
    precondition(AnalogSignalPath.ssmAmplifier(2, envelope: 0.5, gain: 1) == ssmVCA * 0.5)
    precondition(AnalogSignalPath.ssmAmplifier(2, envelope: 0, gain: 1) == 0)
    var ssmFilter = CurtisFilter(rev2: true)
    var peak: Float = 0
    for index in 0..<12000 {
        let drive = 2 * sinf(Float(index) * 0.12)
        let cutoff: Float = index.isMultiple(of: 37) ? 64000 : 1100
        let output = ssmFilter.process(drive, cutoff: cutoff, resonance: 1, sampleRate: 192000, circuit: .ssm)
        precondition(output.isFinite && ssmFilter.twoPoleOutput.isFinite)
        peak = max(peak, abs(output))
    }
    precondition((0.01..<4).contains(peak))
    var ssmPatch = SynthParameters()
    ssmPatch.voiceCircuit = .ssm
    let ssmProgram = try JSONDecoder().decode(Rev3Program.self, from: JSONEncoder().encode(Rev3Program(ssmPatch)))
    precondition(ssmProgram.applying(to: twelvePolePatch)?.voiceCircuit == .ssm)
    print("SSM2030 oscillator fold, SSM2040 resonant filter, SSM2050 attack and SSM2020 gain passed")
}
try checkSSMCircuit()
