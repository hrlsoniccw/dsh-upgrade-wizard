<#
.SYNOPSIS
  DeepSeek Harness 一键维护脚本：清理所有 dsh 实例与端口 -> 升级 -> 重启 Web UI。

.DESCRIPTION
  解决两个常见痛点：
  1. 多个 dsh web 实例互抢 3080 端口，导致 startup failed: EADDRINUSE；
  2. 升级时旧进程占用安装目录，导致 npm EBUSY。
  脚本会先按「进程树 + 端口」双重识别，把 dsh 全部实例连同子进程（PowerBI MCP、
  工具运行时 pwsh 等）一起停掉，确认端口释放后再执行 npm 全局升级，最后启动。

.PARAMETER Channel
  npm 通道：alpha（最新预览版，默认）/ latest（稳定版）/ next。

.PARAMETER Version
  精确版本号，例如 0.2.3-alpha.2。指定后忽略 Channel。

.PARAMETER NoStart
  只清理 + 升级，不启动 dsh web。

.PARAMETER Background
  升级后用新窗口在后台启动，不占用当前终端。

.PARAMETER DryRun
  只打印将要执行的动作，不做任何实际修改（安全演练）。

.EXAMPLE
  .\dsh-upgrade.ps1
  清理全部实例 -> 升级到 alpha 通道最新版 -> 前台启动。

.EXAMPLE
  .\dsh-upgrade.ps1 -Version 0.2.3-alpha.2 -Background
  升级到指定版本并在后台窗口启动。

.EXAMPLE
  .\dsh-upgrade.ps1 -NoStart
  只清理和升级，之后自己手动 dsh web。
#>
[CmdletBinding()]
param(
    [ValidateSet('alpha', 'latest', 'next')]
    [string]$Channel = 'alpha',

    [string]$Version,

    [switch]$NoStart,
    [switch]$Background,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# ---------- 路径常量 ----------
# 注意：系统里可能同时存在豆包沙盒自带 npm，这里强制使用官方 Node 的 npm，
# 保证安装目标始终是 C:\Users\HP\AppData\Roaming\npm（dsh 的实际安装位置）。
$SystemNpm  = 'C:\Program Files\nodejs\npm.cmd'
$SystemNode = 'C:\Program Files\nodejs\node.exe'
$DshCmd     = Join-Path $env:APPDATA 'npm\dsh.cmd'
$DshPkgJson = Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai\dsh\package.json'

# dsh 已知监听端口：Web UI 默认 3080；billion-context 内部服务 18788
$KnownPorts = @(3080, 18788)

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}

# 读取当前已安装版本
function Get-InstalledVersion {
    if (Test-Path $DshPkgJson) {
        return (Get-Content $DshPkgJson -Raw | ConvertFrom-Json).version
    }
    return '未安装'
}

# ---------- 识别：根进程 ----------
# 同时用两种特征，避免漏杀：
#   A. node.exe 的命令行包含 dsh 安装目录 / profile 目录 / billion-context
#   B. 任何占用 3080 / 18788 的监听进程
function Get-DshRootPids {
    $all = Get-CimInstance Win32_Process
    $roots = @()

    $nodeDsh = $all | Where-Object {
        $_.Name -eq 'node.exe' -and $_.CommandLine -and (
            $_.CommandLine -match '@deepseek-ai\\dsh' -or
            $_.CommandLine -match '\.dsh\\profiles' -or
            $_.CommandLine -match 'billion-context'
        )
    }
    $roots += @($nodeDsh.ProcessId)

    try {
        $portOwners = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -in $KnownPorts } |
            Select-Object -ExpandProperty OwningProcess -Unique
        $roots += @($portOwners)
    } catch { }

    return @($roots | Where-Object { $_ -and $_ -ne 0 } | Sort-Object -Unique)
}

# ---------- 识别：整棵进程树 ----------
# dsh 会派生 PowerBI MCP、pwsh 工具进程等子进程，必须递归一并停掉。
function Get-ProcessTree([int[]]$RootPids) {
    $all = Get-CimInstance Win32_Process
    $tree = [System.Collections.Generic.List[int]]::new()
    $queue = [System.Collections.Generic.Queue[int]]::new()

    foreach ($procId in $RootPids) {
        if (-not $tree.Contains($procId)) { $tree.Add($procId); $queue.Enqueue($procId) }
    }

    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        foreach ($child in ($all | Where-Object { $_.ParentProcessId -eq $cur })) {
            if (-not $tree.Contains($child.ProcessId)) {
                $tree.Add($child.ProcessId)
                $queue.Enqueue($child.ProcessId)
            }
        }
    }
    return $tree
}

# ---------- 自我保护 ----------
# 如果本脚本恰好是在 dsh 的终端工具里运行，它的父进程就是 dsh，
# 直接杀父会把自己也杀掉。这里收集自身及全部祖先 PID 并排除。
function Get-SelfAndAncestors {
    $chain = [System.Collections.Generic.HashSet[int]]::new()
    $cur = $PID
    while ($cur -and $cur -ne 0) {
        [void]$chain.Add($cur)
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $cur" -ErrorAction SilentlyContinue
        if (-not $proc) { break }
        $parent = [int]$proc.ParentProcessId
        if ($parent -eq 0 -or $chain.Contains($parent)) { break }
        $cur = $parent
    }
    return $chain
}

# ================= 主流程 =================
$beforeVersion = Get-InstalledVersion
Write-Host "当前 dsh 版本：$beforeVersion" -ForegroundColor Green

# ---- 1. 识别并清理 ----
Write-Step '1/4 识别 dsh 实例与端口'
$roots = Get-DshRootPids
$exclude = Get-SelfAndAncestors

if ($roots.Count -eq 0) {
    Write-Host '没有发现正在运行的 dsh 实例。' -ForegroundColor DarkGray
    $tree = @()
}
else {
    $tree = Get-ProcessTree $roots
    $tree = @($tree | Where-Object { -not $exclude.Contains($_) })
    $all = Get-CimInstance Win32_Process

    foreach ($procId in $tree) {
        $p = $all | Where-Object { $_.ProcessId -eq $procId }
        if ($p) {
            $cmd = ''
            if ($p.CommandLine) { $cmd = $p.CommandLine.Substring(0, [Math]::Min(90, $p.CommandLine.Length)) }
            Write-Host ('  PID {0,-6} {1,-16} {2}' -f $procId, $p.Name, $cmd)
        }
    }
    Write-Host ("共 {0} 个进程待停止。" -f $tree.Count) -ForegroundColor Yellow
}

if (-not $DryRun -and $tree.Count -gt 0) {
    foreach ($procId in $tree) {
        Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
    }

    # 等待端口真正释放，最长 15 秒
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        $busy = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -in $KnownPorts }
        if (-not $busy) { break }
        Start-Sleep -Milliseconds 500
    }

    $busy = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -in $KnownPorts }
    if ($busy) {
        Write-Host '警告：以下端口仍被占用（可能不是 dsh 进程）：' -ForegroundColor Yellow
        $busy | Select-Object LocalAddress, LocalPort, OwningProcess | Format-Table -AutoSize | Out-String | Write-Host
        Write-Host '可用 dsh web --port 3081 换端口启动。' -ForegroundColor Yellow
    }
    else {
        Write-Host ('端口已释放：' + ($KnownPorts -join ', ')) -ForegroundColor Green
    }
}

# ---- 2. 升级 ----
Write-Step '2/4 升级'
$spec = if ($Version) { $Version } else { $Channel }

# allow-scripts 必须显式放行，否则 node-pty / koffi / spawn helper 等原生模块不会编译，
# 表现为终端和子进程功能异常（npm 11 默认拦截安装脚本）。
$installArgs = @(
    'install', '-g', "@deepseek-ai/dsh@$spec",
    '--allow-scripts=@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs'
)

if ($DryRun) {
    Write-Host ('将执行："{0}" {1}' -f $SystemNpm, ($installArgs -join ' ')) -ForegroundColor Gray
}
else {
    Write-Host ("升级目标：@deepseek-ai/dsh@$spec（可能需要几分钟）") -ForegroundColor Gray
    & $SystemNpm @installArgs 2>&1 | Write-Host
    if ($LASTEXITCODE -ne 0) {
        throw "npm 升级失败，退出码 $LASTEXITCODE。请检查上面的 npm 报错（常见为 EBUSY 或网络问题）。"
    }
}

# ---- 3. 校验 ----
Write-Step '3/4 校验'
if (-not $DryRun) {
    $afterVersion = Get-InstalledVersion
    $nodeVer = (& $SystemNode -v).Trim()
    Write-Host ("版本：{0}  ->  {1}" -f $beforeVersion, $afterVersion) -ForegroundColor Green
    Write-Host ("Node：{0}（0.2.3+ 要求 ^24.22.3 或 >=26.13.1）" -f $nodeVer) -ForegroundColor Green
    Write-Host ("入口：{0}" -f $DshCmd)
}

# ---- 4. 启动 ----
Write-Step '4/4 启动'
if ($NoStart) {
    Write-Host '已跳过启动（-NoStart）。需要时手动执行：dsh web' -ForegroundColor Yellow
}
elseif ($DryRun) {
    Write-Host '将启动：dsh web' -ForegroundColor Gray
}
elseif ($Background) {
    # 新窗口后台启动，不占用当前终端
    Start-Process -FilePath $DshCmd -ArgumentList 'web' -WorkingDirectory (Get-Location).Path
    Write-Host '已在后台窗口启动 dsh web，终端里会打印访问地址。' -ForegroundColor Green
}
else {
    Write-Host '前台启动 dsh web，按 Ctrl+C 退出...' -ForegroundColor Gray
    & $DshCmd web
}
