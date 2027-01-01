# wsl-cleaner

[English](README.md) | **日本語**

**WSL2** の Linux ディストロ内でディスク容量を解放し、そのうえで Windows 側の
`.vhdx` を実際に縮小する手順まで案内する、対話式・安全第一のシェルスクリプトです。

WSL2 は Linux のファイルシステムを仮想ディスク（`ext4.vhdx`）に保存しますが、
このファイルは**肥大化する一方で自動では縮みません**。ゲスト内でファイルを消しても
`df` の使用量が減るだけで、トリム＋圧縮をしない限り `.vhdx` は C ドライブを
占有し続けます。本ツールはクリーンアップを自動化し、圧縮までの手順を提示します。

## 特徴

- **先に測る** — 全カテゴリを同時に測り、どこに容量があるかをグラフで見せてから質問します。
- **安全第一** — カテゴリごとに確認してから実行します。まだ要るかもしれないもの
  （コンテナ、イメージ、仮想環境、モデル、最近のビルド）は 1 つずつ選べます。
  実行中のプロセスが開いているフォルダは飛ばします。
- **`--dry-run`** — 何が実行されるかを表示するだけで、一切削除しません。
- **ポータブル** — パスをハードコードせず、`$HOME` 配下を自動探索。
  ツール内部ディレクトリ（`.cache`・`.cargo`・IDE サーバ等）は除外。
  どの WSL2 ディストロでも動きます。
- **冪等** — いつ再実行しても安全。対象が無ければスキップします。
- **効果の大きい対象を狙う** — Rust の `target/`（`~/.cache` や `~/.local/share` にある
  共有分も含む）、`node_modules`、各種パッケージキャッシュ、Docker、`~/.cache` の
  大きなフォルダ、古いバージョンのツール、終わった [Orca](https://github.com/stablyai/orca)
  の worktree、Nix、ログ、ディストロのパッケージキャッシュ、未使用ロケール。
- **進み具合が見える** — 計測中はカテゴリごとに 1 行、削除中は解放した容量のバー、
  Windows Terminal ではタブとタスクバーにも進捗を表示します。最後に、カテゴリごとの
  解放量と所要時間を一覧にします。

## クイックスタート

```bash
git clone https://github.com/UTshion/wsl_cleaner.git
cd wsl_cleaner

# 1. 何をするか下見（削除は一切しません）:
./wsl-cleaner.sh --dry-run

# 2. 対話的に実行（カテゴリごとに確認）:
./wsl-cleaner.sh

# 3. Windows 側で実際にディスクを縮小（手順はスクリプトも表示します）:
#    (最後に windows/CDriveCleaner.ps1 を開くか尋ねます。そちらでも圧縮できます)
#    wsl --shutdown
#    wsl --manage <ディストロ名> --compact      # WSL 2.9.8 以降
```

## オプション

| フラグ | 効果 |
|------|--------|
| `--dry-run` | 下見のみ。削除も設定変更もしません。 |
| `--yes`, `-y` | *安全*（safe）なカテゴリ（古いビルド成果物とキャッシュ）を自動実行。それ以外は都度確認します。 |
| `--include-cuda` | システムの CUDA ツールキット（`/opt/cuda`）の削除も提案します。既定では無効。 |
| `--lang ja\|en\|auto` | 表示する言語（デフォルト `auto`。[表示する言語](#表示する言語)を参照）。 |
| `--help`, `-h` | 使い方を表示します。 |

## 表示する言語

表示は日本語と英語に対応しています。次の順に見て、最初に決まった言語を使います。

1. `--lang ja` または `--lang en`
2. 環境変数 `WSL_CLEANER_LANG`（`ja`、`en`、`auto`）
3. ロケール。`LC_ALL`、`LC_MESSAGES`、`LANG` の順です（`C` ロケール以外では、
   `LANGUAGE` があればそちらを優先します）。
4. ロケールがないときは、`/etc/locale.conf` か `/etc/default/locale` の `LANG`

日本語と英語以外の環境では英語になります。Windows 側のスクリプトは、`-Lang`、
`WSL_CLEANER_LANG`、Windows の表示言語の順に決めます。変わるのは表示だけで、`y` などの
答え方、オプション、終了コードはどちらの言語でも同じです。

## 環境変数による上書き

| 変数 | 既定値 | 用途 |
|----------|---------|---------|
| `WSL_CLEANER_ROOTS` | `$HOME` | プロジェクトを探索する追加ディレクトリ（`:` 区切り）。 |
| `WSL_CLEANER_STALE_DAYS` | `14` | この日数触っていないプロジェクトを「古い」とみなします。`--yes` で消えるのは古いビルド成果物だけです。 |
| `WSL_CLEANER_NIX_KEEP_DAYS` | `14` | これより古い Nix の世代を削除候補にします。 |
| `WSL_CLEANER_ORCA_ROOT` | `~/orca/workspaces` | Orca の worktree の置き場所。 |
| `WSL_CLEANER_KEEP_LOCALES` | `en C` と `$LANG` の言語 | 残すロケールの接頭辞（スペース区切り）。例 `"en ja C"`。 |
| `WSL_CLEANER_EXCLUDE` | （組み込みリスト） | 降りて行かないディレクトリ名（スペース区切り）。 |
| `WSL_CLEANER_LANG` | `auto` | 表示する言語。`ja`、`en`、`auto` のどれか。 |
| `WSL_CLEANER_GOAL_GB` | `20` | 解放量の目標(GiB)。終了時のプログレスバーはこの解放量で100%になります。 |

終了時に解放量と、目標に近づくほど埋まるバーを表示します。`sudo` のパスワードは、
必要な処理が最初に出てきたときに**1回だけ**入力します。

```bash
# 追加のコードディレクトリも走査し、30 日で「古い」とみなす例:
WSL_CLEANER_STALE_DAYS=30 WSL_CLEANER_ROOTS="$HOME:$HOME/work" ./wsl-cleaner.sh
```

## ⚠️ 重要

ゲスト**内部**で空き容量を増やしても、それだけでは Windows の `.vhdx` は
縮みません。スクリプトが最後に表示するホスト側の手順
（`wsl --shutdown` のあと圧縮）を実行する必要があります。スクリプトは Windows 側の
`.vhdx` のサイズを読み取り、圧縮でどれだけ戻るかの目安も表示します。
Docker Desktop のデータは**別の** `docker_data.vhdx` にあり、こちらも圧縮が必要です。

本スクリプトは git 履歴を書き換えず、Docker ボリュームも削除しません。停止中の
コンテナ、イメージ、仮想環境、worktree、CUDA は、`--yes` を付けても自分で選ばない
かぎり削除しません。

## ドキュメント

- [docs/usage.ja.md](docs/usage.ja.md) — 各カテゴリの詳細・リスク・ホスト側圧縮手順の完全ガイド（[English](docs/usage.md)）。
- [docs/windows.ja.md](docs/windows.ja.md) — Windows のドライブの掃除と仮想ディスクの圧縮を行う `windows/CDriveCleaner.ps1` の使い方（[English](docs/windows.md)）。

## 必要環境

Bash、coreutils、`findmnt`、システム操作用の `sudo`。任意のツールは存在する場合
のみ使用します（`uv`・`pnpm`・`npm`・`go`・`docker`・
`nix`・`git`・`paccache`・`tune2fs`）。

## クレジット

プログレスバー、スピナー、計測中の表、グラフ、最後の一覧の見せ方は
[cli-kit](https://github.com/benjilx/cli-kit)（MIT、© 2026 Ben Gordon）から移植しています。
詳しくは [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) を参照してください。

## ライセンス

[MIT](LICENSE)
