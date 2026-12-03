param([switch]$Check)
$ErrorActionPreference = 'Stop'

$script:Root = Join-Path $env:USERPROFILE 'WeComAccounts'
$script:SoftWarn = 10
$DataFile = Join-Path $PSScriptRoot 'accounts.json'
$GateScript = Join-Path $PSScriptRoot 'wxgate.ps1'
$script:LogFile = Join-Path $PSScriptRoot 'launcher.log'

# 定时器和按钮回调里的异常以前会直接把整个界面带走（进程无输出退出码 1）。
# 全部收进 try/catch 并落日志，界面活着比什么都重要。
function Write-Log($msg) {
    try {
        $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + [string]$msg
        Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    catch { }
}
try {
    if ((Test-Path $script:LogFile) -and (Get-Item $script:LogFile).Length -gt 300KB) {
        Remove-Item $script:LogFile -Force -ErrorAction SilentlyContinue
    }
}
catch { }

. (Join-Path $PSScriptRoot 'wxaccount.ps1')

# ---- 自动读账号昵称：微盘组件给每个登录账号都记了一份明文 SQLite（user 表有 nickname）----
# 用 Windows 自带的 winsqlite3.dll，不依赖任何外部程序。
if (-not ('WxSqlite' -as [type])) {
    $sqliteNative = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class WxSqlite
{
    const string Dll = "winsqlite3.dll";
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_close(IntPtr db);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int n, out IntPtr stmt, IntPtr tail);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_step(IntPtr stmt);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr sqlite3_column_text(IntPtr stmt, int col);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_column_bytes(IntPtr stmt, int col);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_column_count(IntPtr stmt);
    [DllImport(Dll, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr sqlite3_errmsg(IntPtr db);

    static byte[] Z(string s)
    {
        var b = Encoding.UTF8.GetBytes(s);
        var r = new byte[b.Length + 1];
        Array.Copy(b, r, b.Length);
        return r;
    }

    static string ColText(IntPtr stmt, int col)
    {
        IntPtr p = sqlite3_column_text(stmt, col);
        if (p == IntPtr.Zero) return "";
        int n = sqlite3_column_bytes(stmt, col);
        if (n <= 0) return "";
        var buf = new byte[n];
        Marshal.Copy(p, buf, 0, n);
        return Encoding.UTF8.GetString(buf);
    }

    // 只读查询。每行用 \u0001 分隔列，返回字符串数组。
    public static string[] Query(string path, string sql)
    {
        IntPtr db = IntPtr.Zero;
        var outp = new List<string>();
        int rc = sqlite3_open_v2(Z(path), out db, 1, IntPtr.Zero); // 1 = SQLITE_OPEN_READONLY
        if (rc != 0) { if (db != IntPtr.Zero) sqlite3_close(db); throw new Exception("open rc=" + rc); }
        IntPtr stmt = IntPtr.Zero;
        try
        {
            int n = sqlite3_prepare_v2(db, Z(sql), -1, out stmt, IntPtr.Zero);
            if (n != 0) throw new Exception("prepare rc=" + n);
            int cols = sqlite3_column_count(stmt);
            while (sqlite3_step(stmt) == 100) // SQLITE_ROW
            {
                var sb = new StringBuilder();
                for (int i = 0; i < cols; i++)
                {
                    if (i > 0) sb.Append('\u0001');
                    sb.Append(ColText(stmt, i));
                }
                outp.Add(sb.ToString());
            }
        }
        finally
        {
            if (stmt != IntPtr.Zero) sqlite3_finalize(stmt);
            sqlite3_close(db);
        }
        return outp.ToArray();
    }
}
'@
    Add-Type -TypeDefinition $sqliteNative -Language CSharp
}

function Get-SlotAutoInfo($homeDir) {
    # 返回 @{ name=昵称; vid=账号vid; corp=企业id }，读不到返回 $null
    if (-not $homeDir) { return $null }
    $db = Join-Path $homeDir 'AppData\Roaming\WXDrive\sqlite3\public.sqlite'
    if (-not (Test-Path $db)) { return $null }
    try {
        $rows = [WxSqlite]::Query($db, 'select nickname, lastTimeLoginVid, lastTimeLoginCorpId from user where nickname is not null and nickname <> "" order by logined desc, loginTime desc')
    }
    catch { return $null }
    if (-not $rows -or $rows.Count -eq 0) { return $null }
    $f = ([string]$rows[0]) -split ([char]1)
    $nm = [string]$f[0]
    if (-not $nm) { return $null }
    return [pscustomobject]@{
        name = $nm
        vid  = if ($f.Count -gt 1) { [string]$f[1] } else { '' }
        corp = if ($f.Count -gt 2) { [string]$f[2] } else { '' }
    }
}

function Get-SlotLivePid($homeDir) {
    # 1) 启动时写在槽位里的 .wb_pid —— 最可靠：登录后 setting.json 会变成账号哈希，只有它能对上进程
    $pf = Join-Path $homeDir '.wb_pid'
    if (Test-Path $pf) {
        try {
            $o = Get-Content -Raw -Path $pf | ConvertFrom-Json
            $p = Get-Process -Id ([int]$o.pid) -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -eq 'WXWork') {
                $rec = [datetime]::MinValue
                [void][datetime]::TryParse([string]$o.start, [ref]$rec)
                # 进程号可能被回收复用，用启动时间交叉验证
                if ($rec -eq [datetime]::MinValue -or [math]::Abs(($p.StartTime - $rec).TotalSeconds) -lt 180) {
                    return $p.Id
                }
            }
        }
        catch { }
    }
    # 2) 未登录的窗口：setting.json 里是 temp_profile_<pid>_
    $f = Join-Path $homeDir 'Documents\WXWork\Profiles\setting.json'
    if (-not (Test-Path $f)) { return 0 }
    try { $raw = Get-Content -Raw -Path $f } catch { return 0 }
    if ($raw -match 'temp_profile_(\d+)_') {
        $cand = [int]$Matches[1]
        $p = Get-Process -Id $cand -ErrorAction SilentlyContinue
        if ($p -and $p.ProcessName -eq 'WXWork') { return $cand }
    }
    return 0
}

function Load-Accounts {
    $list = @()
    if (Test-Path $DataFile) {
        try {
            $raw = Get-Content -Raw -Path $DataFile | ConvertFrom-Json
            $i = 0
            foreach ($e in @($raw)) {
                $i++
                $list += [pscustomobject]@{
                    idx    = if ($e.idx) { [int]$e.idx } else { $i }
                    name   = if ($e.name) { [string]$e.name } else { '企微' + $i }
                    home   = if ($e.home) { [string]$e.home } else { Join-Path $script:Root ('slot' + $i.ToString('00')) }
                    pid    = if ($e.pid) { [int]$e.pid } else { 0 }
                    custom = [bool]$e.custom
                    vid    = if ($e.vid) { [string]$e.vid } else { '' }
                }
            }
        }
        catch { $list = @() }
    }
    if ($list.Count -eq 0) {
        for ($i = 1; $i -le 10; $i++) {
            $list += [pscustomobject]@{
                idx    = $i
                name   = '企微' + $i
                home   = Join-Path $script:Root ('slot' + $i.ToString('00'))
                pid    = 0
                custom = $false
                vid    = ''
            }
        }
    }
    # 名单里的 pid 可能已过时（名单被清零/程序重开），按各槽位 setting.json 自愈
    foreach ($s in $list) {
        $p = Get-Process -Id $s.pid -ErrorAction SilentlyContinue
        if (-not ($p -and $p.ProcessName -eq 'WXWork')) {
            $s.pid = Get-SlotLivePid $s.home
        }
    }
    # 账号名自动识别：用户手动改过名字（custom）就不覆盖
    foreach ($s in $list) {
        if ($s.custom) { continue }
        $info = Get-SlotAutoInfo $s.home
        if ($info -and $info.name) {
            $s.name = $info.name
            $s.vid = $info.vid
        }
    }
    return $list
}

function Save-Accounts($list) {
    # 与磁盘合并：用户手动改过的名字（custom=true）优先级最高。
    # 即使有外部脚本/旧实例重写过 accounts.json，也不会把自定义名字抹掉。
    $disk = @{}
    if (Test-Path $DataFile) {
        try {
            foreach ($e in @(Get-Content -Raw -Path $DataFile | ConvertFrom-Json)) {
                if ($null -ne $e.idx) {
                    $disk[[int]$e.idx] = @{ name = [string]$e.name; custom = [bool]$e.custom }
                }
            }
        }
        catch { }
    }
    foreach ($a in $list) {
        $k = [int]$a.idx
        if (-not $disk.ContainsKey($k)) { continue }
        $d = $disk[$k]
        if ($d.custom -and -not $a.custom) {
            $a.name = $d.name
            $a.custom = $true
        }
    }
    ($list | ConvertTo-Json -Depth 4) | Set-Content -Path $DataFile -Encoding UTF8
}

function Get-WxHomeOf($slot) {
    if ($slot.home) { return $slot.home }
    return (Join-Path $script:Root ('slot' + ([int]$slot.idx).ToString('00')))
}

function Get-LiveWindowCount {
    (@(Get-Process WXWork -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 })).Count
}

if ($Check) {
    $exe = Get-WxExe
    $acc = @(Load-Accounts)
    Write-Output ('Exe      = ' + $exe)
    Write-Output ('ExeExists= ' + (Test-Path $exe))
    Write-Output ('Root     = ' + $script:Root)
    Write-Output ('Gate     = ' + $GateScript + '  exists=' + (Test-Path $GateScript))
    Write-Output ('LiveWin  = ' + (Get-LiveWindowCount))
    Write-Output ('Accounts = ' + $acc.Count)
    foreach ($a in $acc) { Write-Output ('   [' + $a.idx + '] ' + $a.name + '  ->  ' + (Get-WxHomeOf $a)) }
    return
}

try {
    [void][Reflection.Assembly]::Load('System.Windows.Forms, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b77a5c561934e089')
    [void][Reflection.Assembly]::Load('System.Drawing, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b03f5f7f11d50a3a')
}
catch {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
}
Add-Type -AssemblyName Microsoft.VisualBasic

if (-not ('WxWin' -as [type])) {
    $native = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class WxWin
{
    public delegate bool EnumProc(IntPtr h, IntPtr p);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder b, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder b, int n);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool SetWindowTextW(IntPtr h, string t);
    [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr h, bool alt);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr extra);

    // 企业微信主窗口的窗口类名固定为 WeWorkWindow
    public static long[] FindMain(int pid)
    {
        var res = new List<long>();
        EnumWindows(delegate(IntPtr h, IntPtr p)
        {
            uint wp;
            GetWindowThreadProcessId(h, out wp);
            if ((int)wp != pid) return true;
            var cb = new StringBuilder(256);
            GetClassNameW(h, cb, 256);
            if (cb.ToString() == "WeWorkWindow") res.Add(h.ToInt64());
            return true;
        }, IntPtr.Zero);
        return res.ToArray();
    }
    public static string Title(long h) { var sb = new StringBuilder(512); GetWindowTextW((IntPtr)h, sb, 512); return sb.ToString(); }
    public static bool Minimized(long h) { return IsIconic((IntPtr)h); }
    public static void Restore(long h) { if (IsIconic((IntPtr)h)) ShowWindow((IntPtr)h, 9); ShowWindow((IntPtr)h, 5); }
    public static bool Focus(long h)
    {
        IntPtr w = (IntPtr)h;
        BringWindowToTop(w);
        SetForegroundWindow(w);
        if (GetForegroundWindow() == w) return true;
        // 前台锁：模拟按一下 Alt 解锁后再抢前台（企业微信点 X 后窗口是隐藏态，必须强制显示）
        keybd_event(0x12, 0, 0, UIntPtr.Zero);
        keybd_event(0x12, 0, 2, UIntPtr.Zero);
        SetForegroundWindow(w);
        SwitchToThisWindow(w, true);
        return GetForegroundWindow() == w;
    }
}
'@
    Add-Type -TypeDefinition $native -Language CSharp
}

# 只允许一个启动器实例：多实例各自持有一份名单，退出/保存时会互相覆盖（改名就是这么丢的）
$script:singleMutex = New-Object System.Threading.Mutex($false, 'Local\WeComLauncher_SingleInstance')
if (-not $script:singleMutex.WaitOne(0)) {
    $existing = @(Get-Process powershell -ErrorAction SilentlyContinue |
                  Where-Object { $_.MainWindowTitle -eq '企业微信多账号启动器' -and $_.MainWindowHandle -ne 0 })
    foreach ($p in $existing) {
        [void][WxWin]::ShowWindow([IntPtr]$p.MainWindowHandle, 9)
        [void][WxWin]::SwitchToThisWindow([IntPtr]$p.MainWindowHandle, $true)
    }
    if ($existing.Count -gt 0) {
        # 找到了就静默切前台并退出，不弹窗（弹窗会阻塞，还得手动点确定）
        return
    }
    [void][System.Windows.Forms.MessageBox]::Show('启动器已经在后台运行。' + "`n`n" +
        '点屏幕右下角托盘里的图标（蓝色小图标，名字是「企业微信多账号启动器」）可以把它叫回来。', '企业微信多账号启动器')
    return
}

function Get-Hwnd($procId) {
    if (-not $procId) { return [IntPtr]::Zero }
    try {
        $ids = [WxWin]::FindMain([int]$procId)
        if ($ids -and $ids.Count -gt 0) { return [IntPtr][int64]$ids[0] }
    }
    catch { }
    try {
        $p = Get-Process -Id $procId -ErrorAction Stop
        if ($p.MainWindowHandle -ne 0) { return [IntPtr]$p.MainWindowHandle }
    }
    catch { }
    return [IntPtr]::Zero
}

function Set-Title($procId, $name) {
    $h = Get-Hwnd $procId
    if ($h -ne [IntPtr]::Zero) { [void][WxWin]::SetWindowTextW($h, $name) }
}

function Activate-Window($procId) {
    # 返回 ok / foreground-failed / no-window
    $h = Get-Hwnd $procId
    if ($h -eq [IntPtr]::Zero) { return 'no-window' }
    $l = $h.ToInt64()
    [WxWin]::Restore($l)
    Start-Sleep -Milliseconds 120
    if ([WxWin]::Focus($l)) { return 'ok' }
    Start-Sleep -Milliseconds 180
    [WxWin]::Restore($l)
    if ([WxWin]::Focus($l)) { return 'ok' }
    return 'foreground-failed'
}

function Open-WxGate {
    # 释放当前会话里企业微信的独占互斥体（不释放就无法再开新实例）
    if (-not (Test-Path $GateScript)) { return '无 wxgate.ps1' }
    try {
        $out = & $GateScript
        return ([string]$out).Trim()
    }
    catch { return ('释放失败：' + $_.Exception.Message) }
}

function Open-OneAccount($slot) {
    $homeDir = Get-WxHomeOf $slot

    # 名单里的 pid 可能是死的或错位的，先按该槽位自己的 setting.json 校准
    if (-not (Test-WxProcAlive $slot.pid)) { $slot.pid = Get-SlotLivePid $homeDir }

    if (Test-WxProcAlive $slot.pid) {
        Set-Title $slot.pid $slot.name
        $r = Activate-Window $slot.pid
        if ($r -eq 'ok') { return '已在运行，已切到前台' }
        if ($r -eq 'foreground-failed') { return '已在运行，窗口已还原（可能被别的窗口盖住，任务栏里点一下）' }
        return ('打开失败：槽位进程 ' + $slot.pid + ' 在跑但没有主窗口。等两秒再点，或用【关闭选中】后重开')
    }

    $gate = Open-WxGate
    Start-Sleep -Milliseconds 500

    try { $proc = Start-WxAccount -HomeDir $homeDir }
    catch { return ('打开失败：' + $_.Exception.Message) }

    $ok = Wait-WxWindow -Proc $proc -TimeoutSec 30
    if (-not $ok) {
        # 兜底：以该槽位 setting.json 记录的进程为准。不能用"任意新出现的企微窗口"来认领，
        # 那会把别的槽位的窗口认成自己的，出现"提示已打开但其实没有"。
        $live = Get-SlotLivePid $homeDir
        if ($live -and $live -ne $proc.Id -and (Test-WxProcAlive $live)) {
            $proc = Get-Process -Id $live
            $ok = $true
        }
    }
    if (-not $ok) {
        return ('打开失败：窗口没起来（PID ' + $proc.Id + ' 已退出；互斥体没放开或启动被拦，再点一次通常就好）')
    }

    $slot.pid = $proc.Id
    Set-Title $slot.pid $slot.name
    $act = Activate-Window $slot.pid
    Save-Accounts $script:listState
    if ($act -eq 'no-window') { return ('打开失败：进程起来了但找不到主窗口（PID ' + $proc.Id + '）') }
    return ('已打开：' + $homeDir + '（' + $gate + '）')
}

function Restore-AllWindows {
    # 企微点 X 只是最小化到托盘，多开时托盘往往只留一个图标，逐个恢复很麻烦 —— 这里一次全还原
    $ok = 0
    $noWin = 0
    foreach ($a in $script:listState) {
        if (-not (Test-WxProcAlive $a.pid)) { $a.pid = Get-SlotLivePid (Get-WxHomeOf $a) }
        if (-not (Test-WxProcAlive $a.pid)) { continue }
        $r = Activate-Window $a.pid
        if ($r -eq 'no-window') { $noWin++ } else { $ok++ }
        [System.Windows.Forms.Application]::DoEvents()
    }
    $msg = '已还原 ' + $ok + ' 个窗口'
    if ($noWin -gt 0) { $msg += '，' + $noWin + ' 个进程找不到主窗口' }
    return $msg
}

$script:listState = @(Load-Accounts)
# 加载时已按槽位数据认回过进程，这里落盘一次，避免磁盘上的 pid 映射一直是旧的
Save-Accounts $script:listState
New-Item -ItemType Directory -Force -Path $script:Root | Out-Null

$form = New-Object System.Windows.Forms.Form
$form.Text = '企业微信多账号启动器'
$form.Size = New-Object System.Drawing.Size(720, 700)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)

$lv = New-Object System.Windows.Forms.ListView
$lv.Location = New-Object System.Drawing.Point(12, 12)
$lv.Size = New-Object System.Drawing.Size(680, 420)
$lv.View = 'Details'
$lv.FullRowSelect = $true
$lv.GridLines = $true
$lv.MultiSelect = $false
$null = $lv.Columns.Add('序号', 60)
$null = $lv.Columns.Add('账号名', 200)
$null = $lv.Columns.Add('状态', 220)
$null = $lv.Columns.Add('数据量', 110)
$form.Controls.Add($lv)

function Refresh-List {
    $lv.BeginUpdate()
    $lv.Items.Clear()
    $healed = $false
    foreach ($a in $script:listState) {
        $alive = Test-WxProcAlive $a.pid
        if (-not $alive) {
            # 名单里的 pid 可能失效（进程被回收/名单被重写），按槽位自己的 .wb_pid / setting.json 认回来
            $live = Get-SlotLivePid (Get-WxHomeOf $a)
            if ($live) { $a.pid = $live; $alive = $true; $healed = $true }
            elseif ($a.pid) { $a.pid = 0; $healed = $true }
        }
        $st = if ($alive) { '运行中 (PID ' + $a.pid + ')' } else { '未打开' }
        $size = Get-WxHomeSize (Get-WxHomeOf $a)
        $sz = if ($size -gt 1MB) { [math]::Round($size / 1MB, 1).ToString() + ' MB' } else { [math]::Round($size / 1KB, 0).ToString() + ' KB' }
        $it = New-Object System.Windows.Forms.ListViewItem([string]$a.idx)
        [void]$it.SubItems.Add($a.name)
        [void]$it.SubItems.Add($st)
        [void]$it.SubItems.Add($sz)
        $it.Tag = $a
        [void]$lv.Items.Add($it)
    }
    $lv.EndUpdate()
    if ($healed) { Save-Accounts $script:listState }
}

function Add-Button($text, $x, $y, $w, $handler) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, 36)
    $b.Add_Click($handler)
    $form.Controls.Add($b)
    return $b
}

$script:log = New-Object System.Windows.Forms.Label
$script:log.Location = New-Object System.Drawing.Point(14, 430)
$script:log.Size = New-Object System.Drawing.Size(676, 44)
$script:log.Text = '每个槽位是一套完全独立的数据目录（' + $script:Root + '），登录一次就记住，互不干扰。'

$btnOpen = Add-Button '打开选中' 12 480 110 {
    if ($lv.SelectedItems.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('先在列表里选一个槽位'); return }
    $a = $lv.SelectedItems[0].Tag
    $script:log.Text = '[' + $a.name + '] ' + (Open-OneAccount $a)
    Refresh-List
}

$btnOpenAll = Add-Button '一键全部打开' 130 480 130 {
    $ok = 0; $fail = 0; $lastMsg = ''
    foreach ($a in $script:listState) {
        $r = Open-OneAccount $a
        $lastMsg = $r
        if ($r -like '打开失败*' -or $r -like '已达*' -or $r -like '启动失败*') { $fail++ } else { $ok++ }
        Refresh-List
        [System.Windows.Forms.Application]::DoEvents()
        if ($r -like '已达*') { break }
    }
    $script:log.Text = "处理完成：成功 $ok，未打开 $fail（当前共 $((Get-LiveWindowCount)) 个窗口）｜最后一条：$lastMsg"
}

$btnClose = Add-Button '关闭选中' 268 480 100 {
    if ($lv.SelectedItems.Count -eq 0) { return }
    $a = $lv.SelectedItems[0].Tag
    if (Test-WxProcAlive $a.pid) {
        [void](Stop-WxAccount $a.pid)
        Remove-Item -Path (Join-Path (Get-WxHomeOf $a) '.wb_pid') -Force -ErrorAction SilentlyContinue
        $a.pid = 0
        Save-Accounts $script:listState
        Start-Sleep -Milliseconds 500
        $script:log.Text = '[' + $a.name + '] 已关闭'
    }
    else { $script:log.Text = '[' + $a.name + '] 当前没在运行' }
    Refresh-List
}

$btnCloseAll = Add-Button '关闭全部企微' 376 480 130 {
    $r = [System.Windows.Forms.MessageBox]::Show('确定关闭所有企业微信进程？未登录的窗口会直接消失。', '确认', 'YesNo', 'Question')
    if ($r -eq 'Yes') {
        Get-Process WXWork -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        foreach ($a in $script:listState) {
            $a.pid = 0
            Remove-Item -Path (Join-Path (Get-WxHomeOf $a) '.wb_pid') -Force -ErrorAction SilentlyContinue
        }
        Save-Accounts $script:listState
        Refresh-List
        $script:log.Text = '已关闭全部企微进程'
    }
}

$btnRename = Add-Button '重命名' 514 480 90 {
    if ($lv.SelectedItems.Count -eq 0) { return }
    $a = $lv.SelectedItems[0].Tag
    $name = [Microsoft.VisualBasic.Interaction]::InputBox('新的名称（留空则保持自动识别的账号名）', '重命名', $a.name)
    if ($name) {
        $a.name = $name
        $a.custom = $true
        Set-Title $a.pid $name
        Save-Accounts $script:listState
        Refresh-List
    }
}

$btnAdd = Add-Button '新增槽位' 610 480 82 {
    $nextIdx = 1
    foreach ($a in $script:listState) { if ([int]$a.idx -ge $nextIdx) { $nextIdx = [int]$a.idx + 1 } }
    $script:listState += [pscustomobject]@{
        idx    = $nextIdx
        name   = '企微' + $nextIdx
        home   = Join-Path $script:Root ('slot' + $nextIdx.ToString('00'))
        pid    = 0
        custom = $false
        vid    = ''
    }
    Save-Accounts $script:listState
    Refresh-List
    $script:log.Text = '已新增槽位 ' + $nextIdx
}

$btnFolder = Add-Button '打开数据目录' 12 528 130 {
    New-Item -ItemType Directory -Force -Path $script:Root | Out-Null
    Start-Process explorer.exe $script:Root
}

$btnReset = Add-Button '重置该槽数据' 150 528 130 {
    if ($lv.SelectedItems.Count -eq 0) { return }
    $a = $lv.SelectedItems[0].Tag
    if (Test-WxProcAlive $a.pid) {
        [void][System.Windows.Forms.MessageBox]::Show('该槽位正在运行，先关闭再重置。', '提示')
        return
    }
    $homeDir = Get-WxHomeOf $a
    $r = [System.Windows.Forms.MessageBox]::Show("将删除：`n$homeDir`n`n这会清掉该账号的全部本地数据（聊天记录、文件、登录态），不可恢复。", '确认重置', 'YesNo', 'Warning')
    if ($r -eq 'Yes') {
        $okDel = Clear-WxHome -HomeDir $homeDir -Root $script:Root
        $a.pid = 0
        Save-Accounts $script:listState
        Refresh-List
        $script:log.Text = if ($okDel) { '已重置：' + $homeDir } else { '重置失败（路径不在数据根目录下，已阻止）' }
    }
}

$btnDel = Add-Button '从列表移除' 288 528 120 {
    if ($lv.SelectedItems.Count -eq 0) { return }
    $a = $lv.SelectedItems[0].Tag
    if (Test-WxProcAlive $a.pid) {
        [void][System.Windows.Forms.MessageBox]::Show('该槽位正在运行，先关闭再移除。', '提示')
        return
    }
    $script:listState = @($script:listState | Where-Object { $_.idx -ne $a.idx })
    Save-Accounts $script:listState
    Refresh-List
    $script:log.Text = '已从列表移除（数据目录保留在磁盘上）'
}

$btnRefresh = Add-Button '刷新状态' 416 528 100 { Refresh-List }

$btnRestore = Add-Button '还原全部窗口' 12 576 130 {
    # 企微点 X 只是最小化到托盘，多开时托盘图标常只留一个，用它一次把窗口都拉回来
    $script:log.Text = Restore-AllWindows
    Refresh-List
}

$form.Controls.Add($script:log)

$lv.Add_DoubleClick({
    if ($lv.SelectedItems.Count -eq 0) { return }
    $a = $lv.SelectedItems[0].Tag
    $script:log.Text = '[' + $a.name + '] ' + (Open-OneAccount $a)
    Refresh-List
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2000
$script:tick = 0
$timer.Add_Tick({
    try {
        $script:tick++
        # 每 3 次（约 6 秒）重新识别一次账号名，登录完成后名字会自动出现
        $rescan = ($script:tick % 3 -eq 0)
        $changed = $false
        foreach ($a in $script:listState) {
            # pid 丢了就立刻按槽位数据认回来，不然后面点开会重复开实例抢同一份数据
            if (-not (Test-WxProcAlive $a.pid)) { $a.pid = Get-SlotLivePid (Get-WxHomeOf $a) }
            $alive = Test-WxProcAlive $a.pid
            if ($rescan -and $alive -and -not $a.custom) {
                $info = Get-SlotAutoInfo (Get-WxHomeOf $a)
                if ($info -and $info.name -and $info.name -ne $a.name) {
                    $a.name = $info.name
                    $a.vid = $info.vid
                    $changed = $true
                }
            }
            if ($alive) { Set-Title $a.pid $a.name }
        }
        if ($changed) {
            foreach ($it in $lv.Items) {
                $a = $it.Tag
                if ($a -and $it.SubItems.Count -ge 2) { $it.SubItems[1].Text = $a.name }
            }
            Save-Accounts $script:listState
        }
    }
    catch {
        Write-Log ('timer: ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber)
    }
})
$timer.Start()

$form.Add_Shown({
    Write-Log ('started (pid ' + $PID + ')')
    [void][WxWin]::ShowWindow($form.Handle, 5)
    [void][WxWin]::SetForegroundWindow($form.Handle)
})

# ---- 托盘图标：关掉窗口后还有地方把它叫回来 ----
$script:exiting = $false

function Show-Launcher {
    $form.Show()
    $form.WindowState = 'Normal'
    [void][WxWin]::ShowWindow($form.Handle, 9)
    [void][WxWin]::SetForegroundWindow($form.Handle)
    $form.Activate()
}

$ni = New-Object System.Windows.Forms.NotifyIcon
$ni.Icon = [System.Drawing.SystemIcons]::Application
$ni.Text = '企业微信多账号启动器'
$ni.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miShow = $menu.Items.Add('显示启动器')
$miRestore = $menu.Items.Add('还原全部企微窗口')
[void]$menu.Items.Add('-')
$miExit = $menu.Items.Add('退出启动器')
$ni.ContextMenuStrip = $menu

$miShow.Add_Click({ Show-Launcher })
$miRestore.Add_Click({
    $script:log.Text = Restore-AllWindows
    Refresh-List
})
$miExit.Add_Click({
    $script:exiting = $true
    $ni.Visible = $false
    $form.Close()
})
$ni.Add_DoubleClick({ Show-Launcher })

# 点 X 不退出，最小化到任务栏 + 托盘。要彻底退出走托盘菜单。
$form.Add_FormClosing({
    param($sender, $e)
    if (-not $script:exiting) {
        $e.Cancel = $true
        $form.WindowState = 'Minimized'
        try { $ni.ShowBalloonTip(2000, '启动器没有退出', '点任务栏或托盘图标可以重新打开；要彻底退出请用托盘菜单【退出启动器】。', 'Info') } catch { }
    }
})
$form.Add_FormClosed({
    Write-Log 'closed (normal exit)'
    $ni.Visible = $false
    $ni.Dispose()
})

Refresh-List
[void][System.Windows.Forms.Application]::Run($form)
