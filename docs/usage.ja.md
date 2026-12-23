# wsl-cleaner — 詳細ガイド

[English](usage.md) | [日本語]

本ドキュメントでは、各カテゴリが何をするか、なぜ容量が溜まるのか、リスクの
度合い、そして Windows の `.vhdx` を実際に縮小するための重要なホスト側手順を
説明します。

## 目次

1. [WSL2 のディスクが肥大化する仕組み](#1-wsl2-のディスクが肥大化する仕組み)
2. [スクリプトの実行](#2-スクリプトの実行)
3. [各カテゴリが掃除する内容](#3-各カテゴリが掃除する内容)
4. [システム階層（sudo）カテゴリ](#4-システム階層sudoカテゴリ)
5. [ホスト側: .vhdx の縮小](#5-ホスト側-vhdx-の縮小)
6. [予防策](#6-予防策)
7. [安全設計と保証](#7-安全設計と保証)
8. [トラブルシューティング](#8-トラブルシューティング)

---

## 1. WSL2 のディスクが肥大化する仕組み

WSL2 ディストロのファイルシステムは、Windows 上の仮想ディスクファイルに保存されます。
一般的な場所は次のとおりです。

```
%LOCALAPPDATA%\Packages\<ディストロパッケージ>\LocalState\ext4.vhdx
```

これは**動的拡張型**の VHDX で、ゲストがデータを書くと拡大しますが、ファイルを
削除しても**縮みません**。そのため 2 つの異なる数値が存在します。

- **ゲスト使用量** — Linux 内の `df -h /` が示す値。クリーンアップで減ります。
- **ホスト占有量** — C ドライブ上の `.vhdx` ファイルのサイズ。これは、解放済み
  ブロックを *トリム*（`fstrim`）し、そのあと Windows 側で VHDX を *圧縮* して
  はじめて減ります。

`wsl-cleaner` は前者を一通り処理し、`fstrim` まで実行します。圧縮は WSL の
シャットダウンが必要なため Windows 側の操作になります（§5）。

> **Docker Desktop の注意:** Docker Desktop の WSL 統合を使う場合、イメージや
> ボリュームは**別の** `docker_data.vhdx`（多くは `%LOCALAPPDATA%\Docker` 配下
> や別ドライブ）にあります。これが最大の隠れた消費源になりがちで、単独で圧縮
> する必要があります。

---

## 2. スクリプトの実行

```bash
./wsl-cleaner.sh --dry-run   # まずはここから
./wsl-cleaner.sh             # 対話実行
./wsl-cleaner.sh --yes       # 安全な階層を自動実行、それ以外は確認
```

各カテゴリは検出結果を表示し、`y/N` を尋ねます。`y` で実行、`n`（または Enter）
でスキップです。`--dry-run` では確認は出ず、何も削除されません。`[dry-run]` の
行で、実際に**何が起きるか**だけを確認できます。

### スコープ: どのディレクトリを走査するか

既定では `$HOME` を深さ 7 まで走査しますが、ツール内部のディレクトリは**除外**
します。これにより、インストール済みツール（VS Code / Cursor サーバの拡張、
パッケージマネージャのキャッシュ等）に属する `node_modules` や `.venv` を誤って
削除しません。除外リストには `.cache`・`.cargo`・`.rustup`・`.npm`・`.local`・
`.vscode-server`・`.cursor-server` などが含まれます。

追加の探索先（別ドライブのコード等）は `WSL_CLEANER_ROOTS` で加え、除外リストは
`WSL_CLEANER_EXCLUDE` で調整できます。

### 解放量サマリとプログレスバー

開始時と終了時のディスク使用量を記録し、どれだけ解放できたかとプログレスバーを
表示します。

```
  今回の解放量
  使用: 100.0 GiB  →  88.0 GiB   (解放 12.0 GiB / 目標 20 GiB)
  ███████████████████▏············  60%  目標 20 GiB に対して
```

バーは**解放量の目標**（`WSL_CLEANER_GOAL_GB`、既定 20 GiB）で **100%** に達し
ます。これは健全なクリーンアップの「ちょうどよい」量で、達成すると緑色になります。
マシンに合わせて `WSL_CLEANER_GOAL_GB=40` のように調整してください。`--dry-run`
では削除しないためバーは 0% を表示します。

### 実行中の進み具合

ディレクトリの検索、サイズの計測、削除に時間がかかるときは、今の処理を 1 行で表示します。
対象の数が分かっているときはプログレスバー、分からないときはスピナーと経過時間です。

```
··●·  Looking for  0:04  node_modules
▒▒    Removing  ███████▊··················  4/10  …me/you/app/node_modules
```

終わるまで何も出力しないコマンド（`docker system prune`、`npm cache clean`、`fstrim` など）は、
実行中にスピナーを表示し、出力は終わってからまとめて表示します。
端末で実行したときだけ動き、パイプやログ、CI には出ません。`NO_COLOR` を設定すると色を付けません。

### sudo: パスワード入力は1回だけ

セクション 9（システム領域）では冒頭で **1回だけ** `sudo` を認証し、端末から
直接パスワードを読み取ります。1回入力すれば以降のシステム操作は再入力なしで
実行されます。これにより、「パイプにパスワードを奪われて、正しく入力したのに
`sudo` が失敗したように見える」という分かりにくい不具合も回避します。

---

## 3. 各カテゴリが掃除する内容

| # | カテゴリ | 典型サイズ | 再生成方法 | リスク |
|---|----------|--------------|----------------|------|
| 1 | **ビルド成果物** — Rust `target/`、`.next`/`.nuxt`/`.turbo`/`.svelte-kit`/`.parcel-cache` | 最大級になりやすい | `cargo build`、各 JS ビルド | 低。次回ビルドが一度遅くなる程度。 |
| 2 | **node_modules**（ロックファイル有） | 数 GB | `npm ci` / `pnpm i` / `bun i` | 低。ロックから再インストール。 |
| 3 | **PM/ツールチェーンのキャッシュ** — cargo/uv/bun/pnpm/npm/go/pip、`.terraform` | 数 GB | 次回使用時に再取得 | 低。純粋なダウンロードキャッシュ。 |
| 4 | **IDE サーバログ** — VS Code / Cursor の 2 日超のログ | 数十 MB | IDE が再作成 | 低。 |
| 5 | **Docker** — 未使用イメージ + ビルドキャッシュ | 数 GB | 再ビルド / 再取得 | 低。名前付きボリュームは保持（`--volumes` なし）。 |
| 6 | **Nix** — `nix store optimise` + `nix-collect-garbage` | 状況次第 | 再ビルド/再取得 | 低。生存 GC ルートは保持。 |
| 7 | **Python 仮想環境** — `.venv`/`venv` | 各数 GB | `uv sync` / `pip install -r` | **中（同意制）**。使用中の環境かもしれず、再 DL が重い（torch/CUDA）。 |
| 8 | **Git 再パック** — 100MB 超のリポで `git gc --aggressive` | 数十 MB | なし（その場で） | **中（同意制）**。安全（履歴書換なし）だが後述の注意あり。 |

**カテゴリ 1 — ビルド成果物。** Rust の `target/` が最も暴走しやすく、Tauri/GUI
プロジェクト 1 つの `target/debug` が 10〜20 GB になることもあり、似たプロジェクト
が 2 つあると依存のコンパイル結果が重複します。本スクリプトは兄弟に `Cargo.toml`
がある場所で `cargo clean` を実行します（`cargo` が無ければディレクトリ削除に
フォールバック）。

**カテゴリ 7 — 仮想環境。** どのプロジェクトを現在使っているかをスクリプトは
判断できないため、同意制です。各 venv のサイズと、マニフェスト
（`uv.lock`/`requirements.txt`/`pyproject.toml`/`Pipfile.lock`）の有無を表示し、
再生成が保証されるかを示します。ML 環境（torch + CUDA ライブラリ）は数 GB で
再ダウンロードも遅いので、休眠中のものだけを削除してください。

**カテゴリ 8 — git 再パック。** 通常の `git gc` は緩いオブジェクトを回収し
再パックするだけで常に安全です。ただし、**大きなファイルをコミットして後で削除**
したことでリポジトリが肥大化した場合、`gc` だけでは縮みません（その blob が
まだ履歴から到達可能なため）。これを解消するには、リモートが既にクリーンなら
`git clone` のやり直し、そうでなければ `git filter-repo`（**履歴の書き換え**）が
必要です。本スクリプトはどちらも**自動では行いません** — 共有リポジトリの履歴を
書き換えると他の人のクローンが壊れるためです。自分が管理するリポジトリに対して
のみ、注意して手動で行ってください。

---

## 4. システム階層（sudo）カテゴリ

`sudo` が必要で OS 管理領域に触れます。それぞれ個別に `y/N` を尋ねます。

- **journal の縮小** — `journalctl --vacuum-size=200M`。古いログのみ削除。
- **ディストロのパッケージキャッシュ** — Arch: `paccache -rk1`（各 1 版保持）
  または `pacman -Sc`。Debian/Ubuntu: `apt-get clean` + `autoremove`。孤児
  パッケージの削除も提案します。
- **未使用ロケール** — `WSL_CLEANER_KEEP_LOCALES`（既定 `en C`。日本語なら
  `"en ja C"`）の接頭辞以外の `/usr/share/locale/*` を削除します。パッケージ
  更新で復活するため、恒久化には `NoExtract` ルールが必要です（§6）。
- **ext4 予約ブロック 5% → 1%** — `tune2fs -m 1 <ルートデバイス>`。大きな WSL
  ルートディスクでは既定の 5% 予約が**数十 GB** の使えない領域になり得ます。1%
  へ下げるのはオンライン・非破壊のメタデータ変更で、*使える*空き容量が即座に
  増えます。これは**一度きり**の操作です（繰り返さないこと）。**`-m 0` は使わ
  ないでください**: 予約を完全に無くすと断片化リスクが増し、満杯時に root が
  ロックアウトされる恐れがあります。
- **システム CUDA**（`--include-cuda` 時のみ） — `/opt/cuda` を消すと `nvcc` や
  システムツールキットに依存するものが壊れるため、既定では無効です。

> `tune2fs -m 1` は*使える空き*を増やしますが、それ自体では `.vhdx` の占有量を
> 減らしません。価値は、ディスクが再び肥大化するまでの大きな余裕を作れる点です。

---

## 5. ホスト側: .vhdx の縮小

クリーンアップと `fstrim` の実行後、**Windows** 側で次を行います。

```powershell
wsl --shutdown

# 推奨（モダンな WSL）: スパースモード。シャットダウン時に自動圧縮されます。
wsl --manage <ディストロ名> --set-sparse true
#   名前の確認:  wsl -l -v
#   既にスパースなら false -> true で再最適化を強制。

# 代替 A（Hyper-V あり）: 直接圧縮
Optimize-VHD -Path "C:\path\to\ext4.vhdx" -Mode Full

# 代替 B（Hyper-V 無し / Home エディション）: diskpart
diskpart
  select vdisk file="C:\path\to\ext4.vhdx"
  attach vdisk readonly
  compact vdisk
  detach vdisk
  exit
```

VHDX パスの探し方:

```powershell
Get-ChildItem -Recurse $env:LOCALAPPDATA\Packages -Filter *.vhdx |
  Select FullName,@{n='GB';e={[math]::Round($_.Length/1GB,1)}}
```

シャットダウン毎に自動化するには `%UserProfile%\.wslconfig` に追記します。

```ini
[experimental]
sparseVhd=true
```

**Docker Desktop 利用者:** `docker_data.vhdx` にも同じ圧縮を行うか、Docker
Desktop → Settings → Resources からディスクを回収してください。

---

## 6. 予防策

- **Cargo の target ディレクトリ共有**（スクリプトのカテゴリ 11 で提案）。全ての
  Rust ビルドを 1 つのディレクトリに向け、プロジェクトごとの依存重複を防ぎます。
  ```toml
  # ~/.cargo/config.toml
  [build]
  target-dir = "/home/<ユーザー>/.cache/cargo-target"
  ```
  クリーン後の再ビルドを安くするため [`sccache`](https://github.com/mozilla/sccache)
  の併用も検討してください。
- **ロケール/doc の削除を更新後も維持** — Arch なら `/etc/pacman.conf` に追記:
  ```
  NoExtract = usr/share/locale/* !usr/share/locale/{en,ja,C}*
  NoExtract = usr/share/doc/*
  NoExtract = usr/share/man/*
  ```
- **`.wslconfig` の `sparseVhd=true` を有効化**（§5）。シャットダウン時に解放
  済み容量が自動的に Windows へ返ります。
- **定期的なキャッシュ prune** — *キャッシュのみ*（破壊的な `rm` は含めない）の
  手順を週次で実行。例として systemd user timer や cron で:
  ```
  uv cache prune; bun pm cache rm; npm cache clean --force; go clean -cache; nix-collect-garbage; docker system prune -af
  ```

---

## 7. 安全設計と保証

- **`y/N` なしには何も削除しません**（`--yes` の場合を除く。それも再生成可能な
  キャッシュ・成果物の「安全」階層のみ）。
- **`--dry-run` は一切書き込みません** — 削除も設定変更もしません。
- **ツール内部ディレクトリは走査から除外**され、インストール済みツールの
  同梱 `node_modules`/`venv` が削除されることはありません。
- **node_modules はロックファイルがある場合のみ削除** — 再現可能な再インストール
  を保証します。
- **名前付き Docker ボリュームは保持**（`--volumes` を渡しません）。
- **git 履歴は決して書き換えません。** 通常の可逆な `git gc` のみを提案します。
- **無いツールはエラーにせずスキップ** — 環境に応じて緩やかに動作します。

---

## 8. トラブルシューティング

- **「ゲストの空きは増えたのに `.vhdx` が縮まない。」** ホスト側手順を省略して
  います。`fstrim` → `wsl --shutdown` → 圧縮/スパース化（§5）を実行してください。
  それでも縮まず Docker Desktop を使っているなら、対象の VHDX を間違えています
  — `docker_data.vhdx` も圧縮してください。
- **`Optimize-VHD` が使えない。** Windows Home / Hyper-V 無しの環境です。
  `wsl --manage --set-sparse true` か `diskpart` の `compact vdisk` を使ってください。
- **`sudo` が拒否/不在。** システム階層カテゴリは自動的にスキップし、手動実行用の
  コマンドを表示します。
- **クリーンアップ後にプロジェクトの再ビルドが遅い。** 想定内です — ビルド
  キャッシュを消したためです。トレードオフなので、Cargo の target 共有 +
  `sccache`（§6）で緩和してください。
- **予約ブロック変更で `df` の使用量が減らない。** 正しい挙動です。`tune2fs -m 1`
  は*使える空き*を増やすもので、*使用量*を減らすものではありません。削除では
  なく余裕（ヘッドルーム）の調整です。
