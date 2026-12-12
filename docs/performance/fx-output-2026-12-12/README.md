# FX配線切り替えの実出力 / FX routing on device output / FX 路由设备输出

Macの内蔵オーディオ出力を96 kHz・64フレームに設定し、AVAudioEngineからCEM／Extendedを小音量で出力した。最大共振、Sync、Poly-Mod、Ladder 60%、8秒のリリース、全6エフェクトを使用。16鍵を前半に保持し、1秒ごとにDimensionとリバーブの順を交換した。切り替えの前後で6エフェクトすべてが信号経路に残る。

The Mac built-in device ran at 96 kHz/64 frames and played CEM in Extended mode at reduced volume. The patch used maximum resonance, Sync, Poly-Mod, 60% Ladder, eight-second releases, and all six effects. The probe requested 16 held notes for the first half, swapping Dimension and reverb every second while keeping all six effects routed.

Mac 内置设备设为 96 kHz／64 帧，以低音量播放 CEM Extended。音色使用最高共振、Sync、Poly-Mod、60% Ladder、8 秒释放和全部六个效果。前半段保持 16 键，每秒交换 Dimension 和混响的顺序，六个效果始终在线。

比較の両側に約10 msの配線切替フェードを入れ、FX設定の変更検知だけを変えた。処理時間・タイムスタンプ・波形の測定点はAVAudioSourceNode。スピーカーの音響波形は測定していない。試行後、デバイス設定を復元した。

Both builds used the same 10 ms routing fade. The A/B difference was forwarding only changed FX configurations to the DSP. Timing, timestamps, and waveform checks were taken at the AVAudioSourceNode. The probe restored the previous device configuration after each run.

两个版本使用相同的约 10 ms 路由淡化，A/B 仅比较是否只把已变更的效果配置送入 DSP。时序、时间戳和波形在 AVAudioSourceNode 测量，每次试验结束恢复设备设置。

## 初回の60秒比較 / Initial 60-second comparison / 首轮 60 秒比较

| Build | Route changes | Callback overruns | Timestamp gaps |
| --- | ---: | ---: | ---: |
| FX setup every segment | 29 | 124 | 3,259 |
| Revision-based FX setup | 29 | 85 | 2,581 |

変更前後の欠落のうち、配線操作から±20 ms以内は96件／81件。各試行の大半は切り替えから離れていた。計測中の負荷観測ではCPUのアイドルは約11%。この初回計測ではレンダー済みフレーム数で押鍵区間を判定していたため、欠落後の無音ブロックを押鍵中とみなすことがあった。押鍵中の無音判定には再試験を用いる。

Of the initial gaps, 96/81 occurred within ±20 ms of a routing command. Most occurred outside that window. A system-load snapshot during measurement showed approximately 11% CPU idle. The first probe classified held blocks by rendered-frame count, which drifts from key-off wall time when callbacks are skipped. Held-signal results use the revised probe.

首轮缺口分别有 96／81 处出现在路由操作的 ±20 ms 内，大部分位于切换窗口之外。测量期间系统负载快照显示 CPU 空闲约 11%。初版探针按已渲染帧数判定按键区间，跳过回调时会偏离实际离键时刻。按键期间的信号结果采用修正后的探针。

## 計測修正後 / With corrected hold timing / 修正按键时序后

すべて53,980コールバック、配線変更17回。押鍵中の観測上限は5音。36秒はレンダーされたサンプル数で、実経過時間は欠落分を含む。

All three runs measured 53,980 callbacks and 17 route changes. The observed held voice cap was five. Each run produced 36 seconds of rendered samples, with additional elapsed time due to skipped callbacks.

三次均测量 53,980 次回调与 17 次路由切换，按键期间观察到的复音上限为五。每次实际渲染 36 秒样本，回调缺失使经过时间增加。

| Build | Elapsed | Callback overruns | Timestamp gaps | Gaps within ±20 ms | Silent held blocks | DSP CPU p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| FX setup every segment | 49.67 s | 52 | 3,895 | 87 | 0 | 0.567 ms |
| Revision-based FX setup | 54.97 s | 86 | 3,434 | 60 | 0 | 0.567 ms |
| Revision-based setup and stable FX control cache | 41.39 s | 69 | 1,807 | 56 | 0 | 0.563 ms |

追加改善では、ノブ値と変換基数が同じ間だけ指数変換を再利用する。44.1／48／96 kHzのノブ変更・配線変更込みのオフライン出力ハッシュは追加改善前と一致。最終試行の押鍵中の非有限ブロックは0。切り替え前後±120 msにおける左チャンネルの最大サンプル差は0.00583で、区間外の0.00623を超えなかった。欠落は残り、各試行のホスト負荷は固定できていないため件数差を最適化の効果だけに帰属できない。

The added cache reuses exponentiation only when both the smoothed knob value and the base are unchanged. Offline hashes with control and route changes matched at 44.1/48/96 kHz. The final run had no non-finite held blocks. Peak left-channel sample steps were 0.00583 within ±120 ms of a switch and 0.00623 elsewhere. Timestamp gaps remain, and host load varied between runs.

新增缓存仅在平滑旋钮值和底数均不变时复用指数计算。包含控制与路由变化的离线哈希在 44.1／48／96 kHz 下一致。最终试验按键期间无非有限块，切换 ±120 ms 内和其他区间的左声道最大相邻采样差分别为 0.00583 和 0.00623。仍有时间戳缺口，且各试验间的宿主负载存在波动。
