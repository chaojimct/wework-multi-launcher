# wxdiag.ps1 - 列出企业微信进程持有的全部命名内核对象（不限类型），并按名字聚合，找出被多个进程共享的对象
param([switch]$SharedOnly, [switch]$Probe)

$ErrorActionPreference = 'Stop'

if (-not ('WxDiag' -as [type])) {
$src = @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class WxDiag
{
    const int SystemHandleInformation = 16;
    const int ObjectTypeInformation = 2;
    const int ObjectNameInformation = 1;
    const uint PROCESS_DUP_HANDLE = 0x0040;
    const uint PROCESS_VM_READ = 0x0010;
    const uint DUPLICATE_SAME_ACCESS = 0x00000002;

    [StructLayout(LayoutKind.Sequential)]
    public struct UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    public struct SYSTEM_HANDLE_INFORMATION
    {
        public ushort ProcessID;
        public ushort CreatorBackTrackIndex;
        public byte ObjectType;
        public byte HandleAttribute;
        public ushort Handle;
        public IntPtr Object_Pointer;
        public IntPtr AccessMask;
    }

    [DllImport("ntdll.dll")] static extern int NtQuerySystemInformation(int cls, IntPtr buf, int len, ref int ret);
    [DllImport("ntdll.dll")] static extern int NtQueryObject(IntPtr h, int cls, IntPtr buf, int len, ref int ret);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool DuplicateHandle(IntPtr sp, IntPtr sh, IntPtr dp, out IntPtr dh, uint access, bool inherit, uint options);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr h, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool LookupPrivilegeValue(string sys, string name, ref long luid);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TOKEN_PRIVILEGES ns, int len, IntPtr prev, IntPtr retLen);

    [StructLayout(LayoutKind.Sequential)] struct TOKEN_PRIVILEGES { public int Count; public long Luid; public int Attr; }

    public static bool EnableDebug()
    {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0008 | 0x0020, out token)) return false;
        long luid = 0;
        if (!LookupPrivilegeValue(null, "SeDebugPrivilege", ref luid)) return false;
        TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES();
        tp.Count = 1; tp.Luid = luid; tp.Attr = 0x00000002;
        return AdjustTokenPrivileges(token, false, ref tp, Marshal.SizeOf(tp), IntPtr.Zero, IntPtr.Zero);
    }

    static List<SYSTEM_HANDLE_INFORMATION> GetHandles(int pid)
    {
        int MISMATCH = unchecked((int)0xC0000004);
        var list = new List<SYSTEM_HANDLE_INFORMATION>();
        int size = Marshal.SizeOf(typeof(SYSTEM_HANDLE_INFORMATION)) * 65536;
        int need = 0;
        IntPtr buf = Marshal.AllocHGlobal(size);
        try
        {
            int st;
            while ((st = NtQuerySystemInformation(SystemHandleInformation, buf, size, ref need)) == MISMATCH)
            {
                Marshal.FreeHGlobal(buf);
                size = need;
                buf = Marshal.AllocHGlobal(size);
            }
            if (st != 0) return list;
            long count = Marshal.ReadIntPtr(buf).ToInt64();
            IntPtr item = buf + IntPtr.Size;
            int sz = Marshal.SizeOf(typeof(SYSTEM_HANDLE_INFORMATION));
            // 16-bit pid field: fold the 32-bit pid before comparing
            ushort want = (ushort)(pid & 0xFFFF);
            for (long i = 0; i < count; i++)
            {
                var info = (SYSTEM_HANDLE_INFORMATION)Marshal.PtrToStructure(item, typeof(SYSTEM_HANDLE_INFORMATION));
                item += sz;
                if (info.ProcessID == want) list.Add(info);
            }
        }
        finally { Marshal.FreeHGlobal(buf); }
        return list;
    }

    static IntPtr Dup(int pid, ushort h, uint options, out IntPtr dupHandle)
    {
        dupHandle = IntPtr.Zero;
        IntPtr proc = OpenProcess(PROCESS_DUP_HANDLE | PROCESS_VM_READ, false, pid);
        if (proc == IntPtr.Zero) return IntPtr.Zero;
        bool ok = DuplicateHandle(proc, (IntPtr)h, GetCurrentProcess(), out dupHandle, 0, false, options);
        CloseHandle(proc);
        return ok ? dupHandle : IntPtr.Zero;
    }

    static string QueryString(IntPtr h, int cls)
    {
        int len = 0;
        IntPtr buf = Marshal.AllocHGlobal(64 * 1024);
        try
        {
            int st = NtQueryObject(h, cls, buf, 64 * 1024, ref len);
            if (st == unchecked((int)0xC0000004))
            {
                Marshal.FreeHGlobal(buf);
                buf = Marshal.AllocHGlobal(len);
                st = NtQueryObject(h, cls, buf, len, ref len);
            }
            if (st != 0) return null;
            var us = (UNICODE_STRING)Marshal.PtrToStructure(buf, typeof(UNICODE_STRING));
            if (us.Buffer == IntPtr.Zero) return null;
            return Marshal.PtrToStringUni(us.Buffer);
        }
        finally { Marshal.FreeHGlobal(buf); }
    }

    // returns entries: "Type|pid|name" for every NAMED object, any type
    public static string[] ListAll(int[] pids)
    {
        var names = new List<string>();
        foreach (int pid in pids)
        {
            foreach (var sh in GetHandles(pid))
            {
                IntPtr dup;
                if (Dup(pid, sh.Handle, DUPLICATE_SAME_ACCESS, out dup) == IntPtr.Zero) continue;
                try
                {
                    string name = QueryString(dup, ObjectNameInformation);
                    if (name == null || name.Length == 0) continue;
                    string type = QueryString(dup, ObjectTypeInformation);
                    names.Add((type == null ? "?" : type) + "|" + pid + "|" + name);
                }
                finally { CloseHandle(dup); }
            }
        }
        return names.ToArray();
    }

    public static int CountHandles(int pid)
    {
        return GetHandles(pid).Count;
    }

    public static string[] Probe(int[] pids)
    {
        var res = new List<string>();
        foreach (int pid in pids)
        {
            int err = 0;
            IntPtr proc = OpenProcess(PROCESS_DUP_HANDLE, false, pid);
            if (proc == IntPtr.Zero) err = Marshal.GetLastWin32Error();
            int n = -1;
            if (proc != IntPtr.Zero) { n = GetHandles(pid).Count; CloseHandle(proc); }
            res.Add("pid=" + pid + " open=" + (proc == IntPtr.Zero ? "FAIL" : "OK") + " err=" + err + " handles=" + n);
        }
        return res.ToArray();
    }
}
"@
    Add-Type -TypeDefinition $src -Language CSharp
}

[void][WxDiag]::EnableDebug()

$pids = @(Get-Process WXWork -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
if ($pids.Count -eq 0) { Write-Output 'no WXWork'; return }

Write-Output ('PIDS=' + ($pids -join ','))
Write-Output '=== PROBE ==='
if ($Probe) {
    [WxDiag]::Probe($pids) | ForEach-Object { Write-Output ('  ' + $_) }
    return
}
foreach ($p in $pids) { Write-Output ('  handles pid=' + $p + ' total=' + [WxDiag]::CountHandles($p)) }

$rows = @([WxDiag]::ListAll($pids))
$parsed = $rows | ForEach-Object {
    $parts = $_ -split '\|', 3
    [pscustomobject]@{ type = $parts[0]; pid = $parts[1]; name = $parts[2] }
}

Write-Output ('TOTAL NAMED=' + $parsed.Count)
Write-Output '=== TYPE COUNT ==='
$parsed | Group-Object type | Sort-Object Count -Descending | ForEach-Object { Write-Output ('  ' + $_.Name + ' = ' + $_.Count) }

Write-Output '=== SHARED NAMES (held by >1 pid) ==='
$grouped = $parsed | Group-Object name | Where-Object { $_.Count -gt 1 }
Write-Output ('count=' + @($grouped).Count)
$grouped | Sort-Object Count -Descending | ForEach-Object {
    $t = ($_.Group | Select-Object -ExpandProperty type -Unique) -join '/'
    Write-Output ('  x' + $_.Count + ' [' + $t + '] ' + $_.Name)
}

Write-Output '=== SECTION / DIRECTORY (non-File objects) ==='
$parsed | Where-Object { $_.type -ne 'File' -and $_.type -ne 'Key' } | Sort-Object type, name | ForEach-Object {
    Write-Output ('  [' + $_.type + '] pid=' + $_.pid + ' ' + $_.name)
}
