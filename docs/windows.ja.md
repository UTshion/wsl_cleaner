# CDriveCleaner — Windows 側の掃除

[English](windows.md) | **日本語**

[`windows/CDriveCleaner.ps1`](../windows/CDriveCleaner.ps1) は、Windows のドライブの空き容量を
増やすスクリプトです。`wsl-cleaner.sh` の続きとして、WSL と Docker Desktop の仮想ディスクの
圧縮も行います。

> 動作を確認したのは模擬環境（Wine 上の PowerShell 7 と、偽の `wsl`・`docker`・`git`）だけで、
> 実際の Windows では未確認です。必ず `-DryRun` から始めてください。

## 実行のしかた

先に WSL 内を掃除しておくと、圧縮が 1 回で済みます。

### WSL から起動する

`wsl-cleaner.sh` の最後に、続けて開くかを尋ねます。直接起動することもできます。

```bash
windows/run-from-wsl.sh --dry-run              # 下見
windows/run-from-wsl.sh                        # 画面ですべて選ぶ
windows/run-from-wsl.sh --level 3 --drives C,D
```

スクリプトを `%LOCALAPPDATA%\CDriveCleaner` にコピーし、管理者の確認画面（`--no-admin` で省略）の
あと、別の Windows の画面で開きます。圧縮すると WSL も、起動に使った端末も止まるためです。
**圧縮に同意する前に、すべての WSL の画面で作業を保存してください。**

### Windows から起動する

ファイルを Windows のドライブにコピーしてください。WSL の中（`\\wsl.localhost`）に置いたままだと
途中で読めなくなるため、実行できないようにしています。

```powershell
# 下見（何も削除しません）
powershell -ExecutionPolicy Bypass -File .\CDriveCleaner.ps1 -DryRun -Level 3

# モード、レベル、ドライブを画面で選ぶ
powershell -ExecutionPolicy Bypass -File .\CDriveCleaner.ps1
```

| 引数 | 効果 |
|------|------|
| `-DryRun` / `-Live` | 下見だけ / 実際に実行。どちらもなければ起動時に尋ねます。 |
| `-Level 0〜4` | どのレベルまで候補に出すか。 |
| `-Drives C,D` | 対象のドライブ。 |
| `-OrcaRoot <パス>` | Orca の worktree の場所。`%USERPROFILE%\orca\workspaces` と Orca の設定にある場所以外を使うとき。 |
| `-Ascii` | バーを `#` と `-` で描きます。 |
| `-Lang ja\|en\|auto` | 表示する言語。`auto` は環境変数 `WSL_CLEANER_LANG`、Windows の表示言語の順に見て、日本語でなければ英語にします。 |

## レベル

最初に全項目を測ってグラフで見せ、そのあと 1 項目ずつ尋ねます。

| レベル | 対象 |
|--------|------|
| 0 | 測るだけ。 |
| 1 | 一時ファイル、WSL の古い `swap.vhdx`、ブラウザー・pip・npm のキャッシュ、更新用インストーラー、Orca が消し残した worktree。 |
| 2 | 作り直される大きなキャッシュ。シェーダー、アプリ（Teams、Slack、Cursor、Orca など）、uv、ゲームの内蔵ブラウザー、Docker のビルドキャッシュ、ごみ箱、Windows Update、DISM。 |
| 3 | 選んで消すもの、元に戻しにくいもの。Orca の worktree、停止中のコンテナ、使っていないイメージ、Blender の旧版の設定、DISM ResetBase、ページファイルの固定、仮想ディスクの圧縮。 |
| 4 | データやモデルの削除、WSL やページファイルの別ドライブへの移動。文字を入力して確認します。 |

## 安全のためにしていること

- 一時フォルダは、中のどのファイルも 2 日間（Claude Code のセッションは 3 日間）変わっていないときだけ消します。
- ジャンクションやシンボリックリンクの先には入りません。
- Orca の worktree は、未コミットの変更があるもの、どのブランチにもないコミットがあるもの、使用中のもの、
  24 時間以内に更新したものを選べません。ブランチは残ります。`.env` など git が無視するファイルは消えます。
- 使用中のファイルは残し、使っているプログラムを最後に一覧で出します。終了して再試行することもできます。
- 途中で止めても続きから再開できます。状態とログは `%LOCALAPPDATA%\CDriveCleaner` にあります。
- WinSxS、`C:\Windows\Installer`、Package Cache、`pagefile.sys` を直接消すことはありません。

## 仮想ディスクの圧縮

ほかの掃除が終わったあと、最後に行います。WSL 2.9.8 以降では `wsl --manage <ディストロ名> --compact`、
それより古い WSL では `fstrim` のあと、管理者権限で `Optimize-VHD` か `diskpart` を使います。
Docker のディスクの圧縮には、管理者権限と Docker Desktop の終了が必要です。

圧縮は SSD への書き込みを伴うので、戻る量が 2 GB 未満のディストロは飛ばします。成功したかどうかは、
終了コードではなくファイルのサイズで判断します。

## WSL から開けないとき

`run-from-wsl.sh` は、マウントされた Windows のドライブから `powershell.exe` を自分で探します。
`/etc/wsl.conf` に `appendWindowsPath=false` があっても動きます。開けないときは、次のどれかを
メッセージで知らせます。

- **見つからない、または Windows のドライブがマウントされていない**: `/etc/wsl.conf` の `[automount]` を確認します。
- **interop が無効**: `[interop]` の `enabled` を確認し、Windows で `wsl --shutdown` を実行します。
- **見つかったが起動しない**: 新しい WSL の画面を開いて、もう一度試します。

どの場合も、上の手順で Windows から直接起動できます。
