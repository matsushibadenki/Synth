# 96 kHz実出力の切り分け / 96 kHz output isolation / 96 kHz 输出排查

Macの内蔵出力とAVAudioEngineを96 kHz・64フレームに設定。可聴の基準音だけを出す対照と、Extended/CEMで16鍵を入力する音源経路を比較した。音源はSync、Poly-Mod、最大共振、Ladder 60%、全6 FX、8秒リリース。押鍵中はDimensionとリバーブの順序を1秒ごとに交換した。

The built-in device and AVAudioEngine ran at 96 kHz/64 frames. An audible pilot-tone source bypassed the synth for the control. The CEM/Extended path requested 16 notes with Sync, Poly-Mod, maximum resonance, 60% Ladder, all six FX and eight-second releases. During the hold, Dimension and reverb exchanged positions once per second.

Mac 内置输出和 AVAudioEngine 设为 96 kHz／64 帧。对照组输出可听基准音；CEM／Extended 组请求 16 键，开启 Sync、Poly-Mod、最高共振、60% Ladder、全部六个效果及 8 秒释放，按键时每秒交换 Dimension 和混响的顺序。

追加負荷なしの比較に続き、2つのCPU負荷プロセスを起動し、同じプロセスを動かしたまま変更前後を比較。負荷群の前後に基準音を置いた。他のシステム処理は継続していたため、追加負荷は揃えたが総負荷は変動した。測定点は出力機器を駆動するAVAudioSourceNode。物理スピーカーからの録音は行っていない。

The loaded run reused two continuously running CPU workers across both builds and bracketed the synth trials with the pilot tone. Added load was held constant. Other activity was left running and total system load could vary. Measurements were taken at the source callback driving the output device.

负载组在两个版本之间持续运行两个 CPU 工作进程，并在合成器试验前后播放基准音。额外负载一致，系统总负载仍可能变化。测量点为驱动设备的音源回调。

FXの遅延線は先頭31サンプルを末尾に複製し、32タップの補間窓を連続にした。44.1／48／96 kHzで全FX・ノブ変更・配線切り替えを含む64,000ステレオフレームの出力ハッシュは一致した。

The delay line mirrors its first 31 samples so the 32-tap window is contiguous. Before/after hashes matched for 64,000 stereo frames per rate at 44.1/48/96 kHz with all FX, control changes, and rerouting.

延迟线镜像前 31 个采样，使 32 抽头窗口连续。在 44.1／48／96 kHz 下，全部效果、参数与路由变化的每组 64,000 个立体声帧哈希前后一致。

## 実時間16秒の比較 / 16-second wall-clock runs / 16 秒实时间隔

| Added load | Signal | DSP CPU p95 | Callback overruns | Timestamp gaps | Silent held blocks |
| --- | --- | ---: | ---: | ---: | ---: |
| None | Pilot tone | 0.0015 ms | 0 | 0 | — |
| None | Synth before | 0.5960 ms | 14 | 1,463 | 0 |
| None | Synth after | 0.5800 ms | 10 | 1,723 | 0 |
| Two workers | Pilot tone before | 0.0016 ms | 0 | 0 | — |
| Two workers | Synth after | 0.5882 ms | 4 | 1,798 | 0 |
| Two workers | Synth before | 0.6619 ms | 84 | 1,932 | 0 |
| Two workers | Pilot tone after | 0.0015 ms | 0 | 0 | — |

変更後の2ワーカー試行では、1,798件の欠落のうち直前のコールバックが期限を超えていたのは4件、配線操作の±20 ms以内は32件。切り替え前後±120 msの最大サンプル差は0.00421、区間外は0.00479。無音0件は実際に処理した押鍵中のブロックに限る。基準音のみでは欠落を再現せず、音源処理を加えた状態で次のコールバックが遅れた。OS側の個別の遅延原因は未特定。全試行のCPUアイドル率のサンプルは0%で、音源稼働中の発音上限は5音だった。試験終了後、出力を48 kHz・512フレームへ復元した。

In the updated two-worker run, 4 of 1,798 gaps followed a callback over budget and 32 fell within ±20 ms of a route request. The largest sample step was 0.00421 within ±120 ms of a change and 0.00479 elsewhere. Zero silent blocks refers only to callbacks that did render while the notes were held. The pilot did not reproduce the gaps. Late callback delivery appeared with the synth active under contention, with the individual OS scheduling cause still unconfirmed. CPU idle snapshots were 0%, and the held voice limit remained five. The device was restored to 48 kHz/512 frames.

改进后的双工作进程试验中，1,798 处缺口中有 4 处紧接超时回调，32 处位于路由操作的 ±20 ms 内。切换 ±120 ms 内的最大相邻采样差为 0.00421，区间外为 0.00479。静音块为零仅统计实际渲染的按键回调。基准音未重现缺口，系统竞争下启用合成器时出现回调延迟，具体系统调度原因仍未确定。CPU 空闲快照为 0%，复音上限维持五声部。试验后恢复为 48 kHz／512 帧。
