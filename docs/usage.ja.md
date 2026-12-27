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

`wsl-cleaner` は前者を処理し、`fstrim` も提案します。圧縮は WSL の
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
./wsl-cleaner.sh --yes       # 安全なカテゴリを自動実行、それ以外は確認
```

最初に全カテゴリを同時に測り、それぞれどれだけ空けられるかをグラフで表示します。

```
== What can be freed ==
  safe  Old build output            ████████████████████████████  40.0 GiB
  safe  Package caches              ███████·····················  10.0 GiB
  ask   Docker containers + images  ███▌························   5.0 GiB
  ask   Large folders in ~/.cache   ██████████████··············  20.0 GiB
```

そのあとカテゴリを順に処理します。*safe* は `y/N` を尋ねます（`--yes` なら自動で実行）。
*ask* のうち中身が複数あるものは、大きい順に一覧を出すので番号で選びます。

```
  ? Remove which images? (e.g. 1 3-5, a = all, Enter = none)
```

`--dry-run` では質問は出ず、何も削除されません。`[dry-run]` の行で、実際に**何が
起きるか**だけを確認できます。1 MiB 未満のカテゴリは省きます。

端末がないとき（cron やパイプ）は、`--yes` を付けた場合の safe なカテゴリだけが
動きます。

### スコープ: どのディレクトリを走査するか

既定では `$HOME` を深さ 8 まで走査しますが、ツール内部のディレクトリは**除外**
します。これにより、インストール済みツール（VS Code / Cursor サーバの拡張、
パッケージマネージャのキャッシュ等）に属する `node_modules` や `.venv` を誤って
削除しません。除外リストには `.cache`・`.cargo`・`.rustup`・`.npm`・`.local`・
`.vscode-server`・`.cursor-server` などが含まれ、`$HOME` 直下の隠しフォルダも
すべて除外します。例外は `~/.cache` と `~/.local/share` にある Cargo のビルド
フォルダで、Cargo が書き込む目印のファイルで見分けます。

### 「古い」の基準

ビルドフォルダと、その隣のソースの両方が 14 日間（`WSL_CLEANER_STALE_DAYS`）変わって
いなければ「古い」とみなします。`node_modules` では git の index の更新も見ます。
古いビルド成果物は safe です。最近のものは別のカテゴリに一覧で出し、必ず尋ねます。
`--yes` では消えません。

追加の探索先（別ドライブのコード等）は `WSL_CLEANER_ROOTS` で加え、除外リストは
`WSL_CLEANER_EXCLUDE` で調整できます。

### 実行中の進み具合

計測中はカテゴリごとに 1 行を表示し、終わったものからチェックとサイズが付きます。
削除中のバーは、これまでに増えた空き容量を表します。

```
  ✔ Package caches              ████████████████  10.0 GiB
  ◉ Recent build output               ████              3s
▒▒    Removing  ███████▊··················  3.0 GiB of 10.0 GiB  …me/you/app/target
```

終わるまで何も出力しないコマンドは、スピナーと経過時間を表示し、出力は終わってから
まとめて表示します。Windows Terminal では、全体の進捗がタブとタスクバーのボタンにも
出ます。どれも端末で実行したときだけ動き、パイプやログ、CI には出ません。
`NO_COLOR` を設定すると色を付けません。

### まとめ

最後に、カテゴリごとの解放量と所要時間を一覧にし、その下に `WSL_CLEANER_GOAL_GB`
（既定 20 GiB）で 100% になるバーを出します。

```
== Done ==
  ✔ Old build output            ████████████████  40.0 GiB  1:12
  ✔ Package caches              ████············  10.0 GiB  0:31
  · Unused locales              skipped
  2 of 3 done in 2:04
```

続けて Windows 側の `.vhdx` のサイズを読み取り（読み取りのみ）、圧縮で戻る容量の目安と、
そのまま使えるコマンドを表示します（§5）。

### sudo: パスワード入力は1回だけ

`sudo` のパスワードは、必要な処理が最初に出てきたときに端末から 1 回だけ入力します。

---

## 3. 各カテゴリが掃除する内容

| 区分 | カテゴリ | 元に戻す方法 | 補足 |
|------|----------|--------------|------|
| safe | **古いビルド成果物**: Rust `target/`、`.next`、`.nuxt`、`.turbo`、`.svelte-kit`、`.parcel-cache`、`.mypy_cache`、`.ruff_cache`、`.pytest_cache` | 次のビルド | 14 日以上触っていないものだけ。 |
| safe | **古い node_modules** | `npm ci` / `pnpm i` / `bun i` | ロックファイルがあり、14 日以上触っていないものだけ。 |
| safe | **パッケージキャッシュ**: uv、npm（`_npx` も）、bun、pnpm、pip、Go、cargo registry、Nix のダウンロード | 再ダウンロード | ツール自身のコマンドがあればそれを使用。 |
| safe | **エディタのサーバログ** | 自動で再作成 | VS Code / Cursor の 2 日より古いもの。 |
| safe | **Docker のビルドキャッシュ** | 次の `docker build` | タグのないイメージも対象。コンテナとタグ付きイメージは残します。 |
| safe | **Nix ストア** | 再ビルド / 再取得 | ガベージコレクションのあと `--optimise`。古い世代と使っていない direnv 環境は別に尋ねます。 |
| ask | **Docker のコンテナとイメージ** | `docker pull` / ビルド | 停止中のコンテナと、どのコンテナも使っていないイメージ。選択式。 |
| ask | **最近のビルド成果物** | 次のビルド | 作業中のものを丸ごと作り直すことになります。 |
| ask | **プロジェクトの環境**: `.venv`、Lean の `.lake`、Terraform の provider | `uv sync`、`lake`、`terraform init` | 再取得が大きめ。マニフェストがないものには印が付きます。 |
| ask | **`~/.cache` の大きなフォルダ** | ツールによる | 100 MiB 以上。Hugging Face のモデルは 1 つずつ表示。 |
| ask | **古いバージョンのツール**: Claude Code、cursor-agent、エディタのサーバ、Orca のサーバ | 再インストール | 使用中のものは出ません。 |
| ask | **Orca の worktree** | `git worktree add` | 下記を参照。 |
| ask | **大きな Git リポジトリ** | 不要 | `.git` が 100 MiB を超えるものに `git gc`。 |

**ビルド成果物。** 最も膨らみやすいのは Rust の `target/` です。`cargo clean` は使わず、
フォルダそのものを削除します。共有の `target-dir` を設定していると、`cargo clean` は
共有フォルダのほうを空にし、古いフォルダはそのまま残るためです。

**Docker。** 以前の版は `docker system prune -af` を実行していました。これは停止中の
コンテナもすべて削除するので、ボリュームの外に書いたデータも一緒に消えます。いまは、
選ばなくても消えるのはビルドキャッシュとタグのないイメージだけです。ボリュームは
容量を知らせるだけで、削除しません。

**Orca の worktree。** [Orca](https://github.com/stablyai/orca) はタスクごとに git の
worktree を `~/orca/workspaces` に作ります。コミットしていないファイルや、どのブランチ
にもないコミットがあるものは、表示するだけで選べません。残りは `git worktree remove`
（`--force` なし）で削除するので、ブランチとコミットは残ります。`.env` のように git が
無視しているファイルは消えるため、ある場合は一覧に書きます。端末やエージェントが
作業中のフォルダは飛ばします。消え残った `.orca-trash-*` も一覧に出します。

**Git。** 通常の `git gc` は履歴を書き換えずに詰め直します。`--aggressive` は、全体を
書き直すわりに効果が小さいので使いません。**大きなファイルをコミットして後で削除した**
リポジトリは `gc` では縮みません。`git clone` のやり直しか、履歴を書き換える
`git filter-repo` が必要で、本スクリプトはどちらも行いません。

---

## 4. システム階層（sudo）カテゴリ

`sudo` が必要で OS 管理領域に触れます。それぞれ個別に尋ねます。

- **システムログとクラッシュダンプ** — `journalctl --vacuum-size=200M` と、
  `/var/lib/systemd/coredump` のコアダンプ。
- **ディストロのパッケージキャッシュ** — Arch: `paccache -rk1` と `-ruk0`
  （インストール済みのものは 1 版だけ残す）。`pacman-contrib` がなければ `pacman -Sc`。
  Debian/Ubuntu: `apt-get clean` + `autoremove`。孤児パッケージは一覧を見せてから尋ねます。
- **未使用ロケール** — `WSL_CLEANER_KEEP_LOCALES`（既定は `en`、`C` と
  `$LANG` の言語）の接頭辞以外の `/usr/share/locale/*` を削除します。パッケージ
  更新で復活するため、恒久化には `NoExtract` ルールが必要です（§6）。
- **ext4 予約ブロック 5% → 1%** — `tune2fs -m 1 <ルートデバイス>`。予約が
  2% 以上のときだけ提案します。大きな WSL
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

クリーンアップのあと、**Windows** 側で次を行います。すべてのディストロが止まるので、
先に作業を保存してください。

```powershell
wsl --shutdown

# WSL 2.9.8 以降。管理者権限は不要です。
wsl --manage <ディストロ名> --compact
#   名前の確認:      wsl -l -v
#   新しい WSL にする: wsl --update
```

`--compact` はディストロを止め、マウントしていない状態でファイルシステムをトリムしてから
ファイルを圧縮します。このトリムが重要です。WSL は ext4 を `discard` なしでマウントする
ため、中で消したブロックは `.vhdx` 上では使用中のままで、圧縮だけではあまり縮みません。

古い WSL では、スクリプトの `fstrim` を実行してから、管理者の PowerShell で次の
どちらかを使います。

```powershell
# A: Hyper-V あり（Windows Pro）
Optimize-VHD -Path "C:\path\to\ext4.vhdx" -Mode Full

# B: Hyper-V なし
diskpart
  select vdisk file="C:\path\to\ext4.vhdx"
  attach vdisk readonly
  compact vdisk
  detach vdisk
  exit
```

VHDX パスの探し方:

```powershell
Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss |
  Get-ItemProperty | Select DistributionName, BasePath
```

**Docker Desktop:** `docker_data.vhdx` はディストロのディスクではないので、`--compact`
では縮みません。Docker Desktop を終了し、このファイルに `Optimize-VHD` か `diskpart` を
使ってください。

**頻度:** 圧縮はファイル内のブロックを移動するため、SSD への書き込みが発生します。
定期実行ではなく、大きく掃除したあとに行うのがおすすめです。

**スパースモードは近道になりません。** `.wslconfig` の `sparseVhd=true` が効くのは、
設定後に作ったディストロだけです。既存のものに使う `--set-sparse true` は、
[データ破損](https://github.com/microsoft/WSL/issues/13075) のおそれから一時無効になり、
その後は実験的機能の扱いです。スパースにしたファイルは `Optimize-VHD` の妨げになることも
あります。このガイドは以前どちらも勧めていましたが、取りやめました。

---

## 6. 予防策

- **Cargo の target ディレクトリ共有**（スクリプトが提案）。全ての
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
- **定期的なキャッシュ prune** — *キャッシュのみ*（破壊的な `rm` は含めない）の
  手順を週次で実行。例として systemd user timer や cron で:
  ```
  uv cache prune; npm cache clean --force; go clean -cache; nix-collect-garbage; docker buildx prune -af
  ```
  `docker system prune -af` は停止中のコンテナも消すので、ここでは使わないでください。
- **Orca の worktree でフォルダを共有** — リポジトリの `orca.yaml` に
  `worktree.sharedDirectories` を書くと、大きなフォルダが worktree ごとに複製されません。
  終わった worktree は Orca 自身でも片付けられます（Settings → Workspace Cleanup）。

---

## 7. 安全設計と保証

- **答えないかぎり何も削除しません**（`--yes` の場合を除く。それも safe のカテゴリのみ）。
- **使用中のものは削除しません。** 削除の前に、実行中のプロセスがその中のファイルを
  開いていないか、そこで作業していないかを確認します。
- **`--dry-run` は一切書き込みません** — 削除も設定変更もしません。
- **ツール内部ディレクトリは走査から除外**され、インストール済みツールの
  同梱 `node_modules`/`venv` が削除されることはありません。
- **node_modules はロックファイルがある場合のみ削除** — 再現可能な再インストール
  を保証します。
- **Docker ボリュームは削除しません。** コンテナは選んだものだけです。
- **未保存の作業がある worktree は選べません。** ブランチは必ず残ります。
- **git 履歴は決して書き換えません。** 通常の `git gc` のみを提案します。
- **無いツールはエラーにせずスキップ** — 環境に応じて緩やかに動作します。

---

## 8. トラブルシューティング

- **「ゲストの空きは増えたのに `.vhdx` が縮まない。」** ホスト側手順（§5）を省略して
  います。
  それでも縮まず Docker Desktop を使っているなら、対象の VHDX を間違えています
  — `docker_data.vhdx` も圧縮してください。
- **`Optimize-VHD` が使えない。** Windows Home / Hyper-V 無しの環境です。
  `wsl --manage <ディストロ名> --compact` か `diskpart` の `compact vdisk` を使ってください。
- **`sudo` が拒否/不在。** システム階層のカテゴリをスキップします。
- **`uv cache clean` がエラーで終わる。** 別の uv が 1 分以上キャッシュを使っています。
  それを終了してから、もう一度実行してください。
- **クリーンアップ後にプロジェクトの再ビルドが遅い。** 想定内です — ビルド
  キャッシュを消したためです。トレードオフなので、Cargo の target 共有 +
  `sccache`（§6）で緩和してください。
- **予約ブロック変更で `df` の使用量が減らない。** 正しい挙動です。`tune2fs -m 1`
  は*使える空き*を増やすもので、*使用量*を減らすものではありません。削除では
  なく余裕（ヘッドルーム）の調整です。
