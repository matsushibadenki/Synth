# Synth と SDS Studio の共同開発 / Shared development with SDS Studio / 与 SDS Studio 共同开发

- 共通ソースの原本は Synth の `Sources/SynthApp` に置く。対象は `scripts/sync-shared-sources.sh` に登録したファイル。変更後は同スクリプトを `--sync`、続けて `--check` で実行し、取り込み先でも変更内容を確認する。別の場所にチェックアウトしている場合は、第2引数に SDS リポジトリのパスを渡す。
- Synth の減算合成、Classic と Extended の動作、音色や AUv3 の互換性を守る。SDS Studio の Rust DSP、TIMBRE モーフ、出力波形表示も維持する。本体のスペクトル合成実装や AUv3 の識別子・パラメーター・保存形式には製品ごとの差分があるため、ファイルの一括コピーを避ける。
- 新しい共通化では、両製品で挙動と依存関係が一致する単位を抽出し、該当するテストを両方で確認する。SDS 側で見つけた共通部分の修正も Synth の原本に反映する。

- Edit the canonical shared sources in Synth. Run `scripts/sync-shared-sources.sh --sync`, then run it with `--check` and review the SDS diff. Supply the SDS checkout path as the second argument when needed.
- Preserve Synth’s subtractive synthesis, Classic and Extended behavior, and preset and AUv3 compatibility. Preserve SDS Studio’s Rust DSP, TIMBRE morphing, and output scope. Extract additional shared code only where behavior and dependencies agree, and verify it in both products.

- 共享源码以 Synth 为准。修改后先运行 `scripts/sync-shared-sources.sh --sync`，再运行 `--check` 并检查 SDS 的差异。若 SDS 检出目录位于其他位置，请将路径作为第二个参数传入。
- 保留 Synth 的减法合成、Classic 和 Extended 行为，以及音色与 AUv3 兼容性。保留 SDS Studio 的 Rust DSP、TIMBRE 渐变和输出波形显示。仅提取行为和依赖一致的模块，并在两个项目中验证。
