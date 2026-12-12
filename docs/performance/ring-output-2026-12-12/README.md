# Ring FX実出力 / Ring FX device output / Ring FX 设备输出

Mac内蔵出力を96 kHz・64フレームに設定。2つのCPU負荷プロセスを連続稼働させ、変更前→変更後→変更後→変更前の順で比較した。各試行は実時間12秒。前後に基準音だけの対照を置いた。他のシステム処理は継続していたため、追加負荷は同一でも総負荷は変動する。

Mac built-in output ran at 96 kHz/64 frames. Two CPU workers remained active throughout the before/after/after/before sequence. Each trial lasted 12 wall-clock seconds, bracketed by pilot-tone controls. Other work remained running, so total machine load could vary.

Mac 内置输出为 96 kHz／64 帧。两个 CPU 工作进程持续运行，按优化前／优化后／优化后／优化前顺序测试，每次实际 12 秒，前后各测一次基准音。其他系统任务继续运行，整体负载可能波动。

音源はExtended/CEM、16鍵入力、Sync／Poly-Mod、最大共振、Ladder 60%、8秒リリース、全6 FX。押鍵中はDimensionとリバーブの順序を1秒ごとに入れ替えた。測定点は内蔵出力を駆動するAVAudioSourceNodeのコールバック。実際にレンダーされたブロックの無音と、時刻の欠落を別々に集計した。

The Extended/CEM patch requested 16 notes with Sync, Poly-Mod, maximum resonance, 60% Ladder, eight-second releases and all six effects. Dimension and reverb traded positions every second during the hold. The source callback driving the built-in device measured timestamp gaps and silent rendered blocks independently.

Extended／CEM 音色请求 16 键，开启 Sync／Poly-Mod、最高共振、60% Ladder、8 秒释放及全部六个效果；按键期间每秒交换 Dimension 和混响。分别统计设备输出源回调的时间戳缺口与实际渲染的静音块。

## 4倍オーバーサンプリングの変更前後 / 4× oversampling A/B / 4 倍过采样对照

| Run | DSP CPU p95 | Callback overruns | Timestamp gaps | Silent held blocks |
| --- | ---: | ---: | ---: | ---: |
| Pilot before | 0.0014 ms | 0 | 0 | — |
| Before 1 | 0.665 ms | 76 | 1,094 | 0 |
| After 1 | 0.600 ms | 26 | 936 | 0 |
| After 2 | 0.646 ms | 24 | 1,122 | 0 |
| Before 2 | 0.713 ms | 121 | 1,122 | 0 |
| Pilot after | 0.0014 ms | 0 | 0 | — |

各音源試行で配線変更を5回発行し、実測した発音上限は5音。各試行のCPUアイドル率のスナップショットは0%。同じ追加負荷の下でも、他のプロセスの影響でシステム全体の負荷は変動した。改善後の時刻欠落2,058件のうち37件が配線操作の±20 ms以内、50件が期限超過したコールバックの直後だった。押鍵中に実際に処理されたブロックに無音はなかった。

Each synth trial issued five routing commands and observed a five-voice cap. System snapshots showed 0% CPU idle, with other system activity varying despite the fixed added load. Of 2,058 gaps after the optimization, 37 were within ±20 ms of a routing command and 50 followed an over-budget callback. Rendered held-note blocks were non-silent.

每次合成器试验发出五次路由切换指令，实测复音上限为五。CPU 空闲快照为 0%，固定额外负载之外的系统活动仍有波动。优化后的 2,058 处缺口中，37 处位于路由切换前后 20 ms 内，50 处紧随超时回调。实际渲染的按键块均有信号。

## ドライブ正規化の再利用 / Drive normalization cache / 驱动归一化缓存

ドライブ値が変化した場合だけ正規化の `tanhf` を再評価する。固定値と連続変調を組み合わせた384,000フレームのウェット・整列済みドライ出力のハッシュは一致した。同じ2ワーカーで追加対策版を先に測り、次にFIR軽量化のみの対照を測定した。

Drive normalization now reuses `tanhf` for identical drive values. Wet and aligned-dry hashes matched over 384,000 frames with fixed and continuously changing drive. The added cache ran first, followed by the FIR-only build under the same two-worker load.

驱动值相同时复用归一化的 `tanhf` 结果。固定值和连续变化条件下，384,000 帧湿声与对齐干声的哈希一致。相同双工作进程负载下先测试新增缓存版本，再测试仅含 FIR 优化的版本。

| Run | DSP CPU p95 | Callback overruns | Timestamp gaps | Silent held blocks |
| --- | ---: | ---: | ---: | ---: |
| Pilot before | 0.0015 ms | 0 | 0 | — |
| FIR and drive normalization cache | 0.639 ms | 17 | 1,121 | 0 |
| FIR only | 0.657 ms | 42 | 1,106 | 0 |
| Pilot after | 0.0015 ms | 0 | 0 | — |

最終版では1,121件のうち19件が配線操作の±20 ms以内。切り替え前後±120 msの最大サンプル差は0.00323、その他は0.00474。追加キャッシュで欠落が減ったことは確認できない。各試行後に48 kHz・512フレームを復元した。

The final build recorded 19 of the 1,121 gaps within ±20 ms of a route request. Peak sample step stayed at 0.00323 within ±120 ms of a change, compared with 0.00474 elsewhere. The added cache did not establish a reduction in gaps. The output device returned to 48 kHz/512 frames after each trial.

最终版本的 1,121 处缺口中，19 处位于路由切换前后 20 ms 内。切换前后 120 ms 的最大采样差为 0.00323，其他时间为 0.00474。新增缓存未能证明缺口减少。每次试验后恢复 48 kHz／512 帧。
