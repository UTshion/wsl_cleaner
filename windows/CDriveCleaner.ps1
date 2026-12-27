<#
.SYNOPSIS
  C、D などのドライブの空き容量を、破壊度レベル (0〜4) を選んで対話的に解放するスクリプト。

.DESCRIPTION
  レベル 0 : 調査のみ。何も変更しない。
  レベル 1 : 安全なキャッシュ削除 (一時ファイル、WSL の古い swap、ブラウザー、pip/npm、更新用の一時ファイルなど)。
  レベル 2 : 再生成されるが大きいキャッシュ (NVIDIA、Notion、Teams、Slack、DxO、uv 全体、ゲームの内蔵ブラウザー、
             Docker のビルドキャッシュ、ごみ箱、WU キャッシュ、DISM)。
  レベル 3 : 選んで消すもの、元に戻しにくいもの (Orca の worktree、Docker のコンテナとイメージ、旧版のデータ、
             DISM ResetBase、仮想ディスクの圧縮、ページファイル固定など)。
  レベル 4 : アグレッシブ。データやモデルを消す、WSL を D へ移す、ページファイルを D へ移す。

  ・最初に全項目を並行して測り、どこに容量があるかをグラフで見せてから、1 項目ずつ確認します。
  ・仮想ディスクの圧縮は、ほかの掃除が終わったあとに行います。WSL 2.9.8 以降なら wsl --manage --compact を使います。

  ・ジャンクションやシンボリックリンクの先は、測りも消しもしません。
  ・途中で止まったり終了したりしても、次回起動時に続きから再開できます (状態は %LOCALAPPDATA%\CDriveCleaner\state.json)。
  ・使用中で消せなかったファイルは、原因のプロセスを最後にまとめて表示し、終了して再試行するか選べます。
  ・DISM などが「再起動待ち」で失敗した場合は、再起動後の再開で自動的にやり直します。
  ・WinSxS、C:\Windows\Installer、Package Cache、pagefile.sys を直接消す操作は、どのレベルにも含めていません。

.PARAMETER Level
  最大レベル (0〜4)。省略すると対話的に聞きます。

.PARAMETER Drives
  対象ドライブ (例: C,D)。省略すると対話的に聞きます。

.PARAMETER DryRun
  何も変更せず、実行する内容だけを表示します (状態ファイルも書きません)。

.PARAMETER Live
  DryRun ではなく実際に実行します。-DryRun も -Live も付けないと、起動時に聞きます。

  引数を何も付けずに起動すると、DryRun するか、レベル、ドライブを順に画面で選べます。
  引数で指定した項目は、その質問を飛ばします。

.PARAMETER OrcaRoot
  Orca の worktree の置き場所。省略すると %USERPROFILE%\orca\workspaces と、Orca の設定にある場所を見ます。

.PARAMETER Ascii
  バーを # と - で描きます。文字が崩れる端末向けです。

.EXAMPLE
  .\CDriveCleaner.ps1
  .\CDriveCleaner.ps1 -Level 2 -Drives C,D -DryRun
#>
[CmdletBinding()]
param(
    [ValidateRange(0, 4)][int]$Level = -1,
    [string[]]$Drives,
    [switch]$DryRun,
    [switch]$Live,
    [string]$OrcaRoot = '',
    [switch]$Ascii
)
if ($DryRun -and $Live) { Write-Host '-DryRun と -Live は同時に指定できません。' -ForegroundColor Red; return }

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

# ================================================================ 共通
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
$env:WSL_UTF8 = '1'          # wsl.exe の出力を UTF-8 にする
$LocalApp  = $env:LOCALAPPDATA
$RoamApp   = $env:APPDATA
$UserHome  = $env:USERPROFILE
$AppDir    = Join-Path $LocalApp 'CDriveCleaner'
$LogDir    = Join-Path $AppDir 'logs'
$StateFile = Join-Path $AppDir 'state.json'

$LevelInfo = @{
    0 = @{ Name = '調査のみ';          Color = 'Gray'   }
    1 = @{ Name = '安全なキャッシュ';  Color = 'Green'  }
    2 = @{ Name = '大きなキャッシュ';  Color = 'Cyan'   }
    3 = @{ Name = '選択とシステム設定';      Color = 'Yellow' }
    4 = @{ Name = 'アグレッシブ';      Color = 'Red'    }
}
$StatusLabel = @{
    pending = '未実行'; done = '完了'; skipped = 'スキップ'; failed = '失敗'
    reboot = '再起動待ち'; locked = '使用中あり'; admin = '要管理者'; dryrun = 'DryRun'
}
$FinalStatus = @('done', 'skipped')
$StartTime = Get-Date

function Write-Level([int]$l, [string]$text) {
    Write-Host ("[L{0}] {1}" -f $l, $text) -ForegroundColor $LevelInfo[$l].Color
}

function Format-Size([double]$bytes) {
    if ($bytes -ge 1GB) { return '{0:N1} GB' -f ($bytes / 1GB) }
    if ($bytes -ge 1MB) { return '{0:N0} MB' -f ($bytes / 1MB) }
    return '{0:N0} KB' -f ($bytes / 1KB)
}

function Get-Free([string]$letter) { (Get-PSDrive $letter).Free }
function Get-FreeTotal { $s = 0; foreach ($l in $Drives) { $s += Get-Free $l }; $s }

function Test-Cmd([string]$name) { [bool](Get-Command $name -ErrorAction SilentlyContinue) }

function Test-RebootPending {
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { return $true }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { return $true }
    if (Test-Path 'C:\Windows\WinSxS\pending.xml') { return $true }
    return $false
}

# ---------------------------------------------------------------- 結果の種類
# タスクの中から throw して、結果を「再起動待ち」「使用中」「スキップ」に振り分ける
function Stop-Reboot([string]$msg) { throw "REBOOT|$msg" }
function Stop-Locked([string]$msg) { throw "LOCKED|$msg" }
function Stop-Skip([string]$msg) { throw "SKIP|$msg" }

# ---------------------------------------------------------------- 使用中ファイルの記録
$script:Locks = @{}          # TaskId -> @{ Files = List[string]; Pids = List[int] }
$script:CurrentTaskId = ''

function Get-LockBucket([string]$id) {
    if (-not $script:Locks.ContainsKey($id)) {
        $script:Locks[$id] = @{ Files = New-Object System.Collections.Generic.List[string]
                                Pids  = New-Object System.Collections.Generic.List[int] }
    }
    return $script:Locks[$id]
}
function Add-LockFile([string]$path) {
    $b = Get-LockBucket $script:CurrentTaskId
    if ($b.Files.Count -lt 300) { $b.Files.Add($path) }
}
function Add-LockPids([int[]]$ids) {
    $b = Get-LockBucket $script:CurrentTaskId
    foreach ($i in $ids) { if (-not $b.Pids.Contains($i)) { $b.Pids.Add($i) } }
}

# Restart Manager でファイルを使っているプロセスを調べる
if (-not ('CdcRestartManager' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class CdcRestartManager {
    [StructLayout(LayoutKind.Sequential)]
    struct RM_UNIQUE_PROCESS { public int dwProcessId; public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct RM_PROCESS_INFO {
        public RM_UNIQUE_PROCESS Process;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string strAppName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string strServiceShortName;
        public int ApplicationType; public uint AppStatus; public uint TSSessionId;
        [MarshalAs(UnmanagedType.Bool)] public bool bRestartable;
    }
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmStartSession(out uint h, int flags, StringBuilder key);
    [DllImport("rstrtmgr.dll")] static extern int RmEndSession(uint h);
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    static extern int RmRegisterResources(uint h, uint nFiles, string[] files, uint nApps, RM_UNIQUE_PROCESS[] apps, uint nSvcs, string[] svcs);
    [DllImport("rstrtmgr.dll")]
    static extern int RmGetList(uint h, out uint needed, ref uint count, [In, Out] RM_PROCESS_INFO[] info, ref uint reasons);

    public static int[] GetPids(string[] files) {
        var result = new List<int>();
        uint h; var key = new StringBuilder(64);
        if (RmStartSession(out h, 0, key) != 0) return result.ToArray();
        try {
            if (RmRegisterResources(h, (uint)files.Length, files, 0, null, 0, null) != 0) return result.ToArray();
            uint needed = 0, count = 0, reasons = 0;
            int r = RmGetList(h, out needed, ref count, null, ref reasons);
            if (r == 234 && needed > 0) {
                var info = new RM_PROCESS_INFO[needed]; count = needed;
                r = RmGetList(h, out needed, ref count, info, ref reasons);
                if (r == 0) for (int i = 0; i < count; i++) result.Add(info[i].Process.dwProcessId);
            }
        } finally { RmEndSession(h); }
        return result.ToArray();
    }
}
'@
}

function Get-LockingPids([string[]]$files) {
    $existing = @($files | Where-Object { Test-Path -LiteralPath $_ })
    $pids = @()
    for ($i = 0; $i -lt $existing.Count; $i += 100) {
        $chunk = $existing[$i..([Math]::Min($i + 99, $existing.Count - 1))]
        try { $pids += [CdcRestartManager]::GetPids([string[]]$chunk) } catch { }
    }
    return @($pids | Select-Object -Unique)
}

# ================================================================ 高速なファイル走査と削除
# Get-ChildItem / Remove-Item は 1 件ごとにオブジェクトを作るので遅い。Win32 API を直接呼び、
# 複数スレッドで並行して処理する。ジャンクションやシンボリックリンクの先には入らない。
if (-not ('CdcJob' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;

public sealed class CdcItem {
    public string Path; public string Tag; public bool IsDir;
    public long Bytes; public long Files; public long Newest;   // Newest は UTC の FILETIME
    internal int Pending;
}
public sealed class CdcBig { public string Path; public long Size; public DateTime Time; }

public static class CdcNative {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct FindData {
        public uint Attr; public uint CrLow, CrHigh, AcLow, AcHigh, WrLow, WrHigh; public uint SizeHigh, SizeLow; public uint R0, R1;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string Alt;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr FindFirstFileExW(string name, int level, out FindData data, int op, IntPtr filter, uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool FindNextFileW(IntPtr h, out FindData data);
    [DllImport("kernel32.dll")] public static extern bool FindClose(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool DeleteFileW(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool RemoveDirectoryW(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool SetFileAttributesW(string name, uint attr);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr template);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);

    public static readonly IntPtr Invalid = new IntPtr(-1);
    public static string Long(string p) {
        if (p.StartsWith(@"\\?\")) return p;
        if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2);
        return @"\\?\" + p;
    }
    // フォルダをほかのプロセスが開いているか (作業フォルダにしている端末など)
    public static bool IsBusy(string dir) {
        IntPtr h = CreateFileW(Long(dir), 0x00010000, 0, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
        if (h == Invalid) return Marshal.GetLastWin32Error() == 32;
        CloseHandle(h); return false;
    }
}

public sealed class CdcJob {
    sealed class Node { public string Dir; public CdcItem Item; }
    readonly bool del; readonly int threads;
    readonly BlockingCollection<Node> queue = new BlockingCollection<Node>(new ConcurrentStack<Node>());
    readonly List<string> dirs = new List<string>();
    readonly ManualResetEvent done = new ManualResetEvent(false);
    int pending = 1, alive; volatile bool cancel;

    public readonly List<CdcItem> Items = new List<CdcItem>();
    public readonly List<string> Failed = new List<string>();      // 消せなかったもの (先頭 300 件)
    public readonly List<CdcBig> Big = new List<CdcBig>();
    public long Bytes, Files, FailedCount; public int ItemsDone;
    public volatile string Current = "";
    public long BigMin = 0; public DateTime BigBefore = DateTime.MaxValue; public string[] BigSkipExt = new string[0];

    public CdcJob(bool delete, int threadCount) { del = delete; threads = Math.Max(1, threadCount); }

    public CdcItem Add(string path, string tag) {
        var it = new CdcItem(); it.Path = path.Length > 3 ? path.TrimEnd('\\') : path; it.Tag = tag; Items.Add(it); return it;
    }

    public void Start() {
        foreach (var it in Items) {
            it.Pending = 1; Interlocked.Increment(ref pending);
            try { Root(it); } catch (Exception) { }
            Finish(it);
        }
        alive = threads;
        for (int i = 0; i < threads; i++) { var t = new Thread(Work); t.IsBackground = true; t.Start(); }
        if (Interlocked.Decrement(ref pending) == 0) queue.CompleteAdding();
    }
    public bool Wait(int ms) { return done.WaitOne(ms); }
    public void Cancel() { cancel = true; }

    void Root(CdcItem it) {
        CdcNative.FindData d;
        if (it.Path.Length <= 3) { it.IsDir = true; Push(it.Path, it); return; }
        IntPtr h = CdcNative.FindFirstFileExW(CdcNative.Long(it.Path), 1, out d, 0, IntPtr.Zero, 0);
        if (h == CdcNative.Invalid) return;
        CdcNative.FindClose(h);
        it.IsDir = (d.Attr & 0x10) != 0;
        Entry(it.Path, ref d, it);
    }
    void Push(string dir, CdcItem it) {
        Interlocked.Increment(ref it.Pending); Interlocked.Increment(ref pending);
        var n = new Node(); n.Dir = dir; n.Item = it; queue.Add(n);
    }
    void Finish(CdcItem it) {
        if (Interlocked.Decrement(ref it.Pending) == 0) Interlocked.Increment(ref ItemsDone);
        if (Interlocked.Decrement(ref pending) == 0) queue.CompleteAdding();
    }
    void Work() {
        foreach (var n in queue.GetConsumingEnumerable()) {
            try { if (!cancel) List(n); } catch (Exception) { } finally { Finish(n.Item); }
        }
        if (Interlocked.Decrement(ref alive) == 0) {
            if (del && !cancel) RemoveDirs();
            done.Set();
        }
    }
    void List(Node n) {
        CdcNative.FindData d; Current = n.Dir;
        string root = n.Dir.EndsWith(@"\") ? n.Dir : n.Dir + @"\";
        IntPtr h = CdcNative.FindFirstFileExW(CdcNative.Long(root) + "*", 1, out d, 0, IntPtr.Zero, 2);
        if (h == CdcNative.Invalid) return;
        try {
            do {
                if (d.Name == "." || d.Name == "..") continue;
                Entry(root + d.Name, ref d, n.Item);
            } while (!cancel && CdcNative.FindNextFileW(h, out d));
        } finally { CdcNative.FindClose(h); }
    }
    void Entry(string path, ref CdcNative.FindData d, CdcItem it) {
        long wr = ((long)d.WrHigh << 32) | d.WrLow, cr = ((long)d.CrHigh << 32) | d.CrLow;
        Max(ref it.Newest, Math.Max(wr, cr));
        bool link = (d.Attr & 0x400) != 0;
        if ((d.Attr & 0x10) != 0) {
            if (link) { if (del && !RemoveDir(path)) Fail(path); return; }    // リンクそのものだけを消し、先には入らない
            if (del) lock (dirs) dirs.Add(path);
            Push(path, it); return;
        }
        long size = ((long)d.SizeHigh << 32) | d.SizeLow;
        if (del) {
            if (!RemoveFile(path, d.Attr)) { Fail(path); return; }
        } else if (BigMin > 0 && size >= BigMin) {
            var t = DateTime.FromFileTimeUtc(wr); string ext = System.IO.Path.GetExtension(path).ToLowerInvariant();
            if (t < BigBefore && Array.IndexOf(BigSkipExt, ext) < 0) {
                var b = new CdcBig(); b.Path = path; b.Size = size; b.Time = t.ToLocalTime(); lock (Big) Big.Add(b);
            }
        }
        Interlocked.Add(ref it.Bytes, size); Interlocked.Increment(ref it.Files);
        Interlocked.Add(ref Bytes, size); Interlocked.Increment(ref Files);
    }
    static void Max(ref long target, long v) {
        long cur = Interlocked.Read(ref target);
        while (v > cur) { long seen = Interlocked.CompareExchange(ref target, v, cur); if (seen == cur) return; cur = seen; }
    }
    void Fail(string path) { Interlocked.Increment(ref FailedCount); lock (Failed) if (Failed.Count < 300) Failed.Add(path); }
    static bool Gone(int e) { return e == 2 || e == 3; }
    static bool RemoveFile(string path, uint attr) {
        string p = CdcNative.Long(path);
        if (CdcNative.DeleteFileW(p)) return true;
        int e = Marshal.GetLastWin32Error(); if (Gone(e)) return true;
        if (e != 5 || (attr & 1) == 0) return false;                   // 読み取り専用のときだけ属性を外してやり直す
        CdcNative.SetFileAttributesW(p, 0x80);
        if (CdcNative.DeleteFileW(p)) return true;
        CdcNative.SetFileAttributesW(p, attr); return false;
    }
    static bool RemoveDir(string path) {
        string p = CdcNative.Long(path);
        if (CdcNative.RemoveDirectoryW(p)) return true;
        int e = Marshal.GetLastWin32Error(); if (Gone(e)) return true;
        if (e != 5) return false;
        CdcNative.SetFileAttributesW(p, 0x10);
        return CdcNative.RemoveDirectoryW(p);
    }
    void RemoveDirs() {
        dirs.Sort(delegate (string a, string b) { return b.Length.CompareTo(a.Length); });   // 深いものから
        foreach (var d in dirs) {
            if (cancel) return;
            if (RemoveDir(d)) continue;
            // 中のファイルが残っているなら、その記録だけで足りる
            if (FailedCount == 0) Fail(d);
        }
    }
}
'@
}

function New-CdcJob([bool]$Delete) { New-Object CdcJob $Delete, ([Math]::Min(8, [Math]::Max(2, [Environment]::ProcessorCount))) }

# ================================================================ 表示
# バーと行の見せ方は cli-kit (https://github.com/benjilx/cli-kit, MIT, (c) 2026 Ben Gordon) の
# smooth / searching / charts / steps を PowerShell に移したもの。ライセンス全文は末尾にある。
$script:Vt = $false
try { $script:Vt = [bool]$Host.UI.SupportsVirtualTerminal -and $Host.Name -eq 'ConsoleHost' } catch { }
$script:LiveUi = $script:Vt -and -not [Console]::IsOutputRedirected -and -not $env:CI
$BarParts = if ($Ascii) { @('') } else { @('', [string][char]0x258F, [string][char]0x258E, [string][char]0x258D, [string][char]0x258C, [string][char]0x258B, [string][char]0x258A, [string][char]0x2589) }
$BarFull  = if ($Ascii) { '#' } else { [string][char]0x2588 }
$BarRest  = if ($Ascii) { '-' } else { [string][char]0x00B7 }
$SpinWork = if ($Ascii) { '|', '/', '-', '\' } else { @('●···', '·●··', '··●·', '···●', '···●', '··●·', '·●··', '●···') }
$MarkDone = if ($Ascii) { 'v' } else { [string][char]0x2714 }

function Get-Cols { try { $w = $Host.UI.RawUI.WindowSize.Width; if ($w -gt 20) { return $w } } catch { }; return 100 }
function Get-CharWidth([char]$c) {
    $n = [int]$c
    if ($n -ge 0x1100 -and ($n -le 0x115F -or ($n -ge 0x2E80 -and $n -le 0xA4CF) -or ($n -ge 0xAC00 -and $n -le 0xD7A3) -or
        ($n -ge 0xF900 -and $n -le 0xFAFF) -or ($n -ge 0xFE30 -and $n -le 0xFE6F) -or ($n -ge 0xFF00 -and $n -le 0xFF60) -or ($n -ge 0xFFE0 -and $n -le 0xFFE6))) { return 2 }
    return 1
}
function Get-TextWidth([string]$s) { $w = 0; foreach ($c in $s.ToCharArray()) { $w += Get-CharWidth $c }; $w }
# 幅に収める。-Tail なら末尾を残す (パス用)
function Format-Fit([string]$s, [int]$Width, [switch]$Tail) {
    if ($Width -lt 4) { return '' }
    if ((Get-TextWidth $s) -le $Width) { return $s }
    $chars = $s.ToCharArray(); if ($Tail) { [Array]::Reverse($chars) }
    $w = 2; $keep = New-Object System.Collections.Generic.List[char]
    foreach ($c in $chars) { $cw = Get-CharWidth $c; if ($w + $cw -gt $Width) { break }; $w += $cw; $keep.Add($c) }
    $a = $keep.ToArray(); if ($Tail) { [Array]::Reverse($a); return '..' + (New-Object string (, $a)) }
    return (New-Object string (, $a)) + '..'
}
function Format-Pad([string]$s, [int]$Width) { $s + (' ' * [Math]::Max(0, $Width - (Get-TextWidth $s))) }

# 1/8 文字刻みのバー
function Get-Bar([double]$Value, [double]$Max, [int]$Width) {
    if ($Width -le 0) { return '' }
    if ($Max -le 0) { $Max = 1 }
    $steps = $BarParts.Count
    $n = [int][Math]::Floor([Math]::Min([Math]::Max($Value, 0) / $Max, 1) * $Width * $steps)
    if ($Value -gt 0 -and $n -eq 0) { $n = 1 }
    $full = [int][Math]::Floor($n / $steps)
    $s = ($BarFull * $full) + $BarParts[$n % $steps]
    return $s + ($BarRest * ($Width - $s.Length))
}

# 進捗の 1 行。端末でないときとログには出さない。
$script:SpinTick = 0
function Write-Live([string]$Label, [string]$Count, [string]$Detail, [int]$Percent = -1) {
    if (-not $script:LiveUi) { return }
    $spin = $SpinWork[$script:SpinTick % $SpinWork.Count]; $script:SpinTick++
    $room = (Get-Cols) - $spin.Length - (Get-TextWidth $Label) - (Get-TextWidth $Count) - 9
    $e = [char]27
    $line = "`r$e[2K  $e[36m$spin$e[0m  $Label  $Count  $e[90m$(Format-Fit $Detail $room -Tail)$e[0m"
    # Windows Terminal ではタブとタスクバーにも進捗が出る
    if ($Percent -ge 0) { $line += "$e]9;4;1;$([Math]::Min($Percent, 100))$([char]7)" } else { $line += "$e]9;4;3;0$([char]7)" }
    [Console]::Write($line)
}
function Clear-Live { if ($script:LiveUi) { $e = [char]27; [Console]::Write("`r$e[2K$e]9;4;0;0$([char]7)") } }
function Format-Clock([TimeSpan]$t) { if ($t.TotalHours -ge 1) { '{0}:{1:00}:{2:00}' -f [int][Math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds } else { '{0}:{1:00}' -f $t.Minutes, $t.Seconds } }

# ジョブを動かし、終わるまで進捗を出す。$Total があればバイト数のバー、なければ項目数のバー。
function Invoke-CdcJob($Job, [string]$Label, [double]$Total = 0) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $bw = [Math]::Min(24, [Math]::Max(0, (Get-Cols) - 76))
    try {
        $Job.Start()
        while (-not $Job.Wait(100)) {
            if (-not $script:LiveUi -or $clock.ElapsedMilliseconds -lt 300) { continue }
            if ($Total -gt 0) {
                $pct = [int][Math]::Min(100, 100 * $Job.Bytes / $Total)
                Write-Live $Label ("{0}  {1,3}%  {2} / {3}" -f (Get-Bar $Job.Bytes $Total $bw), $pct, (Format-Size $Job.Bytes), (Format-Size $Total)) $Job.Current $pct
            } else {
                $pct = if ($Job.Items.Count) { [int](100 * $Job.ItemsDone / $Job.Items.Count) } else { 0 }
                Write-Live $Label ("{0}  {1}/{2}  {3}  {4:N0} 件" -f (Get-Bar $Job.ItemsDone $Job.Items.Count $bw), $Job.ItemsDone, $Job.Items.Count, (Format-Size $Job.Bytes), $Job.Files) $Job.Current $pct
            }
        }
    } finally { $Job.Cancel(); Clear-Live }     # Ctrl+C でもここを通り、スレッドが止まる
}

function Get-PathSize([string[]]$Paths) {
    $job = New-CdcJob $false
    foreach ($p in $Paths) { if ($p) { [void]$job.Add($p, '') } }
    if (-not $job.Items.Count) { return 0 }
    Invoke-CdcJob $job '測定中'
    return $job.Bytes
}

# ---------------------------------------------------------------- 外部コマンド
function Get-Exe([string]$name) {
    $c = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    if (Test-Path -LiteralPath $name -PathType Leaf) { return $name }
    return $null
}
function Join-Args([string[]]$List) {
    ($List | ForEach-Object { if ($_ -eq '' -or $_ -match '[\s"&|<>^]') { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' } else { $_ } }) -join ' '
}
# 出力を受け取りながら動かす。$Label があれば経過時間を出す。戻り値は Code と Out (行の配列)。
function Start-Quiet([string]$Exe, [string[]]$ArgList, [string]$Label = '', [scriptblock]$Detail = $null) {
    $file = Get-Exe $Exe
    if (-not $file) { return [pscustomobject]@{ Code = 9009; Out = @("$Exe が見つかりません。") } }
    $psi = New-Object Diagnostics.ProcessStartInfo
    if ($file -match '\.(cmd|bat)$') { $psi.FileName = $env:ComSpec; $psi.Arguments = '/d /s /c ""{0}" {1}"' -f $file, (Join-Args $ArgList) }
    else { $psi.FileName = $file; $psi.Arguments = Join-Args $ArgList }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.EnvironmentVariables['WSL_UTF8'] = '1'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $p.StandardInput.Close()
        $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
        while (-not $p.WaitForExit(120)) {
            if ($Label -and $clock.ElapsedMilliseconds -gt 300) { Write-Live $Label (Format-Clock $clock.Elapsed) $(if ($Detail) { & $Detail } else { '' }) }
        }
        [void]$o.Wait(3000); [void]$e.Wait(3000)
        $text = ''
        if ($o.IsCompleted) { $text += $o.Result }
        if ($e.IsCompleted) { $text += "`n" + $e.Result }
        $lines = @(($text -replace "`0", '') -split "[`r`n]+" | Where-Object { $_.Trim() })
        return [pscustomobject]@{ Code = $p.ExitCode; Out = $lines }
    } finally {
        if (-not $p.HasExited) { try { $p.Kill() } catch { } }
        if ($Label) { Clear-Live }
        $p.Dispose()
    }
}
# 問い合わせ用。失敗したら空を返す。
function Get-NativeLines([string]$Exe, [string[]]$ArgList) { $r = Start-Quiet $Exe $ArgList; if ($r.Code -eq 0) { return $r.Out }; return @() }
# 掃除用。表示して実行し、出力の最後の数行を見せ、失敗なら例外にする。
function Invoke-Quiet([string]$Exe, [string[]]$ArgList, [scriptblock]$Detail = $null) {
    $what = "$Exe $(Join-Args $ArgList)"
    if ($DryRun) { Write-Host "    (DryRun) $what" -ForegroundColor DarkGray; return }
    Write-Host "    > $what" -ForegroundColor DarkGray
    $r = Start-Quiet $Exe $ArgList '実行中' $Detail
    $r.Out | Select-Object -Last 4 | ForEach-Object { Write-Host "      $_" -ForegroundColor DarkGray }
    if ($r.Code -eq 0) { return }
    throw ("{0} が終了コード {1} で失敗しました。" -f $Exe, $r.Code)
}

# ---------------------------------------------------------------- 実行の窓口
function Invoke-Step([string]$Description, [scriptblock]$Body) {
    if ($DryRun) { Write-Host "    (DryRun) $Description" -ForegroundColor DarkGray; return }
    Write-Host "    > $Description" -ForegroundColor DarkGray
    & $Body | Out-Host
}

# 外部コマンドを実行し、終了コードを結果に変換する
function Invoke-Native([string]$Exe, [string[]]$ArgList) {
    $global:LASTEXITCODE = 0
    & $Exe @ArgList | Out-Host
    $code = $LASTEXITCODE
    if ($code -eq 0) { return }
    if ($code -eq 3010) { Write-Host '    (完了。反映には再起動が必要)' -ForegroundColor Yellow; return }
    if ($code -eq -2146498554) { Stop-Reboot '保留中の操作があります (0x800f0806)。再起動してから再実行してください。' }
    throw ("{0} が終了コード 0x{1:X8} で失敗しました。" -f $Exe, $code)
}

# ---------------------------------------------------------------- 消してよい場所かの確認
# ここにあるフォルダそのものと、その親は決して消さない。
$KeepRoots = @($UserHome, $LocalApp, $RoamApp, "$UserHome\AppData\LocalLow", "$UserHome\AppData", "$LocalApp\Programs", "$LocalApp\Packages",
    $env:ProgramData, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:SystemRoot, "$env:SystemRoot\System32", "$env:SystemRoot\Logs", "$UserHome\Downloads") +
    @('Desktop', 'MyDocuments', 'MyPictures', 'MyVideos', 'MyMusic' | ForEach-Object { [Environment]::GetFolderPath($_) }) | Where-Object { $_ }
# この中は、どれも直接は消さない。
$NoTouch = @("$env:SystemRoot\WinSxS", "$env:SystemRoot\Installer", "$env:SystemRoot\System32", "$env:ProgramData\Package Cache", "$LocalApp\Programs")

function Test-SafePath([string]$Path) {
    if ($Path -match '[*?]' -or $Path -notmatch '^[A-Za-z]:\\') { return $false }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($full -notmatch '^[A-Za-z]:\\[^\\]+\\[^\\]') { return $false }      # ドライブ直下のフォルダは対象にしない
    $o = [StringComparison]::OrdinalIgnoreCase
    foreach ($k in $KeepRoots) { if ("$($k.TrimEnd('\'))\".StartsWith("$full\", $o)) { return $false } }
    foreach ($k in $NoTouch)   { if ("$full\".StartsWith("$k\", $o)) { return $false } }
    return $true
}

# 渡した項目 (ファイルかフォルダ) を並行して消す。消せなかったものは使用中として記録する。
function Remove-Items([string[]]$Paths, [string]$Label) {
    $job = New-CdcJob $true; $refused = 0
    foreach ($p in $Paths) { if (Test-SafePath $p) { [void]$job.Add($p, '') } else { $refused++; Write-Host "    対象外のため触りません: $p" -ForegroundColor DarkYellow } }
    if (-not $job.Items.Count) { return }
    $size = New-CdcJob $false; foreach ($i in $job.Items) { [void]$size.Add($i.Path, '') }
    Invoke-CdcJob $size '測定中'
    if ($DryRun) { Write-Host ("    (DryRun) {0}: {1} 項目、{2}" -f $Label, $job.Items.Count, (Format-Size $size.Bytes)) -ForegroundColor DarkGray; return }
    Write-Host "    > $Label" -ForegroundColor DarkGray
    Invoke-CdcJob $job '削除中' $size.Bytes
    foreach ($f in $job.Failed) { Add-LockFile $f }
    if ($job.FailedCount) { Write-Host ("    使用中などで消せなかったもの: {0:N0} (最後にまとめて表示します)" -f $job.FailedCount) -ForegroundColor DarkYellow }
}

# フォルダの $Depth 段目にある項目
function Get-Kids([string]$Path, [int]$Depth = 1, [string]$Filter = '*', [string[]]$Exclude = @()) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    foreach ($it in @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)) {
        if ($Exclude -contains $it.Name) { continue }
        # リンクの先には入らない。途中の段にあるファイルは、それ自体を 1 項目とする
        if ($Depth -gt 1 -and $it.PSIsContainer -and -not ($it.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Get-Kids $it.FullName ($Depth - 1) $Filter }
        elseif ($it.Name -like $Filter) { $it.FullName }
    }
}
# $Days 日より古いものだけ。フォルダは、中にあるいちばん新しいファイルの日時で判断する。
function Select-Old([string[]]$Paths, [int]$Days) {
    $Paths = @($Paths | Where-Object { $_ }); if (-not $Paths.Count) { return }
    $job = New-CdcJob $false; foreach ($p in $Paths) { [void]$job.Add($p, '') }
    Invoke-CdcJob $job '測定中'
    $limit = [DateTime]::UtcNow.AddDays(-$Days).ToFileTimeUtc()
    $job.Items | Where-Object { $_.Newest -gt 0 -and $_.Newest -lt $limit } | ForEach-Object Path
}

# フォルダの「中身」を消す。
function Clear-Folder([string]$Path, [int]$OlderThanDays = 0, [string]$Filter = '*', [string[]]$Exclude = @(), [int]$Depth = 1) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $label = "中身を削除: $Path"
    if ($Filter -ne '*') { $label += " ($Filter)" }
    if ($OlderThanDays) { $label += " ($OlderThanDays 日より古いもの)" }
    $items = @(Get-Kids $Path $Depth $Filter $Exclude)
    if ($OlderThanDays) { $items = @(Select-Old $items $OlderThanDays) }
    if (-not $items.Count) { Write-Host "    (対象なし) $Path" -ForegroundColor DarkGray; return }
    Remove-Items $items $label
}
function Remove-Paths([string[]]$Paths) {
    foreach ($p in $Paths) { if ($p -and (Test-Path -LiteralPath $p)) { Remove-Items @($p) "削除: $p" } }
}

# 一覧から番号で選ばせる。Items は Label / Size / Id を持つ。選ばれたものを返す。
function Read-Pick($Items, [string]$Prompt) {
    $Items = @($Items | Sort-Object Size -Descending); if (-not $Items.Count) { return @() }
    $max = ($Items | Measure-Object Size -Maximum).Maximum
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ('    {0,3}  {1}  {2,9}  {3}' -f ($i + 1), (Get-Bar $Items[$i].Size $max 10), $(if ($Items[$i].Size -ge 0) { Format-Size $Items[$i].Size } else { '不明' }), $Items[$i].Label)
    }
    if ($DryRun) { Write-Host '    (DryRun) 実行時は、この中から選んだものだけを消します。' -ForegroundColor DarkGray; return @() }
    $ans = (Read-Host "    $Prompt (例: 1,3-5 / a = 全部 / Enter = 消さない)").Trim()
    if (-not $ans) { return @() }
    if ($ans -eq 'a') { return $Items }
    $set = New-Object 'System.Collections.Generic.SortedSet[int]'
    foreach ($tok in ($ans -split '[,\s]+' | Where-Object { $_ })) {
        if ($tok -match '^(\d{1,4})(?:-(\d{1,4}))?$') {
            $a = [int]$Matches[1]; $b = if ($Matches[2]) { [int]$Matches[2] } else { $a }
            if ($a -ge 1 -and $a -le $b -and $b -le $Items.Count) { $a..$b | ForEach-Object { [void]$set.Add($_) }; continue }
        }
        Write-Host "    一覧にない番号です: $tok。何も消しません。" -ForegroundColor Yellow; return @()
    }
    return @($set | ForEach-Object { $Items[$_ - 1] })
}

# 起動中なら、そのプロセスを「原因」として記録してタスクを止める
function Assert-NotRunning([string[]]$ProcessNames, [string]$Label) {
    if ($DryRun) { return }
    $running = @(Get-Process -Name $ProcessNames -ErrorAction SilentlyContinue)
    if ($running.Count) {
        Add-LockPids ([int[]]($running | ForEach-Object Id))
        Stop-Locked "$Label が起動中です。"
    }
}

# ---------------------------------------------------------------- WSL と Docker の仮想ディスク
function Get-WslDistros {
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    if (-not (Test-Path $key)) { return @() }
    Get-ChildItem $key | ForEach-Object {
        $base = ([string]$_.GetValue('BasePath')) -replace '^\\\\\?\\', ''
        $file = [string]$_.GetValue('VhdFileName'); if (-not $file) { $file = 'ext4.vhdx' }
        if ($base) {
            [pscustomobject]@{
                Name  = [string]$_.GetValue('DistributionName')
                Base  = $base
                Vhd   = Join-Path $base $file
                Drive = $base.Substring(0, 1).ToUpper()
            }
        }
    } | Where-Object { Test-Path -LiteralPath $_.Vhd }
}

function Get-DockerDataVhd {
    $cands = @("$LocalApp\Docker\wsl\disk\docker_data.vhdx", "$LocalApp\Docker\wsl\data\ext4.vhdx")
    $dd = Get-WslDistros | Where-Object Name -eq 'docker-desktop' | Select-Object -First 1
    if ($dd) { $cands += Join-Path (Split-Path $dd.Base -Parent) 'disk\docker_data.vhdx' }
    $cands | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}
function Get-DockerDrive { $v = Get-DockerDataVhd; if ($v) { return $v.Substring(0, 1).ToUpper() }; return 'C' }

# 圧縮対象の仮想ディスク (選んだドライブ上のもの)
function Get-CompactTargets {
    $list = @(Get-WslDistros | Where-Object { $_.Name -ne 'docker-desktop' } | ForEach-Object { $_.Vhd })
    $dv = Get-DockerDataVhd
    if ($dv) { $list += $dv }
    @($list | Where-Object { $Drives -contains $_.Substring(0, 1).ToUpper() })
}

# wsl.exe がこのオプションを持つか (--manage --compact は 2.9.8 以降)
$script:WslHelp = $null
function Test-WslOption([string]$Option) {
    if ($null -eq $script:WslHelp) { $script:WslHelp = (Start-Quiet 'wsl.exe' @('--help')).Out -join "`n" }
    return $script:WslHelp.Contains($Option)
}
function Get-VhdSize([string]$Path) { try { (Get-Item -LiteralPath $Path).Length } catch { 0 } }

# 圧縮中に見せるファイルのサイズ
$script:WatchVhd = ''
$WatchSize = { '現在 ' + (Format-Size (Get-VhdSize $script:WatchVhd)) }

# 管理者権限での圧縮。Hyper-V があれば Optimize-VHD、なければ diskpart。
function Compress-Vhd([string]$Vhd) {
    $script:WatchVhd = $Vhd
    try {
        if (Test-Cmd Optimize-VHD) {
            Invoke-Quiet 'powershell.exe' @('-NoProfile', '-NonInteractive', '-Command', "`$ErrorActionPreference='Stop'; Optimize-VHD -Path '$($Vhd -replace "'", "''")' -Mode Full") $WatchSize
        } else {
            $dp = Join-Path $env:TEMP 'cdc_compact.txt'
            [IO.File]::WriteAllLines($dp, [string[]]@("select vdisk file=`"$Vhd`"", 'attach vdisk readonly', 'compact vdisk', 'detach vdisk'), [Text.Encoding]::Default)
            try { Invoke-Quiet 'diskpart.exe' @('/s', $dp) $WatchSize } finally { Remove-Item -LiteralPath $dp -Force -ErrorAction SilentlyContinue }
        }
    } catch { Add-LockFile $Vhd; throw }
}
function Show-Shrink([string]$Name, [double]$Before, [string]$Vhd) {
    $after = Get-VhdSize $Vhd; $cut = $Before - $after
    $color = if ($cut -ge 1GB) { 'Green' } else { 'Yellow' }
    Write-Host ("    {0}: {1} → {2} (-{3})" -f $Name, (Format-Size $Before), (Format-Size $after), (Format-Size ([Math]::Max($cut, 0)))) -ForegroundColor $color
    if ($cut -lt 1GB) { Write-Host '    ほとんど縮みませんでした。終了コードは成功でも、空きは増えていません。' -ForegroundColor Yellow }
}

function Compress-Distro($d) {
    $native = Test-WslOption '--compact'
    if ($DryRun) {
        if ($native) { Write-Host "    (DryRun) wsl --manage $($d.Name) --compact  (今は $(Format-Size (Get-VhdSize $d.Vhd)))" -ForegroundColor DarkGray }
        else { Write-Host "    (DryRun) $($d.Name): fstrim → wsl --shutdown → Optimize-VHD か diskpart  (今は $(Format-Size (Get-VhdSize $d.Vhd)))" -ForegroundColor DarkGray }
        return
    }
    $before = Get-VhdSize $d.Vhd
    $used = [string](Get-NativeLines 'wsl.exe' @('-d', $d.Name, '-u', 'root', '--', 'df', '-B1', '--output=used', '/') | Select-Object -Last 1)
    if ($used -match '^\s*(\d+)\s*$') {
        $gap = $before - [double]$Matches[1]
        Write-Host ("    {0}: ファイル {1}、中の使用量 {2}。戻る目安は {3}" -f $d.Name, (Format-Size $before), (Format-Size ([double]$Matches[1])), (Format-Size ([Math]::Max($gap, 0))))
        if ($gap -lt 2GB) { Write-Host '    差が 2 GB 未満なので圧縮しません (SSD への書き込みを増やさないため)。' -ForegroundColor DarkGray; return }
    }
    $done = $false
    if ($native) {
        $script:WatchVhd = $d.Vhd
        try { Invoke-Quiet 'wsl.exe' @('--manage', $d.Name, '--compact') $WatchSize; $done = $true }
        catch { Write-Host "    $($_.Exception.Message) 従来の方法を試します。" -ForegroundColor Yellow }
    }
    if (-not $done) {
        if (-not $IsAdmin) { throw 'この方法での圧縮には管理者権限が必要です。管理者で起動し直してください。' }
        Invoke-Quiet 'wsl.exe' @('-d', $d.Name, '-u', 'root', '--', 'fstrim', '-v', '/')
        Invoke-Quiet 'wsl.exe' @('--shutdown'); Start-Sleep -Seconds 5
        Compress-Vhd $d.Vhd
    }
    Show-Shrink $d.Name $before $d.Vhd
}

function Compress-DockerDisk([string]$Vhd) {
    if ($DryRun) { Write-Host "    (DryRun) Docker Desktop を終了 → $Vhd を圧縮  (今は $(Format-Size (Get-VhdSize $Vhd)))" -ForegroundColor DarkGray; return }
    if (-not $IsAdmin) { Write-Host '    Docker のディスクの圧縮には管理者権限が必要なので、飛ばします。' -ForegroundColor DarkYellow; return }
    $names = 'Docker Desktop', 'com.docker.backend'
    if (@(Get-Process -Name $names -ErrorAction SilentlyContinue).Count) {
        $a = Read-Host '    Docker Desktop が起動中です。終了して Docker のディスクも圧縮しますか？ (実行中のコンテナは止まります) [y/N]'
        if ($a -notmatch '^(y|yes)$') { Write-Host '    Docker のディスクは飛ばします。' -ForegroundColor DarkGray; return }
        # 中で消した分を先に解放する。Docker の内部の場所なので、失敗しても先へ進む
        $r = Start-Quiet 'wsl.exe' @('-d', 'docker-desktop', '-u', 'root', '--', 'fstrim', '-v', '/mnt/docker-desktop-disk') 'fstrim'
        if ($r.Code -eq 0) { $r.Out | ForEach-Object { Write-Host "      $_" -ForegroundColor DarkGray } }
        else { Write-Host '    Docker のディスクの fstrim はできませんでした。圧縮で戻る量が少ないかもしれません。' -ForegroundColor DarkYellow }
        [void](Start-Quiet 'docker' @('desktop', 'stop') 'Docker Desktop を終了中')
        for ($i = 0; $i -lt 30 -and @(Get-Process -Name $names -ErrorAction SilentlyContinue).Count; $i++) { Start-Sleep -Seconds 2 }
        Assert-NotRunning $names 'Docker Desktop'
    }
    $before = Get-VhdSize $Vhd
    Invoke-Quiet 'wsl.exe' @('--shutdown'); Start-Sleep -Seconds 5
    Compress-Vhd $Vhd
    Show-Shrink 'Docker' $before $Vhd
}

# ---------------------------------------------------------------- Docker の中身
function Assert-DockerUp { if ((Start-Quiet 'docker' @('info', '--format', '{{.ID}}') 'docker info').Code -ne 0) { throw 'Docker に接続できません。Docker Desktop を起動してからやり直してください。' } }
function ConvertFrom-SiSize([string]$s) {      # docker は 1000 単位で表示する
    if ($s -notmatch '^\s*([\d.]+)\s*([kMGT]?)B') { return 0 }
    $m = @{ '' = 1; 'k' = 1e3; 'M' = 1e6; 'G' = 1e9; 'T' = 1e12 }[$Matches[2]]
    return [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) * $m
}
function Get-DockerStopped {
    Get-NativeLines 'docker' @('ps', '-a', '--size', '--filter', 'status=exited', '--filter', 'status=created', '--filter', 'status=dead', '--format', '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.Size}}') | ForEach-Object {
        $f = $_ -split '\|'
        if ($f.Count -ge 5) { [pscustomobject]@{ Id = $f[0]; Size = (ConvertFrom-SiSize $f[4]); Label = "$($f[1])  ($($f[2])、$($f[3]))" } }
    }
}
function Get-DockerUnusedImages {
    $used = @{}
    $ids = @(Get-NativeLines 'docker' @('ps', '-aq'))
    if ($ids.Count) { Get-NativeLines 'docker' (@('inspect', '--format', '{{.Image}}') + $ids) | ForEach-Object { $used[$_] = 1 } }
    Get-NativeLines 'docker' @('image', 'ls', '--no-trunc', '--format', '{{.ID}}|{{.Repository}}:{{.Tag}}|{{.Size}}|{{.CreatedSince}}') | ForEach-Object {
        $f = $_ -split '\|'
        if ($f.Count -ge 4 -and -not $used.ContainsKey($f[0])) {
            $id = if ($f[1] -like '*<none>*') { $f[0] } else { $f[1] }
            [pscustomobject]@{ Id = $id; Size = (ConvertFrom-SiSize $f[2]); Label = "$id  ($($f[3]))" }
        }
    }
}
function Get-DockerUnusedVolumes {
    $size = @{}
    $j = (Get-NativeLines 'docker' @('system', 'df', '-v', '--format', '{{json .Volumes}}')) -join ''
    try { foreach ($v in ($j | ConvertFrom-Json)) { $size[[string]$v.Name] = ConvertFrom-SiSize ([string]$v.Size) } } catch { }
    Get-NativeLines 'docker' @('volume', 'ls', '-q', '--filter', 'dangling=true') | ForEach-Object {
        [pscustomobject]@{ Id = $_; Size = $(if ($size.ContainsKey($_)) { $size[$_] } else { -1 }); Label = $_ }
    }
}

# ---------------------------------------------------------------- Orca
# Orca はタスクごとに git の worktree を作る。既定の場所と、設定ファイルに書かれた場所を見る。
function Get-OrcaRoots {
    $roots = @()
    if ($OrcaRoot) { $roots += $OrcaRoot } else {
        $roots += "$UserHome\orca\workspaces"
        foreach ($f in @(Get-ChildItem "$RoamApp\orca" -Filter 'orca-data.json' -Recurse -Depth 3 -File -ErrorAction SilentlyContinue)) {
            try {
                foreach ($m in [regex]::Matches([IO.File]::ReadAllText($f.FullName), '"workspaceDir"\s*:\s*("(?:[^"\\]|\\.)*")')) { $roots += [string]($m.Groups[1].Value | ConvertFrom-Json) }
            } catch { }
        }
    }
    $roots | Where-Object { $_ -and $_ -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $_) } | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') } | Select-Object -Unique
}
function Get-OrcaWorktrees {
    foreach ($r in Get-OrcaRoots) {
        foreach ($a in @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue)) {
            # worktree の .git はフォルダではなくファイル
            if (Test-Path -LiteralPath "$($a.FullName)\.git" -PathType Leaf) { $a.FullName; continue }
            foreach ($b in @(Get-ChildItem -LiteralPath $a.FullName -Directory -ErrorAction SilentlyContinue)) {
                if (Test-Path -LiteralPath "$($b.FullName)\.git" -PathType Leaf) { $b.FullName }
            }
        }
    }
}
# Orca が消そうとして名前を変え、消しきれずに残ったもの
function Get-OrcaTrash {
    foreach ($r in Get-OrcaRoots) {
        foreach ($d in @($r) + @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName)) {
            Get-ChildItem -LiteralPath $d -Directory -Force -Filter '.orca-trash-*' -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '^\.orca-trash-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' } | ForEach-Object FullName
            Get-ChildItem -LiteralPath "$d\.orca-worktree-trash" -Directory -Force -Filter 'wt-*' -ErrorAction SilentlyContinue | ForEach-Object FullName
        }
    }
}
function Invoke-GitLines([string]$Dir, [string[]]$GitArgs) { Start-Quiet 'git' (@('--no-optional-locks', '-C', $Dir) + $GitArgs) }

# 圧縮で止まる WSL
function Show-RunningWsl {
    $r = @(Get-NativeLines 'wsl.exe' @('--list', '--running', '--quiet'))
    if ($r.Count) { Write-Host "    実行中の WSL: $($r -join '、')。圧縮すると止まり、保存していない作業は失われます。" -ForegroundColor Yellow }
}

# worktree ごとの状態。Keep に理由があるものは選べない。
function Get-OrcaState {
    $cmds = @(); try { $cmds = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine } | ForEach-Object { $_.CommandLine }) } catch { }
    $all = @(Get-OrcaWorktrees); $n = 0
    $size = New-CdcJob $false; foreach ($w in $all) { [void]$size.Add($w, $w) }
    if ($all.Count) { Invoke-CdcJob $size '測定中' }
    foreach ($w in $all) {
        $n++; Write-Live 'git の状態を確認中' "$n/$($all.Count)" $w ([int](100 * $n / $all.Count))
        $it = $size.Items | Where-Object Tag -eq $w | Select-Object -First 1
        $keep = ''; $note = @()
        $common = Invoke-GitLines $w @('rev-parse', '--path-format=absolute', '--git-common-dir')
        $st = Invoke-GitLines $w @('status', '--porcelain', '--ignored')
        $head = Invoke-GitLines $w @('symbolic-ref', '-q', '--short', 'HEAD')
        $ahead = Invoke-GitLines $w @('rev-list', '--count', 'HEAD', '--not', '--remotes')
        $branch = if ($head.Code -eq 0) { [string]($head.Out | Select-Object -First 1) } else { '' }
        $unpushed = if ($ahead.Code -eq 0 -and "$($ahead.Out)" -match '^\d+$') { [int]"$($ahead.Out)" } else { -1 }
        $changed = @($st.Out | Where-Object { $_ -notlike '!!*' }).Count; $ignored = @($st.Out | Where-Object { $_ -like '!!*' }).Count
        $age = ([DateTime]::UtcNow - [DateTime]::FromFileTimeUtc($it.Newest)).TotalDays
        if ($common.Code -ne 0 -or $st.Code -ne 0 -or $unpushed -lt 0) { $keep = 'git の状態を確認できない' }
        elseif ($changed) { $keep = "未コミットの変更 $changed 件" }
        elseif (-not $branch -and $unpushed) { $keep = 'どのブランチにもないコミットがある' }
        elseif ([CdcNative]::IsBusy($w) -or @($cmds | Where-Object { $_.IndexOf($w, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count) { $keep = '使用中' }
        elseif ($age -lt 1) { $keep = '24 時間以内に更新' }
        $note += "最終更新 $([int][Math]::Floor($age)) 日前"
        if ($unpushed -gt 0) { $note += "未 push のコミット $unpushed 件はブランチ $branch に残る" }
        if ($ignored) { $note += "git 管理外のファイル $ignored 件は消える" }
        $main = if ($common.Code -eq 0) { [string]($common.Out | Select-Object -First 1) -replace '[\\/]\.git[\\/]?$', '' } else { '' }
        [pscustomobject]@{ Id = $w; Main = $main; Size = $it.Bytes; Keep = $keep
            Label = "$(Split-Path (Split-Path $w -Parent) -Leaf)\$(Split-Path $w -Leaf)  ($($note -join '、'))" }
    }
    Clear-Live
}
function Remove-OrcaWorktrees {
    if (-not (Get-Exe 'git')) { throw 'git が見つからないため、状態を確認できません。' }
    $state = @(Get-OrcaState)
    $kept = @($state | Where-Object Keep)
    if ($kept.Count) {
        Write-Host '    残すもの (選べません):'
        foreach ($k in $kept) { Write-Host "      $($k.Id)  ($($k.Keep))" -ForegroundColor DarkGray }
    }
    $free = @($state | Where-Object { -not $_.Keep })
    if (-not $free.Count) { Stop-Skip '消せる worktree はありません。' }
    $pick = @(Read-Pick $free 'どの worktree を消しますか？')
    if (-not $pick.Count) { if ($DryRun) { return }; Stop-Skip '' }
    # Orca が動いていれば Orca に任せる。Orca の一覧からも消え、使っていた端末も閉じる
    $cli = "$LocalApp\Programs\orca\resources\bin\orca.cmd"
    $viaOrca = (Test-Path -LiteralPath $cli) -and @(Get-Process -Name 'Orca' -ErrorAction SilentlyContinue).Count -gt 0
    $bad = 0
    foreach ($p in $pick) {
        try {
            # どちらも --force なし。直前に変更が入っていれば、git や Orca が断る
            if ($viaOrca) { Invoke-Quiet $cli @('worktree', 'rm', '--worktree', "path:$($p.Id)") }
            else { Invoke-Quiet 'git' @('-c', 'core.longpaths=true', '-C', $p.Main, 'worktree', 'remove', '--', $p.Id) }
        } catch { $bad++; Write-Host "    消せませんでした: $($p.Id)" -ForegroundColor Yellow }
    }
    if ($bad) { throw "$bad 件の worktree を消せませんでした。" }
}

# ---------------------------------------------------------------- アプリのキャッシュの場所
# Electron / Chromium 系アプリの再生成されるキャッシュフォルダ
function Get-ChromiumCacheDirs([string]$Root) {
    if (-not (Test-Path -LiteralPath $Root)) { return @() }
    $names = 'Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache', 'GrShaderCache', 'ShaderCache',
             'Service Worker\CacheStorage', 'CachedData', 'CachedExtensionVSIXs'     # 最後の 2 つは VS Code 系
    foreach ($n in $names) { $p = Join-Path $Root $n; if (Test-Path -LiteralPath $p) { $p } }
}

function Get-BrowserProfiles {
    $roots = "$LocalApp\Vivaldi\User Data", "$LocalApp\Google\Chrome\User Data", "$LocalApp\Microsoft\Edge\User Data", "$LocalApp\BraveSoftware\Brave-Browser\User Data"
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        Get-ChildItem -LiteralPath $r -Directory -Force | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' } |
            ForEach-Object { $_.FullName }
    }
}

function Get-ElectronAppRoots {
    foreach ($n in 'Code', 'Cursor', 'discord', 'obsidian', 'Slack', 'Claude', 'GitHub Desktop', 'Zoom', 'orca') { $p = "$RoamApp\$n"; if (Test-Path -LiteralPath $p) { $p } }
    # ストア版の Slack と Teams
    Get-ChildItem "$LocalApp\Packages" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Name -like '*.Slack_*') { "$($_.FullName)\LocalCache\Roaming\Slack" }
        if ($_.Name -like 'MSTeams_*') {
            Get-ChildItem "$($_.FullName)\LocalCache\Microsoft\MSTeams\EBWebView" -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq 'Default' -or $_.Name -like '*Profile*' } | ForEach-Object FullName
        }
    } | Where-Object { Test-Path -LiteralPath $_ }
}

# electron-builder 製アプリが残す更新用インストーラー (Orca や Notion など)
function Get-UpdaterDirs {
    Get-ChildItem $LocalApp -Directory -Filter '*-updater' -ErrorAction SilentlyContinue |
        Where-Object { (Test-Path -LiteralPath "$($_.FullName)\pending") -or (Test-Path -LiteralPath "$($_.FullName)\installer.exe") } | ForEach-Object FullName
}

# HoYoverse のゲームなどの内蔵ブラウザーのキャッシュ (<ゲーム>_Data\webCaches)
function Get-GameWebCaches {
    $skip = 'Windows', 'Users', 'ProgramData', '$Recycle.Bin', 'System Volume Information', 'Recovery'
    foreach ($l in $Drives) {
        foreach ($a in @(Get-ChildItem "${l}:\" -Directory -ErrorAction SilentlyContinue | Where-Object { $skip -notcontains $_.Name })) {
            foreach ($b in @($a) + @(Get-ChildItem -LiteralPath $a.FullName -Directory -ErrorAction SilentlyContinue)) {
                Get-ChildItem -LiteralPath $b.FullName -Directory -Filter '*_Data' -ErrorAction SilentlyContinue |
                    ForEach-Object { "$($_.FullName)\webCaches" } | Where-Object { Test-Path -LiteralPath $_ }
            }
        }
    }
}

# 新しいメジャー版があるのに残っている古い版のフォルダ (例: DxO PhotoLab 9 と 10)
function Get-OldDxoDirs {
    $root = "$LocalApp\DxO"
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    $groups = Get-ChildItem -LiteralPath $root -Directory | Where-Object { $_.Name -match '^(.*\D)\s*(\d+)$' } |
        ForEach-Object { [pscustomobject]@{ Base = $Matches[1].Trim(); Ver = [int]$Matches[2]; Path = $_.FullName } } |
        Group-Object Base
    foreach ($g in $groups) {
        if ($g.Count -lt 2) { continue }
        $max = ($g.Group | Measure-Object Ver -Maximum).Maximum
        $g.Group | Where-Object { $_.Ver -lt $max } | ForEach-Object { $_.Path }
    }
}
function Get-OldBlenderDirs {
    $v = @(Get-ChildItem "$RoamApp\Blender Foundation\Blender" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+\.\d+$' } | Sort-Object { [version]$_.Name })
    if ($v.Count -gt 1) { $v[0..($v.Count - 2)] | ForEach-Object FullName }
}
function Get-HfHub { if ($env:HF_HUB_CACHE) { $env:HF_HUB_CACHE } elseif ($env:HF_HOME) { "$env:HF_HOME\hub" } else { "$UserHome\.cache\huggingface\hub" } }
function Get-SwapDirs { Get-ChildItem $env:TEMP -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'swap.vhdx') } | ForEach-Object FullName }
function Get-IkFolder { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'IK Multimedia\IK Product Manager' }

# ごみ箱の中身のうち大きいもの
function Show-RecycleTop([string]$Letter) {
    try {
        $sh = New-Object -ComObject Shell.Application
        $items = @($sh.Namespace(10).Items() | Where-Object { $_.Path -like "${Letter}:*" } | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Size = [double]$_.Size } })
        if (-not $items.Count) { return }
        Write-Host "    中身 $($items.Count) 項目のうち大きいもの (フォルダのサイズは出ません):"
        $items | Sort-Object Size -Descending | Select-Object -First 8 | ForEach-Object { Write-Host ('      {0,9}  {1}' -f (Format-Size $_.Size), $_.Name) -ForegroundColor DarkGray }
    } catch { }
}

function Read-YesNo([string]$Prompt, [bool]$AllowAll = $false) {
    $opts = if ($AllowAll) { '[y]はい / [N]いいえ / [a]このレベルを全部 / [q]中断' } else { '[y]はい / [N]いいえ / [q]中断' }
    $ans = Read-Host "  $Prompt  $opts"
    switch -Regex ($ans) {
        '^(y|yes)$' { return 'y' }
        '^a$'       { if ($AllowAll) { return 'a' } else { return 'n' } }
        '^q$'       { return 'q' }
        default     { return 'n' }
    }
}

# ---------------------------------------------------------------- 状態ファイル (再開用)
function Read-State {
    if (-not (Test-Path -LiteralPath $StateFile)) { return $null }
    try { $j = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
    $tasks = @{}
    foreach ($p in $j.Tasks.PSObject.Properties) { $tasks[$p.Name] = [string]$p.Value }
    return @{ Started = [string]$j.Started; Level = [int]$j.Level; Drives = @($j.Drives); Tasks = $tasks }
}
function Save-State {
    if ($DryRun) { return }
    New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
    $script:State | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $StateFile -Encoding UTF8
}
function Set-TaskStatus([string]$id, [string]$status) {
    if ($DryRun) { return }
    $script:State.Tasks[$id] = $status
    Save-State
}

# ================================================================ タスク定義
# Drive  : 対象ドライブ (省略時 C)。配列も可。
# Size   : 見積もりに使うパス
# When   : 対象が存在するか (false なら一覧に出さない)
# Days   : Size が返す項目のうち、この日数より古いものだけを見積もる
# NoTotal: 見積もりは現在のサイズで、減る量ではない
# Pick   : 中で 1 件ずつ選ばせるので、先に y/N を聞かない
# NoAuto : 「このレベルを全部」でも必ず聞く。Preview は聞く前に見せるもの
# Last   : ほかの掃除が終わったあとに行う
function Invoke-Uv([string[]]$UvArgs) {
    $env:UV_LOCK_TIMEOUT = '60'     # 既定では、ほかの uv が終わるまで 5 分待つ
    try { Invoke-Quiet 'uv' $UvArgs }
    catch { Assert-NotRunning @('uv', 'uvx') 'uv'; throw }
}

function New-TaskList {
    $script:PnpmStore = ''; $pnpmDrive = 'C'
    if ($Level -ne 1 -and (Test-Cmd pnpm)) {
        $s = [string](Get-NativeLines 'pnpm' @('store', 'path') | Select-Object -Last 1)
        if ($s -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $s)) { $script:PnpmStore = $s; $pnpmDrive = $s.Substring(0, 1).ToUpper() }
    }
    $script:OrcaTrees = @(Get-OrcaWorktrees)
    $list = @(
    # ------------------------------ Level 1
    @{ Id = 'user-temp'; Level = 1; Admin = $false
       Name = 'ユーザーの一時ファイル (2 日より古いもの)'
       Note = '%TEMP%。中のファイルが 1 つでも 2 日以内に更新されたフォルダは残します。'
       Days = 2
       Size = { Get-Kids $env:TEMP 1 '*' (@('claude') + @(Get-SwapDirs | Split-Path -Leaf)) }
       Action = { Clear-Folder $env:TEMP 2 '*' (@('claude') + @(Get-SwapDirs | Split-Path -Leaf)) } }

    @{ Id = 'claude-temp'; Level = 1; Admin = $false; When = { Test-Path "$env:TEMP\claude" }
       Name = 'Claude Code の一時フォルダ (3 日より古いセッション)'
       Note = '%TEMP%\claude。セッションごとに判断し、最近動いたものは残します。'
       Days = 3
       Size = { Get-Kids "$env:TEMP\claude" 2 }
       Action = { Clear-Folder "$env:TEMP\claude" 3 '*' @() 2 } }

    @{ Id = 'wsl-swap'; Level = 1; Admin = $false; When = { @(Get-SwapDirs).Count -gt 0 }
       Name = 'WSL の古い swap.vhdx (%TEMP%\<GUID>\swap.vhdx)'
       Note = 'WSL 起動のたびに作られ、残ったもの。実行中の WSL が使っている 1 つは使用中として残ります。'
       Size = { Get-SwapDirs }
       Action = { Remove-Paths @(Get-SwapDirs) } }

    @{ Id = 'win-temp'; Level = 1; Admin = $true
       Name = 'Windows の一時ファイル (2 日より古いもの)'
       Note = 'C:\Windows\Temp'
       Days = 2
       Size = { Get-Kids 'C:\Windows\Temp' }
       Action = { Clear-Folder 'C:\Windows\Temp' 2 } }

    @{ Id = 'win-logs'; Level = 1; Admin = $true
       Name = 'Windows の古いログ (CBS / DISM、7 日より古いもの)'
       Note = 'C:\Windows\Logs\CBS と DISM の .log / .cab'
       Days = 7
       Size = { Get-Kids 'C:\Windows\Logs\CBS' 1 '*.log'; Get-Kids 'C:\Windows\Logs\CBS' 1 '*.cab'; Get-Kids 'C:\Windows\Logs\DISM' 1 '*.log' }
       Action = {
           Clear-Folder 'C:\Windows\Logs\CBS' 7 '*.log'
           Clear-Folder 'C:\Windows\Logs\CBS' 7 '*.cab'
           Clear-Folder 'C:\Windows\Logs\DISM' 7 '*.log' } }

    @{ Id = 'd3dscache'; Level = 1; Admin = $false
       Name = 'DirectX シェーダーキャッシュ (D3DSCache)'
       Note = '再生成されます。'
       Size = { "$LocalApp\D3DSCache" }
       Action = { Clear-Folder "$LocalApp\D3DSCache" } }

    @{ Id = 'crashdumps'; Level = 1; Admin = $false
       Name = 'アプリのクラッシュダンプ'
       Note = '%LOCALAPPDATA%\CrashDumps'
       Size = { "$LocalApp\CrashDumps" }
       Action = { Clear-Folder "$LocalApp\CrashDumps" } }

    @{ Id = 'wer'; Level = 1; Admin = $true
       Name = 'Windows エラー報告のアーカイブ'
       Note = 'C:\ProgramData\Microsoft\Windows\WER の ReportArchive と ReportQueue'
       Size = { 'C:\ProgramData\Microsoft\Windows\WER\ReportArchive', 'C:\ProgramData\Microsoft\Windows\WER\ReportQueue' }
       Action = {
           Clear-Folder 'C:\ProgramData\Microsoft\Windows\WER\ReportArchive'
           Clear-Folder 'C:\ProgramData\Microsoft\Windows\WER\ReportQueue' } }

    @{ Id = 'browser-cache'; Level = 1; Admin = $false; When = { @(Get-BrowserProfiles).Count -gt 0 }
       Name = 'ブラウザーのキャッシュ (Vivaldi / Chrome / Edge / Brave)'
       Note = '履歴、Cookie、ログインは消しません。起動中のブラウザーのファイルは使用中として残ります。'
       Size = { Get-BrowserProfiles | ForEach-Object { Get-ChromiumCacheDirs $_ } }
       Action = { foreach ($p in Get-BrowserProfiles) { foreach ($d in Get-ChromiumCacheDirs $p) { Clear-Folder $d } } } }

    @{ Id = 'steam-html'; Level = 1; Admin = $false; When = { Test-Path "$LocalApp\Steam\htmlcache" }
       Name = 'Steam のブラウザーキャッシュ (htmlcache)'
       Note = 'Steam を閉じてから。'
       Size = { "$LocalApp\Steam\htmlcache" }
       Action = { Assert-NotRunning 'steam', 'steamwebhelper' 'Steam'; Clear-Folder "$LocalApp\Steam\htmlcache" } }

    @{ Id = 'pip'; Level = 1; Admin = $false; When = { Test-Cmd pip }
       Name = 'pip キャッシュ'
       Note = 'pip cache purge'
       Size = { "$LocalApp\pip\cache" }
       Action = { Invoke-Quiet 'pip' @('cache', 'purge') } }

    @{ Id = 'npm'; Level = 1; Admin = $false; When = { Test-Cmd npm }
       Name = 'npm キャッシュ'
       Note = 'npm cache clean --force と、npx が一度だけ取得したパッケージ (_npx)。'
       Size = { "$LocalApp\npm-cache" }
       Action = { Invoke-Quiet 'npm' @('cache', 'clean', '--force'); Remove-Paths "$LocalApp\npm-cache\_npx" } }

    @{ Id = 'uv-prune'; Level = 1; Admin = $false; When = { $Level -eq 1 -and (Test-Cmd uv) }
       Name = 'uv キャッシュの未使用分'
       Note = 'uv cache prune。レベル 2 以上では、全体を消す項目が代わりに出ます。'
       Size = { "$LocalApp\uv\cache" }; NoTotal = $true
       Action = { Invoke-Uv @('cache', 'prune') } }

    @{ Id = 'updaters'; Level = 1; Admin = $false; When = { @(Get-UpdaterDirs).Count -gt 0 }
       Name = 'アプリの更新用インストーラー (*-updater: Orca、Notion など)'
       Note = '適用済みの更新の残り。次の更新で差分ではなく全体をダウンロードすることがあります。'
       Size = { Get-UpdaterDirs }
       Action = { foreach ($d in Get-UpdaterDirs) { Clear-Folder $d } } }

    @{ Id = 'orca-trash'; Level = 1; Admin = $false; When = { @(Get-OrcaTrash).Count -gt 0 }
       Name = 'Orca が消し残した worktree (.orca-trash-*)'
       Note = 'Orca で削除済みの worktree の残り。使用中のファイルがあって消しきれなかったものです。'
       Size = { Get-OrcaTrash }
       Action = { Remove-Paths @(Get-OrcaTrash) } }

    # ------------------------------ Level 2
    @{ Id = 'nvidia-shader'; Level = 2; Admin = $false
       Name = 'NVIDIA シェーダーキャッシュ (DXCache / GLCache)'
       Note = 'ゲームの初回起動でシェーダーを作り直します。再発防止には NVIDIA コントロールパネルで上限を 10 GB 程度に。'
       Size = { "$LocalApp\NVIDIA\DXCache", "$LocalApp\NVIDIA\GLCache", "$UserHome\AppData\LocalLow\NVIDIA\PerDriverVersion\DXCache" }
       Action = {
           Clear-Folder "$LocalApp\NVIDIA\DXCache"
           Clear-Folder "$LocalApp\NVIDIA\GLCache"
           Clear-Folder "$UserHome\AppData\LocalLow\NVIDIA\PerDriverVersion\DXCache" } }

    @{ Id = 'notion-cache'; Level = 2; Admin = $false; When = { Test-Path "$RoamApp\Notion\Partitions" }
       Name = 'Notion のキャッシュ (Service Worker / Cache / Code Cache)'
       Note = 'ページ本体やログイン情報 (IndexedDB、Local Storage) は残します。Notion を閉じてから。'
       Size = { Get-ChildItem "$RoamApp\Notion\Partitions" -Directory | ForEach-Object { Get-ChromiumCacheDirs $_.FullName } }
       Action = {
           Assert-NotRunning 'Notion' 'Notion'
           foreach ($p in Get-ChildItem "$RoamApp\Notion\Partitions" -Directory) { foreach ($d in Get-ChromiumCacheDirs $p.FullName) { Clear-Folder $d } } } }

    @{ Id = 'electron-cache'; Level = 2; Admin = $false; When = { @(Get-ElectronAppRoots).Count -gt 0 }
       Name = 'アプリのキャッシュ (VS Code / Cursor / Teams / Slack / Orca / Claude など)'
       Note = '設定、履歴、ログイン、拡張機能は残します。起動中のアプリのファイルは使用中として残ります。'
       Size = { Get-ElectronAppRoots | ForEach-Object { Get-ChromiumCacheDirs $_ } }
       Action = { foreach ($r in Get-ElectronAppRoots) { foreach ($d in Get-ChromiumCacheDirs $r) { Clear-Folder $d } } } }

    @{ Id = 'dxo-models'; Level = 2; Admin = $false; When = { @(Get-ChildItem "$LocalApp\DxO" -Directory -Filter CompiledModelsCache -Recurse -Depth 1 -ErrorAction SilentlyContinue).Count -gt 0 }
       Name = 'DxO の AI モデルのコンパイル済みキャッシュ (CompiledModelsCache)'
       Note = '次回の AI 機能の初回使用時に再コンパイルされ、少し待たされます。DxO を閉じてから。'
       Size = { Get-ChildItem "$LocalApp\DxO" -Directory -Filter CompiledModelsCache -Recurse -Depth 1 | ForEach-Object FullName }
       Action = {
           Assert-NotRunning 'DxO*', 'PhotoLab*' 'DxO'
           foreach ($d in Get-ChildItem "$LocalApp\DxO" -Directory -Filter CompiledModelsCache -Recurse -Depth 1) { Clear-Folder $d.FullName } } }

    @{ Id = 'thumbcache'; Level = 2; Admin = $false
       Name = 'エクスプローラーのサムネイルとアイコンのキャッシュ'
       Note = 'エクスプローラーが使用中のものは残ります。原因一覧からエクスプローラーを再起動して再試行できます。'
       Size = { Get-ChildItem "$LocalApp\Microsoft\Windows\Explorer" -File -Force -ErrorAction SilentlyContinue | Where-Object Name -match '^(thumbcache|iconcache)_' | ForEach-Object FullName }
       Action = {
           Clear-Folder "$LocalApp\Microsoft\Windows\Explorer" 0 'thumbcache_*'
           Clear-Folder "$LocalApp\Microsoft\Windows\Explorer" 0 'iconcache_*' } }

    @{ Id = 'uv-clean'; Level = 2; Admin = $false; When = { Test-Cmd uv }
       Name = 'uv キャッシュ全体'
       Note = 'uv cache clean。次回のインストールで再ダウンロードします。ほかの uv が動いていると失敗します。'
       Size = { "$LocalApp\uv\cache" }
       Action = { Invoke-Uv @('cache', 'clean') } }

    @{ Id = 'pnpm'; Level = 2; Admin = $false; NoTotal = $true; Drive = $pnpmDrive; When = { [bool]$script:PnpmStore }
       Name = 'pnpm ストアの未使用分'
       Note = 'pnpm store prune。どのプロジェクトも使っていないパッケージだけを消します。'
       Size = { $script:PnpmStore }
       Action = { Invoke-Quiet 'pnpm' @('store', 'prune') } }

    @{ Id = 'puppeteer'; Level = 2; Admin = $false; When = { Test-Path "$UserHome\.cache\puppeteer" }
       Name = 'Puppeteer が取得したブラウザー'
       Note = '次に使うプロジェクトで npx puppeteer browsers install が必要になることがあります。'
       Size = { "$UserHome\.cache\puppeteer" }
       Action = { Clear-Folder "$UserHome\.cache\puppeteer" } }

    @{ Id = 'nvidia-ota'; Level = 2; Admin = $true; When = { Test-Path "$env:ProgramData\NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts" }
       Name = 'NVIDIA App がダウンロードした更新ファイル (ota-artifacts)'
       Note = 'ドライバーなどの更新中でないときに。必要になれば NVIDIA App が再ダウンロードする想定です (公式の記述は未確認)。'
       Size = { "$env:ProgramData\NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts" }
       Action = { Clear-Folder "$env:ProgramData\NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts" } }

    @{ Id = 'game-web'; Level = 2; Admin = $false; Drive = $Drives; When = { @(Get-GameWebCaches).Count -gt 0 }
       Name = 'ゲームの内蔵ブラウザーのキャッシュ (原神、スターレイル、ゼンゼロなどの webCaches)'
       Note = 'ゲーム本体とセーブには触れません。ガチャ履歴の URL を取り出すツールは、ゲーム内で履歴を開き直すまで使えません。'
       Size = { Get-GameWebCaches }
       Action = {
           foreach ($c in Get-GameWebCaches) {
               $exe = (Split-Path (Split-Path $c -Parent) -Leaf) -replace '_Data$', ''
               Assert-NotRunning $exe $exe
               Clear-Folder $c
           } } }

    @{ Id = 'google-crx'; Level = 2; Admin = $true; When = { Test-Path "${env:ProgramFiles(x86)}\Google\GoogleUpdater\crx_cache" }
       Name = 'Google Updater のダウンロード済みファイル (crx_cache)'
       Note = '次の更新で差分ではなく全体をダウンロードします。'
       Size = { "${env:ProgramFiles(x86)}\Google\GoogleUpdater\crx_cache" }
       Action = { Clear-Folder "${env:ProgramFiles(x86)}\Google\GoogleUpdater\crx_cache" } }

    @{ Id = 'docker-build'; Level = 2; Admin = $false; Drive = (Get-DockerDrive); When = { Test-Cmd docker }
       Name = 'Docker のビルドキャッシュとタグのないイメージ'
       Note = 'コンテナ、タグ付きイメージ、ボリュームは残します。仮想ディスクは圧縮するまで縮みません。'
       Size = { $null }
       Action = {
           if (-not $DryRun) { Assert-DockerUp }
           Invoke-Quiet 'docker' @('buildx', 'prune', '-af')
           Invoke-Quiet 'docker' @('image', 'prune', '-f') } }

    @{ Id = 'nuget'; Level = 2; Admin = $false; When = { Test-Cmd dotnet }
       Name = 'NuGet のローカルキャッシュ'
       Note = 'dotnet nuget locals all --clear。次回のビルドで再ダウンロード。'
       Size = { "$UserHome\.nuget\packages", "$LocalApp\NuGet" }
       Action = { Invoke-Quiet 'dotnet' @('nuget', 'locals', 'all', '--clear') } }

    @{ Id = 'hf-prune'; Level = 2; Admin = $false; NoTotal = $true; When = { Test-Cmd hf }
       Name = 'Hugging Face キャッシュの不要リビジョン'
       Note = 'hf cache prune (参照されていないリビジョンと中断ファイルだけ)'
       Size = { "$UserHome\.cache\huggingface" }
       Action = { Invoke-Quiet 'hf' @('cache', 'prune', '--yes') } }

    @{ Id = 'squirrel'; Level = 2; Admin = $false
       Name = 'SquirrelTemp (Electron アプリの更新用一時ファイル)'
       Note = 'アプリの更新中でなければ不要。'
       Size = { "$LocalApp\SquirrelTemp" }
       Action = { Clear-Folder "$LocalApp\SquirrelTemp" } }

    @{ Id = 'wu-download'; Level = 2; Admin = $true
       Name = 'Windows Update のダウンロード済みファイル'
       Note = 'wuauserv と bits を止めて SoftwareDistribution\Download を空にし、再開します。'
       Size = { 'C:\Windows\SoftwareDistribution\Download' }
       Action = {
           if (Test-RebootPending) { Stop-Reboot '更新の再起動待ちです。再起動してから実行します。' }
           Invoke-Step 'Stop-Service wuauserv, bits' { Stop-Service wuauserv, bits -Force -ErrorAction SilentlyContinue }
           try { Clear-Folder 'C:\Windows\SoftwareDistribution\Download' }
           finally { Invoke-Step 'Start-Service wuauserv, bits' { Start-Service wuauserv, bits -ErrorAction SilentlyContinue } } } }

    @{ Id = 'delivery-opt'; Level = 2; Admin = $true; When = { Test-Cmd Delete-DeliveryOptimizationCache }
       Name = '配信の最適化キャッシュ'
       Note = 'Delete-DeliveryOptimizationCache'
       Size = { 'C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache' }
       Action = { Invoke-Step 'Delete-DeliveryOptimizationCache -Force' { Delete-DeliveryOptimizationCache -Force } } }

    @{ Id = 'dism-cleanup'; Level = 2; Admin = $true; NeedsNoReboot = $true
       Name = 'コンポーネントストア (WinSxS) のクリーンアップ'
       Note = 'DISM /StartComponentCleanup。Microsoft 推奨の方法。再起動待ちの更新があると失敗するので、そのときは再起動後に再開します。'
       Size = { $null }
       Action = { Invoke-Step 'Dism /Online /Cleanup-Image /StartComponentCleanup' {
           Invoke-Native 'Dism.exe' @('/Online', '/Cleanup-Image', '/StartComponentCleanup') } } }

    # ------------------------------ Level 3
    @{ Id = 'dism-resetbase'; Level = 3; Admin = $true; NeedsNoReboot = $true
       Name = 'WinSxS の ResetBase'
       Note = '置き換え済みの全コンポーネントを削除。今ある更新プログラムはアンインストールできなくなります。'
       Size = { $null }
       Action = { Invoke-Step 'Dism /Online /Cleanup-Image /StartComponentCleanup /ResetBase' {
           Invoke-Native 'Dism.exe' @('/Online', '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase') } } }

    @{ Id = 'vhd-compact'; Level = 3; Last = $true; NoTotal = $true; Drive = @('C', 'D', 'E', 'F', 'G', 'H')
       Admin = $(@(Get-WslDistros).Count -gt 0 -and -not (Test-WslOption '--compact'))
       When = { @(Get-CompactTargets).Count -gt 0 }
       Name = 'WSL と Docker の仮想ディスクを圧縮 (ほかの掃除のあとに実行)'
       Note = 'WSL を停止します。作業を保存してから。中のブロックを移動するので SSD への書き込みが発生します。先に WSL 内を掃除しておくと 1 回で済みます。'
       Size = { Get-CompactTargets }
       Preview = { Show-RunningWsl }
       Action = {
           $errs = @()
           foreach ($d in Get-WslDistros | Where-Object { $_.Name -ne 'docker-desktop' -and $Drives -contains $_.Drive }) {
               try { Compress-Distro $d } catch { $errs += $_.Exception.Message; Write-Host "    $($_.Exception.Message)" -ForegroundColor Yellow }
           }
           $dv = Get-DockerDataVhd
           if ($dv -and $Drives -contains $dv.Substring(0, 1).ToUpper()) { Compress-DockerDisk $dv }
           if ($errs.Count) { throw ($errs -join ' / ') } } }

    @{ Id = 'orca-worktrees'; Level = 3; Admin = $false; Pick = $true; NoTotal = $true; Drive = @($script:OrcaTrees | ForEach-Object { $_.Substring(0, 1).ToUpper() })
       When = { $script:OrcaTrees.Count -gt 0 }
       Name = 'Orca の終わった worktree'
       Note = '未コミットの変更があるもの、使用中のもの、24 時間以内に更新したものは選べません。ブランチとコミットは残ります。'
       Size = { $script:OrcaTrees }
       Action = { Remove-OrcaWorktrees } }

    @{ Id = 'docker-containers'; Level = 3; Admin = $false; Pick = $true; Drive = (Get-DockerDrive); When = { Test-Cmd docker }
       Name = 'Docker の停止中のコンテナ'
       Note = 'ボリュームの外に書いたデータはコンテナと一緒に消えます。ボリュームは残ります。'
       Size = { $null }
       Action = {
           Assert-DockerUp
           $p = @(Read-Pick @(Get-DockerStopped) 'どのコンテナを消しますか？')
           if ($p.Count) { Invoke-Quiet 'docker' (@('rm') + @($p | ForEach-Object Id)) } elseif (-not $DryRun) { Stop-Skip '' } } }

    @{ Id = 'docker-images'; Level = 3; Admin = $false; Pick = $true; Drive = (Get-DockerDrive); When = { Test-Cmd docker }
       Name = 'Docker の使っていないイメージ'
       Note = '停止中のものも含め、どのコンテナも使っていないイメージ。必要になれば再取得か再ビルドします。'
       Size = { $null }
       Action = {
           Assert-DockerUp
           $p = @(Read-Pick @(Get-DockerUnusedImages) 'どのイメージを消しますか？')
           if ($p.Count) { Invoke-Quiet 'docker' (@('image', 'rm') + @($p | ForEach-Object Id)) } elseif (-not $DryRun) { Stop-Skip '' } } }

    @{ Id = 'blender-old'; Level = 3; Admin = $false; Pick = $true; When = { @(Get-OldBlenderDirs).Count -gt 0 }
       Name = 'Blender の旧バージョンの設定とアドオン'
       Note = '最新版のフォルダは出ません。旧版で入れたアドオンや設定も消えます。旧版をまだ使うなら選ばないでください。'
       Size = { Get-OldBlenderDirs }
       Action = {
           $p = @(Read-Pick @(Get-OldBlenderDirs | ForEach-Object { [pscustomobject]@{ Id = $_; Size = (Get-PathSize $_); Label = $_ } }) 'どれを消しますか？')
           if ($p.Count) { Assert-NotRunning 'blender' 'Blender'; Remove-Paths @($p | ForEach-Object Id) } elseif (-not $DryRun) { Stop-Skip '' } } }

    @{ Id = 'dxo-old'; Level = 3; Admin = $false; When = { @(Get-OldDxoDirs).Count -gt 0 }
       Name = 'DxO の旧バージョンのデータ (新しい版があるもの)'
       Note = '例: PhotoLab 10 があるときの PhotoLab 9 のフォルダ。旧版をまだ使うなら実行しない。'
       Size = { Get-OldDxoDirs }
       Action = { Assert-NotRunning 'DxO*', 'PhotoLab*' 'DxO'; Remove-Paths @(Get-OldDxoDirs) } }

    @{ Id = 'ik-installers'; Level = 3; Admin = $false; Drive = (Get-IkFolder).Substring(0, 1).ToUpper()
       When = { Test-Path (Get-IkFolder) }
       Name = 'IK Product Manager がダウンロードしたインストーラー (zip)'
       Note = 'インストール済みなら不要。再インストール時はもう一度ダウンロードされます。'
       Size = { Get-ChildItem (Get-IkFolder) -Recurse -File -Filter *.zip | ForEach-Object FullName }
       Action = { Remove-Paths @(Get-ChildItem (Get-IkFolder) -Recurse -File -Filter *.zip | ForEach-Object FullName) } }

    @{ Id = 'pagefile-fixed'; Level = 3; Admin = $true; NoTotal = $true
       Name = 'C のページファイルを固定サイズにする'
       Note = 'システム管理 → 固定サイズ。再起動後に反映。4 GB 未満にはしません。'
       Size = { 'C:\pagefile.sys' }
       Action = {
           $u = Get-CimInstance Win32_PageFileUsage | Where-Object Name -like 'C:*'
           if ($u) { Write-Host ("    現在: 割り当て {0} MB / 使用 {1} MB / ピーク {2} MB" -f $u.AllocatedBaseSize, $u.CurrentUsage, $u.PeakUsage) }
           $in = if ($DryRun) { '' } else { Read-Host '    固定サイズ (GB) を入力 [既定 16]' }
           $gb = 16; if ($in -match '^\d+$') { $gb = [int]$in }
           if ($gb -lt 4) { throw '4 GB 未満は設定しません (クラッシュダンプとコミット上限の保護のため)。' }
           $mb = $gb * 1024
           Invoke-Step "C:\pagefile.sys を $mb MB 固定に設定" {
               $cs = Get-CimInstance Win32_ComputerSystem
               if ($cs.AutomaticManagedPagefile) { Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $false } }
               $pf = Get-CimInstance Win32_PageFileSetting | Where-Object Name -like 'C:*'
               if (-not $pf) { $pf = New-CimInstance -ClassName Win32_PageFileSetting -Property @{ Name = 'C:\pagefile.sys' } }
               Set-CimInstance -InputObject $pf -Property @{ InitialSize = [uint32]$mb; MaximumSize = [uint32]$mb }
               Write-Host '    再起動後に反映されます。' -ForegroundColor Yellow
           } } }

    # ------------------------------ Level 4
    @{ Id = 'hf-all'; Level = 4; Admin = $false; Confirm = 'DELETE'; Drive = (Get-HfHub).Substring(0, 1).ToUpper()
       Name = 'Hugging Face のハブキャッシュを全削除'
       Note = 'ダウンロード済みモデルをすべて消します。次回使うときに再ダウンロード。'
       Size = { Get-HfHub }
       Action = { Clear-Folder (Get-HfHub) } }

    @{ Id = 'omnivoice'; Level = 4; Admin = $false; Confirm = 'DELETE'; When = { Test-Path "$LocalApp\OmniVoice\hf_cache" }
       Name = 'OmniVoice のモデルキャッシュ (hf_cache)'
       Note = 'OmniVoice を次に使うときにモデルを再ダウンロードします。'
       Size = { "$LocalApp\OmniVoice\hf_cache" }
       Action = { Assert-NotRunning 'OmniVoice*' 'OmniVoice'; Clear-Folder "$LocalApp\OmniVoice\hf_cache" } }

    @{ Id = 'claude-vm'; Level = 4; Admin = $false; Confirm = 'DELETE'; When = { Test-Path "$RoamApp\Claude\vm_bundles" }
       Name = 'Claude デスクトップの vm_bundles'
       Note = 'VM 機能を使うと再ダウンロードされる想定 (公式の記述は未確認)。Claude を完全に終了してから実行します。'
       Size = { "$RoamApp\Claude\vm_bundles" }
       Action = { Assert-NotRunning 'Claude' 'Claude デスクトップ'; Clear-Folder "$RoamApp\Claude\vm_bundles" } }

    @{ Id = 'docker-volumes'; Level = 4; Admin = $false; Pick = $true; Drive = (Get-DockerDrive); When = { Test-Cmd docker }
       Name = 'Docker の使っていないボリューム'
       Note = 'データベースなどの中身そのものです。消すと元に戻せません。'
       Size = { $null }
       Action = {
           Assert-DockerUp
           $p = @(Read-Pick @(Get-DockerUnusedVolumes) 'どのボリュームを消しますか？')
           if (-not $p.Count) { if ($DryRun) { return }; Stop-Skip '' }
           if ((Read-Host '    元に戻せません。消すなら DELETE と入力') -cne 'DELETE') { Stop-Skip '' }
           Invoke-Quiet 'docker' (@('volume', 'rm') + @($p | ForEach-Object Id)) } }

    @{ Id = 'wsl-move'; Level = 4; Admin = $false; Confirm = '<distro>'; NoTotal = $true
       When = { @(Get-WslDistros | Where-Object { $_.Drive -eq 'C' -and $_.Name -ne 'docker-desktop' }).Count -gt 0 }
       Name = 'WSL ディストリビューションを D へ移す'
       Note = 'wsl --manage --move (ない場合は export → 検証 → unregister → import-in-place)。移動先に vhdx と同じ程度の空きが必要。'
       Size = { Get-WslDistros | Where-Object { $_.Drive -eq 'C' -and $_.Name -ne 'docker-desktop' } | ForEach-Object Vhd }
       Action = {
           $d = @(Get-WslDistros | Where-Object { $_.Drive -eq 'C' -and $_.Name -ne 'docker-desktop' })
           Write-Host ('    対象候補: ' + (($d | ForEach-Object { "$($_.Name) ($(Format-Size (Get-PathSize $_.Vhd)))" }) -join ', '))
           if ($DryRun) { Write-Host '    (DryRun) 名前と移動先を聞いてから移します。' -ForegroundColor DarkGray; return }
           $name = Read-Host '    移すディストリビューション名'
           $t = $d | Where-Object Name -eq $name
           if (-not $t) { throw "C 上のディストリビューション '$name' が見つかりません。" }
           $destRoot = Read-Host '    移動先フォルダ [既定 D:\WSL]'
           if (-not $destRoot) { $destRoot = 'D:\WSL' }
           $dest = Join-Path $destRoot $t.Name
           $vhd  = Join-Path $dest 'ext4.vhdx'
           if (Test-Path -LiteralPath $vhd) { throw "$vhd が既にあります。前回の書き出しなら、確認してから wsl --import-in-place で登録してください。" }
           $need = (Get-Item -LiteralPath $t.Vhd).Length
           $free = Get-Free ($dest.Substring(0, 1))
           if ($free -lt $need * 1.1) { throw "移動先の空き ($(Format-Size $free)) が足りません。必要: $(Format-Size $need)" }
           $confirm = Read-Host "    最終確認: $dest へ移します。続けるならディストリビューション名 '$($t.Name)' を入力"
           if ($confirm -cne $t.Name) { throw '中止しました。' }
           if (Test-WslOption '--move') {
               Invoke-Quiet 'wsl.exe' @('--shutdown')
               Invoke-Quiet 'wsl.exe' @('--manage', $t.Name, '--move', $dest)
               return
           }
           Invoke-Step "wsl --shutdown / export to $vhd" {
               New-Item -ItemType Directory -Force -Path $dest | Out-Null
               Invoke-Native 'wsl.exe' @('--shutdown')
               Invoke-Native 'wsl.exe' @('--export', $t.Name, $vhd, '--vhd')
               $exported = (Get-Item -LiteralPath $vhd).Length
               if ($exported -lt 1GB) { throw "書き出したファイルが小さすぎます ($(Format-Size $exported))。元のディストリビューションには触れていません。" }
           }
           Invoke-Step "wsl --unregister $($t.Name) → wsl --import-in-place" {
               Invoke-Native 'wsl.exe' @('--unregister', $t.Name)
               try { Invoke-Native 'wsl.exe' @('--import-in-place', $t.Name, $vhd) }
               catch { throw "import に失敗しました。書き出しは $vhd に残っています。wsl --import-in-place $($t.Name) `"$vhd`" で再試行してください。" }
               Write-Host '    既定ユーザーが root になった場合は /etc/wsl.conf の [user] default=<名前> を設定してください。' -ForegroundColor Yellow
           } } }

    @{ Id = 'pagefile-to-d'; Level = 4; Admin = $true; Confirm = 'PAGEFILE'; NoTotal = $true; When = { Test-Path 'D:\' }
       Name = 'ページファイルの本体を D へ移す (C は 4 GB 固定)'
       Note = 'D をシステム管理、C を 4 GB 固定にします。再起動後に反映。'
       Size = { 'C:\pagefile.sys' }
       Action = {
           Invoke-Step 'C: 4096 MB 固定 + D: システム管理' {
               $cs = Get-CimInstance Win32_ComputerSystem
               if ($cs.AutomaticManagedPagefile) { Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $false } }
               $c = Get-CimInstance Win32_PageFileSetting | Where-Object Name -like 'C:*'
               if (-not $c) { $c = New-CimInstance -ClassName Win32_PageFileSetting -Property @{ Name = 'C:\pagefile.sys' } }
               Set-CimInstance -InputObject $c -Property @{ InitialSize = [uint32]4096; MaximumSize = [uint32]4096 }
               $dpf = Get-CimInstance Win32_PageFileSetting | Where-Object Name -like 'D:*'
               if (-not $dpf) { $dpf = New-CimInstance -ClassName Win32_PageFileSetting -Property @{ Name = 'D:\pagefile.sys' } }
               Set-CimInstance -InputObject $dpf -Property @{ InitialSize = [uint32]0; MaximumSize = [uint32]0 }
               Write-Host '    再起動後に反映されます。' -ForegroundColor Yellow
           } } }
    )

    # ドライブごとのごみ箱 (レベル 2。必ず確認する)
    foreach ($l in $Drives) {
        $list += @{ Id = "recycle-$l"; Level = 2; Admin = $false; Drive = $l; NoAuto = $true
            Name = "$l ドライブのごみ箱を空にする"
            Note = '完全削除です。中身を確認してから。'
            Size = [scriptblock]::Create("'${l}:\`$Recycle.Bin'")
            Preview = [scriptblock]::Create("Show-RecycleTop '$l'")
            Action = [scriptblock]::Create("Invoke-Step 'Clear-RecycleBin -DriveLetter $l' { Clear-RecycleBin -DriveLetter $l -Force -ErrorAction SilentlyContinue }") }
    }
    # レベル順に並べる (同じレベル内は定義順)。仮想ディスクの圧縮は、中身を減らしたあとに回す
    $i = 0
    $list | ForEach-Object { $_['Order'] = $i++; $_ } | Sort-Object { $_.ContainsKey('Last') }, { $_.Level }, { $_.Order }
}

function Test-TaskDrive($t) {
    $d = if ($t.ContainsKey('Drive')) { @($t.Drive) } else { @('C') }
    foreach ($x in $d) { if ($Drives -contains $x) { return $true } }
    return $false
}

# ================================================================ 1 タスクの実行
function Invoke-Task($t) {
    $script:CurrentTaskId = $t.Id
    [void]$script:Locks.Remove($t.Id)
    if ($t.Admin -and -not $IsAdmin) { return [pscustomobject]@{ Status = 'admin'; Message = '管理者権限がないためスキップ'; Gain = 0 } }
    if ($t.ContainsKey('NeedsNoReboot') -and -not $DryRun -and (Test-RebootPending)) {
        return [pscustomobject]@{ Status = 'reboot'; Message = '再起動待ちの更新があります。再起動してから再開してください。'; Gain = 0 }
    }
    $free0 = Get-FreeTotal
    # 空き容量は D: の圧縮などでも変わるので、選んだドライブ全体の差で測る
    try { & $t.Action | Out-Host }
    catch {
        $m = $_.Exception.Message
        if ($m -like 'REBOOT|*') { return [pscustomobject]@{ Status = 'reboot'; Message = $m.Substring(7); Gain = 0 } }
        if ($m -like 'LOCKED|*') { return [pscustomobject]@{ Status = 'locked'; Message = $m.Substring(7); Gain = 0 } }
        if ($m -like 'SKIP|*') { return [pscustomobject]@{ Status = 'skipped'; Message = $m.Substring(5); Gain = 0 } }
        if ($script:Locks.ContainsKey($t.Id) -and $script:Locks[$t.Id].Files.Count) {
            return [pscustomobject]@{ Status = 'locked'; Message = $m; Gain = 0 }
        }
        return [pscustomobject]@{ Status = 'failed'; Message = $m; Gain = 0 }
    }
    if ($DryRun) { return [pscustomobject]@{ Status = 'dryrun'; Message = ''; Gain = 0 } }
    $gain = [Math]::Max((Get-FreeTotal) - $free0, 0)
    if ($script:Locks.ContainsKey($t.Id) -and ($script:Locks[$t.Id].Files.Count -or $script:Locks[$t.Id].Pids.Count)) {
        return [pscustomobject]@{ Status = 'locked'; Message = "一部が使用中"; Gain = $gain }
    }
    return [pscustomobject]@{ Status = 'done'; Message = ''; Gain = $gain }
}

function Show-TaskResult($t, $r) {
    $color = switch ($r.Status) { 'done' { 'Green' } 'dryrun' { 'Green' } 'locked' { 'DarkYellow' } 'reboot' { 'Yellow' } 'admin' { 'DarkYellow' } default { 'Red' } }
    if ($r.Status -eq 'skipped') { $color = 'DarkGray' }
    $gain = if ($r.Gain -gt 0) { "+$(Format-Size $r.Gain) " } else { '' }
    Write-Host ("    {0} {1}{2}" -f $StatusLabel[$r.Status], $gain, $r.Message) -ForegroundColor $color
}

# ================================================================ 使用中プロセスの報告と再試行
$ProtectedNames = 'System', 'Idle', 'Registry', 'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'svchost',
    'fontdrvhost', 'dwm', 'MsMpEng', 'SecurityHealthService', 'audiodg', 'spoolsv', 'sihost', 'ctfmon', 'avp', 'avpui',
    'Memory Compression', 'conhost', 'OpenConsole', 'WindowsTerminal'
$WslNames = 'vmmem', 'vmmemWSL', 'vmwp', 'vmcompute', 'wslservice', 'wslhost', 'wslrelay', 'wsl'

function Get-AncestorPids {
    $ids = @(); $cur = $PID
    for ($i = 0; $i -lt 10 -and $cur; $i++) {
        $ids += $cur
        $p = Get-CimInstance Win32_Process -Filter "ProcessId=$cur" -ErrorAction SilentlyContinue
        if (-not $p) { break }
        $cur = [int]$p.ParentProcessId
    }
    return $ids
}

function Get-LockReport($TaskById) {
    $rows = @{}
    foreach ($id in @($script:Locks.Keys)) {
        $b = $script:Locks[$id]
        $pids = @($b.Pids)
        if ($b.Files.Count) { $pids += Get-LockingPids ([string[]]$b.Files) }
        $pids = @($pids | Select-Object -Unique)
        $sample = if ($b.Files.Count) { $b.Files[0] } else { '' }
        if (-not $pids.Count -and $b.Files.Count) { $pids = @(0) }
        foreach ($p in $pids) {
            if (-not $rows.ContainsKey($p)) {
                $proc = if ($p) { Get-Process -Id $p -ErrorAction SilentlyContinue } else { $null }
                $rows[$p] = [pscustomobject]@{
                    Pid = $p
                    Name = if ($proc) { $proc.ProcessName } elseif ($p) { '(終了済み)' } else { '(不明: 権限不足か既に解放)' }
                    Path = if ($proc) { try { $proc.Path } catch { '' } } else { '' }
                    Tasks = New-Object System.Collections.Generic.List[string]
                    Files = 0
                    Sample = $sample
                    Action = ''
                }
            }
            $row = $rows[$p]
            if (-not $row.Tasks.Contains($TaskById[$id].Name)) { $row.Tasks.Add($TaskById[$id].Name) }
            $row.Files += $b.Files.Count
        }
    }
    $ancestors = Get-AncestorPids
    foreach ($r in $rows.Values) {
        $r.Action = if ($r.Pid -eq 0 -or $r.Name -eq '(終了済み)') { '---' }
                    elseif ($ancestors -contains $r.Pid -or $ProtectedNames -contains $r.Name) { '終了不可 (システム / このシェル)' }
                    elseif ($WslNames -contains $r.Name) { 'wsl --shutdown' }
                    elseif ($r.Name -eq 'explorer') { 'エクスプローラーを再起動' }
                    else { 'プロセスを終了' }
    }
    return @($rows.Values | Sort-Object Name)
}

function Stop-Blockers($rows) {
    $restartExplorer = $false
    $wslDone = $false
    foreach ($r in $rows) {
        switch ($r.Action) {
            'wsl --shutdown' {
                if (-not $wslDone) { Write-Host '    > wsl --shutdown'; wsl.exe --shutdown | Out-Host; $wslDone = $true; Start-Sleep -Seconds 5 }
            }
            'エクスプローラーを再起動' {
                Write-Host "    > explorer を停止 (PID $($r.Pid))"
                Stop-Process -Id $r.Pid -Force -ErrorAction SilentlyContinue; $restartExplorer = $true
            }
            'プロセスを終了' {
                $p = Get-Process -Id $r.Pid -ErrorAction SilentlyContinue
                if (-not $p) { continue }
                Write-Host "    > $($p.ProcessName) (PID $($p.Id)) を終了"
                if ($p.MainWindowHandle -ne 0) { [void]$p.CloseMainWindow(); [void]$p.WaitForExit(8000) }
                if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
            }
        }
    }
    Start-Sleep -Seconds 2
    return $restartExplorer
}

# ================================================================ 大きくて古いファイルの一覧 (表示のみ)
function Show-BigOldFiles([string[]]$Letters, [long]$MinSize = 2GB, [int]$Days = 180) {
    Write-Host ''
    Write-Host ("大きくて古いファイル ({0} 以上、{1} 日以上更新なし) を探しています..." -f (Format-Size $MinSize), $Days) -ForegroundColor DarkGray
    $skip = '$RECYCLE.BIN', 'System Volume Information', 'Windows', 'Program Files', 'Program Files (x86)', 'ProgramData', 'AppData', 'Recovery', '$WinREAgent'
    $job = New-CdcJob $false
    $job.BigMin = $MinSize; $job.BigBefore = [DateTime]::UtcNow.AddDays(-$Days)
    $job.BigSkipExt = [string[]]('.vhdx', '.vdi', '.vmdk', '.pak', '.ucas', '.utoc', '.blk', '.chk')
    foreach ($l in $Letters) {
        $top = if ($l -eq 'C') { $UserHome } else { "${l}:\" }
        Get-ChildItem -LiteralPath $top -Force -ErrorAction SilentlyContinue | Where-Object { $skip -notcontains $_.Name } | ForEach-Object { [void]$job.Add($_.FullName, $l) }
    }
    Invoke-CdcJob $job '検索中'
    $found = @($job.Big | Sort-Object Size -Descending | Select-Object -First 25)
    if (-not $found.Count) { Write-Host '  該当なし'; return }
    foreach ($f in $found) {
        Write-Host ('  {0}  {1,9}  {2:yyyy-MM-dd}  {3}' -f (Get-Bar $f.Size $found[0].Size 10), (Format-Size $f.Size), $f.Time, $f.Path)
    }
    Write-Host '  (表示のみ。ゲーム本体や仮想ディスクの拡張子は除外しています。消すかどうかは手作業で判断してください)' -ForegroundColor DarkGray
}

# ================================================================ 起動
try { Clear-Host } catch {}
Write-Host '==============================================' -ForegroundColor DarkCyan
Write-Host '  ドライブ容量クリーナー' -ForegroundColor White
Write-Host '==============================================' -ForegroundColor DarkCyan
Write-Host ("  管理者: {0}" -f $(if ($IsAdmin) { 'はい' } else { 'いいえ' }))
Write-Host ''

# --- ドライブの状況
$fixed = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.TotalSize } |
    ForEach-Object { [pscustomobject]@{ Letter = $_.Name.Substring(0, 1); Size = [double]$_.TotalSize; Free = [double]$_.AvailableFreeSpace; Label = $_.VolumeLabel } })
foreach ($d in $fixed) {
    $pct = 100 - [int](100 * $d.Free / $d.Size)
    $color = if ($pct -ge 95) { 'Red' } elseif ($pct -ge 85) { 'Yellow' } else { 'Green' }
    Write-Host ("  {0}:  {1}  {2,3}%  空き {3,9} / {4,-9} {5}" -f $d.Letter, (Get-Bar ($d.Size - $d.Free) $d.Size 28), $pct, (Format-Size $d.Free), (Format-Size $d.Size), $d.Label) -ForegroundColor $color
}
Write-Host ''

# --- DryRun するか (-DryRun / -Live を付けたときは聞かない)
if (-not $DryRun -and -not $Live) {
    Write-Host '  実行モード'
    Write-Host '    [1] 実際に実行する'
    Write-Host '    [2] DryRun (何も変更せず、実行する内容だけを表示)'
    $m = Read-Host '  選んでください [既定 1]'
    if ($m -eq '2') { $DryRun = [switch]$true }
    Write-Host ''
}
Write-Host ("  モード: {0}" -f $(if ($DryRun) { 'DryRun (何も変更しません)' } else { '実行' })) -ForegroundColor $(if ($DryRun) { 'Cyan' } else { 'White' })
Write-Host ''

# WSL の中に置いたまま動かすと、WSL を止めたときに自分のファイルが見えなくなる
if ($PSScriptRoot -like '\\wsl*') {
    Write-Host '  WSL の中にあるスクリプトは、圧縮で WSL を止めると続けられません。Windows 側のフォルダにコピーしてから実行してください。' -ForegroundColor Red
    return
}

# --- 管理者で起動し直すか
if (-not $IsAdmin) {
    Write-Host '  管理者権限がないため、[管理] のタスクはスキップされます。' -ForegroundColor DarkYellow
    $r = Read-Host '  管理者として起動し直しますか？ [y/N]'
    if ($r -match '^(y|yes)$') {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$PSCommandPath`"")
        if ($Level -ge 0) { $argList += @('-Level', $Level) }
        if ($Drives) { $argList += @('-Drives', ($Drives -join ',')) }
        if ($DryRun) { $argList += '-DryRun' } else { $argList += '-Live' }
        if ($OrcaRoot) { $argList += @('-OrcaRoot', "`"$OrcaRoot`"") }
        if ($Ascii) { $argList += '-Ascii' }
        Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList $argList
        return
    }
    Write-Host ''
}

# --- 前回の続きがあるか
$resuming = $false
$prev = if ($DryRun) { $null } else { Read-State }
if ($prev) {
    $counts = $prev.Tasks.Values | Group-Object | ForEach-Object { "{0} {1}" -f $StatusLabel[$_.Name], $_.Count }
    Write-Host ("  前回の作業が残っています ({0}、レベル {1}、ドライブ {2})" -f $prev.Started, $prev.Level, ($prev.Drives -join ',')) -ForegroundColor Yellow
    Write-Host ("    {0}" -f ($counts -join ' / '))
    if (Test-RebootPending) { Write-Host '    まだ再起動待ちの更新があります。DISM などは再起動後でないと進みません。' -ForegroundColor DarkYellow }
    $a = Read-Host '  [R] 続きから再開 / [n] 最初からやり直す'
    if ($a -match '^n') {
        Remove-Item -LiteralPath $StateFile -Force
    } else {
        $resuming = $true
        $Level = $prev.Level
        $Drives = $prev.Drives
    }
    Write-Host ''
}

# --- レベルとドライブ
if ($Level -lt 0) {
    foreach ($l in 0..4) { Write-Level $l $LevelInfo[$l].Name }
    $in = Read-Host '  最大レベルを選んでください (0-4) [既定 0]'
    $Level = 0; if ($in -match '^[0-4]$') { $Level = [int]$in }
}
if (-not $Drives) {
    $default = @('C') + @($fixed | Where-Object Letter -eq 'D' | ForEach-Object Letter)
    $in = Read-Host ("  対象ドライブ (例: C,D) [既定 {0}]" -f ($default -join ','))
    $Drives = if ($in) { $in -split '[,\s]+' | Where-Object { $_ } } else { $default }
}
$Drives = @($Drives | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ } | ForEach-Object { $_.Trim().TrimEnd(':').ToUpper() } | Where-Object { $fixed.Letter -contains $_ } | Select-Object -Unique)
if (-not $Drives.Count) { Write-Host '有効なドライブがありません。' -ForegroundColor Red; return }
Write-Host ''
Write-Host ("  設定: モード {0} / 最大レベル {1} ({2}) / ドライブ {3}" -f $(if ($DryRun) { 'DryRun' } else { '実行' }), $Level, $LevelInfo[$Level].Name, ($Drives -join ',')) -ForegroundColor White

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$logFile = Join-Path $LogDir ("{0:yyyyMMdd_HHmmss}_L{1}{2}.log" -f (Get-Date), $Level, $(if ($DryRun) { '_dryrun' } else { '' }))
try { Start-Transcript -LiteralPath $logFile | Out-Null } catch {}

try {
    if (-not $resuming) {
        $script:State = @{ Started = (Get-Date).ToString('yyyy-MM-dd HH:mm'); Level = $Level; Drives = $Drives; Tasks = @{} }
    } else {
        $script:State = $prev
    }
    if (Test-RebootPending) {
        Write-Host '  注意: 再起動待ちの更新があります。DISM 系のタスクは「再起動待ち」として記録し、再起動後の再開で実行します。' -ForegroundColor DarkYellow
    }

    # ---------------------------------------------------------------- 見積もり
    Write-Host ''
    Write-Host '対象を調べています...' -ForegroundColor DarkGray
    $allTasks = @(New-TaskList)
    $taskById = @{}; foreach ($t in $allTasks) { $taskById[$t.Id] = $t }

    # 全項目のファイルをまとめて 1 回で測る
    $job = New-CdcJob $false
    $visible = foreach ($t in $allTasks) {
        if ($Level -ne 0 -and $t.Level -gt $Level) { continue }
        if (-not (Test-TaskDrive $t)) { continue }
        if ($resuming -and $script:State.Tasks.ContainsKey($t.Id) -and $FinalStatus -contains $script:State.Tasks[$t.Id]) { continue }
        if ($t.ContainsKey('When') -and -not (& $t.When)) { continue }
        $paths = @(& $t.Size)
        # Size が { $null } の項目は「測れない」、何も返さない項目は「対象なし」
        $t['Est'] = if ($paths.Count -and -not @($paths | Where-Object { $_ }).Count) { $null } else { 0 }
        foreach ($p in $paths) { if ($p) { [void]$job.Add([string]$p, $t.Id) } }
        $t
    }
    $visible = @($visible)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    if ($job.Items.Count) { Invoke-CdcJob $job '測定中' }
    foreach ($it in $job.Items) {
        $t = $taskById[$it.Tag]
        if ($t.ContainsKey('Days') -and $it.Newest -ge [DateTime]::UtcNow.AddDays(-$t.Days).ToFileTimeUtc()) { continue }
        $t['Est'] += $it.Bytes
    }
    # 1 MB に満たないものは出さない (サイズのわからないものは出す)
    $visible = @($visible | Where-Object { $null -eq $_.Est -or $_.Est -ge 1MB -or $_.ContainsKey('NoTotal') })
    Write-Host ("{0:N0} 件のファイルを {1} で測りました。" -f $job.Files, (Format-Clock $clock.Elapsed)) -ForegroundColor DarkGray

    Write-Host ''
    $max = ($visible | Where-Object { $_.Est } | ForEach-Object { $_.Est } | Measure-Object -Maximum).Maximum
    $nameWidth = [Math]::Max(20, (Get-Cols) - 47); $barWidth = 14
    Write-Host ('{0,-3} {1,-3} {2} {3} {4,11}  {5}' -f 'Lv', 'Dr', '権限', (' ' * $barWidth), '見積もり ', 'タスク')
    Write-Host ('-' * [Math]::Min((Get-Cols) - 1, 110)) -ForegroundColor DarkGray
    $byLevel = @{}
    foreach ($t in $visible) {
        $noTotal = $t.ContainsKey('NoTotal')
        $est = if ($null -eq $t.Est) { '---' } elseif ($noTotal) { '(' + (Format-Size $t.Est) + ')' } else { Format-Size $t.Est }
        if ($t.Est -and -not $noTotal) { $byLevel[$t.Level] = [double]$byLevel[$t.Level] + $t.Est }
        $adm = if ($t.Admin) { '管理' } else { '    ' }
        $drv = if ($t.ContainsKey('Drive')) { (@($t.Drive) | Where-Object { $Drives -contains $_ } | Select-Object -Unique) -join '' } else { 'C' }
        $prevSt = if ($resuming -and $script:State.Tasks.ContainsKey($t.Id)) { "[前回: $($StatusLabel[$script:State.Tasks[$t.Id]])] " } else { '' }
        $bar = if ($null -eq $t.Est) { ' ' * $barWidth } else { Get-Bar $t.Est $max $barWidth }
        # 1 行を 1 回で書く。分けて書くと、ログではそこで改行されてしまう
        Write-Host ('L{0}  {1,-3} {2} {3} {4,11}  {5}' -f $t.Level, $drv, $adm, $bar, $est, (Format-Fit "$prevSt$($t.Name)" $nameWidth)) -ForegroundColor $LevelInfo[$t.Level].Color
    }
    Write-Host ('-' * [Math]::Min((Get-Cols) - 1, 110)) -ForegroundColor DarkGray
    foreach ($l in 1..4) {
        if (-not $byLevel.ContainsKey($l)) { continue }
        Write-Level $l ("{0}  {1,9}" -f (Format-Pad $LevelInfo[$l].Name 18), (Format-Size $byLevel[$l]))
    }
    Write-Host '括弧付きは対象の現在のサイズで、合計には含めていません (減る量は実行するまでわかりません)。' -ForegroundColor DarkGray

    if ($Level -eq 0) {
        $b = Read-Host '大きくて古いファイルの一覧も作りますか？ (時間がかかります) [y/N]'
        if ($b -match '^(y|yes)$') { Show-BigOldFiles $Drives }
        Write-Host ''
        Write-Host 'レベル 0 は調査のみです。何も変更していません。' -ForegroundColor Gray
        return
    }

    foreach ($t in $visible) { if (-not $script:State.Tasks.ContainsKey($t.Id)) { $script:State.Tasks[$t.Id] = 'pending' } }
    Save-State

    # ---------------------------------------------------------------- 実行
    $freeBefore = @{}; foreach ($l in $Drives) { $freeBefore[$l] = Get-Free $l }
    $results = [ordered]@{}
    $autoLevels = @{}
    $quit = $false
    $took = @{}; $index = 0

    foreach ($t in $visible) {
        Write-Host ''
        $index++
        Write-Host ("[{0}/{1}] {2}  [L{3}] {4}" -f $index, $visible.Count, (Get-Bar ($index - 1) $visible.Count 12), $t.Level, $t.Name) -ForegroundColor $LevelInfo[$t.Level].Color
        Write-Host "    $($t.Note)" -ForegroundColor DarkGray
        if ($null -ne $t.Est) { Write-Host "    $(if ($t.ContainsKey('NoTotal')) { '今のサイズ' } else { '見積もり' }): $(Format-Size $t.Est)" -ForegroundColor DarkGray }
        if ($resuming -and $script:State.Tasks.ContainsKey($t.Id) -and $script:State.Tasks[$t.Id] -ne 'pending') {
            Write-Host "    前回: $($StatusLabel[$script:State.Tasks[$t.Id]])" -ForegroundColor DarkYellow
        }

        if ($t.Admin -and -not $IsAdmin) {
            Write-Host '    管理者権限がないためスキップ' -ForegroundColor DarkYellow
            $results[$t.Id] = [pscustomobject]@{ Status = 'admin'; Message = '管理者で再実行すると続きから実行できます'; Gain = 0 }
            Set-TaskStatus $t.Id 'admin'; continue
        }

        # 確認: L1-2 は一括可、L3 は 1 件ずつ、L4 は文字列入力。DryRun では聞かずに全部見せる
        $go = $false
        if ($t.ContainsKey('Preview')) { & $t.Preview }
        if ($DryRun -or $t.ContainsKey('Pick')) {
            $go = $true
        } elseif ($t.ContainsKey('NoAuto')) {
            switch (Read-YesNo '実行しますか？') { 'y' { $go = $true } 'q' { $quit = $true } }
        } elseif ($t.Level -le 2 -and $autoLevels.ContainsKey($t.Level)) {
            $go = $true
        } elseif ($t.Level -le 2) {
            switch (Read-YesNo '実行しますか？' $true) {
                'y' { $go = $true }
                'a' { $go = $true; $autoLevels[$t.Level] = $true }
                'q' { $quit = $true }
            }
        } elseif ($t.Level -eq 3) {
            switch (Read-YesNo '実行しますか？') { 'y' { $go = $true } 'q' { $quit = $true } }
        } else {
            if ($t.Confirm -eq '<distro>') {
                switch (Read-YesNo '手順に進みますか？ (途中でもう一度確認します)') { 'y' { $go = $true } 'q' { $quit = $true } }
            } else {
                $ans = Read-Host "  元に戻せません。実行するなら $($t.Confirm) と入力 (q で中断、それ以外はスキップ)"
                if ($ans -ceq $t.Confirm) { $go = $true } elseif ($ans -eq 'q') { $quit = $true }
            }
        }
        if ($quit) { break }
        if (-not $go) {
            $results[$t.Id] = [pscustomobject]@{ Status = 'skipped'; Message = ''; Gain = 0 }
            Set-TaskStatus $t.Id 'skipped'; continue
        }

        $watch = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-Task $t
        $took[$t.Id] = $watch.Elapsed
        Show-TaskResult $t $r
        $results[$t.Id] = $r
        Set-TaskStatus $t.Id $r.Status
    }

    # ---------------------------------------------------------------- 使用中だったものの報告と再試行
    for ($round = 1; $round -le 3 -and -not $DryRun; $round++) {
        $lockedIds = @($results.Keys | Where-Object { $results[$_].Status -eq 'locked' })
        if (-not $lockedIds.Count) { break }
        $rows = @(Get-LockReport $taskById)
        Write-Host ''
        Write-Host '============ 使用中で止まったもの ============' -ForegroundColor DarkYellow
        $n = 0
        foreach ($row in $rows) {
            $n++
            Write-Host ("  [{0}] {1} (PID {2})  → {3}" -f $n, $row.Name, $row.Pid, $row.Action) -ForegroundColor White
            if ($row.Path) { Write-Host "      $($row.Path)" -ForegroundColor DarkGray }
            Write-Host ("      タスク: {0}" -f ($row.Tasks -join ' / ')) -ForegroundColor DarkGray
            if ($row.Sample) { Write-Host ("      例: {0}" -f $row.Sample) -ForegroundColor DarkGray }
        }
        $killable = @($rows | Where-Object { $_.Action -in 'wsl --shutdown', 'エクスプローラーを再起動', 'プロセスを終了' })
        if (-not $killable.Count) {
            Write-Host '  終了できる原因プロセスがありません。再起動後に再実行すると、続きから再開できます。' -ForegroundColor DarkYellow
            break
        }
        Write-Host '  終了するプロセスの作業内容は保存されないことがあります。保存してから選んでください。' -ForegroundColor Yellow
        $ans = Read-Host '  [a] 終了できるものを全部終了して再試行 / 番号 (例: 1,3) / [N] しない'
        $targets = @()
        if ($ans -eq 'a') { $targets = $killable }
        elseif ($ans -match '^[\d,\s]+$') {
            foreach ($x in ($ans -split '[,\s]+' | Where-Object { $_ })) {
                $i = [int]$x - 1
                if ($i -ge 0 -and $i -lt $rows.Count -and $killable -contains $rows[$i]) { $targets += $rows[$i] }
            }
        }
        if (-not $targets.Count) { break }

        $restartExplorer = Stop-Blockers $targets
        Write-Host ''
        Write-Host "再試行 ($round 回目)" -ForegroundColor Cyan
        foreach ($id in $lockedIds) {
            $t = $taskById[$id]
            Write-Host ''
            Write-Level $t.Level $t.Name
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-Task $t
            $took[$id] = $took[$id] + $watch.Elapsed
            $r.Gain += $results[$id].Gain
            Show-TaskResult $t $r
            $results[$id] = $r
            Set-TaskStatus $id $r.Status
        }
        if ($restartExplorer -and -not (Get-Process explorer -ErrorAction SilentlyContinue)) {
            Write-Host '    > エクスプローラーを起動'; Start-Process explorer.exe
        }
    }

    # ---------------------------------------------------------------- 結果
    Write-Host ''
    Write-Host '================ 結果 ================' -ForegroundColor DarkCyan
    $maxGain = ($results.Values | ForEach-Object { [double]$_.Gain } | Measure-Object -Maximum).Maximum
    $w = [Math]::Min(56, [Math]::Max(24, (Get-Cols) - 46))
    foreach ($id in $results.Keys) {
        $r = $results[$id]
        $ok = $r.Status -eq 'done'
        $color = switch ($r.Status) { 'done' { 'Green' } 'skipped' { 'DarkGray' } 'dryrun' { 'DarkGray' } 'failed' { 'Red' } default { 'Yellow' } }
        $line = "  {0} {1}" -f $(if ($ok) { $MarkDone } elseif ($r.Status -in 'skipped', 'dryrun') { '-' } else { '!' }), (Format-Pad (Format-Fit $taskById[$id].Name $w) $w)
        if ($ok -or $r.Gain -gt 0) {
            $line += "  {0}  {1,9}  {2}" -f (Get-Bar $r.Gain $maxGain 12), (Format-Size $r.Gain), $(if ($took.ContainsKey($id)) { Format-Clock $took[$id] } else { '' })
            if (-not $ok) { $line += '  ' + $StatusLabel[$r.Status] }
        } else { $line += "  {0} {1}" -f $StatusLabel[$r.Status], $r.Message }
        Write-Host $line -ForegroundColor $color
    }
    Write-Host ''
    $gainAll = 0
    foreach ($l in $Drives) {
        $after = Get-Free $l; $gainAll += $after - $freeBefore[$l]
        $size = ($fixed | Where-Object Letter -eq $l | Select-Object -First 1).Size
        Write-Host ("  {0}:  {1}  空き {2} → {3}  (+{4})" -f $l, (Get-Bar ($size - $after) $size 28), (Format-Size $freeBefore[$l]), (Format-Size $after), (Format-Size ([Math]::Max($after - $freeBefore[$l], 0))))
    }
    Write-Host ("  合計 +{0}、所要時間 {1}" -f (Format-Size ([Math]::Max($gainAll, 0))), (Format-Clock ((Get-Date) - $StartTime))) -ForegroundColor White

    $reboot = @($results.Keys | Where-Object { $results[$_].Status -eq 'reboot' })
    if ($reboot.Count -or ($results.Keys | Where-Object { $_ -like 'pagefile*' -and $results[$_].Status -eq 'done' })) {
        Write-Host ''
        Write-Host '再起動が必要です。再起動後にこのスクリプトをもう一度実行すると、続きから再開できます。' -ForegroundColor Yellow
        foreach ($id in $reboot) { Write-Host "  ・$($taskById[$id].Name)" -ForegroundColor Yellow }
    }

    if (-not $DryRun) {
        $remaining = @($script:State.Tasks.Keys | Where-Object { $FinalStatus -notcontains $script:State.Tasks[$_] })
        if ($remaining.Count) {
            Write-Host ("未完了のタスクが {0} 件あります。次回起動時に続きから再開できます。" -f $remaining.Count) -ForegroundColor DarkYellow
        } else {
            Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
            Write-Host 'すべてのタスクが終わりました。' -ForegroundColor Green
        }
    }
    Write-Host "ログ: $logFile" -ForegroundColor DarkGray
}
finally {
    Clear-Live
    try { Stop-Transcript | Out-Null } catch {}
}

<#
進捗表示の一部は cli-kit (https://github.com/benjilx/cli-kit) から移植しています。

MIT License

Copyright (c) 2026 Ben Gordon

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
#>
