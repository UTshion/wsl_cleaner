# wsl-cleaner — 詳細ガイド

[English](usage.md) | [日本語]

各モジュールが何をするのか、なぜ容量が溜まるのか、リスクはどの程度か、そして
Windows 側の `.vhdx` を実際に縮小するための決定的な手順を解説します。

## 目次

1. [WSL2 のディスクが肥大化する仕組み](#1-wsl2-のディスクが肥大化する仕組み)
2. [容量がどこに消えたのかを突き止める](#2-容量がどこに消えたのかを突き止める)
3. [スクリプトの実行](#3-スクリプトの実行)
4. [強度: safe / deep / max](#4-強度-safe--deep--max)
5. [各モジュールの掃除対象](#5-各モジュールの掃除対象)
6. [システム階層（sudo）モジュール](#6-システム階層sudoモジュール)
7. [ホスト側: .vhdx の縮小](#7-ホスト側-vhdx-の縮小)
8. [予防策](#8-予防策)
9. [安全設計と保証](#9-安全設計と保証)
10. [トラブルシューティング](#10-トラブルシューティング)

---

## 1. WSL2 のディスクが肥大化する仕組み

WSL2 ディストロのファイルシステムは、Windows 上の仮想ディスクファイルに保存されます。
一般的な場所は次のとおりです。

```
%LOCALAPPDATA%\Packages\<ディストロパッケージ>\LocalState\ext4.vhdx
```

これは**動的拡張**の VHDX です。ゲストが書き込むと大きくなりますが、ファイルを
削除しても**縮みません**。したがって数値が2つ存在します。

- **ゲスト使用量** — Linux 内の `df -h /` が示す値。掃除するとこれが減ります。
- **ホスト占有量** — C ドライブ上の `.vhdx` ファイルのサイズ。つまり WizTree や
  エクスプローラーに見える値。これは解放済みブロックを *トリム*（`fstrim`）し、
  さらに Windows 側で *圧縮* して初めて減ります。

この2つに差があるのは正常です。WizTree が 169GB、`df` が 141GB と表示するなら、
差の 28GB は VHDX の「最高水位」— かつて使い、返却しなかったブロックです。

`wsl-cleaner` はゲスト側の数値を最後まで面倒を見て `fstrim` まで実行します。
圧縮は WSL の停止が必要なため Windows 側の作業です（§7）。またスクリプトは
`.wslconfig` を確認し、`sparseVhd=true` が設定されているかを教えます。
これが無いと、上記の差は広がる一方です。

> **Docker Desktop 利用者への注意:** Docker Desktop の WSL 統合を使っている場合、
> イメージやボリュームは**別の** `docker_data.vhdx`（多くは `%LOCALAPPDATA%\Docker`
> または任意のドライブ）にあります。隠れた最大の消費者であることが多く、
> 個別に圧縮する必要があります。

---

## 2. 容量がどこに消えたのかを突き止める

まずここから。`--analyze` は読み取り専用で、何も削除しません。

```bash
./wsl-cleaner.sh --analyze
```

3つの情報を出力します。

**ディスクマップ** — `/` 直下、`$HOME` 直下、`~/.cache` 直下をまとめて表示するため、
深い場所にある巨大ディレクトリが親と並んで浮かび上がります。

```
  Largest consumers
   102.7 GiB  /home
    66.6 GiB  /home/satellite/.cache
    35.1 GiB  /home/satellite/.cache/cargo-target
    24.3 GiB  /nix
    16.3 GiB  /home/satellite/.cache/uv
    14.3 GiB  /home/satellite/.cache/huggingface
```

**強度別の回収見込み** — `safe` で何 GB 空くのか、`deep` や `max` まで踏み込んで
初めて回収できるのはどれか、が一目で分かります。

```
  Reclaimable by this script
    35.1 GiB  safe   Rust shared target dir
    16.3 GiB  safe   uv (Python) cache
    24.3 GiB  deep   Nix store*
    14.7 GiB  max    HuggingFace/torch models
  ------------------------------------------------
   103.6 GiB  total candidate
```

`*` Nix の行はストア全体のサイズです。GC が回収するのは参照されていないパスのみ。

**触らない大容量データ** — `$HOME` 直下の 2GiB 超のディレクトリ（ドットで
始まらないもの）。これは**あなたの判断材料として列挙するだけ**で、スクリプトは
削除を提案しません。自分でダウンロードした動画・データセット・モデルなどが
ここに該当し、まだ必要かどうかを知っているのはあなただけだからです。

---

## 3. スクリプトの実行

```bash
./wsl-cleaner.sh --analyze              # 読み取り専用レポート
./wsl-cleaner.sh --dry-run --level max  # 最も強力な設定の下見
./wsl-cleaner.sh                        # 対話式・safe 段階
./wsl-cleaner.sh -y --level deep        # 全自動・deep 段階
```

対話実行では、各モジュールが調査結果を表示してから `[Y/n]` を尋ねます。
**Enter で承認**される点に注意してください。スキップするには `n` を入力します。
`-y` を付けると一切尋ねません。`--dry-run` では確認も削除も行われず、
「何が起きるはずだったか」を示す `[dry-run]` 行だけが表示されます。

### 走査範囲

`$HOME` を深さ8まで走査しますが、ツール内部のディレクトリは**除外**します。
インストール済みツールに属する `node_modules` や `.venv`（VS Code / Cursor の
サーバ拡張、パッケージマネージャの内部など）を削除しないためです。除外リストには
`.cache`・`.cargo`・`.rustup`・`.npm`・`.local`・`.vscode-server`・
`.cursor-server`・`nix` などが含まれます。

ただしこれらは**無視されるわけではありません**。それぞれに専用モジュールがあり、
ツール固有の正しいコマンド（`uv cache prune`、`nix-collect-garbage` など）で
処理します。汎用走査から外しているのは、専用コマンドの方が安全な場所で
無差別な `rm -rf` を走らせないためです。

別ドライブのコードなどを追加するには `WSL_CLEANER_ROOTS`、除外リストの調整には
`WSL_CLEANER_EXCLUDE` を使います。

### モジュール別の集計

各モジュールが自身の前後で `df` を測定するため、どこで容量が空いたかが正確に
分かります。

```
  Reclaimed per module
    34.8 GiB  Rust shared target dir (~/.cache/cargo-target)
    16.3 GiB  Package-manager & toolchain caches
     9.1 GiB  Nix store optimise + garbage collect
     1.6 GiB  IDE remote servers

  Total
  used: 141.2 GiB  ->  74.9 GiB   (freed 66.3 GiB, goal 20 GiB)
  ████████████████████████████████ 100%  toward 20 GiB goal
```

バーは目標解放量（`--goal-gb`、既定 20GiB）で 100% になり、達成すると緑になります。
`--dry-run` では 0% のままです。

### sudo: パスワード入力は最初の1回だけ

`sudo` の認証は**どのモジュールよりも先に1回だけ**、端末から直接読み取ります。
以降はバックグラウンドのキープアライブがタイムスタンプを更新し続けます。
これにより `-y` 実行が途中で入力待ちになって止まることがありません。
数分かかる実行では重要な違いです。

`sudo` が使えない、または認証に失敗した場合、root が必要なモジュールは自動的に
スキップされ、同等の手動コマンドが表示されます。`--no-sudo` は同じ動作を
意図的に行います。

---

## 4. 強度: safe / deep / max

強度は「再生成コストをどこまで許容するか」を決める唯一のつまみです。
どの強度でも、取り返しのつかないものは削除しません。

### `safe`（既定）

`--keep-days`（既定14日）による期間ベースの削除。最近触ったキャッシュは残り、
古いものだけが消えます。具体的には:

- Cargo の target ディレクトリ: `incremental/` と `examples/` は純粋なキャッシュ
  なので無条件に削除、コンパイル成果物は `--keep-days` より古いものだけ削除。
- `uv cache prune`・`pnpm store prune`・`go clean -cache` — 各ツール自身が持つ
  「参照されていないものを消す」コマンドであり、全消去ではありません。
- `~/.cache/*` の各サブディレクトリは空にせず、期間で間引きます。

週次の定期実行に適した設定です。コストは増分ビルドが数回走る程度。

### `deep`

`safe` の内容を、期間を問わず無条件に実行します。

- Cargo の target ディレクトリを完全に空にする（次回はフルビルド）。
- `uv cache clean`・`go clean -modcache`・`~/.m2/repository`・
  `~/.gradle/caches` などを丸ごと削除。
- `nix-collect-garbage -d` — **すべての旧世代**を削除するため、ロールバック先を
  失います。現行世代は無傷です。
- 既定以外の rustup ツールチェインをアンインストールし、`rust-docs` を削除
  （しばしば約900MB）。
- 管理下の CPython を最新1つだけ残す。ただし走査範囲内の `.python-version` で
  ピン留めされたバージョンは**検出して保持**します。
- IDE リモートサーバのビルドを最新1つだけ残し、`workspaceStorage` と
  エディタの `History` は30日より古いものを削除。
- `/usr/share/doc`・`/usr/share/man`・`/usr/share/info` を空にし、ロケールを間引く。

本気で容量を回収するなら推奨の設定です。永久に失うものはなく、コストは
ダウンロードとビルドの時間だけです。

### `max`

`deep` に加えて、実際に通信量が発生する2カテゴリを対象にします。

- **モデルキャッシュ** — `~/.cache/huggingface/hub`・`~/.cache/torch/hub`・
  `~/.cache/whisper` など。10〜20GB になることが多い領域です。次回使用時に
  自動で再ダウンロードされますが、待ち時間は相当長くなります。
- **システム CUDA ツールキット** — `/opt/cuda` または `/usr/local/cuda`、
  おおむね5GB。削除すると `nvcc` とローカルの CUDA コンパイルが使えなくなります。
  ただし GPU の*ランタイム*には影響しません。WSL はドライバライブラリを
  `/usr/lib/wsl` 経由で提供するため、PyTorch などのビルド済み CUDA wheel は
  そのまま動作します。

どちらも低い強度のまま `--include-models` / `--include-cuda` で個別に
有効化できます。

---

## 5. 各モジュールの掃除対象

| # | モジュール | 必要強度 | 典型サイズ | 復元方法 | リスク |
|---|-----------|---------|-----------|---------|-------|
| 1 | **Cargo 共有 target ディレクトリ**（`~/.cache/cargo-target`） | safe | 単体で最大になりがち | `cargo build` | 低。次回ビルドが1回遅くなるだけ。 |
| 2 | **プロジェクト別ビルド成果物** — `target/`・`.next`・`.nuxt`・`.turbo`・`.svelte-kit`・`.angular`・`.vite`・`.output`・`__pycache__`・`.pytest_cache`・`.mypy_cache`・`.ruff_cache`・`.tox`・`.terraform` | safe | GB 級 | 再ビルド / `terraform init` | 低。 |
| 3 | **node_modules**（ロックファイルあり） | safe | GB 級 | `npm ci` / `pnpm i` / `bun i` | 低。ロックファイルから再現。 |
| 4 | **パッケージ/ツールチェインのキャッシュ** — cargo・uv・bun・pnpm・npm・go・pip・poetry・maven・gradle・composer・gem・deno | safe | GB 級 | 次回使用時に再取得 | 低。純粋なダウンロードキャッシュ。 |
| 5 | **`~/.cache` 汎用掃除** — ブラウザ・playwright/puppeteer・typescript・prisma・fontconfig・エディタ他30種類以上、ゴミ箱と古い `/tmp` を含む | safe | MB〜GB | 必要時に再生成 | 低。 |
| 6 | **Nix** — `nix store optimise` + `nix-collect-garbage` | safe | GB 級 | 再ビルド / 再取得 | `safe` では低（期間ベース）。`deep` では旧世代が消えます。 |
| 7 | **Docker** — 未使用イメージ + ビルドキャッシュ | safe | GB 級 | 再ビルド / 再 pull | 低。名前付きボリュームは保持（`--volumes` を渡しません）。 |
| 8 | **Python 仮想環境** — `.venv`/`venv` | safe | 各 GB 級 | `uv sync` / `pip install -r` | 低〜中。マニフェストがある場合のみ削除。 |
| 9 | **古いランタイム・ツールチェイン** — 余分な rustup ツールチェイン・`rust-docs`・古い CPython・古い node | deep | GB 級 | バージョン管理ツールで再インストール | 低。ピン留めは検出して保持。 |
| 10 | **IDE リモートサーバ** — VS Code / Cursor / Windsurf | safe | GB 級 | 接続時に IDE が再取得 | 低。`deep` では最新ビルドのみ保持。 |
| 11 | **モデルキャッシュ** — HuggingFace・torch・whisper | max | 10〜20GB | 次回使用時に再ダウンロード | **中（明示的同意制）**。大容量で低速。 |
| 12 | **システム: パッケージキャッシュ + journal** | safe（sudo） | GB 級 | 再ダウンロード | 低。孤立パッケージとローテート済みログも削除。 |
| 13 | **システム: docs・man・ロケール** | deep（sudo） | 数百 MB | パッケージ再インストール | 低。オフラインの `man` が使えなくなります。 |
| 14 | **ext4 予約ブロック** 5% → 1% | safe（sudo） | 数十 GB の*余裕* | — | 低、1回限り。§6 参照。 |
| 15 | **システム CUDA ツールキット** | max（sudo） | 約5GB | パッケージ再インストール | **中（明示的同意制）**。`nvcc` は壊れますが GPU ランタイムは無事。 |
| 16 | **Git 再パック** — 100MB 超のリポジトリに `git gc --aggressive` | safe | MB 級 | —（その場で完結） | 低。履歴の書き換えなし。下記参照。 |
| 17 | **再発防止** — Cargo 共有 target ディレクトリの設定 | safe | — | — | 低、設定のみ。 |

**モジュール1 — Cargo 共有 target ディレクトリ。** モジュール17の提案に従った
（あるいは自分で `build.target-dir` を設定した）場合、*すべての* Rust ビルドが
1つのディレクトリに書き込まれます。プロジェクトごとの重複を避けられる優れた設定
ですが、このディレクトリは**自動的に上限を持ちません**。過去にビルドした全
プロジェクトの成果物が蓄積し、何も追い出してくれません。Rust 開発者の WSL
ディスクでは、単体で最大の消費者になることが非常に多く、数十 GB に達し、
その大半は `debug/deps` と `debug/incremental` です。このモジュールがそれを
抑える役割を担っており、本スクリプトを一度きりではなく**定期的に**実行すべき
最大の理由でもあります。

**モジュール3 — node_modules。** `package.json` とロックファイルの両方がある
プロジェクトのみ削除するため、再インストールは決定的に再現できます。
ロックファイルが無いものは一覧表示して保持します。

**モジュール8 — 仮想環境。** 2段階に分かれています。プロジェクトにマニフェスト
（`uv.lock` / `requirements.txt` / `pyproject.toml` / `Pipfile.lock`）がある環境は
まとめて削除候補になります。マニフェストが**無い**環境は一覧表示するだけで、
自動削除は決してしません。再生成が保証できないからです。ML 環境
（torch + CUDA ライブラリ）は数 GB あり再ダウンロードも遅いため、日常的に使う
環境は削除より `--keep-days` の運用で対処するのが賢明です。

**モジュール16 — git 再パック。** 通常の `git gc` は未参照オブジェクトを回収して
再パックするだけで、常に安全です。ただし、**大きなファイルをコミットして後から
削除した**ことでリポジトリが肥大化している場合、`gc` だけでは縮みません。
その blob はまだ履歴から到達可能だからです。これを直すには、リモートが既に
クリーンなら新規 `git clone`、そうでなければ `git filter-repo`（**履歴の書き換え**）
が必要です。本スクリプトはそのどちらも**意図的に自動実行しません**。
共有リポジトリで履歴を書き換えると、他の全員の clone が壊れるためです。
自分が管理するリポジトリに対して、慎重に手動で行ってください。

---

## 6. システム階層（sudo）モジュール

- **journal の縮小** — `journalctl --vacuum-size=200M`（`deep` では 50M）。
  古いログのみ削除します。
- **ディストロのパッケージキャッシュ** — Arch: `paccache -rk1`（各1世代保持）に
  加え `paccache -ruk0`（インストール済みでないパッケージのキャッシュを削除）、
  または `pacman -Sc`/`-Scc`。Debian/Ubuntu: `apt-get clean` +
  `autoremove --purge`。`dnf`・`zypper` にも対応。パッケージマネージャが識別
  できる孤立パッケージも削除します。
- **ローテート済みログとコアダンプ** — `/var/log` 配下の `*.gz`/`*.old`/`*.N`、
  および `/var/lib/systemd/coredump`。
- **docs・man・info**（`deep`） — 空にします。パッケージ自体は動作し、
  失うのはオフラインのドキュメントだけです。
- **未使用ロケール**（`deep`） — `WSL_CLEANER_KEEP_LOCALES` の接頭辞（既定
  `en C`、日本語なら `"en ja C"`）以外の `/usr/share/locale/*` を削除します。
  `NoExtract` ルール（§8）を入れない限り、パッケージ更新時に復活します。
- **ext4 予約ブロック 5% → 1%** — `tune2fs -m 1 <ルートデバイス>`。大容量の WSL
  ルートディスクでは、既定の 5% root 予約が**数十 GB** の使用不能領域になり得ます。
  1% への引き下げはオンラインかつ非破壊のメタデータ変更で、即座に*利用可能な*
  空き容量が増えます。**1回限り**の操作で、既に 1% ならスクリプトが検出して
  スキップします。**`-m 0` は使わないでください**。予約を完全になくすと断片化の
  リスクが上がり、ディスク満杯時に root が締め出される可能性があります。
- **システム CUDA**（`--include-cuda` / `--level max`） — 既定では無効。
  パッケージマネージャがそのディレクトリを管理していればそちらを使い、
  無ければ `rm -rf` にフォールバックします。

> `tune2fs -m 1` は*利用可能な空き容量*を増やしますが、それ自体が `.vhdx` の
> 占有量を減らすわけではありません。次にディスクが成長するまでの余裕を
> 大きく取ることに価値があります。

---

## 7. ホスト側: .vhdx の縮小

クリーンアップと `fstrim` の実行後、**Windows** 側で以下を実行します。

```powershell
wsl --shutdown

# 推奨（新しい WSL）: スパースモード。シャットダウン時に自動で縮みます。
wsl --manage <ディストロ名> --set-sparse true
#   名前の確認:  wsl -l -v
#   既にスパースの場合は false -> true と切り替えて再最適化を強制。

# 代替 A（Hyper-V あり）: 直接圧縮
Optimize-VHD -Path "C:\path\to\ext4.vhdx" -Mode Full

# 代替 B（Hyper-V なし / Home エディション）: diskpart
diskpart
  select vdisk file="C:\path\to\ext4.vhdx"
  attach vdisk readonly
  compact vdisk
  detach vdisk
  exit
```

VHDX のパスを調べる:

```powershell
Get-ChildItem -Recurse $env:LOCALAPPDATA\Packages -Filter *.vhdx |
  Select FullName,@{n='GB';e={[math]::Round($_.Length/1GB,1)}}
```

シャットダウンのたびに自動化するには `%UserProfile%\.wslconfig` に追記します。

```ini
[experimental]
sparseVhd=true
```

スクリプトは毎回の実行の最後にこのファイルを確認し、設定が無ければ警告します。
**掃除したのに WizTree で `.vhdx` が巨大なままである原因は、たいていこれです。**

**Docker Desktop 利用者:** `docker_data.vhdx` にも同じ圧縮を行うか、
Docker Desktop → 設定 → リソース から容量を回収してください。

---

## 8. 予防策

- **Cargo 共有 target ディレクトリ**（モジュール17が提案）。すべての Rust ビルドを
  1つのディレクトリに向けて、依存関係のプロジェクト別重複をなくします。
  ```toml
  # ~/.cargo/config.toml
  [build]
  target-dir = "/home/<you>/.cache/cargo-target"
  ```
  ただし**上限なく成長する**点に注意し、本スクリプトの定期実行と必ず併用して
  ください。掃除後の再ビルドを安くするために
  [`sccache`](https://github.com/mozilla/sccache) の併用も検討を。
- **アップグレード後もロケール/docs を抑える** — Arch なら `/etc/pacman.conf` に:
  ```
  NoExtract = usr/share/locale/* !usr/share/locale/{en,ja,C}*
  NoExtract = usr/share/doc/*
  NoExtract = usr/share/man/*
  ```
- **`.wslconfig` で `sparseVhd=true` を有効化**（§7）。シャットダウン時に
  解放領域が自動で Windows へ返却されます。
- **safe 段階の定期実行をスケジュール**。設計上、非破壊です。
  ```
  0 3 * * 0  /path/to/wsl-cleaner.sh -y --no-sudo >> ~/.local/state/wsl-cleaner.log 2>&1
  ```
  NOPASSWD の設定が無い限り、無人実行から `sudo` 系は外してください。

---

## 9. 安全設計と保証

- **確認なしには何も削除しません**。例外は `-y` を渡した場合のみで、これは
  無人実行を明示的に要求したことを意味します。
- **強度は明示的な段階制**。`safe` は無条件の全消去を行わず、モデルキャッシュと
  CUDA には `max` か明示的な `--include-*` が必要です。
- **`--dry-run` は一切書き込みません** — 削除も設定変更もなし。
- **`--analyze` は完全に読み取り専用**。
- **ツール内部ディレクトリは汎用走査から除外**されるため、インストール済み
  ツールが同梱する `node_modules`/`venv` が削除されることはありません。
- **node_modules はロックファイルがある場合のみ**、**仮想環境はマニフェストが
  ある場合のみ**削除します。どちらも再現可能な復元を保証します。
- **あなたのデータディレクトリには一切触れません**。削除対象は既知のキャッシュ／
  成果物の場所に限られます。大容量の個人ディレクトリは報告するだけで、
  処分の提案はしません。
- **ピン留めされた言語バージョンは `.python-version` から検出**して保持します。
- **名前付き Docker ボリュームは保持**します（`--volumes` を渡しません）。
- **git 履歴を書き換えることは決してありません**。通常の可逆な `git gc` のみ。
- **存在しないツールはエラーではなくスキップ**。段階的に劣化します。

---

## 10. トラブルシューティング

- **「ゲスト側は空いたのに `.vhdx` が縮まない」** ほぼ確実に `sparseVhd` が原因です。
  スクリプトが最後に出力する "Host reclaim readiness" の欄を確認してください。
  それ以外ならホスト側の手順を飛ばしています。`fstrim` → `wsl --shutdown` →
  圧縮 / set-sparse（§7）を実行してください。それでも縮まず Docker Desktop を
  使っているなら、見ている VHDX が違います。`docker_data.vhdx` も圧縮してください。
- **`Optimize-VHD` が無い。** Windows Home / Hyper-V 無しの環境です。
  `wsl --manage --set-sparse true` か `diskpart compact vdisk` を使ってください。
- **`sudo` が拒否される / 存在しない。** root が必要なモジュールは自動でスキップされ、
  手動実行用のコマンドが表示されます。
- **実行に時間がかかる。** 100GB 超のファイルシステムに対する `du` は本質的に
  低速で、`--analyze` は複数回走査します。ハングではなく I/O 待ちです。
- **掃除後にプロジェクトのビルドが遅い。** 想定どおりです。ビルドキャッシュを
  消したためです。`safe` 段階で `--keep-days` を大きくし（保持が増えます）、
  Cargo 共有 target + `sccache`（§8）で緩和してください。
- **`nix-collect-garbage` の解放量がストアのサイズより少ない。** 正常です。
  GC は生存プロファイル／世代から参照されていないパスしか削除しません。
  `--level deep` は `-d` を付けて旧世代も削除するため、大幅に多く回収できます。
- **予約ブロックの変更で `df used` が減らない。** 正しい挙動です。`tune2fs -m 1` は
  *利用可能な*空き容量を増やすもので、*使用量*を減らすものではありません。
  削除ではなく余裕の確保です。
