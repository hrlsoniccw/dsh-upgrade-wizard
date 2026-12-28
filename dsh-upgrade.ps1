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
  npm 通道：alpha（最新预览版，默认）/ latest（稳定版）/ next / auto（三个通道里取最高版本）。
  stage 通道（0.0.0-stage.x 占位包）一律忽略。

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
  预检 -> 清理全部实例 -> 升级到 alpha 通道最新版 -> 前台启动。

.EXAMPLE
  .\dsh-upgrade.ps1 -Channel latest
  走稳定版通道，升级到 latest 指向的版本。

.EXAMPLE
  .\dsh-upgrade.ps1 -Version 0.2.3-alpha.2 -Background
  升级到指定版本并在后台窗口启动。

.EXAMPLE
  .\dsh-upgrade.ps1 -NoStart
  只做预检、清理和升级，之后自己手动 dsh web。
#>
[CmdletBinding()]
param(
    # auto：在 latest / next / alpha 三个通道里取 semver 最大者（默认仍是 alpha，保持原有习惯）
    [ValidateSet('alpha', 'latest', 'next', 'auto')]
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

# ---------- 版本工具（与图形版向导同一套语义） ----------
# 只认官方三个发布通道；stage 里是 0.0.0-stage.1 这种 CI 占位包（engines/bin 为 null），必须排除
$ChannelWhitelist = @('latest', 'next', 'alpha')

function Get-VerTriple([string]$v) {
    if (-not $v) { return $null }
    $m = [regex]::Match($v.Trim(), '^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?')
    if (-not $m.Success) { return $null }
    $minor = if ($m.Groups[2].Success) { [int]$m.Groups[2].Value } else { 0 }
    $patch = if ($m.Groups[3].Success) { [int]$m.Groups[3].Value } else { 0 }
    return @([int]$m.Groups[1].Value, $minor, $patch)
}

function Compare-Triple($a, $b) {
    for ($i = 0; $i -lt 3; $i++) {
        if ($a[$i] -gt $b[$i]) { return 1 }
        if ($a[$i] -lt $b[$i]) { return -1 }
    }
    return 0
}

function Compare-SemVer([string]$a, [string]$b) {
    $pa = [regex]::Match($a.Trim(), '^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z\.\-]+))?')
    $pb = [regex]::Match($b.Trim(), '^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z\.\-]+))?')
    if (-not $pa.Success -or -not $pb.Success) { return 0 }
    for ($i = 1; $i -le 3; $i++) {
        $x = [int]$pa.Groups[$i].Value; $y = [int]$pb.Groups[$i].Value
        if ($x -gt $y) { return 1 }
        if ($x -lt $y) { return -1 }
    }
    $prea = $pa.Groups[4].Value; $preb = $pb.Groups[4].Value
    if (-not $prea -and -not $preb) { return 0 }
    if (-not $prea) { return 1 }
    if (-not $preb) { return -1 }
    $sa = $prea -split '\.'; $sb = $preb -split '\.'
    for ($i = 0; $i -lt [Math]::Max($sa.Count, $sb.Count); $i++) {
        if ($i -ge $sa.Count) { return -1 }
        if ($i -ge $sb.Count) { return 1 }
        $xn = $sa[$i] -match '^\d+$'; $yn = $sb[$i] -match '^\d+$'
        if ($xn -and $yn) {
            $xi = [int]$sa[$i]; $yi = [int]$sb[$i]
            if ($xi -gt $yi) { return 1 }
            if ($xi -lt $yi) { return -1 }
        }
        elseif ($xn) { return -1 }
        elseif ($yn) { return 1 }
        else {
            if ($sa[$i] -gt $sb[$i]) { return 1 }
            if ($sa[$i] -lt $sb[$i]) { return -1 }
        }
    }
    return 0
}

function Test-Comparator([int[]]$Ver, [string]$Cmp) {
    $m = [regex]::Match($Cmp, '^(>=|<=|>|<|~|\^|=)?\s*v?(\d+(?:\.\d+){0,2})')
    if (-not $m.Success) { return $true }
    $op = $m.Groups[1].Value
    if (-not $op) { $op = '=' }
    $ref = Get-VerTriple $m.Groups[2].Value
    if (-not $ref) { return $true }
    $c = Compare-Triple $Ver $ref
    if ($op -eq '>=') { return ($c -ge 0) }
    if ($op -eq '<=') { return ($c -le 0) }
    if ($op -eq '>') { return ($c -gt 0) }
    if ($op -eq '<') { return ($c -lt 0) }
    if ($op -eq '=') { return ($c -eq 0) }
    if ($op -eq '~') {
        if ($c -lt 0) { return $false }
        return ((Compare-Triple $Ver @($ref[0], ($ref[1] + 1), 0)) -lt 0)
    }
    if ($c -lt 0) { return $false }
    if ($ref[0] -gt 0) { return ((Compare-Triple $Ver @(($ref[0] + 1), 0, 0)) -lt 0) }
    if ($ref[1] -gt 0) { return ((Compare-Triple $Ver @(0, ($ref[1] + 1), 0)) -lt 0) }
    return ((Compare-Triple $Ver @(0, 0, ($ref[2] + 1))) -lt 0)
}

function Test-VersionRange([string]$Version, [string]$Range) {
    $ver = Get-VerTriple $Version
    if (-not $ver) { return $false }
    if (-not $Range) { return $true }
    foreach ($clause in ($Range -split '\|\|')) {
        $parts = @($clause.Trim() -split '\s+' | Where-Object { $_ })
        if ($parts.Count -eq 0) { continue }
        $ok = $true
        foreach ($p in $parts) {
            if (-not (Test-Comparator $ver $p)) { $ok = $false; break }
        }
        if ($ok) { return $true }
    }
    return $false
}

function Get-TagVersion($Tags, [string]$Name) {
    if (-not $Tags) { return '' }
    $prop = $Tags.PSObject.Properties[$Name]
    if (-not $prop) { return '' }
    $v = [string]$prop.Value
    if (-not $v.Trim()) { return '' }
    if ($v.Trim() -match '^0\.0\.0') { return '' }
    if ($v.Trim() -match '-stage\.') { return '' }
    return $v.Trim()
}

function Resolve-TargetVersion($Tags, [string]$Channel) {
    $cands = @()
    foreach ($n in $ChannelWhitelist) {
        $v = Get-TagVersion $Tags $n
        if ($v) { $cands += [pscustomobject]@{ Channel = $n; Version = $v } }
    }
    if ($cands.Count -eq 0) { throw 'npm dist-tags 里没有可用的 latest / next / alpha 版本' }
    $hit = @($cands | Where-Object { $_.Channel -eq $Channel })
    if ($Channel -eq 'auto' -or $hit.Count -eq 0) {
        $best = $cands[0]
        foreach ($c in $cands) { if ((Compare-SemVer $c.Version $best.Version) -gt 0) { $best = $c } }
        return $best.Version
    }
    return $hit[0].Version
}

function Get-NpmDistTags {
    $raw = & $SystemNpm view '@deepseek-ai/dsh' dist-tags --json 2>$null | Out-String
    return ($raw | ConvertFrom-Json)
}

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

# npm 11 默认拦截安装脚本，node-pty / koffi / spawn helper 等原生模块必须显式放行，
# 否则终端与子进程功能会异常。升级与回滚共用同一份名单，避免两处漂移。
$AllowScripts = '--allow-scripts=@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs'

# ---- 0. 预检：只读，不通过就不停服务 ----
Write-Step '0/5 预检（只读）'
if ($Version) {
    $spec = $Version
    $targetVer = $Version
}
else {
    $spec = $Channel
    try { $targetVer = Resolve-TargetVersion (Get-NpmDistTags) $Channel }
    catch { throw "解析目标版本失败：$($_.Exception.Message)" }
    # auto 不是 npm 认识的 tag，解析出具体版本号后再装
    if ($Channel -eq 'auto') { $spec = $targetVer }
}
Write-Host ("目标：@deepseek-ai/dsh@{0}  ->  {1}" -f $spec, $targetVer) -ForegroundColor Gray

$preflightProblems = @()

if (-not (Test-Path $SystemNode)) {
    $preflightProblems += "找不到 Node：$SystemNode"
}
else {
    $nodeVer = (& $SystemNode -v).Trim()
    Write-Host "Node：$nodeVer" -ForegroundColor Green
}

# 目标版本必须真实存在，并拿它自己声明的 engines.node 来判断 Node 是否够用
$engines = ''
try {
    $info = (& $SystemNpm view "@deepseek-ai/dsh@$targetVer" version engines.node --json 2>$null | Out-String).Trim()
    $infoObj = $info | ConvertFrom-Json
    if ($infoObj.engines -and $infoObj.engines.node) { $engines = [string]$infoObj.engines.node }
    elseif ($infoObj -is [string]) { $engines = $infoObj }
}
catch { }

if (-not $engines) {
    $preflightProblems += "取不到 @deepseek-ai/dsh@$targetVer 的 engines.node，无法确认 Node 兼容性（常见于网络不可达或版本不存在）"
}
elseif ($nodeVer) {
    if (Test-VersionRange $nodeVer $engines) {
        Write-Host "Node 满足要求：engines.node $engines" -ForegroundColor Green
    }
    else {
        $preflightProblems += "Node $nodeVer 不满足 engines.node $engines"
    }
}

try {
    $item = Get-Item -LiteralPath (Join-Path $env:APPDATA 'npm') -Force -ErrorAction Stop
    $freeMB = [int64]($item.PSDrive.Free / 1MB)
    if ($freeMB -lt 500) { $preflightProblems += "安装盘可用空间只有 $freeMB MB（要求 ≥ 500 MB）" }
    else { Write-Host "磁盘可用：$freeMB MB" -ForegroundColor Green }
}
catch {
    $preflightProblems += "读取安装盘剩余空间失败：$($_.Exception.Message)"
}

if ($preflightProblems.Count -gt 0) {
    Write-Host '预检未通过，未做任何改动（服务没有被停止）：' -ForegroundColor Red
    foreach ($p in $preflightProblems) { Write-Host "  - $p" -ForegroundColor Red }
    throw '升级前预检未通过'
}
Write-Host '预检通过。' -ForegroundColor Green

# ---- 1. 识别并清理 ----
Write-Step '1/5 识别 dsh 实例与端口'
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
Write-Step '2/5 升级'

$installArgs = @(
    'install', '-g', "@deepseek-ai/dsh@$spec", $AllowScripts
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

# ---- 3. 校验（含版本不符自动回滚） ----
Write-Step '3/5 校验'
if (-not $DryRun) {
    $afterVersion = Get-InstalledVersion
    Write-Host ("版本：{0}  ->  {1}（目标 {2}）" -f $beforeVersion, $afterVersion, $targetVer) -ForegroundColor Green

    if ($targetVer -match '^\d+\.\d+\.\d+' -and $afterVersion -ne $targetVer) {
        Write-Host ("版本不符：期望 {0}，实际 {1}，开始回滚到 {2}" -f $targetVer, $afterVersion, $beforeVersion) -ForegroundColor Red
        if ($beforeVersion -match '^\d+\.\d+\.\d+') {
            & $SystemNpm install -g "@deepseek-ai/dsh@$beforeVersion" $AllowScripts 2>&1 | Write-Host
            $rolledBack = (Get-InstalledVersion)
            Write-Host ("回滚后版本：{0}" -f $rolledBack) -ForegroundColor Yellow
            if ($LASTEXITCODE -ne 0 -or $rolledBack -ne $beforeVersion) {
                throw "升级后版本不符且回滚未成功：期望 $targetVer，当前 $rolledBack。请手动执行：npm i -g @deepseek-ai/dsh@$beforeVersion"
            }
        }
        throw "升级失败：期望 $targetVer，实际 $afterVersion（已回滚到 $beforeVersion）"
    }

    $nodeVer = (& $SystemNode -v).Trim()
    Write-Host ("Node：{0}（目标包要求 {1}）" -f $nodeVer, $engines) -ForegroundColor Green
    Write-Host ("入口：{0}" -f $DshCmd)
}

# ---- 4. 启动 ----
Write-Step '4/5 启动'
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
