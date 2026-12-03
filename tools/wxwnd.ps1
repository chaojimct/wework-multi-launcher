param([int[]]$TargetPid, [switch]$Restore)

$ErrorActionPreference = 'Stop'

if (-not ('WxWnd' -as [type])) {
    $src = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class WxWnd
{
    public delegate bool EnumProc(IntPtr h, IntPtr p);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr p);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder b, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder b, int n);
    [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h, uint cmd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetWindowTextW(IntPtr h, string t);

    public static string[] List(int pid)
    {
        var res = new List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr p)
        {
            uint wp;
            GetWindowThreadProcessId(h, out wp);
            if ((int)wp != pid) return true;
            var sb = new StringBuilder(512);
            GetWindowTextW(h, sb, 512);
            string title = sb.ToString();
            var cb = new StringBuilder(256);
            GetClassNameW(h, cb, 256);
            string cls = cb.ToString();
            bool visible = IsWindowVisible(h);
            bool iconic = IsIconic(h);
            bool owned = GetWindow(h, 4) != IntPtr.Zero;
            res.Add(h.ToInt64() + "|" + (visible ? 1 : 0) + "|" + (iconic ? 1 : 0) + "|" + (owned ? 1 : 0) + "|" + cls + "|" + title);
            return true;
        }, IntPtr.Zero);
        return res.ToArray();
    }
}
'@
    Add-Type -TypeDefinition $src -Language CSharp
}

foreach ($tp in $TargetPid) {
    $p = Get-Process -Id $tp -ErrorAction SilentlyContinue
    if (-not $p) { Write-Output ("PID " + $tp + " 不存在"); continue }
    Write-Output ("=== PID " + $tp + " ===")
    foreach ($line in [WxWnd]::List($tp)) {
        $f = $line -split '\|', 6
        Write-Output ("  hwnd=" + $f[0] + " visible=" + $f[1] + " iconic=" + $f[2] + " owned=" + $f[3] + " class='" + $f[4] + "' title='" + $f[5] + "'")
        if ($Restore) {
            $h = [IntPtr][int64]$f[0]
            if ($f[1] -eq '0') { [void][WxWnd]::ShowWindow($h, 5) }
            if ($f[2] -eq '1') { [void][WxWnd]::ShowWindow($h, 9) }
            [void][WxWnd]::BringWindowToTop($h)
            [void][WxWnd]::SetForegroundWindow($h)
        }
    }
}
