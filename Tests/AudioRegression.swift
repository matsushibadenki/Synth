// Run with SampleLoop.swift, AnalogOscillatorShape.swift, Rev3Parameters.swift, EffectsGraph.swift, EffectsDSP.swift and ProphetCore.swift concatenated before this file (see README).
// Direct AU rendering exercises DSP without requiring an audio output device.
func checkEnvelope() {
    for sr: Float in [44100, 48000, 96000] {
        var envelope = AnalogEnvelope()
        envelope.trigger()
        for _ in 0..<Int(sr) {
            envelope.advance(gate: true, attack: 0.01, decay: 0.1, sustain: 0.35, release: 0.1, sr: sr)
        }
        precondition(abs(envelope.level - 0.35) < 0.001, "ADSR must remain at sustain")
        envelope.trigger()
        for _ in 0..<Int(sr * 0.02) {
            envelope.advance(gate: true, attack: 0.01, decay: 0.1, sustain: 0.35, release: 0.1, sr: sr)
        }
        precondition(envelope.level > 0.35, "Retrigger must restart attack")
        for _ in 0..<Int(sr * 0.2) {
            envelope.advance(gate: false, attack: 0.01, decay: 0.1, sustain: 0.35, release: 0.1, sr: sr)
        }
        precondition(envelope.level == 0, "Release must reach silence")
    }
}

func checkRender() throws {
    let parameters = SharedSynthParameters()
    let unit = try ProphetLikeAudioUnit(componentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Generator, componentSubType: 0x50723535,
        componentManufacturer: 0x53796E74, componentFlags: 0, componentFlagsMask: 0),
        parameters: parameters, effects: SharedEffects())
    for sr in [44100.0, 48000.0, 96000.0] {
        try unit.outputBusses[0].setFormat(AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!)
        try unit.allocateRenderResources()
        let buffer = AVAudioPCMBuffer(pcmFormat: unit.outputBusses[0].format, frameCapacity: 256)!
        let render = unit.internalRenderBlock
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        var peak: Float = 0
        for unison in [false, true] {
            for resonance: Float in [0, 0.5, 1] {
                parameters.set {
                    $0.unisonMode = unison; $0.resonance = resonance
                    $0.oscSync = true; $0.polyModOscB = 0.7; $0.polyModToFreqA = true; $0.polyModToPWA = true; $0.polyModToFilter = true
                    $0.lfoToPWA = true; $0.oscAPulse = true; $0.modWheel = 0.5
                }
                for note in [36, 48, 60, 72, 96] { unit.noteOn(note, velocity: 0.85) }
                for block in 0..<200 {
                    parameters.set { $0.cutoffNorm = Float(block) / 199 }
                    let status = render(&flags, &timestamp, 256, 0, buffer.mutableAudioBufferList, nil, nil)
                    precondition(status == noErr)
                    for channel in 0..<2 {
                        for i in 0..<256 {
                            let value = buffer.floatChannelData![channel][i]
                            precondition(value.isFinite && abs(value) <= 1, "Invalid output")
                            peak = max(peak, abs(value))
                        }
                    }
                    timestamp.mSampleTime += 256
                }
                parameters.set { $0.masterVolume = 0 }
                precondition(render(&flags, &timestamp, 256, 0, buffer.mutableAudioBufferList, nil, nil) == noErr)
                for channel in 0..<2 {
                    precondition((0..<256).allSatisfy { buffer.floatChannelData![channel][$0] == 0 }, "Master output must mute both channels")
                }
                parameters.set { $0.masterVolume = 1 }
                for note in [36, 48, 60, 72, 96] { unit.noteOff(note) }
            }
        }
        precondition(peak > 0.001, "Synth must produce audio")
        for _ in 0..<Int(sr / 256 * 2) {
            precondition(render(&flags, &timestamp, 256, 0, buffer.mutableAudioBufferList, nil, nil) == noErr)
        }
        precondition((0..<256).allSatisfy { abs(buffer.floatChannelData![0][$0]) < 0.0001 }, "Release must silence output")
        unit.deallocateRenderResources()
        print("Render passed: \(Int(sr)) Hz, peak \(peak)")
    }
}
checkSchema()
try checkRev3Behavior()
checkEnvelope()
try checkRender()
print("Audio regression checks passed")

func checkFastNoteOnset() throws {
    for unison in [false, true] {
        var patch = SynthParameters()
        patch.unisonMode = unison
        patch.envBAttack = 0.001
        patch.cutoffNorm = 0.94
        patch.oscAPulse = true
        let probe = try AudioProbe(patch)
        _ = probe.samples(1)
        probe.unit.noteOn(48, velocity: 1)
        let samples = probe.samples(3)
        let early = samples[32..<52]
        let peakStep = zip(early, early.dropFirst()).map { abs($1 - $0) }.max()!
        precondition(peakStep < 0.008, "Fast attack must not introduce a sharp onset step")
        precondition(rms(Array(samples.suffix(256))) > 0.01, "Onset fade must reach normal level")
    }
    print("Fast polyphonic and unison note onsets passed")
}

try checkFastNoteOnset()

func checkSampleOscillator() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384)!
    buffer.frameLength = buffer.frameCapacity
    for i in 0..<Int(buffer.frameLength) {
        buffer.floatChannelData![0][i] = sinf(Float(i) * 0.04)
        buffer.floatChannelData![1][i] = 0
    }
    do {
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
    let audio = try SampleAudio.read(url)
    precondition(audio.rate == 48_000 && audio.frames.count == Int(buffer.frameLength))
    precondition(abs(audio.frames[9000] - buffer.floatChannelData![0][9000] / 2) < 0.00001)
    var loop = SampleLoop(audio: audio)
    loop.start = 0.25
    loop.end = 0.5
    loop.root = 69
    loop.crossfade = false
    loop.gain = 0.5
    for reversed in [false, true] {
        loop.reversed = reversed
        for looping in [false, true] {
            loop.looping = looping
            // An octave up at twice the input rate visits each PCM frame exactly.
            let region = SampleRegion(loop, rate: 96_000)
            var position = 0.0
            for i in 0..<(region.count + 3) {
                let offset = i % region.count
                let frame = region.first + (reversed ? region.count - 1 - offset : offset)
                let expected = !looping && i >= region.count ? 0 : audio.frames[frame] * 0.5
                precondition(abs(region.sample(position: &position, hz: 880) - expected) < 0.00001)
            }
        }
    }

    loop.reversed = false
    loop.crossfade = true
    let smooth = SampleRegion(loop, rate: 48_000)
    precondition(smooth.overlap == 240)
    var position = Double(smooth.count - smooth.overlap / 2)
    let middle = (audio.frames[smooth.first + Int(position)] + audio.frames[smooth.first + smooth.overlap / 2]) / 4
    precondition(abs(smooth.sample(position: &position, hz: 440) - middle) < 0.00001)
    var p = SynthParameters()
    p.oscALevel = 0
    p.oscBLevel = 0
    p.noiseLevel = 0
    p.cutoffNorm = 1
    p.sampleLoop = loop
    let data = try JSONEncoder().encode(Rev3Program(p))
    try FileManager.default.removeItem(at: url)
    let recalled = try JSONDecoder().decode(Rev3Program.self, from: data).applying(to: SynthParameters())!
    precondition(recalled.sampleLoop == loop)
    let probe = try AudioProbe(recalled)
    probe.unit.noteOn(69, velocity: 1)
    precondition(rms(probe.samples()) > 0.001)
    print("WAV import, stereo downmix, trim, octave transposition, reverse, loop, one-shot, crossfade and program recall passed")
}

try checkSampleOscillator()

func checkSampleInterpolation() throws {
    for factor in [1, 2, 4] {
        // The three source frequencies all transpose to 15 kHz at the mixer.
        let cycles = 5.0 / Double(16 * factor)
        let frames = (0..<2048).map { Float(sin(2 * Double.pi * cycles * Double($0))) }
        let audio = try SampleAudio(name: "Tone", rate: 48_000, frames: frames)
        var patch = SampleLoop(audio: audio, gain: 1, root: 69, crossfade: false)
        for reverse in [false, true] {
            patch.reversed = reverse
            let region = SampleRegion(patch, rate: 384_000)
            var position = 0.0, squaredError = 0.0
            for _ in 0..<32768 {
                let phase = reverse ? Double(frames.count - 1) - position : position
                let expected = sin(2 * Double.pi * cycles * phase)
                let actual = region.sample(position: &position, hz: Float(440 * factor))
                squaredError += pow(Double(actual) - expected, 2)
            }
            precondition(squaredError / 32768 < 1e-7, "Bright loop interpolation exceeds −70 dBFS RMS error")
        }
    }
    // Faster-than-input reads must attenuate frequencies above the resampled Nyquist.
    let high = (0..<1024).map { Float(sin(2 * Double.pi * 0.375 * Double($0))) }
    let tone = try SampleAudio(name: "Stopband", rate: 48_000, frames: high)
    let region = SampleRegion(SampleLoop(audio: tone, gain: 1, root: 69, crossfade: false), rate: 48_000)
    var position = 0.0
    for _ in 0..<1024 { precondition(abs(region.sample(position: &position, hz: 880)) < 0.02) }

    // Padding outside a 2- or 8-frame selection must never bleed into the filter.
    let padded = [-1.0 as Float, -1] + Array(repeating: Float(0.4), count: 8) + Array(repeating: -1, count: 6)
    let short = try SampleAudio(name: "Trim", rate: 48000, frames: padded)
    for end in [0.25, 0.625] {
        for reverse in [false, true] {
            for fade in [false, true] {
                let patch = SampleLoop(audio: short, start: 0.125, end: end, gain: 1, root: 69, reversed: reverse, crossfade: fade)
                let loop = SampleRegion(patch, rate: 48_000)
                var position = 0.0
                for _ in 0..<100 { precondition(abs(loop.sample(position: &position, hz: 678) - 0.4) < 1e-6) }
            }
        }
    }
}
try checkSampleInterpolation()
func checkTransposedLoopSpectrum() throws {
    let frames = 1024
    func signal(_ position: Double) -> Float {
        let phase = 2 * Double.pi * position / 16
        return Float((sin(phase) + sin(3 * phase) + sin(5 * phase)) / 3)
    }
    let pcm = (0..<frames).map { signal(Double($0)) }
    let audio = try SampleAudio(name: "3, 9, 15 kHz", rate: 48_000, frames: pcm)
    for factor in [1, 2, 4] {
        for reverse in [false, true] {
            let patch = SampleLoop(audio: audio, gain: 1, root: 69, reversed: reverse, crossfade: false)
            let region = SampleRegion(patch, rate: 384_000)
            var actual = VoiceDecimator(factor: 8), reference = VoiceDecimator(factor: 8)
            var position = 0.0, error = 0.0
            for frame in 0..<2176 {
                for tick in 0..<8 {
                    let phase = Double(frame * 8 + tick) * Double(factor) / 8
                    reference.push(signal(reverse ? Double(frames - 1) - phase : phase))
                    actual.push(region.sample(position: &position, hz: Float(440 * factor)))
                }
                if frame >= 128 { error += pow(Double(actual.output() - reference.output()), 2) }
            }
            let db = 10 * log10(error / 2048)
            print("Sample transpose x\(factor), reverse \(reverse), RMS error \(db) dBFS")
            precondition(db < -75)
        }
    }
}
try checkTransposedLoopSpectrum()
