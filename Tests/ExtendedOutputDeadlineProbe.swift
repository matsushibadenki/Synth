// Opt in with --run-muted-output or --run-audible-output. Audible runs use reduced gain.
// Use --device-only for a low-level pilot tone with no synth render.
// Use --switch-fx to swap two routed effects during held notes.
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
    var peak: Float = 0, peakStep: Float = 0
    var nonfinite = false, voiceLimit = 0
}
private final class Capture {
    let done=DispatchSemaphore(value:0)
    var points: [Point]
    var count=0,total: UInt64=0,frozen=false,overflow=false
    var status: OSStatus=0,qos: UInt32=0
    var previousSample: Float?
    var observedSwitches = 0
    let duration: Double
    init(rate: Double,duration: Double) {
        self.duration = duration
        points=Array(repeating:Point(),count:Int(ceil(rate*duration/16))+2048)
    }
}
private func makeUnit(rate: Double, params: SharedSynthParameters, document: FXDocument) throws -> ProphetLikeAudioUnit {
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
        let deviceOnly = CommandLine.arguments.contains("--device-only")
        let switchFX = !deviceOnly && CommandLine.arguments.contains("--switch-fx")
        var document = FXDocument.initial
        for i in 1...6 { document.nodes[i].settings.enabled = true }
        document.nodes[EffectKind.studio.rawValue].settings.mode = 2
        let originalFX = try document.configuration()
        var swapped = document
        // Exchange Dimension and reverb, keeping all six processors connected.
        let chain = [0, 2, 1, 3, 4, 5, 6, 8]
        swapped.edges = zip(chain, chain.dropFirst()).map { FXEdge(from: $0, to: $1, port: "in") }
        let alternateFX = try swapped.configuration()
        let unit=try makeUnit(rate:rate, params:params, document:document),capture=Capture(rate:rate,duration:duration)
        let switchSlope = !deviceOnly && CommandLine.arguments.contains("--switch-slope")
        #if SYNTH_TEST_HOST
        let render = unit.renderBlock
        let pathName = "public Audio Unit render and scheduled MIDI"
        #else
        let render = unit.internalRenderBlock
        let pathName = "standalone DSP"
        #endif
        let source=AVAudioSourceNode(format:unit.outputBusses[0].format) { silent,timestamp,frames,buffers in
            let entry = seconds(CLOCK_UPTIME_RAW)
            var flags=AudioUnitRenderActionFlags(),time=timestamp.pointee
            let start=seconds(CLOCK_UPTIME_RAW),cpuStart=seconds(CLOCK_THREAD_CPUTIME_ID)
            let status: OSStatus
            if deviceOnly {
                // Same AVAudioEngine and output graph. A quiet, continuous test
                // signal keeps this control on the audible output path.
                let output = UnsafeMutableAudioBufferListPointer(buffers)
                for channel in output {
                    guard let data = channel.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    for frame in 0..<Int(frames) {
                        data[frame] = 0.01 * sinf(Float((capture.total + UInt64(frame)) % 240) * (2 * .pi / 240))
                    }
                }
                status = noErr
            } else {
                #if SYNTH_TEST_HOST
                status = render(&flags, &time, frames, 0, buffers, nil)
                #else
                status = render(&flags, &time, frames, 0, buffers, nil, nil)
                #endif
            }
            let cpu=seconds(CLOCK_THREAD_CPUTIME_ID)-cpuStart,wall=seconds(CLOCK_UPTIME_RAW)-start
            var peak: Float = 0, peakStep: Float = 0
            var nonfinite = false
            if !capture.frozen, status == noErr {
                let output = UnsafeMutableAudioBufferListPointer(buffers)
                if let samples = output[0].mData?.assumingMemoryBound(to: Float.self) {
                    for index in 0..<Int(frames) {
                        let value = samples[index]
                        if !value.isFinite { nonfinite = true; break }
                        peak = max(peak, abs(value))
                        if let previous = capture.previousSample {
                            peakStep = max(peakStep, abs(value - previous))
                        }
                        capture.previousSample = value
                    }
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
                        sampleTimeValid:timestamp.pointee.mFlags.contains(.sampleTimeValid),
                        peak:peak, peakStep:peakStep, nonfinite:nonfinite, voiceLimit:unit.renderVoiceLimit)
                    capture.count += 1;capture.total += UInt64(frames)
                } else { capture.overflow=true }
                if capture.overflow || entry - capture.points[0].entry >= capture.duration {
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
        if switchSlope || switchFX {
            for second in 1..<Int(duration * 0.5) {
                Thread.sleep(forTimeInterval:max(0, holdStart + Double(second) - ProcessInfo.processInfo.systemUptime))
                if switchFX {
                    let forward = second % 2 == 0
                    unit.effectStorage.set(forward ? originalFX : alternateFX, document: forward ? document : swapped)
                }
                if switchSlope {
                    let slope: MainFilterSlope? = second % 2 == 1 ? .db12 : nil
                    #if SYNTH_TEST_HOST
                    unit.parameterStorage.set { $0.mainFilterSlope = slope }
                    #else
                    params.set { $0.mainFilterSlope = slope }
                    #endif
                }
                switchTimes.append(seconds(CLOCK_UPTIME_RAW))
                capture.observedSwitches += 1
            }
        }
        Thread.sleep(forTimeInterval:max(0, holdStart + duration * 0.5 - ProcessInfo.processInfo.systemUptime))
        let noteOffTime = seconds(CLOCK_UPTIME_RAW)
        for note in 48..<64 { sendNote(note, on: false, to: unit) }
        let completed=capture.done.wait(timeout:.now()+duration+15) == .success
        engine.stop();unit.deallocateRenderResources()
        guard completed && !capture.overflow && capture.status == noErr && capture.count > 20 else {
            throw NSError(domain: "Probe render failed", code: Int(capture.status), userInfo: [
                NSLocalizedDescriptionKey: "completed=\(completed), overflow=\(capture.overflow), callbacks=\(capture.count)"
            ])
        }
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
            "device":summary(device,rate:rate,qos:capture.qos),"timestamp_gaps":gaps.count,"timestamp_offset_histogram":gapHistogram,"render_path":deviceOnly ? "device pilot tone" : pathName,
            "scope":"Extended adaptive polyphony with sixteen requested notes, eight-second releases, Sync/Poly-Mod, high resonance, ladder and all FX. Note-off halfway through capture. Measures core callback, excluding downstream mixer/driver. Held signal is checked at the source; physical speaker signal is not recaptured. Device rate and buffer restored on completion/errors."]
        report["voice_circuit"] = CommandLine.arguments.contains("--cem") ? "cem" : "rev2"
        report["initial_slope_db_oct"] = CommandLine.arguments.contains("--fixed-12") ? 12 : 24
        report["timestamp_gap_events"] = gaps
        report["missing_sample_timestamps"] = measured.filter { !$0.sampleTimeValid }.count
        report["callback_max_ms"] = measured.map(\.callback).max()! * 1000
        report["callback_deadline_misses"] = measured.filter { $0.callback > Double($0.frames)/rate }.count
        // Wall-clock gates remain aligned even when the device skips callbacks.
        let held = measured.filter { $0.entry >= device[0].entry + 0.25 && $0.entry < noteOffTime - 0.25 }
        report["held_voice_limit_histogram"] = Dictionary(grouping: held, by: { String($0.voiceLimit) }).mapValues(\.count)
        report["held_slope_switches"] = switchSlope ? capture.observedSwitches : 0
        report["held_fx_route_switches"] = switchFX ? capture.observedSwitches : 0
        if switchSlope || switchFX {
            var near: Float = 0, away: Float = 0
            var next = 0
            for point in held {
                while next < switchTimes.count && switchTimes[next] < point.entry - 0.12 { next += 1 }
                if next < switchTimes.count && abs(switchTimes[next] - point.entry) <= 0.12 {
                    near = max(near, point.peakStep)
                } else {
                    away = max(away, point.peakStep)
                }
            }
            report["held_peak_sample_step_near_switch"] = near
            report["held_peak_sample_step_away_from_switch"] = away
        }
        report["held_silent_blocks"] = held.filter { !$0.nonfinite && $0.peak < 0.000001 }.count
        report["held_nonfinite_blocks"] = held.filter(\.nonfinite).count
        report["rendered_frames"] = capture.total
        report["elapsed_wall_seconds"] = measured.last!.entry - device[0].entry
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path))
        print("Report: \(path)")
    }
}
