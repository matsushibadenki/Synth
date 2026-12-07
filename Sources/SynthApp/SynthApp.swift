import SwiftUI

#if !SYNTH_AUDIO_UNIT
@main
struct SynthApp: App {
    @StateObject private var engine = SynthEngine()
    var body: some Scene {
        WindowGroup { ContentView(engine: engine) }
        #if os(macOS)
        .defaultSize(width: 1120, height: 920)
        #endif
    }
}

#endif

struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var engine: SynthEngine
    @State private var parameters = SynthParameters()
    @State private var selectedTab: WorkspaceTab = .synth
    @State private var selectedEffect: RackTab = .dimension
    @State private var programmerExpanded: Bool?
    @State private var showEditor = false
    @State private var showInfo = false
    @State private var selectedFile = 1
    @State private var bank = 1
    @State private var program = 1
    @State private var memoryStatus = ""

    private func title(_ names: [String]) -> String { instrumentText(names[0],names[1],names[2]) }
    private func binding(_ key: WritableKeyPath<SynthParameters,Float>) -> Binding<Double> {
        Binding(get:{ Double(parameters[keyPath:key]) },set:{ parameters[keyPath:key]=Float($0) })
    }
    private func binding(_ key: WritableKeyPath<SynthParameters,Bool>) -> Binding<Bool> {
        Binding(get:{ parameters[keyPath:key] },set:{ parameters[keyPath:key]=$0 })
    }
    private var controls: [PanelControl] {
        Rev3.knobs.map { item in
            PanelControl(label:item.label,title:title(item.names),value:binding(item.key),range:Double(item.range.lowerBound)...Double(item.range.upperBound),logarithmic:item.curve == 1,quantized:item.curve == 2,resetValue:Double(SynthParameters()[keyPath:item.key]))
        } + [
            PanelControl(label:"PITCH",title:instrumentText("Pitch wheel","ピッチホイール","弯音轮"),value:binding(\.pitchWheel),range:-1...1,resetValue:0),
            PanelControl(label:"MOD",title:instrumentText("Modulation wheel","モジュレーションホイール","调制轮"),value:binding(\.modWheel),range:0...1,resetValue:0)
        ]
    }
    private var switches: [PanelSwitch] {
        Rev3.switches.map { PanelSwitch(label:$0.label,title:title($0.names),value:binding($0.key)) }
    }

    var body: some View {
        ZStack {
            InstrumentFinish.backdrop.ignoresSafeArea()
            GeometryReader { viewport in
                let width = max(1, viewport.size.width - 32)
                let compact = width < 700 || viewport.size.height < 520
                let expanded = programmerExpanded ?? !compact
                VStack(spacing: 6) {
                    toolbar(panelWidth: width, short: viewport.size.height < 420)
                        .background(CabinetFinish())
                    HStack(spacing: 6) {
                        RackTabStrip(selection: $selectedTab)
                        programmerToggle(expanded: expanded)
                    }
                    .padding(.horizontal, 8)
                    .background(InstrumentFinish.recess)

                    if expanded {
                        if viewport.size.height < 420 {
                            ScrollView { programmerPanel }
                                .frame(height: min(88, viewport.size.height * 0.24))
                        } else {
                            programmerPanel
                        }
                    }

                    ScrollViewReader { scroll in
                        ScrollView {
                            VStack(spacing: 0) {
                                Color.clear.frame(height: 0).id("workspace-start")
                                VStack(spacing: 0) { workspace }
                                    .id(selectedTab)
                                    .transition(reduceMotion ? .identity : InterfaceMotion.panelTransition)
                            }
                            .animation(InterfaceMotion.panel.animation(reduced: reduceMotion), value: expanded)
                            .animation(InterfaceMotion.panel.animation(reduced: reduceMotion), value: selectedTab)
                            .animation(InterfaceMotion.selection.animation(reduced: reduceMotion), value: selectedEffect)
                        }
                        .onChange(of: selectedTab) { _ in
                            scroll.scrollTo("workspace-start", anchor: .top)
                        }
                        .onChange(of: selectedEffect) { _ in
                            if selectedTab == .fx {
                                scroll.scrollTo("workspace-start", anchor: .top)
                            }
                        }
                    }
                    .background(CabinetFinish())
                    .overlay(CabinetRails())

                    performanceKeyboard(width: width, height: viewport.size.height)
                        .layoutPriority(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
        .preferredColorScheme(.dark)
        .onReceive(engine.$midiControlEvent) { event in
            switch event {
            case let .pitch(value): parameters.pitchWheel=value
            case let .mod(value): parameters.modWheel=value
            default: break
            }
        }
        .onReceive(engine.$hostParameters) { next in
            if engine.isHosted,let next { parameters=next }
        }
        .alert(instrumentText("Audio could not start", "音源を起動できません", "无法启动音频"),isPresented:Binding(get:{engine.startupError != nil},set:{ if !$0 {engine.startupError=nil} })) {
            Button(instrumentText("Retry","再試行","重试")) { engine.start() }
            Button(instrumentText("Close","閉じる","关闭"),role:.cancel) { engine.startupError=nil }
        } message: { Text(engine.startupError ?? "") }
        .onAppear {
            if engine.isHosted { parameters=engine.sharedParams.snapshot();engine.start();return }
            if let data=UserDefaults.standard.data(forKey:"synth.expression.v1"),
               let expression=try? JSONDecoder().decode(ExpressionParameters.self,from:data) { parameters.expression=expression }
            loadProgram(); apply(); engine.start()
        }
    }

    private func programmerToggle(expanded: Bool) -> some View {
        let label = instrumentText("Programmer", "音色管理", "音色管理")
        return Button {
            programmerExpanded = !expanded
        } label: {
            Image(systemName: expanded ? "square.stack.fill" : "square.stack")
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(HardwareButtonStyle(selected: expanded))
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(expanded
            ? instrumentText("Expanded", "展開済み", "已展开")
            : instrumentText("Collapsed", "折りたたみ済み", "已折叠"))
    }

    private var programmerPanel: some View {
        ProgrammerPanel(file: $selectedFile, bank: $bank, program: $program,
                        status: memoryStatus, recall: loadProgram, record: saveProgram,
                        loadPreset: loadInstrumentPreset, compact: true)
            .transition(reduceMotion ? .identity : .opacity)
    }

    @ViewBuilder private var workspace: some View {
        switch selectedTab {
        case .synth:
            expressionPanel
            InstrumentPanel(controls: controls, switches: switches, enabled: engine.isRunning, changed: apply,
                            classic: !parameters.expression.enabled, extendedControls: parameters.expression.enabled,
                            accessory: instrumentAccessory,
                            onUnavailable: { showEditor = true })
            SampleLoopPanel(patch: $parameters.sampleLoop, changed: apply)
            DisclosureGroup(isExpanded: $showEditor) {
                nativeEditor
            } label: {
                Label(instrumentText("Parameter editor", "パラメーター編集", "参数编辑"),
                      systemImage: "slider.horizontal.3")
            }
            .help(instrumentText("Show or hide the parameter editor", "パラメーター編集を開閉する", "展开或收起参数编辑器"))
            .font(InstrumentFinish.legend())
            .tint(InstrumentFinish.muted)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        case .fx:
            Menu {
                ForEach(RackTab.allCases.filter { $0 != .synth && $0 != .patch }) { effect in
                    Button { selectedEffect = effect } label: {
                        Label(effect.title, systemImage: selectedEffect == effect ? "checkmark" : effect.icon)
                    }
                }
            } label: {
                Label(selectedEffect.title, systemImage: selectedEffect.icon)
                    .frame(minHeight: 36)
            }
            .help(instrumentText("Select an effect to edit", "編集するエフェクトを選ぶ", "选择要编辑的效果"))
            .accessibilityLabel(instrumentText("Effect", "エフェクト", "效果"))
            .accessibilityValue(selectedEffect.title)
            .padding(.horizontal, 16)
            EffectsWorkspace(rack: engine.effects, tab: selectedEffect,
                             openPatch: { selectedTab = .patch })
                .id(selectedEffect)
                .transition(reduceMotion ? .identity : .opacity)
        case .patch:
            EffectsPatchView(rack: engine.effects, editEffect: openEffect)
        }
    }

    private func instrumentAccessory(_ bank: Int) -> AnyView? {
        let extended = parameters.expression.enabled
        if bank == 6 {
            return AnyView(VStack(spacing: 4) {
                if extended { ExpressionBankControls(bank: bank, parameters: $parameters.expression, changed: apply) }
                mainFilterSlopeSelector
            })
        }
        guard extended && ExpressionPanel.banks.contains(bank) else { return nil }
        return AnyView(ExpressionBankControls(bank: bank, parameters: $parameters.expression, changed: apply))
    }

    private var mainFilterSlopeSelector: some View {
        let selected = parameters.mainFilterSlope ?? .db24
        return HStack(spacing: 6) {
            ForEach(MainFilterSlope.allCases, id: \.self) { slope in
                let title = "\(slope.rawValue) dB/oct"
                Button {
                    parameters.mainFilterSlope = slope == .db24 ? nil : slope
                    apply()
                } label: {
                    Text(title).fixedSize().padding(.horizontal, 5).frame(minHeight: 32)
                }
                .buttonStyle(HardwareButtonStyle(selected: selected == slope))
                .help(instrumentText("Set main filter to \(title)", "メインフィルターを \(title) に設定",
                                     "将主滤波器设为 \(title)"))
                .accessibilityAddTraits(selected == slope ? .isSelected : [])
            }
            Menu {
                Picker(instrumentText("Voice circuit", "ボイス回路", "声部电路"), selection: Binding(
                    get: { parameters.voiceCircuit },
                    set: { parameters.voiceCircuit = $0; apply() }
                )) {
                    Text("Rev.2").tag(nil as VoiceCircuit?)
                    Text("CEM3340 / CEM3320").tag(VoiceCircuit.cem as VoiceCircuit?)
                    Text("SSM2030 / 2040 / 2050 / 2020").tag(VoiceCircuit.ssm as VoiceCircuit?)
                }
            } label: {
                Text(parameters.voiceCircuit?.panelLabel ?? "REV 2").fixedSize()
            }
            .help(instrumentText("Select voice circuit", "ボイス回路を選択", "选择声部电路"))
        }
        .foregroundStyle(InstrumentFinish.ink)
    }

    private func performanceKeyboard(width: CGFloat, height: CGFloat) -> some View {
        let availableWidth = min(1200, max(1, width - 32))
        let keyboardHeight = min(height < 420 ? 96 : 156, max(1,height*0.24))
        let layout = PanelLayout(columns:availableWidth >= 600 ? 2 : 1,keyboardOnly:true)
        #if os(macOS)
        let keyCount = 37
        #else
        let keyCount = availableWidth < 600 && height >= width ? 15 : (availableWidth < 1000 ? 25 : 37)
        #endif
        let firstNote = keyCount == 15 ? 60 : 48
        let keyNotes = (firstNote..<(firstNote+keyCount)).filter { [0,2,4,5,7,9,11].contains($0%12) }

        return SharedMetalKeyboard(layout: layout, keyNotes:keyNotes, controls: controls,
                                   switches: switches.map { $0.value.wrappedValue },
                                   enabled: engine.isRunning, changed: apply,
                                   noteOn: { engine.playNote($0) }, noteOff: { engine.releaseNote($0) })
            .frame(width: availableWidth, height: keyboardHeight)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            .background(CabinetFinish())
            .overlay(CabinetRails())
    }

    private func openEffect(_ kind: EffectKind) {
        switch kind {
        case .synth:
            selectedTab = .synth
            return
        case .dimension: selectedEffect = .dimension
        case .sky, .time: selectedEffect = .ambience
        case .pedal: selectedEffect = .pedal
        case .ring: selectedEffect = .ring
        case .studio: selectedEffect = .studio
        default: return
        }
        selectedTab = .fx
    }

    private func toolbar(panelWidth: CGFloat, short: Bool) -> some View {
        ViewThatFits(in:.horizontal) {
            HStack(alignment:.center,spacing:8) { nameplate; Spacer(minLength:8); masterVolume(panelWidth:panelWidth,horizontal:true,short:short); utilityControls }
            HStack(spacing:8) {
                VStack(alignment:.leading,spacing:4) { nameplate; utilityControls }
                Spacer(minLength:0)
                masterVolume(panelWidth:panelWidth,horizontal:false,short:short)
            }
        }
        .padding(.horizontal,18).padding(.vertical,6)
        .overlay(alignment:.bottom) { Rectangle().fill(InstrumentFinish.metalEdge).frame(height:1).padding(.horizontal,12) }
    }
    private func masterVolume(panelWidth: CGFloat,horizontal: Bool,short: Bool) -> some View {
        let layout=PanelLayout(columns:PanelLayout.columns(for:panelWidth),showsKeyboard:false)
        return MasterVolumeControl(controls:controls,switches:switches.map { $0.value.wrappedValue },
                                   scale:min(short ? 30 : .greatestFiniteMagnitude, panelWidth/CGFloat(layout.width+0.4)),horizontal:horizontal,changed:apply)
    }
    private var nameplate: some View {
        HStack(spacing:10) {
            PanelScrew()
            VStack(alignment:.leading,spacing:1) {
                Text("SYNTH/05").font(InstrumentFinish.wordmark).tracking(1).foregroundStyle(InstrumentFinish.ink)
                Text("\(parameters.voiceCircuit?.panelLabel ?? "REV 2") · \(parameters.expression.enabled ? "5–16" : "5") VOICES / 2 VCO").font(InstrumentFinish.legend(8)).tracking(0.6).foregroundStyle(InstrumentFinish.muted)
            }.fixedSize()
        }
    }
    private var utilityControls: some View {
        HStack(spacing:6) {
            Button { showInfo.toggle() } label: { Image(systemName:"info.circle").frame(width:32,height:32) }
                .help(instrumentText("Controls","操作方法","操作说明"))
                .accessibilityLabel(instrumentText("Controls","操作方法","操作说明"))
                .popover(isPresented:$showInfo) {
                    VStack(alignment:.leading,spacing:12) {
                        Text(instrumentText("Drag knobs and wheels vertically. Double-click to restore their initial setting. Hold keys to play.","ノブとホイールは上下にドラッグ。ダブルタップで初期値に戻ります。鍵盤を押して演奏します。","上下拖动旋钮和控制轮，双击恢复初始值，按住琴键演奏。"))
                        Text(instrumentText("Extended adjusts polyphony between 5 and 16 voices to fit the audio buffer.",
                                            "Extendedは音声バッファの処理負荷に応じて、同時発音数を5〜16音に調整します。",
                                            "Extended根据音频缓冲区的处理负载，在5至16声部之间自动调整。"))
                        Text(engine.isHosted ? instrumentText("Audio Unit · MIDI and audio are managed by the host.","Audio Unit · MIDIと音声はホストが管理します。","Audio Unit · MIDI与音频由宿主管理。") : instrumentText(
                            "MIDI inputs: \(engine.midiSourceCount). All channels · Sustain CC64 · Mod CC1 · Pitch ±7 semitones. DAW destination: SYNTH/05.",
                            "MIDI入力: \(engine.midiSourceCount)。全チャンネル・サステインCC64・Mod CC1・ピッチ±7半音。DAW入力先: SYNTH/05。",
                            "MIDI输入：\(engine.midiSourceCount)。所有通道・延音CC64・调制CC1・弯音±7半音。DAW目标：SYNTH/05。"))
                        if let error=engine.midiError {
                            Text(instrumentText("MIDI unavailable", "MIDIを利用できません", "MIDI不可用")+" (\(error))")
                        }
                    }.padding(20).frame(idealWidth:280)
                }
            Button { parameters.autoTuneTrigger &+= 1; apply() } label: { Image(systemName:"tuningfork").frame(width:32,height:32) }
                .help(instrumentText("Tune oscillators","オシレーターをチューニング","振荡器调音"))
                .accessibilityLabel(instrumentText("Tune","チューニング","调音"))
            Button { parameters.referenceA440.toggle(); apply() } label: { Text("A-440").frame(width:46,height:32) }
                .buttonStyle(HardwareButtonStyle(selected:parameters.referenceA440))
                .help(instrumentText("440 Hz reference tone","440 Hz 基準音","440 Hz 参考音"))
                .accessibilityValue(parameters.referenceA440 ? instrumentText("On","オン","开"):instrumentText("Off","オフ","关"))
            Button(action:togglePower) { Image(systemName:"power").frame(width:32,height:32) }
                .disabled(engine.isHosted)
                .buttonStyle(HardwareButtonStyle(selected:engine.isRunning))
                .help(instrumentText("Power","電源","电源"))
                .accessibilityLabel(instrumentText("Power","電源","电源"))
                .accessibilityValue(engine.isRunning ? instrumentText("On","オン","开"):instrumentText("Off","オフ","关"))
        }.buttonStyle(HardwareButtonStyle())
    }

    private var expressionPanel: some View {
        ExpressionPanel(parameters:$parameters.expression,changed:apply)
    }

    private var nativeEditor: some View {
        VStack(alignment:.leading,spacing:18) {
            ForEach(Rev3.sections.indices,id:\.self) { index in
                VStack(alignment:.leading,spacing:8) {
                    if let accessory = instrumentAccessory(index) { accessory }
                    Text(Rev3.sections[index].title).font(.system(.caption,design:.monospaced)).foregroundStyle(.mint)
                    ForEach(Rev3.sections[index].knobs.filter { $0 != 25 },id:\.self) { knob in editorControl(knob) }
                    ForEach(Rev3.sections[index].switches,id:\.self) { index in
                        Toggle(switches[index].title,isOn:Binding(get:{switches[index].value.wrappedValue},set:{switches[index].value.wrappedValue=$0; apply()}))
                            .help(switches[index].title)
                    }
                }
            }
            editorControl(26)
            editorControl(27)
        }.padding(.vertical,12)
    }
    private func editorControl(_ index: Int) -> some View {
        let control=controls[index]
        return VStack(alignment:.leading,spacing:2) {
            HStack {
                Text(control.title).fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:4)
                Text(control.displayValue).monospacedDigit()
            }
            Slider(value:Binding(get:{control.normalized},set:{control.setNormalized($0); apply()}),in:0...1)
                .accessibilityLabel(control.title).accessibilityValue(control.displayValue)
                .help(control.title + " · " + control.displayValue)
        }
    }
    private func apply() {
        engine.applyParameters(parameters)
        if !engine.isHosted,let data=try? JSONEncoder().encode(parameters.expression) {
            UserDefaults.standard.set(data,forKey:"synth.expression.v1")
        }
    }
    private func togglePower() {
        if engine.isRunning { engine.stop() } else { engine.start(); apply() }
    }
    private var memoryKey: String { "synth.rev3.v1.\(selectedFile).\(bank).\(program)" }
    private func loadInstrumentPreset(_ preset: InstrumentPreset) {
        engine.noteOffCurrent()
        parameters=preset.applying(to:parameters)
        apply()
        memoryStatus=title(preset.names)
    }
    private func saveProgram() {
        do {
            try SampleProgramStore.save(JSONEncoder().encode(Rev3Program(parameters)), key: memoryKey)
        } catch {
            memoryStatus = instrumentText("Save failed", "保存できませんでした", "保存失败")
            return
        }
        memoryStatus=instrumentText("Recorded","保存しました","已保存")
    }
    private func loadProgram() {
        let stored: Data?
        do { stored = try SampleProgramStore.load(memoryKey) }
        catch {
            memoryStatus = instrumentText("Read failed", "読み込みに失敗しました", "读取失败")
            return
        }
        guard let data = stored else {
            let legacyKey="synth.preset.\(selectedFile == 1 ? "A":"B").\((bank-1)*8+program)"
            if selectedFile <= 2,let data=UserDefaults.standard.data(forKey:legacyKey),
               let migrated=Rev3Program.migratingLegacy(data),let next=migrated.applying(to:parameters) {
                parameters=next; apply()
                memoryStatus=instrumentText("Legacy sound adapted to Rev3; original retained","旧音色をRev3用に変換しました（元データは保持）","旧音色已适配Rev3，保留原数据")
            } else { memoryStatus=instrumentText("Empty program","空きプログラム","空音色位") }
            return
        }
        guard let program=try? JSONDecoder().decode(Rev3Program.self,from:data),let next=program.applying(to:parameters) else {
            memoryStatus=instrumentText("Could not read program","音色を読み込めませんでした","无法读取音色"); return
        }
        parameters=next; apply()
        memoryStatus=instrumentText("Recalled","読み込みました","已载入")
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView(engine:SynthEngine()).previewDevice("iPhone SE (3rd generation)")
        ContentView(engine:SynthEngine()).previewDevice("iPhone 16 Pro Max")
    }
}
