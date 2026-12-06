<#
.SYNOPSIS
    LocalSend —— Windows 端一键编译入口。

.DESCRIPTION
    真正的逻辑在 support/scripts/build_all.sh 里（macOS / Linux / Windows(Git Bash) 通用）。
    这个包装脚本负责在 Windows 上找到 Git Bash 并转发参数。

    不想装 Git Bash 的话，可以直接用 PowerShell 手工跑：
        cd app
        flutter pub get
        dart run build_runner build
        dart run slang
        flutter build apk --release
        flutter build windows --release

    注意：Windows 上只能编出 Android 和 Windows 两端。
    macOS / Linux 端需要各自的宿主系统（或虚拟机 / WSL2）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File support\scripts\build_all.ps1
    powershell -ExecutionPolicy Bypass -File support\scripts\build_all.ps1 -Targets android,windows
    powershell -ExecutionPolicy Bypass -File support\scripts\build_all.ps1 -Check
#>
[CmdletBinding()]
param(
    # 逗号分隔：android,macos,linux,windows
    [string]$Targets = 'android,macos,linux,windows',
    # 只做工具链自检，不编译
    [switch]$Check,
    # 裁掉内购/捐赠（F-Droid 那一版）
    [switch]$Foss,
    # Android 按 ABI 拆分
    [switch]$SplitApk,
    # 跳过签名
    [switch]$NoSign,
    # 先 flutter clean
    [switch]$Clean
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$scriptRel = 'support/scripts/build_all.sh'

if (-not (Test-Path (Join-Path $repoRoot $scriptRel))) {
    throw "找不到 $scriptRel"
}

# --- 找 Git Bash -----------------------------------------------------------
$bashCandidates = @(
    (Join-Path $env:ProgramFiles 'Git\bin\bash.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Git\bin\bash.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\Git\bin\bash.exe')
)
$bash = $bashCandidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $bash) {
    $cmd = Get-Command bash.exe -ErrorAction SilentlyContinue
    if ($cmd) { $bash = $cmd.Source }
}
if (-not $bash) {
    Write-Host '[错误] 没找到 Git Bash。' -ForegroundColor Red
    Write-Host '       请安装 Git for Windows（https://git-scm.com/download/win），'
    Write-Host '       或者按上面的说明直接用 flutter 命令手工编译。'
    exit 1
}

# --- 组装参数（用相对路径，Git Bash 会继承当前工作目录）--------------------
$bashArgs = @($scriptRel, "--targets=$Targets")
if ($Check)    { $bashArgs += '--check' }
if ($Foss)     { $bashArgs += '--foss' }
if ($SplitApk) { $bashArgs += '--split-apk' }
if ($NoSign)   { $bashArgs += '--no-sign' }
if ($Clean)    { $bashArgs += '--clean' }

Write-Host "[信息] 使用 $bash" -ForegroundColor Cyan
Write-Host "[信息] 目标：$Targets" -ForegroundColor Cyan

Push-Location $repoRoot
try {
    & $bash @bashArgs
    $code = $LASTEXITCODE
} finally {
    Pop-Location
}
exit $code
