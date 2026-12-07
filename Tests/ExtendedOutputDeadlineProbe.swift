// Opt in with --run-muted-output or --run-audible-output. Audible runs use reduced gain.
// Temporarily sets the default output device to 96 kHz and restores its prior rate/buffer.
// Use --cem --switch-slope for CEM transitions or --cem --fixed-12 for a 12 dB/oct control.
// Compile with the DSP sources, -O and -parse-as-library.
// Add -D SYNTH_TEST_HOST plus MIDIInputState.swift and HostedSynthAudioUnit.swift
// to measure the public AU render/scheduled MIDI path with the same patch.
import AVFoundation
import AudioToolbox
import Darwin
import CoreAudio
import Dispatch

private func seconds(_ clock: clockid_t) -> Double {
    var t=timespec();precondition(clock_gettime(clock,&t)==0)
    return Double(t.tv_sec)+Double(t.tv_nsec)*1e-9
}
private struct Point {
    var frames: UInt32=0
    var wall=0.0,cpu=0.0,sampleTime=0.0
    var entry=0.0, callback=0.0, sampleTimeValid=false
}
private final class Capture {
    let done=DispatchSemaphore(value:0)
    var points: [Point]
    var count=0,total: UInt64=0,frozen=false,overflow=false
    var status: OSStatus=0,qos: UInt32=0
    var heldSilentBlocks = 0
    var heldPeakStep: Float = 0
    var switchingPeakStep: Float = 0
    var previousSample: Float?
    var observedSwitches = 0
    var heldVoiceLimits = Array(repeating: 0, count: ExpressionParameters.maximumVoices + 1)
    var heldNonfiniteBlocks = 0
    let target: UInt64
    init(rate: Double,duration: Double) {
        target=UInt64(rate*duration)
        points=Array(repeating:Point(),count:Int(ceil(rate*duration/16))+2048)
    }
}
private func makeUnit(rate: Double, params: SharedSynthParameters) throws -> ProphetLikeAudioUnit {
    let fx=SharedEffects()
    params.set {
        $0.masterVolume=0.35
        if CommandLine.arguments.contains("--cem") { $0.voiceCircuit = .cem }
        if CommandLine.arguments.contains("--fixed-12") { $0.mainFilterSlope = .db12 }
        $0.expression.enabled=true;$0.expression.ladder=0.6
        $0.expression.oscillatorColor=0.5;$0.expression.mixerDrive=0.5;$0.expression.pan=0
        $0.envBRelease=8;$0.envARelease=8
        $0.oscSync=true;$0.oscAPulse=true;$0.oscBPulse=true
        $0.polyModOscB=0.7;$0.polyModToFreqA=true;$0.polyModToFilter=true;$0.polyModToPWA=true
        $0.resonance=1
    }
    var document=FXDocument.initial
    for i in 1...6 { document.nodes[i].settings.enabled=true }
    document.nodes[EffectKind.studio.rawValue].settings.mode=2
    fx.set(try document.configuration())
    #if SYNTH_TEST_HOST
    let unit = try HostedSynthAudioUnit(componentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_MusicDevice, componentSubType: 0x53303561,
        componentManufacturer: 0x53793035, componentFlags: 0, componentFlagsMask: 0))
    unit.parameterStorage.set { $0 = params.snapshot() }
    unit.effectStorage.set(try document.configuration(), document: document)
    unit.maximumFramesToRender = 512
    #else
    let unit=try ProphetLikeAudioUnit(componentDescription:AudioComponentDescription(
        componentType:kAudioUnitType_Generator,componentSubType:0x50723535,
        componentManufacturer:0x53796E74,componentFlags:0,componentFlagsMask:0),
        parameters: params, effects: fx)
    #endif
    try unit.outputBusses[0].setFormat(AVAudioFormat(standardFormatWithSampleRate:rate,channels:2)!)
    try unit.allocateRenderResources()
    for note in 48..<64 { sendNote(note, on: true, to: unit) }
    return unit
}
private func sendNote(_ note: Int, on: Bool, to unit: ProphetLikeAudioUnit) {
    #if SYNTH_TEST_HOST
    let bytes: [UInt8] = [on ? 0x90 : 0x80, UInt8(note), on ? 102 : 0]
    bytes.withUnsafeBufferPointer {
        unit.scheduleMIDIEventBlock!(AUEventSampleTimeImmediate, 0, 3, $0.baseAddress!)
    }
    #else
    if on { unit.noteOn(note, velocity: 0.8) }
    else { unit.noteOff(note) }
    #endif
}

private func summary(_ all: [Point],rate: Double,qos: UInt32) -> [String:Any] {
    let points=Array(all.dropFirst(20));precondition(!points.isEmpty)
    func percentile(_ values:[Double],_ fraction:Double)->Double {
        let sorted=values.sorted();return sorted[Int(Double(sorted.count-1)*fraction)]*1000
    }
    let over=points.filter { $0.wall>Double($0.frames)/rate }
    return ["callbacks":points.count,"qos_code":qos,
        "wall_overruns":over.count,"cpu_overruns":points.filter { $0.cpu>Double($0.frames)/rate }.count,
        "non_cpu_wall_overruns":over.filter { $0.cpu<=Double($0.frames)/rate }.count,
        "wall_p95_ms":percentile(points.map(\.wall),0.95),"wall_max_ms":points.map(\.wall).max()!*1000,
        "cpu_p95_ms":percentile(points.map(\.cpu),0.95),"cpu_max_ms":points.map(\.cpu).max()!*1000,
        "minimum_budget_ms":Double(points.map(\.frames).min()!)/rate*1000,
        "frame_histogram":Dictionary(grouping:points,by:{String($0.frames)}).mapValues(\.count)]
}
private func readProperty<T>(_ device:AudioObjectID,_ selector:AudioObjectPropertySelector,_ value:inout T) throws {
    var address=AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var size=UInt32(MemoryLayout<T>.size)
    let status=AudioObjectGetPropertyData(device,&address,0,nil,&size,&value)
    if status != noErr { throw NSError(domain:NSOSStatusErrorDomain,code:Int(status)) }
}
private func writeProperty<T>(_ device:AudioObjectID,_ selector:AudioObjectPropertySelector,_ value:T) throws {
    var address=AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var copy=value
    let status=AudioObjectSetPropertyData(device,&address,0,nil,UInt32(MemoryLayout<T>.size),&copy)
    if status != noErr { throw NSError(domain:NSOSStatusErrorDomain,code:Int(status)) }
}
@main private struct ExtendedOutputDeadlineProbe {
    static func main() throws {
        let audible = CommandLine.arguments.contains("--run-audible-output")
        guard audible || CommandLine.arguments.contains("--run-muted-output") else {
            print("Opt in with --run-muted-output or --run-audible-output")
            return
        }
        func argument(_ key:String)->String? {
            guard let i=CommandLine.arguments.firstIndex(of:key),i+1<CommandLine.arguments.count else { return nil }
            return CommandLine.arguments[i+1]
        }
        setbuf(stdout,nil)
        let duration=min(120,max(5,Double(argument("--seconds") ?? "30") ?? 30))
        let path=argument("--report") ?? "/tmp/synth-matched-deadline.json"
        let requestedFrames=UInt32(argument("--frames") ?? "64") ?? 64
        guard [64,128].contains(requestedFrames) else { throw NSError(domain:"Probe",code:1) }
        var deviceID=AudioDeviceID(0),oldFrames:UInt32=0,oldRate:Double=0
        try readProperty(AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice,&deviceID)
        try readProperty(deviceID,kAudioDevicePropertyBufferFrameSize,&oldFrames)
        try readProperty(deviceID,kAudioDevicePropertyNominalSampleRate,&oldRate)
        defer {
            do {
                try writeProperty(deviceID,kAudioDevicePropertyNominalSampleRate,oldRate)
                try writeProperty(deviceID,kAudioDevicePropertyBufferFrameSize,oldFrames)
                print("Restored device rate \(oldRate), frames \(oldFrames)")
            } catch { print("DEVICE RESTORE FAILED: \(error)") }
        }
        try writeProperty(deviceID,kAudioDevicePropertyNominalSampleRate,96000.0)
        try writeProperty(deviceID,kAudioDevicePropertyBufferFrameSize,requestedFrames)
        var actualFrames: UInt32 = 0
        var actualRate: Double = 0
        let formatDeadline = Date().addingTimeInterval(3)
        repeat {
            Thread.sleep(forTimeInterval: 0.05)
            try readProperty(deviceID, kAudioDevicePropertyBufferFrameSize, &actualFrames)
            try readProperty(deviceID, kAudioDevicePropertyNominalSampleRate, &actualRate)
        } while (actualFrames != requestedFrames || abs(actualRate - 96000) >= 1) && Date() < formatDeadline
        let engine=AVAudioEngine(),rate=engine.outputNode.inputFormat(forBus:0).sampleRate
        guard actualFrames==requestedFrames,abs(rate-96000)<1 else { throw NSError(domain:"Probe device format mismatch",code:2) }
        precondition(rate>0)
        let params = SharedSynthParameters()
        let unit=try makeUnit(rate:rate, params:params),capture=Capture(rate:rate,duration:duration)
        let switchSlope = CommandLine.arguments.contains("--switch-slope")
        #if SYNTH_TEST_HOST
        let render = unit.renderBlock
        let pathName = "public Audio Unit render and scheduled MIDI"
        #else
        let render = unit.internalRenderBlock
        let pathName = "standalone DSP"
        #endif
        let source=AVAudioSourceNode(format:unit.outputBusses[0].format) { silent,timestamp,frames,buffers in
            let entry = seconds(CLOCK_UPTIME_RAW)
            let phase = Double(capture.total) / rate
            let offset = phase - phase.rounded()
            let switching = switchSlope && phase > 0.8 && abs(offset) < 0.12
            var flags=AudioUnitRenderActionFlags(),time=timestamp.pointee
            let start=seconds(CLOCK_UPTIME_RAW),cpuStart=seconds(CLOCK_THREAD_CPUTIME_ID)
            #if SYNTH_TEST_HOST
            let status = render(&flags, &time, frames, 0, buffers, nil)
            #else
            let status = render(&flags, &time, frames, 0, buffers, nil, nil)
            #endif
            let cpu=seconds(CLOCK_THREAD_CPUTIME_ID)-cpuStart,wall=seconds(CLOCK_UPTIME_RAW)-start
            // Ignore startup and leave margin before note-off on the control thread.
            if status == noErr, capture.count >= 100, capture.total < capture.target / 2 - UInt64(rate / 4) {
                capture.heldVoiceLimits[unit.renderVoiceLimit] += 1
                let output = UnsafeMutableAudioBufferListPointer(buffers)
                if let samples = output[0].mData?.assumingMemoryBound(to: Float.self) {
                    var peak: Float = 0
                    for index in 0..<Int(frames) {
                        let value = samples[index]
                        if !value.isFinite { capture.heldNonfiniteBlocks += 1; break }
                        peak = max(peak, abs(value))
                        if let previous = capture.previousSample {
                            let step = abs(value - previous)
                            if switching { capture.switchingPeakStep = max(step, capture.switchingPeakStep) }
                            else { capture.heldPeakStep = max(step, capture.heldPeakStep) }
                        }
                        capture.previousSample = value
                    }
                    if peak < 0.000001 { capture.heldSilentBlocks += 1 }
                }
            }
            silent.pointee = ObjCBool(!audible || flags.contains(.unitRenderAction_OutputIsSilence))
            if !capture.frozen {
                capture.status=status == noErr ? capture.status:status
                if capture.count<capture.points.count {
                    if capture.count == 0 { capture.qos=qos_class_self().rawValue }
                    capture.points[capture.count]=Point(frames:frames, wall:wall, cpu:cpu,
                        sampleTime:timestamp.pointee.mSampleTime, entry:entry,
                        callback:seconds(CLOCK_UPTIME_RAW)-entry,
                        sampleTimeValid:timestamp.pointee.mFlags.contains(.sampleTimeValid))
                    capture.count += 1;capture.total += UInt64(frames)
                } else { capture.overflow=true }
                if capture.total>=capture.target || capture.overflow {
                    capture.frozen=true;capture.done.signal()
                }
            }
            return status
        }
        engine.attach(source);engine.connect(source,to:engine.mainMixerNode,format:unit.outputBusses[0].format)
        engine.mainMixerNode.outputVolume = audible ? 0.2 : 0
        engine.prepare();try engine.start()
        print("Capturing output (audible: \(audible)): \(Int(rate)) Hz, \(duration) seconds")
        let holdStart = ProcessInfo.processInfo.systemUptime
        var switchTimes: [Double] = []
        if switchSlope {
            for second in 1..<Int(duration * 0.5) {
                Thread.sleep(forTimeInterval:max(0, holdStart + Double(second) - ProcessInfo.processInfo.systemUptime))
                let slope: MainFilterSlope? = second % 2 == 1 ? .db12 : nil
                #if SYNTH_TEST_HOST
                unit.parameterStorage.set { $0.mainFilterSlope = slope }
                #else
                params.set { $0.mainFilterSlope = slope }
                #endif
                switchTimes.append(seconds(CLOCK_UPTIME_RAW))
                capture.observedSwitches += 1
            }
        }
        Thread.sleep(forTimeInterval:max(0, holdStart + duration * 0.5 - ProcessInfo.processInfo.systemUptime))
        for note in 48..<64 { sendNote(note, on: false, to: unit) }
        let completed=capture.done.wait(timeout:.now()+duration+15) == .success
        engine.stop();unit.deallocateRenderResources()
        guard completed && !capture.overflow && capture.status==noErr else { throw NSError(domain:"Probe render failed",code:Int(capture.status)) }
        let device=Array(capture.points.prefix(capture.count))
        let measured=Array(device.dropFirst(20))
        let gaps: [[String: Double]] = zip(measured, measured.dropFirst()).compactMap { previous, next in
            guard previous.sampleTimeValid, next.sampleTimeValid else { return nil }
            let frames = next.sampleTime - previous.sampleTime - Double(previous.frames)
            guard abs(frames) > 0.5 else { return nil }
            var detail = ["offset_frames": frames, "capture_seconds": next.entry - device[0].entry,
                          "entry_spacing_ms": (next.entry - previous.entry) * 1000,
                          "previous_callback_ms": previous.callback * 1000,
                          "previous_render_ms": previous.wall * 1000,
                          "next_callback_ms": next.callback * 1000]
            if let closest = switchTimes.min(by: { abs($0-next.entry) < abs($1-next.entry) }) {
                detail["since_nearest_switch_ms"] = (next.entry - closest) * 1000
            }
            return detail
        }
        let gapHistogram = Dictionary(grouping: gaps, by: { String(Int($0["offset_frames"]!.rounded())) }).mapValues(\.count)
        var report:[String:Any]=["sample_rate":rate,"requested_frames":requestedFrames,"requested_seconds":duration,"muted":!audible,
            "device":summary(device,rate:rate,qos:capture.qos),"timestamp_gaps":gaps.count,"timestamp_offset_histogram":gapHistogram,"render_path":pathName,
            "scope":"Extended adaptive polyphony with sixteen requested notes, eight-second releases, Sync/Poly-Mod, high resonance, ladder and all FX. Note-off halfway through capture. Measures core callback, excluding downstream mixer/driver. Held signal is checked at the source; physical speaker signal is not recaptured. Device rate and buffer restored on completion/errors."]
        report["voice_circuit"] = CommandLine.arguments.contains("--cem") ? "cem" : "rev2"
        report["initial_slope_db_oct"] = CommandLine.arguments.contains("--fixed-12") ? 12 : 24
        report["timestamp_gap_events"] = gaps
        report["missing_sample_timestamps"] = measured.filter { !$0.sampleTimeValid }.count
        report["callback_max_ms"] = measured.map(\.callback).max()! * 1000
        report["callback_deadline_misses"] = measured.filter { $0.callback > Double($0.frames)/rate }.count
        report["held_voice_limit_histogram"] = Dictionary(uniqueKeysWithValues: capture.heldVoiceLimits.enumerated().filter { $0.element > 0 }.map { (String($0.offset), $0.element) })
        report["held_slope_switches"] = capture.observedSwitches
        if switchSlope {
            report["held_peak_sample_step_near_switch"] = capture.switchingPeakStep
            report["held_peak_sample_step_away_from_switch"] = capture.heldPeakStep
        }
        report["held_silent_blocks"] = capture.heldSilentBlocks
        report["held_nonfinite_blocks"] = capture.heldNonfiniteBlocks
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path))
        print("Report: \(path)")
    }
}
