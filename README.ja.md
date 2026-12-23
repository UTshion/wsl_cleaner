# wsl-cleaner

[English](README.md) | **日本語**

**WSL2** の Linux ディストロ内でディスク容量を解放し、そのうえで Windows 側の
`.vhdx` を実際に縮小する手順まで案内する、対話式・安全第一のシェルスクリプトです。

WSL2 は Linux のファイルシステムを仮想ディスク（`ext4.vhdx`）に保存しますが、
このファイルは**肥大化する一方で自動では縮みません**。ゲスト内でファイルを消しても
`df` の使用量が減るだけで、トリム＋圧縮をしない限り `.vhdx` は C ドライブを
占有し続けます。本ツールはクリーンアップを自動化し、圧縮までの手順を提示します。

## 特徴

- **安全第一** — カテゴリごとに `y/N` を確認してから実行します。
- **`--dry-run`** — 何が実行されるかを表示するだけで、一切削除しません。
- **ポータブル** — パスをハードコードせず、`$HOME` 配下を自動探索。
  ツール内部ディレクトリ（`.cache`・`.cargo`・IDE サーバ等）は除外。
  どの WSL2 ディストロでも動きます。
- **冪等** — いつ再実行しても安全。対象が無ければスキップします。
- **効果の大きい対象を狙う** — Rust の `target/`、`node_modules`、
  フレームワークのビルドキャッシュ、各種パッケージキャッシュ、Docker、Nix、
  journal、ディストロのパッケージキャッシュ、未使用ロケール、
  そして ext4 の 5% 予約ブロックの無駄。

## クイックスタート

```bash
git clone https://github.com/UTshion/wsl_cleaner.git
cd wsl_cleaner

# 1. 何をするか下見（削除は一切しません）:
./wsl-cleaner.sh --dry-run

# 2. 対話的に実行（カテゴリごとに確認）:
./wsl-cleaner.sh

# 3. Windows 側で実際にディスクを縮小（手順はスクリプトも表示します）:
#    wsl --shutdown
#    wsl --manage <ディストロ名> --set-sparse true
```

## オプション

| フラグ | 効果 |
|------|--------|
| `--dry-run` | 下見のみ。削除も設定変更もしません。 |
| `--yes`, `-y` | *安全* な階層（再生成可能なキャッシュ・成果物）を自動実行。それ以外は都度確認します。 |
| `--include-cuda` | システムの CUDA ツールキット（`/opt/cuda`）の削除も提案します。既定では無効。 |
| `--help`, `-h` | 使い方を表示します。 |

## 環境変数による上書き

| 変数 | 既定値 | 用途 |
|----------|---------|---------|
| `WSL_CLEANER_ROOTS` | `$HOME` | プロジェクトを探索する追加ディレクトリ（`:` 区切り）。 |
| `WSL_CLEANER_KEEP_LOCALES` | `en C` | 残すロケールの接頭辞（スペース区切り）。例 `"en ja C"`。 |
| `WSL_CLEANER_EXCLUDE` | （組み込みリスト） | 降りて行かないディレクトリ名（スペース区切り）。 |
| `WSL_CLEANER_GOAL_GB` | `20` | 解放量の目標(GiB)。終了時のプログレスバーはこの解放量で100%になります。 |

開始時と終了時に解放量を表示し、目標に近づくほど埋まるプログレスバーを出します
（良いクリーンアップは 100% に達します）。システム（sudo）操作を実行する際は、
そのセクションの冒頭で**1回だけ**パスワードを入力します。

```bash
# 日本語ロケールを残しつつ、追加のコードディレクトリも走査する例:
WSL_CLEANER_KEEP_LOCALES="en ja C" WSL_CLEANER_ROOTS="$HOME:/mnt/d/code" ./wsl-cleaner.sh
```

## ⚠️ 重要

ゲスト**内部**で空き容量を増やしても、それだけでは Windows の `.vhdx` は
縮みません。スクリプトが最後に表示するホスト側の手順
（`fstrim` → `wsl --shutdown` → 圧縮 / `--set-sparse`）を実行する必要があります。
Docker Desktop の WSL 統合を使っている場合、そのデータは**別の**
`docker_data.vhdx` にあり、こちらも同様に圧縮が必要です。

本スクリプトは git 履歴を書き換えたり、名前付き Docker ボリュームを削除したり
しません。リスクのある操作（仮想環境・CUDA・git の再パック）はカテゴリごとの
明示的な同意制です。

## ドキュメント

- [docs/usage.ja.md](docs/usage.ja.md) — 各カテゴリの詳細・リスク・ホスト側圧縮手順の完全ガイド（[English](docs/usage.md)）。

## 必要環境

Bash、coreutils、`findmnt`、システム操作用の `sudo`。任意のツールは存在する場合
のみ使用します（`cargo`・`uv`・`bun`・`pnpm`・`npm`・`go`・`pip`・`docker`・
`nix`・`git`・`paccache`・`tune2fs`）。

## クレジット

プログレスバーとスピナーのコマは
[cli-kit](https://github.com/benjilx/cli-kit)（MIT、© 2026 Ben Gordon）から移植しています。

## ライセンス

[MIT](LICENSE)
