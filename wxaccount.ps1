# wxaccount.ps1 — 企业微信多账号引擎（独立数据目录方案）
#
# 原理（本机 5.0.13.8035 实测确认）：
#   企业微信的数据根目录 = %USERPROFILE%\Documents\WXWork（账号数据、CEF profile）
#                        + %APPDATA%\Tencent\WXWork（日志、缓存、运行时）
#   这两个路径都由环境变量解析。只要给子进程换掉 USERPROFILE / APPDATA / LOCALAPPDATA，
#   它就会在指定目录里重建一整套私有数据（含登录态），与其它实例完全隔离。
#   不需要动互斥体、不需要注册表、不需要第三方工具。
#
# 已实测：主实例（真实用户目录）运行时，再用独立目录启动第二个实例，
#         新实例正常出窗口，且认的是自己的数据目录。

function Get-WxExe {
    $exe = $null
    $key = 'HKCU:\Software\Tencent\WXWork'
    if (Test-Path $key) {
        $exe = (Get-ItemProperty $key -Name Executable -ErrorAction SilentlyContinue).Executable
    }
    if (-not $exe -or -not (Test-Path $exe)) {
        foreach ($p in @('C:\Program Files (x86)\WXWork\WXWork.exe', 'C:\Program Files\WXWork\WXWork.exe')) {
            if (Test-Path $p) { $exe = $p; break }
        }
    }
    return $exe
}

function Initialize-WxHome {
    param([string]$HomeDir)
    foreach ($d in @('Documents', 'AppData\Roaming', 'AppData\Local', 'AppData\Local\Temp')) {
        $full = Join-Path $HomeDir $d
        if (-not (Test-Path $full)) {
            New-Item -ItemType Directory -Force -Path $full | Out-Null
        }
    }
}

function Get-WxHomeSize {
    param([string]$HomeDir)
    if (-not $HomeDir -or -not (Test-Path $HomeDir)) { return 0 }
    $s = (Get-ChildItem $HomeDir -Recurse -File -Force -ErrorAction SilentlyContinue |
          Measure-Object Length -Sum).Sum
    if (-not $s) { return 0 }
    return [int64]$s
}

function Start-WxAccount {
    param([string]$HomeDir)
    $exe = Get-WxExe
    if (-not $exe) { throw '找不到企业微信主程序（WXWork.exe）' }
    Initialize-WxHome $HomeDir

    $vars = @('USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'HOMEDRIVE', 'HOMEPATH', 'TEMP', 'TMP')
    $backup = @{}
    foreach ($n in $vars) { $backup[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }

    try {
        $env:USERPROFILE  = $HomeDir
        $env:APPDATA      = Join-Path $HomeDir 'AppData\Roaming'
        $env:LOCALAPPDATA = Join-Path $HomeDir 'AppData\Local'
        $env:TEMP         = Join-Path $HomeDir 'AppData\Local\Temp'
        $env:TMP          = $env:TEMP
        $drive = [IO.Path]::GetPathRoot($HomeDir).TrimEnd('\')
        $env:HOMEDRIVE    = $drive
        $env:HOMEPATH     = $HomeDir.Substring($drive.Length)
        $proc = Start-Process -FilePath $exe -PassThru -ErrorAction Stop
    }
    finally {
        foreach ($n in $backup.Keys) {
            if ($null -eq $backup[$n]) {
                Remove-Item -Path ('Env:' + $n) -ErrorAction SilentlyContinue
            }
            else {
                Set-Item -Path ('Env:' + $n) -Value $backup[$n] -ErrorAction SilentlyContinue
            }
        }
    }
    # 把 pid 记进槽位目录：登录后 setting.json 会从 temp_profile_<pid>_ 变成账号哈希，
    # 光靠它认不回进程，所以自己留一份（带启动时间，防止进程号被复用后误认）
    try {
        $pi = Get-Process -Id $proc.Id -ErrorAction Stop
        $rec = [pscustomobject]@{ pid = $proc.Id; start = $pi.StartTime.ToString('o') }
        ($rec | ConvertTo-Json -Compress) | Set-Content -Path (Join-Path $HomeDir '.wb_pid') -Encoding UTF8
    }
    catch { }
    return $proc
}

function Wait-WxWindow {
    param([System.Diagnostics.Process]$Proc, [int]$TimeoutSec = 25)
    if (-not $Proc) { return $false }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            if ($Proc.HasExited) { return $false }
            $Proc.Refresh()
            if ($Proc.MainWindowHandle -ne 0) { return $true }
        }
        catch { return $false }
        Start-Sleep -Milliseconds 400
    }
    return $false
}

function Test-WxProcAlive {
    param($ProcessId)
    if (-not $ProcessId -or $ProcessId -eq 0) { return $false }
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    return [bool]$p
}

function Stop-WxAccount {
    param($ProcessId)
    if (-not $ProcessId -or $ProcessId -eq 0) { return $false }
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    try { Stop-Process -Id $ProcessId -Force -ErrorAction Stop; return $true } catch { return $false }
}

function Clear-WxHome {
    param([string]$HomeDir, [string]$Root)
    # 只允许删 Root 之下的目录，防止误删
    if (-not $HomeDir -or -not $Root) { return $false }
    $h = [IO.Path]::GetFullPath($HomeDir).TrimEnd('\')
    $r = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    if (-not $h.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if (-not (Test-Path $h)) { return $true }
    try { Remove-Item -LiteralPath $h -Recurse -Force -ErrorAction Stop; return $true } catch { return $false }
}
