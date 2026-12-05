# メインフィルターの実出力検証 / Main filter output test / 主滤波器输出测试

## 48 kHz · macOSアプリ / Mac app / Mac 应用

SYNTH/05のExtendedで、MIDIノート48、52、55、59、60、64、67、71を保持。ハードSync、Poly-Modの周波数・パルス幅・フィルター経路、レゾナンス10.0、Dimension FX（Mix 35%）を併用しました。アプリのボタンで24→12→24→12→24と切り替え、Core Audioのプロセスタップでアプリのステレオ出力を収録しました。

Extended held MIDI notes 48, 52, 55, 59, 60, 64, 67 and 71 with hard sync, Poly-Mod routed to frequency, pulse width and filter, resonance at 10.0, and Dimension FX at 35% mix. The four switches used the app’s buttons. A Core Audio process tap captured its stereo output.

Extended 持续输入 MIDI 音符 48、52、55、59、60、64、67、71，开启硬同步，将 Poly-Mod 路由至频率、脉宽和滤波器，共振为 10.0，Dimension 效果混合量为 35%。使用应用按钮切换四次，并通过 Core Audio 进程分接采集立体声输出。

- 時刻欠落0。切り替えを含む区間の10 ms窓で無音0。最大サンプル間差分は切り替え付近0.138、定常区間0.136で、波形に明瞭なクリックを示す大きな突出はありませんでした。
- Zero timestamp gaps and zero silent 10 ms windows around switches. The largest sample step was 0.138 near switches and 0.136 in steady windows. No clear click-sized outlier was visible in this comparison.
- 时间戳缺口为 0，切换附近的 10 ms 静音窗口为 0。切换附近与稳定区间的最大相邻采样差分别为 0.138 和 0.136，未见明显的爆音尖峰。

[48 kHz capture metrics](app-output-48k.json)

## 96 kHz · 64 frames · 可聴デバイス出力 / Audible device output / 可听设备输出

専用プローブで同じExtendedエンジンを内蔵出力へ接続し、16鍵を要求しました。最大共振、Sync、Poly-Mod、Ladder 60%、全FX、8秒のリリースで24秒ずつ測定。切り替え試行では、押鍵中に1秒間隔で11回切り替えました。実際の同時発音数は負荷に応じて変動します。

A standalone probe drove the same Extended engine through the built-in output and requested 16 notes. Each run lasted 24 seconds with maximum resonance, Sync, Poly-Mod, 60% Ladder mix, all FX and an eight-second release. Switching runs toggled the slope 11 times at one-second intervals while the notes were held. The active voice count adapts to load.

独立探针将同一 Extended 引擎连接至内置输出，请求 16 键。每次测试 24 秒，使用最高共振、同步、Poly-Mod、60% Ladder 混合、全部效果及 8 秒释放。切换测试在按住音符时每秒切换一次，共 11 次。实际发声数随负载调整。

| Run | 64-frame callbacks | Deadline misses | Timestamp gaps | Silent held-note blocks |
| --- | ---: | ---: | ---: | ---: |
| [Switching](output-96k-64.json) | 35,980 | 27 | 281 | 0 |
| [Fixed at 24 dB/oct](output-96k-64-fixed.json) | 35,980 | 0 | 0 | 0 |
| [Switching repeat](output-96k-64-repeat.json) | 35,980 | 37 | 1,171 | 0 |

両切り替え試行で切り替え付近の最大サンプル間差分は定常区間より小さく、クリックを示す突出はありませんでした。時刻欠落は両試行で発生したため、この条件で途切れのない出力は確認できませんでした。測定点はプローブのレンダーコールバックです。内蔵スピーカーの音響は測定していません。

Both switching runs had smaller peak sample steps near transitions than away from them. Timestamp gaps repeated, so uninterrupted output could not be verified at this load. Timing and waveform checks were made at the probe render callback. No acoustic speaker measurement was taken.

两次切换测试中，切换附近的最大相邻采样差都小于稳定区间。两次均出现时间戳缺口，因此未能确认该负载下输出连续。时序与波形均在探针渲染回调中测量，未对扬声器做声学测量。
