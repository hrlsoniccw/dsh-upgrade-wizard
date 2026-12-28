<#
  dsh-upgrade-gui.ps1
  DeepSeek Harness 图形化升级向导

  流程：
    第 1 步  显示当前版本（CLI + 桌面版），选目标通道（latest / next / alpha / auto）
    第 2 步  点「下一步」查 npm 版本，按所选通道算出目标版本（跨通道取最大时也排除 0.0.0-stage 占位包）
    第 3 步  升级前预检：Node 版本是否满足目标包 engines、registry 可达、目标版本存在、磁盘余量、安装目录可写
            任何一项不通过都在这里中止，服务不会被停
    第 4 步  有新版则询问是否升级；确认后先把当前版本打成 tarball 缓存（用于回滚），再停止所有 dsh 实例与端口
    第 5 步  执行 npm 升级（进度条 + 百分比）
    第 6 步  启动 dsh web 并做健康检查：包版本 / dsh --version / 3080 监听 / token 地址 / 插件加载报错
            健康检查不通过 -> 自动回滚到旧版本并重新拉起服务
    任何环节失败：界面提示 + 生成结构化错误日志，方便交给 AI Agent 分析
#>
param(
    # 冒烟测试：启动 3 秒后自动关闭窗口，用于验证脚本能否正常构建 UI
    [switch]$SmokeTest,
    # 命令行自检：只输出当前/最新版本对比后退出，不建窗口
    [switch]$CliCheck
)

$ErrorActionPreference = 'Stop'

# ---------------- 常量 ----------------
$Npm        = 'C:\Program Files\nodejs\npm.cmd'       # 强制使用系统 npm，避免装到沙盒目录
$SystemNode = 'C:\Program Files\nodejs\node.exe'
$DshCmd     = Join-Path $env:APPDATA 'npm\dsh.cmd'
$DshPkg     = Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai\dsh\package.json'
$DesktopDir = Join-Path $env:LOCALAPPDATA 'Programs\DeepSeek Harness'
$KnownPorts = @(3080, 18788)                            # Web UI / billion-context
$WorkDir    = Join-Path $env:USERPROFILE 'Desktop'      # dsh web 的默认工作区

$RootDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$LogDir  = Join-Path $RootDir 'logs'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$PkgCache = Join-Path $LogDir 'pkgcache'                # 回滚用的旧版本 tarball 缓存

$script:RunLog      = Join-Path $LogDir ('dsh-upgrade-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$script:LogLines    = @()
$script:Stage       = 'init'
$script:TargetVer   = ''
$script:LastError   = $null
$script:NpmStdout   = ''
$script:NpmStderr   = ''
$script:WebUrl      = ''
$script:WebStdErrPath = ''
$script:BeforeVer   = ''

# ---------------- 通用函数 ----------------
function Add-Log([string]$Line) {
    $ts = Get-Date -Format 'HH:mm:ss'
    $entry = "[$ts] $Line"
    $script:LogLines += $entry
    try { Add-Content -LiteralPath $script:RunLog -Value $entry -Encoding utf8 } catch { }
    if ($script:txtLog) {
        $script:txtLog.AppendText($entry + "`r`n")
        if ($script:txtLog.TextLength -gt 120000) {
            # 防止日志无限增长拖慢界面
            $script:txtLog.Text = $script:txtLog.Text.Substring($script:txtLog.TextLength - 60000)
        }
        $script:txtLog.SelectionStart = $script:txtLog.TextLength
        $script:txtLog.ScrollToCaret()
    }
}

function Set-Progress([int]$Value, [string]$Text) {
    $v = [Math]::Max(0, [Math]::Min(100, $Value))
    $script:progress.Value = $v
    $script:lblPercent.Text = "$v%"
    if ($Text) { $script:lblStatus.Text = $Text }
    [System.Windows.Forms.Application]::DoEvents()
}

function Get-InstalledVersion {
    if (Test-Path $DshPkg) {
        try { return (Get-Content $DshPkg -Raw | ConvertFrom-Json).version } catch { return '读取失败' }
    }
    return '未安装'
}

# 简化 semver：支持 x.y.z 与 x.y.z-<prerelease>
function ConvertTo-VerParts([string]$v) {
    $m = [regex]::Match($v.Trim(), '^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z\.\-]+))?')
    if (-not $m.Success) { throw "无法解析版本号：$v" }
    return @{
        major = [int]$m.Groups[1].Value
        minor = [int]$m.Groups[2].Value
        patch = [int]$m.Groups[3].Value
        pre   = $m.Groups[4].Value
    }
}

function Compare-SemVer([string]$a, [string]$b) {
    $pa = ConvertTo-VerParts $a
    $pb = ConvertTo-VerParts $b
    foreach ($k in 'major', 'minor', 'patch') {
        if ($pa[$k] -gt $pb[$k]) { return 1 }
        if ($pa[$k] -lt $pb[$k]) { return -1 }
    }
    $prea = $pa.pre
    $preb = $pb.pre
    if (-not $prea -and -not $preb) { return 0 }
    if (-not $prea) { return 1 }      # 正式版大于同号预发布版
    if (-not $preb) { return -1 }

    $sa = $prea -split '\.'
    $sb = $preb -split '\.'
    for ($i = 0; $i -lt [Math]::Max($sa.Count, $sb.Count); $i++) {
        if ($i -ge $sa.Count) { return -1 }
        if ($i -ge $sb.Count) { return 1 }
        $x = $sa[$i]; $y = $sb[$i]
        $xn = $x -match '^\d+$'; $yn = $y -match '^\d+$'
        if ($xn -and $yn) {
            $xi = [int]$x; $yi = [int]$y
            if ($xi -gt $yi) { return 1 }
            if ($xi -lt $yi) { return -1 }
        }
        elseif ($xn) { return -1 }   # 数字段小于字母段
        elseif ($yn) { return 1 }
        else {
            if ($x -gt $y) { return 1 }
            if ($x -lt $y) { return -1 }
        }
    }
    return 0
}

# ---- 版本号工具：三元组 / semver 区间（用于校验 Node 是否满足 engines.node） ----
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

# 支持 >= <= > < = ~ ^ 六种比较符；Node 的 engines 实际只用到 ≥/^，这里按需覆盖
function Test-Comparator([int[]]$Ver, [string]$Cmp) {
    $m = [regex]::Match($Cmp, '^(>=|<=|>|<|~|\^|=)?\s*v?(\d+(?:\.\d+){0,2})')
    if (-not $m.Success) { return $true }      # 无法识别就别拦人，交给 npm 自己报错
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
    # ^x.y.z：x>0 时上限 (x+1).0.0；x=0 且 y>0 时上限 0.(y+1).0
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

# ---- 通道选择：只认官方三个发布通道 ----
# stage 通道里出现的是 CI 占位包（0.0.0-stage.1，engines/bin 均为 null、零依赖），
# 一律过滤，避免"跨通道取最大版本"时被 0.0.0 这种非法候选带偏。
$ChannelWhitelist = @('latest', 'next', 'alpha')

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

# 返回 @{ Version；Source；Candidates }；Channel 传 auto 时在三个通道里取 semver 最大
function Resolve-TargetVersion($Tags, [string]$Channel) {
    $cands = @()
    foreach ($n in $ChannelWhitelist) {
        $v = Get-TagVersion $Tags $n
        if ($v) { $cands += [pscustomobject]@{ Channel = $n; Version = $v } }
    }
    if ($cands.Count -eq 0) {
        throw 'npm dist-tags 里没有可用的 latest / next / alpha 版本（可能网络异常或包已下架）'
    }

    $hit = @($cands | Where-Object { $_.Channel -eq $Channel })
    if ($Channel -eq 'auto' -or $hit.Count -eq 0) {
        $best = $cands[0]
        foreach ($c in $cands) {
            if ((Compare-SemVer $c.Version $best.Version) -gt 0) { $best = $c }
        }
        $why = if ($Channel -eq 'auto') { '多通道取最高' } else { "所选通道 $Channel 不可用，已回退到最高可用" }
        return [pscustomobject]@{ Version = $best.Version; Source = ("{0}（{1} 通道）" -f $why, $best.Channel); Candidates = $cands }
    }
    return [pscustomobject]@{ Version = $hit[0].Version; Source = ("{0} 通道" -f $hit[0].Channel); Candidates = $cands }
}

# ---- 桌面版版本（Electron 安装目录里的 version 文本文件） ----
function Get-DesktopVersion {
    $files = @(
        (Join-Path $DesktopDir 'version'),
        (Join-Path $DesktopDir 'resources\app\package.json')
    )
    foreach ($f in $files) {
        if (-not (Test-Path $f)) { continue }
        try {
            $raw = (Get-Content -LiteralPath $f -Raw -ErrorAction Stop)
            if ($f -like '*.json') { $raw = (($raw | ConvertFrom-Json).version) }
            $m = [regex]::Match([string]$raw, '\d+\.\d+\.\d+(?:-[0-9A-Za-z\.\-]+)?')
            if ($m.Success) { return $m.Value }
        }
        catch { }
    }
    return ''
}

function Get-DesktopNote([string]$CliVer, [string]$DeskVer) {
    if (-not $DeskVer) { return '桌面版：未检测到安装' }
    try {
        $d = ConvertTo-VerParts $DeskVer
        if ($CliVer -notmatch '^\d') { return ("桌面版：{0}（请在桌面版应用内更新）" -f $DeskVer) }
        $c = ConvertTo-VerParts $CliVer
        # 0.2.x -> 0.4.x 差的是次版本号，别把 minor 差说成"大版本"
        $majorGap = $c.major - $d.major
        $minorGap = $c.minor - $d.minor
        if ($majorGap -ge 1) {
            return ("桌面版：{0}（比 CLI 落后 {1} 个大版本，请在桌面版应用内更新）" -f $DeskVer, $majorGap)
        }
        if ($majorGap -eq 0 -and $minorGap -ge 1) {
            return ("桌面版：{0}（比 CLI 落后 {1} 个版本，请在桌面版应用内更新）" -f $DeskVer, $minorGap)
        }
        return ("桌面版：{0}" -f $DeskVer)
    }
    catch { return ("桌面版：{0}" -f $DeskVer) }
}

function Get-CurrentVersionText {
    $cli = Get-InstalledVersion
    $desk = Get-DesktopVersion
    return "CLI 版本：$cli    桌面版：$(if ($desk) { $desk } else { '未检测到' })"
}

# 查询 npm dist-tags，30 秒超时
function Get-NpmTags {
    $out = Join-Path $env:TEMP ('dsh-tags-{0}.json' -f [guid]::NewGuid().ToString('N'))
    $err = "$out.err"
    $p = Start-Process -FilePath $Npm -ArgumentList @('view', '@deepseek-ai/dsh', 'dist-tags', '--json') `
        -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden -PassThru
    $finished = $p.WaitForExit(30000)
    if (-not $finished) {
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        throw '检查 npm 版本超时（30 秒），请检查网络或 npm 镜像'
    }
    $raw = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
    $errText = Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    if (-not $raw) { throw "npm view 返回为空。$errText" }
    return $raw | ConvertFrom-Json
}

# ---------------- dsh 进程识别 ----------------
function Get-DshRootPids {
    $all = Get-CimInstance Win32_Process
    $roots = @()

    $roots += @(($all | Where-Object {
        $_.Name -eq 'node.exe' -and $_.CommandLine -and (
            $_.CommandLine -match '@deepseek-ai\\dsh' -or
            $_.CommandLine -match '\.dsh\\profiles' -or
            $_.CommandLine -match 'billion-context'
        )
    }).ProcessId)

    try {
        $roots += @((Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -in $KnownPorts } |
            Select-Object -ExpandProperty OwningProcess -Unique))
    } catch { }

    return @($roots | Where-Object { $_ -and $_ -ne 0 } | Sort-Object -Unique)
}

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

# 自身及祖先 PID，避免在 dsh 内部运行时把自己杀掉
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

# ---------------- 核心步骤 ----------------
function Stop-Instances {
    $roots = Get-DshRootPids
    if ($roots.Count -eq 0) { Add-Log '没有发现正在运行的 dsh 实例'; return 0 }

    $tree = Get-ProcessTree $roots
    $exclude = Get-SelfAndAncestors
    $tree = @($tree | Where-Object { -not $exclude.Contains($_) })
    if ($tree.Count -eq 0) { Add-Log '检测到的进程均为当前脚本自身，跳过'; return 0 }

    $n = $tree.Count
    Add-Log ("发现 {0} 个 dsh 相关进程（含子进程），开始停止" -f $n)
    $i = 0
    foreach ($procId in $tree) {
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        $name = if ($proc) { $proc.ProcessName } else { '已退出' }
        Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        $i++
        Add-Log ("  停止 PID {0} ({1})" -f $procId, $name)
        Set-Progress ([int](8 + 7 * ($i / $n))) ("停止实例 {0}/{1}" -f $i, $n)
    }

    # 等待端口释放，最长 15 秒
    for ($k = 0; $k -lt 30; $k++) {
        Start-Sleep -Milliseconds 500
        [System.Windows.Forms.Application]::DoEvents()
        $busy = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -in $KnownPorts }
        if (-not $busy) { break }
    }
    $busy = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -in $KnownPorts }
    if ($busy) {
        $ports = ($busy | ForEach-Object { "$($_.LocalPort)(PID $($_.OwningProcess))" }) -join ', '
        Add-Log "警告：端口仍被占用：$ports"
    }
    else {
        Add-Log ('端口已释放：' + ($KnownPorts -join ', '))
    }
    return $n
}

function Invoke-NpmInstall([string]$Spec) {
    $out = Join-Path $env:TEMP ('dsh-npm-{0}.out' -f [guid]::NewGuid().ToString('N'))
    $err = "$out.err"
    # Spec 可以是通道名（latest/next/alpha）、精确版本号、@scope/name@ver，或本地 .tgz 路径（回滚用）
    $pkgArg = if ($Spec -match '^@deepseek-ai/' -or $Spec -match '\.tgz$') { $Spec } else { "@deepseek-ai/dsh@$Spec" }
    $args = @(
        'install', '-g', $pkgArg,
        '--allow-scripts=@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs'
    )
    Add-Log ('执行："{0}" {1}' -f $Npm, ($args -join ' '))
    $p = Start-Process -FilePath $Npm -ArgumentList $args `
        -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden -PassThru

    $start = Get-Date
    $estimateSec = 360   # 经验值：全局安装约 5-10 分钟，用于换算百分比
    while ($true) {
        $exited = $false
        try { $exited = $p.HasExited } catch { $exited = $true }
        if ($exited) { break }

        $elapsed = ((Get-Date) - $start).TotalSeconds
        $ratio = [Math]::Min(1.0, $elapsed / $estimateSec)
        $pct = [int](15 + 73 * $ratio)

        $tail = Get-Content -LiteralPath $out -Tail 1 -ErrorAction SilentlyContinue
        $status = ('正在安装依赖（已用 {0:N0}s）' -f $elapsed)
        if ($tail) { $status = $status + '：' + (($tail -join ' ').Trim()) }
        if ($status.Length -gt 110) { $status = $status.Substring(0, 110) }
        Set-Progress $pct $status
        Start-Sleep -Milliseconds 500
    }

    $p.WaitForExit()
    $code = $p.ExitCode
    $script:NpmStdout = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
    $script:NpmStderr = Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue
    $script:NpmLogPath = $out
    if ($code -ne 0) {
        $tailErr = ($script:NpmStderr -split "`r?`n" | Where-Object { $_ -and $_.Trim() } | Select-Object -Last 8) -join ' | '
        throw ("npm 安装失败，退出码 {0}。错误摘要：{1}" -f $code, $tailErr)
    }
}

# ---------------- 预检（升级前只读检查，不通过就不动服务） ----------------
function New-PreflightItem([string]$Name, [bool]$Ok, [string]$Detail) {
    return [pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail }
}

function Invoke-NpmQuery([string[]]$NpmArgs, [int]$TimeoutSec = 45) {
    $out = Join-Path $env:TEMP ('dsh-q-{0}.txt' -f [guid]::NewGuid().ToString('N'))
    $err = "$out.err"
    $p = Start-Process -FilePath $Npm -ArgumentList $NpmArgs `
        -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
        throw "npm 查询超时（$TimeoutSec 秒）"
    }
    $raw = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
    $errText = Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    if (-not $raw) { throw "npm 返回为空。$errText" }
    return $raw
}

function Invoke-Preflight([string]$TargetSpec) {
    $items = New-Object System.Collections.Generic.List[object]
    $resolved = ''
    $engines = ''

    # 1) npm / Node 可执行文件
    $npmPathOk = Test-Path $Npm
    $nodePathOk = Test-Path $SystemNode
    $nodeVer = ''
    if ($nodePathOk) {
        try { $nodeVer = (& $SystemNode -v).Trim() } catch { $nodePathOk = $false; $nodeVer = '' }
    }
    $items.Add((New-PreflightItem 'Node 可执行文件' $nodePathOk $(if ($nodePathOk) { "$SystemNode（$nodeVer）" } else { "找不到：$SystemNode" })))

    # 2) registry 可达 + 目标版本真实存在 + 目标包的 engines.node（一次 npm view 取齐）
    $regOk = $false
    $regDetail = ''
    if ($npmPathOk) {
        try {
            $raw = @(Invoke-NpmQuery @('view', "@deepseek-ai/dsh@$TargetSpec", 'version', 'engines.node', '--json') 45)
            $obj = ($raw -join '') | ConvertFrom-Json
            if ($obj -is [array]) { $obj = $obj[0] }
            $resolved = [string]$obj.version
            if ($obj.engines -and $obj.engines.node) { $engines = [string]$obj.engines.node }
            $regOk = ($resolved -and $resolved -match '^\d+\.\d+\.\d+')
            $regDetail = if ($regOk) { "目标版本 $resolved 存在" } else { 'npm 未返回版本号' }
        }
        catch { $regDetail = "npm 查询失败：$($_.Exception.Message)" }
    }
    else { $regDetail = "找不到 npm：$Npm" }
    $items.Add((New-PreflightItem 'npm registry 可达 / 目标版本存在' $regOk $regDetail))

    # 3) Node 版本是否满足目标包 engines.node
    $nodeOk = $false
    $nodeDetail = '取不到目标包 engines.node，无法确认 Node 兼容性'
    if ($regOk -and $engines -and $nodeVer) {
        $nodeOk = Test-VersionRange $nodeVer $engines
        $nodeDetail = if ($nodeOk) { "Node $nodeVer 满足 engines.node $engines" } else { "Node $nodeVer 不满足 engines.node $engines，请先升级 Node" }
    }
    elseif (-not $nodePathOk) { $nodeDetail = 'Node 不存在，无法校验' }
    elseif (-not $regOk) { $nodeDetail = 'registry 查询失败，无法取到 engines.node' }
    $items.Add((New-PreflightItem 'Node 版本满足目标包要求' $nodeOk $nodeDetail))

    # 4) 磁盘余量（全局安装目录所在盘）
    $globalDir = Join-Path $env:APPDATA 'npm'
    $diskOk = $false
    $diskDetail = ''
    try {
        $anchor = if (Test-Path $globalDir) { $globalDir } else { $env:APPDATA }
        $item = Get-Item -LiteralPath $anchor -Force -ErrorAction Stop
        $free = $item.PSDrive.Free
        if ($null -eq $free) { throw '取不到该盘的剩余空间' }
        $freeMB = [int64]($free / 1MB)
        $diskOk = ($freeMB -ge 500)
        $diskDetail = "安装盘 $($item.PSDrive.Name) 可用 $freeMB MB（要求 ≥ 500 MB）"
    }
    catch { $diskDetail = "读取磁盘余量失败：$($_.Exception.Message)" }
    $items.Add((New-PreflightItem '磁盘余量' $diskOk $diskDetail))

    # 5) 全局安装目录可写
    $writeOk = $false
    $writeDetail = ''
    try {
        if (-not (Test-Path $globalDir)) { throw "全局安装目录不存在：$globalDir" }
        $probe = Join-Path $globalDir ('.dsh-wizard-write-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
        Set-Content -LiteralPath $probe -Value 'ok' -Encoding ascii -ErrorAction Stop
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        $writeOk = $true
        $writeDetail = "可写：$globalDir"
    }
    catch { $writeDetail = "不可写：$($_.Exception.Message)" }
    $items.Add((New-PreflightItem '全局安装目录可写' $writeOk $writeDetail))

    $allOk = -not ($items | Where-Object { -not $_.Ok })
    return [pscustomobject]@{ Ok = $allOk; Items = $items; Resolved = $resolved; Engines = $engines }
}

# ---------------- 回滚支持 ----------------
function Save-CurrentTarball([string]$Ver) {
    if ($Ver -notmatch '^\d+\.\d+\.\d+') { Add-Log '当前版本不是具体版本号，跳过缓存（回滚将按版本号重装）'; return '' }
    try {
        if (-not (Test-Path $PkgCache)) { New-Item -ItemType Directory -Path $PkgCache -Force | Out-Null }
        $raw = @(Invoke-NpmQuery @('pack', "@deepseek-ai/dsh@$Ver", '--pack-destination', $PkgCache, '--json') 120)
        $obj = ($raw -join '') | ConvertFrom-Json
        if ($obj -is [array]) { $obj = $obj[0] }
        $file = [string]$obj.filename
        if ($file) {
            $tgz = Join-Path $PkgCache $file
            if (Test-Path $tgz) {
                Add-Log "已缓存当前版本：$tgz"
                # 只保留最近 3 个 tarball
                Get-ChildItem $PkgCache -Filter '*.tgz' -File -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending | Select-Object -Skip 3 |
                    Remove-Item -Force -ErrorAction SilentlyContinue
                return $tgz
            }
        }
        Add-Log '缓存当前版本失败：npm pack 未返回文件名'
    }
    catch { Add-Log "缓存当前版本失败（不影响升级）：$($_.Exception.Message)" }
    return ''
}

function Restore-PreviousVersion([string]$OldVer, [string]$Tgz) {
    if (-not $OldVer -or $OldVer -in @('未安装', '读取失败')) { Add-Log '没有可回滚的旧版本记录'; return $false }
    try {
        Stop-Instances | Out-Null
        $spec = if ($Tgz -and (Test-Path $Tgz)) { $Tgz } else { $OldVer }
        Add-Log "回滚：安装 $spec"
        Invoke-NpmInstall $spec
        $v = Get-InstalledVersion
        Add-Log "回滚后版本：$v"
        return ($v -eq $OldVer)
    }
    catch {
        Add-Log "回滚失败：$($_.Exception.Message)"
        return $false
    }
}

# ---------------- 升级后健康检查 ----------------
function Get-DshCliVersion {
    if (-not (Test-Path $DshCmd)) { return '' }
    $out = Join-Path $env:TEMP ('dsh-ver-{0}.txt' -f [guid]::NewGuid().ToString('N'))
    $err = "$out.err"
    try {
        $p = Start-Process -FilePath $DshCmd -ArgumentList '--version' `
            -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden -PassThru
        if (-not $p.WaitForExit(30000)) {
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
            return ''
        }
        $raw = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
        $m = [regex]::Match([string]$raw, '\d+\.\d+\.\d+(?:-[0-9A-Za-z\.\-]+)?')
        if ($m.Success) { return $m.Value }
    }
    catch { }
    return ''
}

function Get-PostUpgradeIssues([string]$Expect, [string]$StdErrPath, [string]$Url) {
    $issues = New-Object System.Collections.Generic.List[string]

    $installed = Get-InstalledVersion
    if ($Expect -and $installed -ne $Expect) { $issues.Add("包版本不符：期望 $Expect，实际 $installed") }

    $cli = Get-DshCliVersion
    if ($Expect -and $cli -and $cli -ne $Expect) { $issues.Add("dsh --version 自报 $cli，与期望 $Expect 不一致") }

    if (-not (Get-LiveListenerPid 3080)) { $issues.Add('3080 未监听：web 服务没有起来') }
    if (-not $Url) { $issues.Add('未解析到带 token 的访问地址，浏览器进不去') }

    if ($StdErrPath -and (Test-Path $StdErrPath)) {
        $errText = Get-Content -LiteralPath $StdErrPath -Raw -ErrorAction SilentlyContinue
        foreach ($pat in @('Failed to load plugin', 'plugin load failed', 'Cannot find module', 'ERR_MODULE_NOT_FOUND')) {
            if ($errText -and $errText.Contains($pat)) { $issues.Add("启动 stderr 出现插件加载错误：$pat"); break }
        }
    }
    return ,$issues
}

function Start-WebAndGetUrl {
    # 启动输出落到 logs 目录（不是 TEMP），这样 token 地址在重启向导后仍可回溯
    $out = Join-Path $LogDir ('dsh-web-stdout-{0}-{1}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 6))
    $err = "$out.err"
    $script:WebStdErrPath = $err
    $p = Start-Process -FilePath $DshCmd -ArgumentList 'web' -WorkingDirectory $WorkDir `
        -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden -PassThru

    $url = $null
    for ($i = 0; $i -lt 80; $i++) {
        Start-Sleep -Milliseconds 500
        [System.Windows.Forms.Application]::DoEvents()
        $text = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
        if ($text -and $text -match 'http://127\.0\.0\.1:\d+/?\?token=[A-Za-z0-9_\-]+') {
            $url = $Matches[0]
            break
        }
        try { if ($p.HasExited) { break } } catch { }
    }
    if (-not $url) {
        $errText = Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue
        Add-Log '警告：未能从启动输出中解析访问地址'
        if ($errText) { Add-Log ('启动 stderr 摘要：' + (($errText -split "`r?`n" | Select-Object -Last 6) -join ' | ')) }
    }
    else {
        Save-WebUrl $url (Get-LiveListenerPid 3080)
        # 只保留最近 15 份启动输出，避免 logs 无限增长
        try {
            Get-ChildItem $LogDir -Filter 'dsh-web-stdout-*.log' -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending | Select-Object -Skip 15 |
                Remove-Item -Force -ErrorAction SilentlyContinue
            Get-ChildItem $LogDir -Filter 'dsh-web-stdout-*.log.err' -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending | Select-Object -Skip 15 |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
        catch { }
    }
    return $url
}

# ---------------- 网页地址（token）解析 ----------------
# dsh web 的登录 token 是每个进程随机生成的，只打印在启动它的终端里，磁盘上没有副本。
# 所以这里做三件事：把向导自己拉起的地址记进注册表 → 点击时先用 HTTP 探活验证 → 验证不过再退回首页。

$script:UrlRegistry = Join-Path $LogDir 'dsh-web-urls.tsv'

function Get-LiveListenerPid([int]$Port = 3080) {
    try {
        $c = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c) { return [int]$c.OwningProcess }
    }
    catch { }
    return 0
}

function Save-WebUrl([string]$Url, [int]$OwnerPid = 0) {
    if (-not $Url) { return }
    try {
        $lines = @()
        if (Test-Path $script:UrlRegistry) {
            $lines = @(Get-Content -LiteralPath $script:UrlRegistry -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.Trim() })
        }
        $kept = @($lines | Where-Object { ($_ -split "`t")[1] -ne $Url })
        $kept += ("{0}`t{1}`t{2}" -f $OwnerPid, $Url, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
        if ($kept.Count -gt 30) { $kept = $kept[($kept.Count - 30)..($kept.Count - 1)] }
        Set-Content -LiteralPath $script:UrlRegistry -Value $kept -Encoding utf8
    }
    catch { Add-Log "写入访问地址记录失败：$($_.Exception.Message)" }
}

function Read-SavedWebUrls {
    $res = @()
    if (Test-Path $script:UrlRegistry) {
        $res = @(Get-Content -LiteralPath $script:UrlRegistry -ErrorAction SilentlyContinue |
            ForEach-Object {
                $m = [regex]::Match($_, "`t(http://[^`t]+)")
                if ($m.Success) { $m.Groups[1].Value }
            })
    }
    return $res
}

function Get-RawCandidateUrls {
    $list = New-Object System.Collections.Generic.List[string]
    if ($script:WebUrl) { $list.Add($script:WebUrl) }

    # 注册表按追加顺序存储，倒过来就是新的在前
    $reg = @(Read-SavedWebUrls)
    if ($reg.Count -gt 1) {
        $regRev = New-Object object[] $reg.Count
        for ($i = 0; $i -lt $reg.Count; $i++) { $regRev[$i] = $reg[$reg.Count - 1 - $i] }
        foreach ($u in $regRev) { $list.Add($u) }
    }
    elseif ($reg.Count -eq 1) { $list.Add($reg[0]) }

    # 向导历次启动输出里残留的地址（新的文件优先）
    $files = @()
    $files += @(Get-ChildItem $LogDir -Filter 'dsh-web-stdout-*.log' -File -ErrorAction SilentlyContinue)
    $files += @(Get-ChildItem $env:TEMP -Filter 'dsh-web-*.out' -File -ErrorAction SilentlyContinue)
    $files = @($files | Sort-Object LastWriteTime -Descending | Select-Object -First 12)
    foreach ($f in $files) {
        $txt = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction SilentlyContinue
        if (-not $txt) { continue }
        foreach ($m in [regex]::Matches($txt, 'http://127\.0\.0\.1:\d+/?\?token=[A-Za-z0-9_\-]+')) { $list.Add($m.Value) }
    }
    return $list
}

function Get-UrlCandidates {
    $seen = @{}
    $res = New-Object System.Collections.Generic.List[string]
    foreach ($u in (Get-RawCandidateUrls)) {
        if (-not $u) { continue }
        if (-not $seen.ContainsKey($u)) { $seen[$u] = $true; $res.Add($u) }
    }
    return $res
}

# 真正发一次请求：带有效 token 才会 200，失效 token 是 401
function Test-WebUrl([string]$Url) {
    try {
        $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 6 -MaximumRedirection 2
        return ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400)
    }
    catch {
        $code = 0
        try { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } } catch { }
        return ($code -ge 200 -and $code -lt 400)
    }
}

function Resolve-LiveWebUrl {
    $pidNow = Get-LiveListenerPid 3080
    $tried = 0
    foreach ($u in (Get-UrlCandidates)) {
        $tried++
        if ($tried -gt 8) { break }        # 候选太多就停，避免点击后卡太久
        if (Test-WebUrl $u) {
            Add-Log "地址验证通过：$u"
            Save-WebUrl $u $pidNow
            return $u
        }
        Add-Log "地址已失效（token 对不上当前实例）：$u"
    }
    return ''
}

# ---------------- 错误日志 ----------------
function Write-DiagnosticLog([string]$Reason) {
    $path = Join-Path $LogDir ('dsh-upgrade-error-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $sb = New-Object System.Text.StringBuilder

    [void]$sb.AppendLine('================ DeepSeek Harness 升级错误报告 ================')
    [void]$sb.AppendLine("时间        : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    [void]$sb.AppendLine("主机        : $env:COMPUTERNAME")
    [void]$sb.AppendLine("用户        : $env:USERNAME")
    [void]$sb.AppendLine("系统        : $([System.Environment]::OSVersion.VersionString)")
    [void]$sb.AppendLine("PowerShell  : $($PSVersionTable.PSVersion)")
    [void]$sb.AppendLine("工作目录    : $WorkDir")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('---- 版本信息 ----')
    [void]$sb.AppendLine("当前版本    : $(Get-InstalledVersion)")
    [void]$sb.AppendLine("桌面版      : $(if (Get-DesktopVersion) { Get-DesktopVersion } else { '未检测到' })")
    [void]$sb.AppendLine("目标版本    : $(if ($script:TargetVer) { $script:TargetVer } else { '未确定' })")
    [void]$sb.AppendLine("dsh 包路径  : $DshPkg")
    try { [void]$sb.AppendLine("Node        : $((& $SystemNode -v).Trim())") } catch { [void]$sb.AppendLine('Node        : 读取失败') }
    try { [void]$sb.AppendLine("npm         : $((& $Npm --version).Trim())") } catch { [void]$sb.AppendLine('npm         : 读取失败') }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('---- 错误原因 ----')
    [void]$sb.AppendLine($Reason)
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('---- 异常详情 ----')
    if ($script:LastError) {
        [void]$sb.AppendLine(($script:LastError | Out-String))
        [void]$sb.AppendLine("ScriptStackTrace: $($script:LastError.ScriptStackTrace)")
    }
    else { [void]$sb.AppendLine('(无异常对象)') }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('---- npm stdout ----')
    if ($script:NpmStdout) { [void]$sb.AppendLine(($script:NpmStdout -split "`r?`n" | Select-Object -Last 60) -join "`r`n") } else { [void]$sb.AppendLine('(空)') }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('---- npm stderr ----')
    if ($script:NpmStderr) { [void]$sb.AppendLine(($script:NpmStderr -split "`r?`n" | Select-Object -Last 60) -join "`r`n") } else { [void]$sb.AppendLine('(空)') }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('---- 端口占用 ----')
    try {
        $conns = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -in $KnownPorts }
        if ($conns) {
            foreach ($c in $conns) {
                $procName = (Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName
                [void]$sb.AppendLine("$($c.LocalAddress):$($c.LocalPort)  PID=$($c.OwningProcess)  进程=$procName")
            }
        }
        else { [void]$sb.AppendLine('相关端口未被占用') }
    }
    catch { [void]$sb.AppendLine("端口查询失败：$($_.Exception.Message)") }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('---- dsh 相关进程 ----')
    try {
        $procs = Get-CimInstance Win32_Process | Where-Object {
            $_.CommandLine -and ($_.CommandLine -match '@deepseek-ai\\dsh|\.dsh\\profiles|billion-context')
        }
        if ($procs) {
            foreach ($pr in $procs) { [void]$sb.AppendLine(("PID {0}  {1}  {2}" -f $pr.ProcessId, $pr.Name, $pr.CommandLine)) }
        }
        else { [void]$sb.AppendLine('(无)') }
    }
    catch { [void]$sb.AppendLine("进程查询失败：$($_.Exception.Message)") }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('---- 本次运行日志 ----')
    foreach ($line in $script:LogLines) { [void]$sb.AppendLine($line) }

    [System.IO.File]::WriteAllText($path, $sb.ToString(), [System.Text.UTF8Encoding]::new($true))
    return $path
}

function Show-Error([object]$ErrObj, [string]$Reason, [string]$Action = '操作') {
    $script:LastError = $ErrObj
    Add-Log "[错误] $Reason"
    $diag = Write-DiagnosticLog $Reason
    $script:DiagPath = $diag
    Set-Progress $script:progress.Value ("${Action}失败：$Reason")

    Add-Log "错误日志已保存：$diag"
    [System.Windows.Forms.MessageBox]::Show(
        "${Action}失败：$Reason`r`n`r`n诊断日志已保存到：`r`n$diag`r`n`r`n可以把该文件直接发给 AI Agent 分析。",
        "${Action}失败",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null

    if ($script:btnOpenLog) { $script:btnOpenLog.Enabled = $true }
    if ($script:btnUpgrade) { $script:btnUpgrade.Enabled = $true }
    $script:Stage = 'failed'
}

# ---------------- 升级主流程 ----------------
function Invoke-UpgradeFlow([string]$Spec) {
    $script:Stage = 'running'
    $script:btnUpgrade.Enabled = $false
    $script:btnNext.Enabled = $false
    Set-Progress 2 '升级前预检...'
    Add-Log "========== 开始升级到 $Spec =========="

    try {
        $script:BeforeVer = Get-InstalledVersion
        Add-Log "升级前版本：$($script:BeforeVer)"

        # 1) 预检：任何一项不通过就停在这里，服务不被停、磁盘不被改
        $pf = Invoke-Preflight $Spec
        foreach ($it in $pf.Items) {
            Add-Log ("预检 {0}：{1} — {2}" -f $(if ($it.Ok) { '通过' } else { '未通过' }), $it.Name, $it.Detail)
        }
        if (-not $pf.Ok) {
            $bad = @($pf.Items | Where-Object { -not $_.Ok } | ForEach-Object { "· $($_.Name)：$($_.Detail)" })
            throw ("升级前预检未通过，已中止，服务没有被停止：`r`n" + ($bad -join "`r`n"))
        }
        $expect = if ($pf.Resolved) { $pf.Resolved } else { $Spec }
        $script:TargetVer = $expect
        Add-Log "预检通过，目标版本 $expect"
        Set-Progress 8 '预检通过'

        # 2) 先把当前版本打成 tarball 缓存，撤包了也能回滚
        $cacheTgz = Save-CurrentTarball $script:BeforeVer

        # 3) 停止实例与端口
        $stopped = Stop-Instances
        Add-Log "共停止 $stopped 个进程"
        Set-Progress 18 '开始安装新版本'

        # 4) npm 安装
        Invoke-NpmInstall $Spec
        Set-Progress 88 '安装完成，正在启动'

        # 5) 启动 + 解析访问地址
        $script:WebUrl = Start-WebAndGetUrl
        Set-Progress 94 '健康检查'

        # 6) 健康检查：版本 / CLI 自报 / 端口 / token 地址 / 插件加载报错
        # 注意：Get-PostUpgradeIssues 返回的是 List 对象本身，这里不要再套 @()，
        # 否则 @() 会把它当成单个元素，Count 恒为 1，从而误判"健康检查失败"
        $issues = Get-PostUpgradeIssues $expect $script:WebStdErrPath $script:WebUrl
        foreach ($i in $issues) { Add-Log "健康检查未通过：$i" }

        if ($issues.Count -gt 0) {
            Set-Progress 96 '健康检查未通过，正在回滚'
            $rolled = Restore-PreviousVersion $script:BeforeVer $cacheTgz
            $script:WebUrl = Start-WebAndGetUrl
            $tail = if ($rolled) { "已自动回滚到 $($script:BeforeVer)，服务已用旧版本重新拉起。" } else { "自动回滚失败，需要手动重装旧版本 $($script:BeforeVer)。" }
            throw ("升级后健康检查未通过。$tail`r`n问题清单：`r`n· " + ($issues -join "`r`n· "))
        }

        Set-Progress 100 '升级完成'
        $newVer = Get-InstalledVersion
        $script:lblCurrent.Text = Get-CurrentVersionText
        $script:lblDesktop.Text = Get-DesktopNote $newVer (Get-DesktopVersion)
        $script:lblStatus.Text = "升级完成：$($script:BeforeVer) → $newVer"
        if ($script:WebUrl) {
            Add-Log "Web UI：$script:WebUrl"
            if ($script:btnOpenWeb) {
                $script:btnOpenWeb.Enabled = $true
                $script:btnOpenWeb.Visible = $true
            }
        }
        $script:Stage = 'done'

        [System.Windows.Forms.MessageBox]::Show(
            ("升级完成。`r`n`r`n版本：{0} -> {1}`r`n{2}`r`n{3}" -f $script:BeforeVer, $newVer,
                $(if ($script:WebUrl) { "访问地址：$script:WebUrl" } else { '服务已启动，但未解析到访问地址，请查看日志。' }),
                $(Get-DesktopNote $newVer (Get-DesktopVersion))),
            '升级成功',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
    }
    catch {
        Show-Error $_ $_.Exception.Message '升级'
    }
}

# ---------------- 命令行自检模式 ----------------
if ($CliCheck) {
    $cur = Get-InstalledVersion
    $desk = Get-DesktopVersion
    Write-Host "当前版本（CLI）：$cur"
    Write-Host ("桌面版：{0}" -f $(if ($desk) { $desk } else { '未检测到' }))
    try {
        $tags = Get-NpmTags
        foreach ($n in $ChannelWhitelist) {
            Write-Host ("{0,-6}：{1}" -f $n, (Get-TagVersion $tags $n))
        }
        Write-Host ("stage ：{0}（CI 占位包，已排除）" -f $tags.stage)
        $t = Resolve-TargetVersion $tags 'latest'
        Write-Host ("目标版本（latest）：{0} — {1}" -f $t.Version, $t.Source)
        Write-Host ("与当前比较：{0}" -f (Compare-SemVer $t.Version $cur))
        $pf = Invoke-Preflight $t.Version
        foreach ($it in $pf.Items) {
            Write-Host ("预检 {0}：{1} — {2}" -f $(if ($it.Ok) { '通过' } else { '未通过' }), $it.Name, $it.Detail)
        }
    }
    catch { Write-Host "检查失败：$($_.Exception.Message)" }
    exit 0
}

# ---------------- 构建界面 ----------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = 'DeepSeek Harness 升级向导'
$form.ClientSize = New-Object System.Drawing.Size(780, 620)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false   # 布局是固定像素排布的，不允许最大化拉伸
$form.MinimizeBox = $true    # 允许最小化到任务栏，升级跑着也能收起来
$form.ShowInTaskbar = $true
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.BackColor = [System.Drawing.Color]::White

function New-Label([string]$text, [int]$x, [int]$y, [int]$w, [int]$h, [single]$size, [bool]$bold) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    $fontStyle = if ($bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    $l.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', $size, $fontStyle)
    return $l
}

$lblTitle = New-Label 'DeepSeek Harness 升级向导' 24 14 500 30 15 $true
$form.Controls.Add($lblTitle)

$lblHint = New-Label '先选目标通道，再检查是否有可用更新；升级前会自动预检，失败则不动服务。' 24 46 700 22 9 $false
$lblHint.ForeColor = [System.Drawing.Color]::Gray
$form.Controls.Add($lblHint)

$lblCurrent = New-Label (Get-CurrentVersionText) 24 74 730 22 9 $true
$form.Controls.Add($lblCurrent)

# 桌面版是独立安装（Electron），npm 升级管不到它，单独一行显示差距
$lblDesktop = New-Label (Get-DesktopNote (Get-InstalledVersion) (Get-DesktopVersion)) 24 96 730 20 9 $false
$lblDesktop.ForeColor = [System.Drawing.Color]::FromArgb(120, 80, 0)
$form.Controls.Add($lblDesktop)

$lblLatest = New-Label '最新版本：尚未检查' 24 118 730 22 9 $false
$form.Controls.Add($lblLatest)

# 目标通道：默认 latest（稳定版），可选 next / alpha / auto
$lblChannel = New-Label '目标通道' 24 150 80 22 9 $true
$form.Controls.Add($lblChannel)

$cmbChannel = New-Object System.Windows.Forms.ComboBox
$cmbChannel.DropDownStyle = 'DropDownList'
$cmbChannel.Location = New-Object System.Drawing.Point(104, 146)
$cmbChannel.Size = New-Object System.Drawing.Size(160, 24)
[void]$cmbChannel.Items.AddRange(@('latest（稳定版）', 'next', 'alpha（预览版）', 'auto（多通道取最高）'))
$cmbChannel.SelectedIndex = 0
$form.Controls.Add($cmbChannel)

$lblChannelHint = New-Label '默认 latest；只按该通道决定目标版本，不会被 0.0.0-stage 之类的占位包带偏' 274 150 440 22 8 $false
$lblChannelHint.ForeColor = [System.Drawing.Color]::Gray
$form.Controls.Add($lblChannelHint)

$lblStatus = New-Label '点击「下一步」检查最新版本' 24 176 730 42 9 $false
$lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(0, 90, 160)
$form.Controls.Add($lblStatus)

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Location = New-Object System.Drawing.Point(24, 226)
$progress.Size = New-Object System.Drawing.Size(660, 22)
$progress.Minimum = 0
$progress.Maximum = 100
$progress.Value = 0
$form.Controls.Add($progress)

$lblPercent = New-Label '0%' 694 224 60 24 10 $true
$form.Controls.Add($lblPercent)

$lblLogTitle = New-Label '详细日志' 24 256 200 22 9 $true
$form.Controls.Add($lblLogTitle)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point(24, 280)
$txtLog.Size = New-Object System.Drawing.Size(730, 198)
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.WordWrap = $false
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(250, 250, 250)
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 8.5)
$form.Controls.Add($txtLog)

$lblServiceTitle = New-Label '服务控制' 24 488 100 22 9 $true
$form.Controls.Add($lblServiceTitle)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '停止全部实例'
$btnStop.Location = New-Object System.Drawing.Point(24, 510)
$btnStop.Size = New-Object System.Drawing.Size(150, 32)
$btnStop.ForeColor = [System.Drawing.Color]::FromArgb(170, 40, 40)
$form.Controls.Add($btnStop)

$btnRestart = New-Object System.Windows.Forms.Button
$btnRestart.Text = '重启服务'
$btnRestart.Location = New-Object System.Drawing.Point(184, 510)
$btnRestart.Size = New-Object System.Drawing.Size(150, 32)
$btnRestart.ForeColor = [System.Drawing.Color]::FromArgb(0, 100, 60)
$form.Controls.Add($btnRestart)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '启动服务'
$btnStart.Location = New-Object System.Drawing.Point(344, 510)
$btnStart.Size = New-Object System.Drawing.Size(150, 32)
$btnStart.ForeColor = [System.Drawing.Color]::FromArgb(0, 80, 150)
$form.Controls.Add($btnStart)

# 常驻「打开 dsh web」：服务在跑就直接开浏览器，没跑就先拉起再开
$btnOpenWebUi = New-Object System.Windows.Forms.Button
$btnOpenWebUi.Text = '打开 dsh web'
$btnOpenWebUi.Location = New-Object System.Drawing.Point(502, 510)
$btnOpenWebUi.Size = New-Object System.Drawing.Size(144, 32)
$btnOpenWebUi.ForeColor = [System.Drawing.Color]::FromArgb(40, 40, 40)
$form.Controls.Add($btnOpenWebUi)

$lblServiceHint = New-Label '停止会断开 Web UI；启动 / 重启会自动解析访问地址' 132 486 620 20 8 $false
$lblServiceHint.ForeColor = [System.Drawing.Color]::Gray
$form.Controls.Add($lblServiceHint)

$btnNext = New-Object System.Windows.Forms.Button
$btnNext.Text = '下一步：检查最新版本'
$btnNext.Location = New-Object System.Drawing.Point(24, 552)
$btnNext.Size = New-Object System.Drawing.Size(190, 34)
$form.Controls.Add($btnNext)

$btnUpgrade = New-Object System.Windows.Forms.Button
$btnUpgrade.Text = '升级到最新版'
$btnUpgrade.Location = New-Object System.Drawing.Point(224, 552)
$btnUpgrade.Size = New-Object System.Drawing.Size(230, 34)
$btnUpgrade.Enabled = $false
$form.Controls.Add($btnUpgrade)

$btnOpenLog = New-Object System.Windows.Forms.Button
$btnOpenLog.Text = '打开日志'
$btnOpenLog.Location = New-Object System.Drawing.Point(464, 552)
$btnOpenLog.Size = New-Object System.Drawing.Size(100, 34)
$btnOpenLog.Enabled = $false
$form.Controls.Add($btnOpenLog)

$btnOpenWeb = New-Object System.Windows.Forms.Button
$btnOpenWeb.Text = '打开界面'
$btnOpenWeb.Location = New-Object System.Drawing.Point(572, 552)
$btnOpenWeb.Size = New-Object System.Drawing.Size(94, 34)
$btnOpenWeb.Enabled = $false
$btnOpenWeb.Visible = $false
# 不再加入窗体：功能已并入「打开 dsh web」，这里只保留对象避免旧代码置空报错

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Text = '关闭'
$btnClose.Location = New-Object System.Drawing.Point(676, 552)
$btnClose.Size = New-Object System.Drawing.Size(74, 34)
$form.Controls.Add($btnClose)

# 把控件暴露到 $script: 作用域，供函数与事件使用
$script:form = $form
$script:txtLog = $txtLog
$script:progress = $progress
$script:lblPercent = $lblPercent
$script:lblStatus = $lblStatus
$script:lblCurrent = $lblCurrent
$script:lblDesktop = $lblDesktop
$script:cmbChannel = $cmbChannel
$script:lblLatest = $lblLatest
$script:btnNext = $btnNext
$script:btnUpgrade = $btnUpgrade
$script:btnStop = $btnStop
$script:btnRestart = $btnRestart
$script:btnStart = $btnStart
$script:btnOpenWebUi = $btnOpenWebUi
$script:btnOpenLog = $btnOpenLog
$script:btnOpenWeb = $btnOpenWeb

Add-Log '向导已启动'
Add-Log ("当前版本：{0}" -f (Get-InstalledVersion))
try {
    $deskNow = Get-DesktopVersion
    Add-Log ("桌面版：{0}" -f $(if ($deskNow) { $deskNow } else { '未检测到（%LOCALAPPDATA%\Programs\DeepSeek Harness 下无 version 文件）' }))
}
catch { Add-Log "桌面版版本读取失败：$($_.Exception.Message)" }

# 启动时报告一次服务状态，避免"以为是断连、其实进程早没了"这类误判
try {
    $listenNow = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -eq 3080 }
    if ($listenNow) {
        $ownerPid = ($listenNow | Select-Object -First 1).OwningProcess
        $procName = (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue).ProcessName
        Add-Log "服务状态：正在运行（3080，PID $ownerPid $procName）"
        $lblStatus.Text = "服务正在运行（3080，PID $ownerPid）。如需升级请点「下一步」检查版本。"
    }
    else {
        Add-Log '服务状态：未运行（3080 无监听）'
        $lblStatus.Text = '服务当前未运行。可点「启动服务」拉起，或点「下一步」检查版本。'
    }
}
catch {
    Add-Log "服务状态检查失败：$($_.Exception.Message)"
}

# ---------------- 事件 ----------------
function Get-SelectedChannel {
    $i = if ($script:cmbChannel) { $script:cmbChannel.SelectedIndex } else { 0 }
    switch ($i) {
        1 { return 'next' }
        2 { return 'alpha' }
        3 { return 'auto' }
        default { return 'latest' }
    }
}

function Invoke-CheckUpdate {
    # 检查/升级过程中不接受重复触发（连点「下一步」或切通道都会走到这里）
    if ($script:Stage -in @('running', 'checking')) { return }
    $script:btnNext.Enabled = $false
    $script:Stage = 'checking'
    Set-Progress 0 '正在查询 npm 上的最新版本...'
    Add-Log '================ 检查更新 ================'

    try {
        $tags = Get-NpmTags
        Add-Log ("npm dist-tags：alpha={0}  latest={1}  next={2}  stage={3}" -f $tags.alpha, $tags.latest, $tags.next, $tags.stage)

        $t = Resolve-TargetVersion $tags (Get-SelectedChannel)
        $script:TargetVer = $t.Version
        Add-Log ('候选：' + (($t.Candidates | ForEach-Object { "$($_.Channel)=$($_.Version)" }) -join '，'))
        Add-Log ("目标版本：{0}（{1}）" -f $t.Version, $t.Source)
        $script:lblLatest.Text = ("最新版本：{0}（{1}）" -f $t.Version, $t.Source)

        $cur = Get-InstalledVersion
        $script:BeforeVer = $cur
        $script:lblDesktop.Text = Get-DesktopNote $cur (Get-DesktopVersion)

        $cmp = Compare-SemVer $t.Version $cur
        if ($cmp -gt 0) {
            $script:btnUpgrade.Text = "升级到 $($t.Version)"
            $script:btnUpgrade.Enabled = $true
            $script:Stage = 'checked'
            Set-Progress 0 '预检中（只读检查，不会停服务）'

            $pf = Invoke-Preflight $t.Version
            foreach ($it in $pf.Items) {
                Add-Log ("预检 {0}：{1} — {2}" -f $(if ($it.Ok) { '通过' } else { '未通过' }), $it.Name, $it.Detail)
            }
            if ($pf.Ok) {
                $script:lblStatus.Text = ("发现新版本：{0}（当前 {1}）。预检通过，可点右侧按钮升级。" -f $t.Version, $cur)
                Set-Progress 0 '预检通过，等待确认升级'
            }
            else {
                $bad = @($pf.Items | Where-Object { -not $_.Ok })
                $script:lblStatus.Text = ("发现新版本：{0}，但预检未通过：{1}。点升级也会先被拦下。" -f $t.Version, (($bad | ForEach-Object { $_.Name }) -join '、'))
                Set-Progress 0 '预检未通过'
            }
        }
        else {
            $script:lblStatus.Text = ("已是最新版本（{0}），无需升级。" -f $cur)
            $script:Stage = 'uptodate'
            $script:btnUpgrade.Enabled = $false
            $script:btnUpgrade.Text = '升级到最新版'
            Set-Progress 100 '已是最新版本'
        }
    }
    catch {
        Show-Error $_ $_.Exception.Message
        Set-Progress 0 '检查失败'
    }
    finally {
        $script:btnNext.Enabled = $true
    }
}

$btnNext.Add_Click({ Invoke-CheckUpdate })

# 切换通道后立刻按新通道重算目标版本（纯只读，不动服务）
$cmbChannel.Add_SelectedIndexChanged({
    if ($script:Stage -in @('running', 'stopping', 'restarting', 'starting', 'opening')) { return }
    Add-Log ('切换通道：' + (Get-SelectedChannel))
    Invoke-CheckUpdate
})

$btnUpgrade.Add_Click({
    if ($script:Stage -ne 'checked') { return }
    $target = $script:TargetVer
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "确定升级到 $target 吗？`r`n`r`n升级过程中会先停止当前所有 dsh 实例（含 Web 服务和子进程），然后覆盖安装。",
        '确认升级',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Invoke-UpgradeFlow $target
})

$btnStop.Add_Click({
    if ($script:Stage -in @('running', 'stopping', 'restarting', 'starting')) { return }
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "将停止所有 dsh 实例并释放 3080 / 18788 端口，Web UI 会立即断开。`r`n`r`n继续吗？",
        '停止服务',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning
    )
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    $script:Stage = 'stopping'
    Set-Progress 0 '正在停止所有 dsh 实例'
    Add-Log '================ 停止服务 ================'
    try {
        $n = Stop-Instances
        $script:WebUrl = ''
        $script:btnOpenWeb.Visible = $false
        $script:btnOpenWeb.Enabled = $false
        Set-Progress 100 ("已停止 {0} 个进程，端口已释放" -f $n)
        $script:lblStatus.Text = ("服务已停止：结束 {0} 个进程，3080 / 18788 已释放" -f $n)
        $script:Stage = 'stopped'
    }
    catch {
        Show-Error $_ $_.Exception.Message
    }
})

$btnRestart.Add_Click({
    if ($script:Stage -in @('running', 'stopping', 'restarting', 'starting')) { return }
    $script:Stage = 'restarting'
    Set-Progress 3 '重启：正在停止旧实例'
    Add-Log '================ 重启服务 ================'
    try {
        $n = Stop-Instances
        Add-Log "重启：已停止 $n 个进程"
        Set-Progress 55 '正在启动 dsh web'
        $url = Start-WebAndGetUrl
        $script:WebUrl = $url
        if ($url) {
            Set-Progress 100 '服务已启动'
            $script:lblStatus.Text = "服务已重启：$url"
            $script:btnOpenWeb.Visible = $true
            $script:btnOpenWeb.Enabled = $true
            Add-Log "服务已启动：$url"
        }
        else {
            Set-Progress 100 '启动完成，但未解析到访问地址'
            $script:lblStatus.Text = '服务已重启，但未解析到访问地址，请查看日志'
        }
        $script:Stage = 'done'
    }
    catch {
        Show-Error $_ $_.Exception.Message
    }
})

$btnStart.Add_Click({
    if ($script:Stage -in @('running', 'stopping', 'restarting', 'starting')) { return }
    $script:Stage = 'starting'
    Set-Progress 3 '正在检查服务状态'
    Add-Log '================ 启动服务 ================'

    try {
        # 先看端口：已在运行就不重复拉起，否则会 EADDRINUSE 直接失败
        $busy = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -in $KnownPorts }
        if ($busy) {
            $desc = ($busy | ForEach-Object {
                $procName = (Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName
                "$($_.LocalPort)(PID $($_.OwningProcess) $procName)"
            }) -join ', '
            Add-Log "服务已在运行，端口占用：$desc，跳过启动"
            Set-Progress 100 '服务已在运行'
            $script:lblStatus.Text = "服务已在运行：$desc。如需重新拉起请点「重启服务」"
            if ($script:WebUrl) {
                $script:btnOpenWeb.Visible = $true
                $script:btnOpenWeb.Enabled = $true
            }
            $script:Stage = 'done'
            return
        }

        Set-Progress 40 '正在拉起 dsh web'
        $url = Start-WebAndGetUrl
        $script:WebUrl = $url

        if ($url) {
            Set-Progress 100 '服务已启动'
            $script:lblStatus.Text = "服务已启动：$url"
            $script:btnOpenWeb.Visible = $true
            $script:btnOpenWeb.Enabled = $true
            Add-Log "服务已启动：$url"
        }
        else {
            Set-Progress 100 '启动完成，但未解析到访问地址'
            $script:lblStatus.Text = '服务已启动，但未解析到访问地址，请点「打开日志」排查'
            Add-Log '警告：dsh web 已拉起，但 40 秒内未解析到带 token 的访问地址'
        }
        $script:Stage = 'done'
    }
    catch {
        Show-Error $_ $_.Exception.Message
    }
})

$btnOpenWebUi.Add_Click({
    if ($script:Stage -in @('running', 'stopping', 'restarting', 'starting', 'opening')) { return }
    $script:Stage = 'opening'
    Set-Progress 3 '正在定位 dsh web'
    Add-Log '================ 打开 dsh web ================'

    try {
        $listen = Get-NetTCPConnection -State Listen -LocalPort 3080 -ErrorAction SilentlyContinue

        # 情况一：服务没跑 —— 先拉起，解析到 token 再开浏览器
        if (-not $listen) {
            Add-Log '服务未运行（3080 无监听），先拉起再打开'
            Set-Progress 20 '服务未运行，正在启动 dsh web'
            $url = Start-WebAndGetUrl
            $script:WebUrl = $url
            if ($url) {
                Start-Process $url
                Set-Progress 100 '服务已启动并在浏览器打开'
                $script:lblStatus.Text = "服务已启动并已在浏览器打开：$url"
                Add-Log "已打开浏览器：$url"
            }
            else {
                Set-Progress 100 '启动完成，但没解析到地址'
                $script:lblStatus.Text = '服务已拉起，但没解析到访问地址，请点「打开日志」排查'
                Add-Log '警告：dsh web 已拉起，但未解析到带 token 的访问地址'
            }
            $script:Stage = 'done'
            return
        }

        # 情况二：服务在跑 —— 找当前实例真正有效的 token
        Set-Progress 30 '服务在运行，正在验证登录地址'
        $pidNow = Get-LiveListenerPid 3080
        Add-Log ("服务在运行：3080 PID {0}" -f $pidNow)

        $url = if ($script:WebUrl -and (Test-WebUrl $script:WebUrl)) { $script:WebUrl } else { Resolve-LiveWebUrl }
        if ($url) {
            $script:WebUrl = $url
            Start-Process $url
            Set-Progress 100 '已在浏览器打开'
            $script:lblStatus.Text = "已在浏览器打开：$url"
            Add-Log "已打开浏览器：$url"
            $script:Stage = 'done'
            return
        }

        # 情况三：在跑但 token 找不回来（实例是在外部终端启动的）
        Add-Log '未能取回当前实例的 token：它不是由本向导启动，token 只存在于它自己的终端窗口里'
        Set-Progress 60 '未能取回 token，先尝试直接打开首页'
        Start-Process 'http://127.0.0.1:3080/'
        Set-Progress 100 '已直接打开首页'
        $script:lblStatus.Text = '未能取回 token，已直接打开首页；若提示未授权请点「重启服务」'
        Add-Log '已直接打开首页 http://127.0.0.1:3080/ （浏览器若仍有登录 cookie 可直接进入）'

        $ans = [System.Windows.Forms.MessageBox]::Show(
            ("当前 dsh web 实例（PID {0}）不是由本向导启动的，它的登录 token 只打印在启动它的那个终端窗口里，磁盘上没有副本，所以取不回来。`r`n`r`n已经先直接打开了首页：如果你的浏览器还留着登录 cookie，可以直接进去。`r`n如果页面提示未授权（401 / Unauthorized），就只能重启服务换一个新地址——重启会断开当前的 Web 会话（会话内容已落盘，不会丢）。`r`n`r`n现在重启服务吗？" -f $pidNow),
            '打开 dsh web',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            $script:Stage = 'done'
            $script:btnRestart.PerformClick()
        }
        else {
            $script:Stage = 'done'
        }
    }
    catch {
        Show-Error $_ $_.Exception.Message
    }
})

$btnOpenLog.Add_Click({
    $path = if ($script:DiagPath) { $script:DiagPath } else { $script:RunLog }
    Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $path + '"')
})

$btnOpenWeb.Add_Click({
    if ($script:WebUrl) { Start-Process $script:WebUrl }
})

$btnClose.Add_Click({ $script:form.Close() })

# 冒烟测试模式：3 秒后自动关闭
if ($SmokeTest) {
    $script:timer = New-Object System.Windows.Forms.Timer
    $script:timer.Interval = 3000
    $script:timer.Add_Tick({ $script:timer.Stop(); $script:form.Close() })
    $script:timer.Start()
}

[void]$form.ShowDialog()
[System.Windows.Forms.Application]::Exit()
