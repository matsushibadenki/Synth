# 多音レンダーの実出力 / Voice rendering on device output / 多声部设备输出

Mac内蔵出力を96 kHz・64フレームに設定。Extended/CEMで16鍵を入力し、Sync、Poly-Mod、最大共振、Ladder 60%、8秒リリース、全6 FXを使用した。自動発音数調整を有効にし、押鍵中にDimensionとリバーブの順序を1秒おきに交換した。各試行は実時間12秒。

The built-in Mac device ran at 96 kHz/64 frames. Extended/CEM requested 16 notes with adaptive polyphony enabled, Sync, Poly-Mod, maximum resonance, 60% Ladder, eight-second release and all six FX. Dimension and reverb exchanged order every second during the held chord. Runs lasted 12 wall-clock seconds.

Mac 内置输出为 96 kHz／64 帧。Extended/CEM 请求 16 键，开启自适应复音、Sync、Poly-Mod、最高共振、60% Ladder、8 秒释放和全部六个效果。按键期间每秒交换 Dimension 和混响的顺序，各试验为 12 秒实时间隔。

2つのCPU負荷ワーカーを一連の比較中に動かし続け、前後に基準音の対照を置いた。追加負荷は同じでも総負荷は変動した。期限と時刻は内蔵出力を駆動するAVAudioSourceNodeで測り、無音は実際にレンダーされた押鍵中のブロックから数えた。

Two CPU workers ran continuously across the comparison, with pilot tone controls before and after. Other machine load varied. The AVAudioSourceNode driving the device measured callback deadlines and timestamps. Silent held blocks count only callbacks that did render.

两条 CPU 工作进程在比较期间持续运行，前后测量基准音。其他系统负载仍波动。回调截止期限和时间戳在驱动内置设备的 AVAudioSourceNode 测量，静音块只统计实际渲染的按键区间。

| Run | DSP CPU p95 | Callback overruns | Timestamp gaps | Silent held blocks |
| --- | ---: | ---: | ---: | ---: |
| Before 1 | 0.621 ms | 17 | 1,051 | 0 |
| After 1 | 0.601 ms | 18 | 1,366 | 0 |
| After 2 | 0.628 ms | 46 | 1,544 | 0 |
| Before 2 | 0.636 ms | 35 | 1,119 | 0 |

各音源試行で配線変更は5回、押鍵中に観測した発音上限は5音。基準音の対照は前後とも期限超過・時刻欠落0件。軽量化後はCPU時間p95が両試行で短くなったが、期限超過・欠落イベントは増えた。欠落フレームの合計は1,932,445→1,750,176フレーム。イベント数と欠落フレーム数は、欠落の長さが異なるため同じ傾向になるとは限らない。

Each synth test issued five routing requests and observed a held voice cap of five. Pilot-tone controls had zero misses and gaps. The optimized runs had lower DSP CPU p95, more gap events, and fewer summed missing frames (1,932,445 to 1,750,176). Gap counts and gap lengths measure different aspects of continuity.

每次合成器试验发出五次路由切换，按键期间的复音上限为五。基准音无超时或时间戳缺口。优化后的 DSP CPU p95 下降，缺口事件增加，缺失帧总数由 1,932,445 减至 1,750,176。两种统计衡量的连续性特征不同。

追加改善では、ノート周波数と共通ピッチ設定が同じ場合に固定ピッチとキー追従値を再利用する。OSC Bの低周波設定・微調整、キー追従、ピッチベンド、ユニゾン・グライドのオン／オフ、離鍵と再発音を含む96 kHz・64フレームのオフライン比較で、Rev.2／CEM／SSMの出力ハッシュが一致した。

The follow-up reuses fixed per-voice pitch and filter tracking whenever note frequency and pitch controls are unchanged. The 96 kHz/64-frame offline hashes matched for Rev.2/CEM/SSM through oscillator B low-frequency and fine changes, tracking, pitch bend, unison glide toggles, release and retrigger.

后续优化在音符频率及公共音高设置不变时复用固定音高和滤波键盘跟踪。96 kHz／64 帧离线比较覆盖振荡器 B 低频与微调、键盘跟踪、弯音、齐奏滑音开关、离键与再触发，Rev.2／CEM／SSM 的输出哈希一致。

追加改善版の可聴A/Bは未完了。2ワーカーありの追加試行では、音源処理のない基準音が12秒・10秒の両方でタイムアウトした。追加ワーカーを外した8秒試行ではデバイスの形式確認が失敗した。これらの試行時はCPUアイドル0%、1分ロードアベレージは約329〜350。各試行の終了処理で48 kHz・512フレームへ戻した。

The follow-up audible A/B did not complete. Its pilot tone timed out in both 12- and 10-second runs with the two workers. An 8-second attempt without added workers failed device-format validation. System snapshots showed 0% idle and one-minute load averages of roughly 329–350. Each attempt restored 48 kHz/512 frames.

后续可听 A/B 未完成。两个工作进程下，12 秒和 10 秒的基准音试验均超时；去除额外工作进程的 8 秒试验未通过设备格式验证。系统快照的空闲率为 0%，1 分钟平均负载约 329–350。每次均恢复为 48 kHz／512 帧。
