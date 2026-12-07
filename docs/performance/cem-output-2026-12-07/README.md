# CEM出力の連続性 / CEM output continuity / CEM 输出连续性

macOSの内蔵出力を96 kHz・64フレームに設定し、AVAudioEngineからCEMモードのStandalone音源を可聴出力した。全FX、Sync／Poly-Mod、最大共振、Ladder 60%、8秒リリースで、16鍵を試行前半に保持した。切り替え試行は前半1秒ごとに12／24 dB/octを交互に選んだ。測定点はソースのレンダーコールバック。スピーカーの音響波形は収録していない。

The Mac’s built-in device ran at 96 kHz/64 frames with audible AVAudioEngine output from the standalone CEM engine. Each run requested 16 held notes for its first half, with all FX, Sync/Poly-Mod, maximum resonance, 60% Ladder and eight-second releases. Switching runs alternated slopes every second during the hold. Timing and signal checks were taken at the source callback.

Mac 内置输出设为 96 kHz／64 帧，由 AVAudioEngine 播放独立 CEM 引擎。前半段请求并保持 16 键，同时开启全部效果、同步／Poly-Mod、最高共振、60% Ladder 混合及 8 秒释放。切换试验在按键期间每秒交替切换斜率，时序与信号在源回调中测量。

| Run | Seconds | Switches | Timestamp gaps | Whole callback overruns | Silent held blocks | DSP CPU p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Before | 120 | 59 | 194 | 67 | 0 | 0.485 ms |
| Phase wrapping only | 120 | 59 | 600 | 72 | 0 | 0.550 ms |
| Phase wrapping only, fixed at 12 dB/oct | 60 | 0 | 0 | 0 | 0 | 0.470 ms |
| Phase wrapping and short-buffer headroom | 120 | 59 | 0 | 0 | 0 | 0.394 ms |
| Final build including SSM, CEM selected | 120 | 59 | 0 | 0 | 0 | 0.432 ms |

変更前の194件のうち190件は切り替え時刻から20 ms以上離れていた。67件は直前のコールバックが0.667 msを超え、残り127件では直前のコールバックが期限内だった。スロープの切り替えに同期した波形の突出は見つからず、以前の36秒試行の2件は発生時刻の情報がないため個別には帰属できない。

Of the 194 baseline gaps, 190 occurred more than 20 ms away from a switch. For 67 gaps the preceding callback exceeded its 0.667 ms budget. The 127 others had a preceding callback within budget. The original two gaps from the 36-second run lack the timing data required to assign an individual cause.

基线的 194 处缺口中，190 处距离切换超过 20 ms。67 处前一回调超过 0.667 ms 预算，另 127 处前一回调在预算内。最早 36 秒试验的两处缺口缺乏逐事件时序，无法分别归因。

改善後の120秒試行では発音上限が押鍵中の大半で8音、最終ビルドでの再試験では9音だった。処理負荷に応じて発音上限を動かし、発振器、フィルター、FXの計算精度を維持した。位相処理の最適化前後で、48／96 kHzのRev.2とCEMのオフライン・サンプルハッシュは一致した。

The adaptive limit was eight voices for most of the held section in the improved run and nine in the final-build repeat. The oscillator, filter and effects retain their numerical precision. Rev.2 and CEM offline sample hashes matched at 48 and 96 kHz before and after the phase-wrap optimization.

改进试验中，按键期间绝大部分时间的自适应上限为八声部，最终版本复测时为九。振荡器、滤波器和效果保持原计算精度。相位回绕优化前后，Rev.2 与 CEM 在 48 和 96 kHz 的离线采样哈希一致。
