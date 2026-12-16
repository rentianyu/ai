#Requires -Version 5.1
<#
.SYNOPSIS
    xbta 工具箱（Windows）：安装常用工具、调用自研开源项目、执行系统维护动作。

.DESCRIPTION
    交互式菜单，一条命令即可进入：

        irm https://xbta.cc/wins | iex

    也可以非交互调用：

        .\wins.ps1 -List                     列出全部动作
        .\wins.ps1 -Action jq                执行指定动作
        .\wins.ps1 -Action sysinfo -Yes      跳过确认（慎用）

    设计原则：
      - 远程脚本先落盘、显示来源与片段、确认后才执行（不裸 irm|iex）
      - 下载校验 HTTP 状态、字节数、PE 头、可选 SHA256
      - 写操作一律确认；高风险（重启进 BIOS、系统精简、激活类）二次确认
      - 工具装到同一个 bin 目录（默认 C:\Tools\bin），自动写入用户级 PATH

.PARAMETER Action
    动作 Id（用 -List 查看）。省略则进入交互菜单。

.PARAMETER List
    只列出动作，不执行。

.PARAMETER Yes
    跳过所有确认（高风险动作也跳过）。仅用于脚本化。

.PARAMETER Preview
    预览模式：对支持预览的动作（如 Win11Debloat）只显示将做什么。

.PARAMETER ToolDir
    工具安装目录，默认 C:\Tools\bin。

.PARAMETER Proxy
    GitHub 加速前缀，默认 https://p.xbta.cc/ 。设为空串则不走代理。

.NOTES
    作者：小贝塔
    版本：1.0.0
    许可证：MIT
#>

[CmdletBinding()]
param(
    [string]$Action,
    [switch]$List,
    [switch]$Yes,
    [switch]$Preview,
    [string]$ToolDir = 'C:\Tools\bin',
    [string]$Proxy = 'https://p.xbta.cc/',
    [switch]$NoLog,
    [switch]$NoColor
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

$Script:Version = '1.4.2'
$Script:UpdatedAt = '2026-12-16 13:17'
$Script:ToolDirFallback = $false
$Script:ToolDir = $ToolDir
$Script:Proxy   = $Proxy
$Script:Yes     = [bool]$Yes
$Script:Preview = [bool]$Preview
$Script:NoColor = [bool]$NoColor
$Script:NoLog   = [bool]$NoLog
$Script:IsAdmin = $false
$Script:Actions = New-Object System.Collections.ArrayList
$Script:GroupOrder = @('基础工具', '系统维护', '三方脚本', '我的开源', '工具管理')

# ============================================================================
# 输出
# ============================================================================

function Write-C {
    param([string]$Text, [string]$Color = 'Gray')
    if ($Script:NoColor) { Write-Host $Text } else { Write-Host $Text -ForegroundColor $Color }
}
function Out-Info   { param([string]$Text) Write-C ("  {0}" -f $Text) 'Gray' }
function Out-Ok     { param([string]$Text) Write-C ("  [OK]   {0}" -f $Text) 'Green' }
function Out-Warn   { param([string]$Text) Write-C ("  [警告] {0}" -f $Text) 'Yellow' }
function Out-Fail   { param([string]$Text) Write-C ("  [失败] {0}" -f $Text) 'Red' }
function Out-Step   { param([string]$Text) Write-C ("`n>> {0}" -f $Text) 'Cyan' }
function Out-Title  { param([string]$Text) Write-C $Text 'White' }

# ============================================================================
# 环境与权限
# ============================================================================

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Restart-Elevated {
    param([string]$ActionId)
    $self = $PSCommandPath
    if ($self -and (Test-Path -LiteralPath $self)) {
        $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $self
        if ($ActionId) { $argLine += (' -Action "{0}"' -f $ActionId) }
        if ($Script:Yes) { $argLine += ' -Yes' }
        if ($Script:Preview) { $argLine += ' -Preview' }
        if ($Script:NoLog) { $argLine += ' -NoLog' }
        if ($Script:NoColor) { $argLine += ' -NoColor' }
        if ($Script:ToolDir -ne 'C:\Tools\bin') { $argLine += (' -ToolDir "{0}"' -f $Script:ToolDir) }
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -Verb RunAs
        return
    }
    # 通过 irm ... | iex 运行（没有脚本文件路径）：提权后再拉一次脚本并直接执行该动作
    $url = 'https://f.xbta.cc/ai/win/toolbox/wins.ps1'
    $expr = "& ([scriptblock]::Create((Invoke-WebRequest -UseBasicParsing '{0}').Content.TrimStart([char]0xFEFF))) -Action '{1}'" -f $url, $ActionId
    if ($Script:Yes) { $expr += ' -Yes' }
    if ($Script:Preview) { $expr += ' -Preview' }
    if ($Script:NoLog) { $expr += ' -NoLog' }
    if ($Script:NoColor) { $expr += ' -NoColor' }
    if ($Script:ToolDir -ne 'C:\Tools\bin') { $expr += (" -ToolDir '{0}'" -f $Script:ToolDir) }
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($expr))
    Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -EncodedCommand ' + $enc) -Verb RunAs
}

function Confirm-Action {
    param([string]$Prompt)
    if ($Script:Yes) { return $true }
    $ans = Read-Host ("  {0} [y/N]" -f $Prompt)
    return ($ans -match '^(y|yes|是)$')
}

function Confirm-Danger {
    param([string]$Prompt, [string]$Word = 'YES')
    if ($Script:Yes) { return $true }
    $ans = Read-Host ("  {0}`n  输入 {1} 继续，其他任意键取消：" -f $Prompt, $Word)
    return ($ans -ceq $Word)
}

# ============================================================================
# 下载与校验
# ============================================================================

function Resolve-Url {
    param([string]$Url)
    if (-not $Script:Proxy) { return $Url }
    if ($Url -match '^https?://((raw\.)?github\.com|raw\.githubusercontent\.com)/') {
        return ($Script:Proxy.TrimEnd('/') + '/' + $Url)
    }
    return $Url
}

function Invoke-Download {
    param(
        [string]$Url,
        [string]$OutFile,
        [string]$Sha256,
        [switch]$NoProxy,
        [int]$TimeoutSec = 120
    )
    $target = if ($NoProxy) { $Url } else { Resolve-Url $Url }
    $dir = Split-Path -Parent $OutFile
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $part = "$OutFile.part"
    $lastErr = $null
    for ($i = 1; $i -le 3; $i++) {
        try {
            $oldProtocol = [Net.ServicePointManager]::SecurityProtocol
            try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
            Invoke-WebRequest -Uri $target -OutFile $part -UseBasicParsing -TimeoutSec $TimeoutSec -ErrorAction Stop
            [Net.ServicePointManager]::SecurityProtocol = $oldProtocol

            $len = (Get-Item -LiteralPath $part).Length
            if ($len -le 0) { throw '下载到的文件为空' }
            if ($Sha256) {
                $actual = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash.ToLower()
                if ($actual -ne $Sha256.ToLower()) {
                    throw ("SHA256 不匹配：期望 {0}，实际 {1}" -f $Sha256, $actual)
                }
            }
            Move-Item -LiteralPath $part -Destination $OutFile -Force
            return (Get-Item -LiteralPath $OutFile)
        } catch {
            $lastErr = $_.Exception.Message
            if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
            if ($i -lt 3) { Out-Warn ("第 {0} 次下载失败：{1}，重试…" -f $i, $lastErr); Start-Sleep -Seconds 2 }
        }
    }
    throw ("下载失败：{0}（{1}）" -f $Url, $lastErr)
}

function Test-PeFile {
    param([string]$Path)
    $fs = [IO.File]::OpenRead($Path)
    try {
        $buf = New-Object byte[] 2
        [void]$fs.Read($buf, 0, 2)
    } finally { $fs.Dispose() }
    if (-not ($buf[0] -eq 0x4D -and $buf[1] -eq 0x5A)) {
        throw '文件不是有效的 Windows 可执行程序（PE 头校验失败）'
    }
}

function Add-ToUserPath {
    param([string]$Dir)
    $cur = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ($null -eq $cur) { $cur = '' }
    $parts = @($cur -split ';' | Where-Object { $_ -ne '' })
    if ($parts -contains $Dir) {
        if (-not (($env:Path -split ';') -contains $Dir)) { $env:Path = "$env:Path;$Dir" }
        return $false
    }
    $new = (@($parts) + $Dir) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $new, 'User')
    $env:Path = "$env:Path;$Dir"
    return $true
}

function Test-WritableDir {
    param([string]$Dir)
    try {
        if (-not (Test-Path -LiteralPath $Dir)) {
            New-Item -ItemType Directory -Force -Path $Dir -ErrorAction Stop | Out-Null
        }
        $probe = Join-Path $Dir ('.write-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [IO.File]::WriteAllText($probe, '')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

function Ensure-ToolDir {
    if (-not (Test-Path -LiteralPath $Script:ToolDir)) {
        New-Item -ItemType Directory -Force -Path $Script:ToolDir | Out-Null
    }
}

# ============================================================================
# 远程脚本执行（先落盘、看片段、再确认）
# ============================================================================

function Invoke-RemotePs1 {
    param(
        [string]$Url,
        [string]$Name,
        [string]$Risk = '中',
        [string[]]$Arguments = @()
    )
    Out-Info ("来源：{0}" -f $Url)
    Out-Info '内容由第三方维护，不是本工具箱的代码。'
    $tmp = Join-Path $env:TEMP ('xbta-{0}-{1}.ps1' -f $Name, (Get-Date -Format 'yyyyMMddHHmmss'))
    $file = Invoke-Download -Url $Url -OutFile $tmp
    Out-Info ("已下载：{0:N0} 字节 → {1}" -f $file.Length, $tmp)

    Out-Step '脚本开头片段（供你核对）'
    Get-Content -LiteralPath $tmp -TotalCount 12 | ForEach-Object {
        Write-C ("    {0}" -f $_) 'DarkGray'
    }

    if (-not (Confirm-Action '确认下载并执行这个三方脚本？')) { Out-Warn '已取消'; return }
    if ($Risk -eq '高') {
        if (-not (Confirm-Danger '这是高风险操作（修改授权/系统状态），不可一键撤销。' 'YES')) { Out-Warn '已取消'; return }
    }

    Out-Step '执行中（脚本可能有自己的交互菜单）'
    $content = Get-Content -LiteralPath $tmp -Raw
    $sb = [scriptblock]::Create($content)
    if ($Arguments.Count -gt 0) { & $sb @Arguments } else { & $sb }
    Out-Ok ('执行结束：{0}' -f $Name)
}

function Invoke-RemoteCommands {
    param([string]$Url, [string]$Name)
    Out-Info ("来源：{0}（命令清单）" -f $Url)
    $tmp = Join-Path $env:TEMP ('xbta-{0}-{1}.txt' -f $Name, (Get-Date -Format 'yyyyMMddHHmmss'))
    $file = Invoke-Download -Url $Url -OutFile $tmp
    $lines = @(Get-Content -LiteralPath $tmp | Where-Object { $_.Trim() -ne '' -and -not $_.TrimStart().StartsWith('#') })
    if ($lines.Count -eq 0) { Out-Warn '清单为空，退出'; return }

    Out-Step ('共 {0} 条命令：' -f $lines.Count)
    $i = 0
    foreach ($l in $lines) { $i++; Write-C ("    {0}. {1}" -f $i, $l.Trim()) 'DarkGray' }

    if (-not (Confirm-Action '逐条执行以上命令？')) { Out-Warn '已取消'; return }
    foreach ($l in $lines) {
        Out-Step ('> {0}' -f $l.Trim())
        try { Invoke-Expression $l } catch { Out-Fail $_.Exception.Message }
    }
    Out-Ok '命令清单执行完毕'
}

# ============================================================================
# 基础工具安装
# ============================================================================

function Install-Jq {
    Ensure-ToolDir
    $dest = Join-Path $Script:ToolDir 'jq.exe'
    $url = 'https://f.xbta.cc/ai/win/toolbox/bin/jq.exe'
    $hash = 'a6fc67fedaf9128a3309a1e2ebb8b986aeccf70122ee46d2cb4849e423f0c627'
    Out-Info '下载 jq 1.8.2（f.xbta.cc）…'
    $f = Invoke-Download -Url $url -OutFile $dest -Sha256 $hash -NoProxy
    Test-PeFile -Path $dest
    Out-Ok ("jq 已安装：{0}（{1:N0} 字节）" -f $dest, $f.Length)
    $v = & $dest --version 2>$null
    if ($v) { Out-Ok ("版本：{0}" -f $v) }
    if (Add-ToUserPath -Dir $Script:ToolDir) { Out-Ok ("已加入用户 PATH：{0}（新开的终端生效）" -f $Script:ToolDir) }
}

function Install-Busybox {
    Ensure-ToolDir
    $dest = Join-Path $Script:ToolDir 'busybox.exe'
    $url = 'https://f.xbta.cc/ai/win/toolbox/bin/busybox.exe'
    $hash = '1aa736a5334eb74a3342b74a5cd6e66297cdba6ca6d890e83e7b46afa5b9ce5c'
    Out-Info '下载 busybox（f.xbta.cc）…'
    $f = Invoke-Download -Url $url -OutFile $dest -Sha256 $hash -NoProxy
    Test-PeFile -Path $dest
    Out-Ok ("busybox 已安装：{0}（{1:N0} 字节）" -f $dest, $f.Length)
    if (Add-ToUserPath -Dir $Script:ToolDir) { Out-Ok "已加入用户 PATH（新开的终端生效）" }
}

function Install-Tcping {
    Ensure-ToolDir
    $dest = Join-Path $Script:ToolDir 'tcping.exe'
    $url = 'https://f.xbta.cc/ai/win/toolbox/bin/tcping.exe'
    $hash = '466ae1e8eaa7f75ee368ff08eae43ea6cb9ab3d786f6dd73ce061a4f30c2c928'
    Out-Info '下载 tcping（f.xbta.cc）…'
    $f = Invoke-Download -Url $url -OutFile $dest -Sha256 $hash -NoProxy
    Test-PeFile -Path $dest
    Out-Ok ("tcping 已安装：{0}（{1:N0} 字节）" -f $dest, $f.Length)
    if (Add-ToUserPath -Dir $Script:ToolDir) { Out-Ok "已加入用户 PATH（新开的终端生效）" }
    Out-Info '用法：tcping 目标 端口    例：tcping www.baidu.com 443'
    Out-Info '提示：Win10+ 也可直接用内置的 Test-NetConnection 目标 -Port 443'
}

function Install-TelnetClient {
    Out-Info '用 dism 启用 Telnet 客户端（pkgmgr 已废弃，dism 等效）'
    $out = & dism.exe /online /Enable-Feature /FeatureName:TelnetClient /All /NoRestart 2>&1
    if ($LASTEXITCODE -ne 0) { $out | ForEach-Object { Out-Info $_ }; throw '启用失败' }
    Out-Ok 'Telnet 客户端已启用'
    Out-Info '用法：telnet 主机 端口'
}

function Install-OpenSSHClient {
    Out-Info '检查 OpenSSH 客户端…'
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Client*' -ErrorAction SilentlyContinue
    if ($cap -and $cap.State -eq 'Installed') { Out-Ok '已安装，无需处理'; return }
    $r = Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0' -ErrorAction Stop
    if ($r.RestartNeeded) { Out-Warn '安装完成，需要重启后完全生效' } else { Out-Ok 'OpenSSH 客户端已安装' }
    Out-Info '用法：ssh 用户@主机 / ssh-keygen / scp'
}

# ============================================================================
# 网络工具：批量 ping / 路由追踪 / 端口路径
# ============================================================================

function Get-DefaultTargetSpec {
    # 取「在线网卡」的 IPv4 所在 /24（优先默认路由出口那块网卡）
    try {
        $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Sort-Object { $_.RouteMetric + $_.InterfaceMetric })
        foreach ($r in $routes) {
            $ip = @(Get-NetIPAddress -InterfaceIndex $r.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' }) | Select-Object -First 1
            if ($ip) {
                $parts = $ip.IPAddress.Split('.')
                return ('{0}.{1}.{2}.0/24' -f $parts[0], $parts[1], $parts[2])
            }
        }
    } catch { }
    try {
        $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' })
        if ($ips.Count -gt 0) {
            $parts = $ips[0].IPAddress.Split('.')
            return ('{0}.{1}.{2}.0/24' -f $parts[0], $parts[1], $parts[2])
        }
    } catch { }
    return '192.168.1.0/24'
}

function Expand-TargetList {
    param([string]$Spec)
    $result = New-Object System.Collections.ArrayList
    foreach ($raw in ($Spec -split '[,;，\s]+')) {
        $t = $raw.Trim()
        if (-not $t) { continue }

        # 192.168.1.10-254
        if ($t -match '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.(\d{1,3})-(\d{1,3})$') {
            $prefix = $Matches[1]; $a = [int]$Matches[2]; $b = [int]$Matches[3]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            foreach ($i in $a..$b) { [void]$result.Add("$prefix.$i") }
            continue
        }

        # 192.168.1.0/24
        if ($t -match '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}/(\d{1,2})$') {
            $prefix = $Matches[1]; $bits = [int]$Matches[2]
            if ($bits -ge 24) {
                foreach ($i in 1..254) { [void]$result.Add("$prefix.$i") }
            } else {
                Out-Warn ("暂只支持 /24 及更细的网段：{0}" -f $t)
            }
            continue
        }

        [void]$result.Add($t)
    }
    return @($result)
}

function Get-TargetGridInfo {
    param([string[]]$Targets)
    # 全部落在同一个 /24 的 IPv4 → 返回 prefix/min/max；否则返回 $null（回退列表显示）
    $prefix = $null
    $octs = New-Object System.Collections.ArrayList
    foreach ($t in $Targets) {
        if ($t -notmatch '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.(\d{1,3})$') { return $null }
        if ($null -eq $prefix) { $prefix = $Matches[1] }
        elseif ($prefix -ne $Matches[1]) { return $null }
        [void]$octs.Add([int]$Matches[2])
    }
    if ($octs.Count -eq 0) { return $null }
    $mm = $octs | Measure-Object -Minimum -Maximum
    return [pscustomobject]@{ Prefix = $prefix; Min = [int]$mm.Minimum; Max = [int]$mm.Maximum }
}

function Write-ResultGrid {
    param([string]$Title, [object[]]$Cells, [int]$Columns = 10)
    if (-not $Cells -or $Cells.Count -eq 0) { return }
    $maxLen = 1
    foreach ($c in $Cells) { if ($c.Label.Length -gt $maxLen) { $maxLen = $c.Label.Length } }
    $w = [Math]::Max(3, $maxLen) + 2
    $border = '  +' + ((('-' * $w) + '+') * $Columns)
    Write-C ''
    if ($Title) { Write-C ('  ' + $Title) 'Cyan'; Write-C '' }
    Write-C $border 'DarkGray'
    for ($i = 0; $i -lt $Cells.Count; $i += $Columns) {
        if ($Script:NoColor) { Write-Host '  |' -NoNewline } else { Write-Host '  |' -NoNewline -ForegroundColor DarkGray }
        for ($j = 0; $j -lt $Columns; $j++) {
            $idx = $i + $j
            if ($idx -lt $Cells.Count) {
                $c = $Cells[$idx]
                $pad = $w - $c.Label.Length
                $left = [int][Math]::Floor($pad / 2)
                $cellTxt = (' ' * $left) + $c.Label + (' ' * ($pad - $left))
                if ($Script:NoColor) { Write-Host $cellTxt -NoNewline }
                elseif ($c.Up) { Write-Host $cellTxt -NoNewline -BackgroundColor Green -ForegroundColor White }
                else { Write-Host $cellTxt -NoNewline -ForegroundColor DarkGray }
            } else {
                Write-Host (' ' * $w) -NoNewline
            }
            if ($Script:NoColor) { Write-Host '|' -NoNewline } else { Write-Host '|' -NoNewline -ForegroundColor DarkGray }
        }
        Write-Host ''
    }
    Write-C $border 'DarkGray'
}

function Invoke-BatchPing {
    $defaultSpec = Get-DefaultTargetSpec
    $spec = $defaultSpec
    if (-not $Script:Yes) {
        $ans = Read-Host ("  目标（如 192.168.1.1-254 / 192.168.1.0/24 / 多个用逗号分隔，回车默认 {0}）" -f $defaultSpec)
        if ($ans) { $spec = $ans.Trim() }
    }
    $targets = @(Expand-TargetList -Spec $spec)
    if ($targets.Count -eq 0) { Out-Warn '没有解析到目标'; return }
    if ($targets.Count -gt 1024) { Out-Warn ("目标过多（{0} 个，上限 1024），已取消" -f $targets.Count); return }
    Out-Info ("共 {0} 个目标，并发探测中…" -f $targets.Count)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $rows = New-Object System.Collections.ArrayList
    $batch = 64
    for ($start = 0; $start -lt $targets.Count; $start += $batch) {
        $end = [Math]::Min($start + $batch - 1, $targets.Count - 1)
        $slice = @($targets[$start..$end])
        $pending = New-Object System.Collections.ArrayList
        foreach ($ip in $slice) {
            $pinger = New-Object System.Net.NetworkInformation.Ping
            $task = $pinger.SendPingAsync($ip, 1000)
            [void]$pending.Add([pscustomobject]@{ IP = $ip; Ping = $pinger; Task = $task })
        }
        foreach ($x in $pending) {
            $isUp = $false
            $rtt = -1
            try {
                if ($x.Task.Wait(1600) -and $x.Task.Result.Status -eq 'Success') {
                    $isUp = $true
                    $rtt = [int]$x.Task.Result.RoundtripTime
                }
            } catch { }
            try { $x.Ping.Dispose() } catch { }
            [void]$rows.Add([pscustomobject]@{ IP = $x.IP; Up = $isUp; Rtt = $rtt })
        }
    }
    $sw.Stop()

    $upCount = 0
    foreach ($r in $rows) { if ($r.Up) { $upCount++ } }

    $grid = Get-TargetGridInfo -Targets @($rows | ForEach-Object { $_.IP })
    if ($grid) {
        $sorted = @($rows | Sort-Object { [int]($_.IP.Substring($_.IP.LastIndexOf('.') + 1)) })
        $cells = New-Object System.Collections.ArrayList
        foreach ($r in $sorted) {
            $oct = $r.IP.Substring($r.IP.LastIndexOf('.') + 1)
            [void]$cells.Add([pscustomobject]@{ Label = $oct; Up = [bool]$r.Up; Rtt = $r.Rtt })
        }
        Write-ResultGrid -Title ("{0}.{1}-{0}.{2}（共 {3} 台）" -f $grid.Prefix, $grid.Min, $grid.Max, $rows.Count) -Cells @($cells) -Columns 10
    } else {
        Write-C ''
        Write-C ("  {0,3}  {1,-18} {2,-6} {3,8}" -f '#', 'IP / Host', 'Status', 'RTT') 'Cyan'
        Write-C ('  ' + ('-' * 44)) 'DarkGray'
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $r = $rows[$i]
            if ($r.Up) { Write-C ("  {0,3}  {1,-18} {2,-6} {3,8}" -f ($i + 1), $r.IP, 'UP', ("{0} ms" -f $r.Rtt)) 'Green' }
            else { Write-C ("  {0,3}  {1,-18} {2,-6} {3,8}" -f ($i + 1), $r.IP, 'down', '-') 'DarkGray' }
        }
        Write-C ('  ' + ('-' * 44)) 'DarkGray'
    }
    Write-C ''
    Out-Ok ("在线 {0} / {1}，离线 {2}，耗时 {3:N1} 秒" -f $upCount, $rows.Count, ($rows.Count - $upCount), $sw.Elapsed.TotalSeconds)
    if ($upCount -gt 0) {
        $upList = @($rows | Where-Object { $_.Up } | ForEach-Object { "{0} ({1}ms)" -f $_.IP, $_.Rtt })
        Out-Info ("在线主机：{0}" -f ($upList -join '  '))
    }
}

function Invoke-TraceRoute {
    $target = '223.5.5.5'
    if (-not $Script:Yes) {
        $ans = Read-Host ("  目标主机/IP（回车默认 {0}）" -f $target)
        if ($ans) { $target = $ans.Trim() }
    }
    if (-not (Confirm-Action ("追踪到 {0} 的路由（最多 30 跳）？" -f $target))) { Out-Warn '已取消'; return }
    Out-Info 'tracert -d（不解析域名，速度快）'
    & tracert.exe -d -h 30 -w 1000 $target
}

function Test-TcpPortFast {
    param([string]$TargetIp, [int]$Port, [int]$TimeoutMs = 800)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $task = $client.ConnectAsync($TargetIp, $Port)
        if ($task.Wait($TimeoutMs)) {
            $sw.Stop()
            return [pscustomobject]@{ Open = $true; Ms = [int]$sw.ElapsedMilliseconds }
        }
        return [pscustomobject]@{ Open = $false; Ms = -1 }
    } catch {
        return [pscustomobject]@{ Open = $false; Ms = -1 }
    } finally {
        try { $client.Close() } catch { }
    }
}

function Invoke-PortTraceRoute {
    $target = 'www.baidu.com'
    $port = 443
    if (-not $Script:Yes) {
        $a1 = Read-Host ("  目标主机/IP（回车默认 {0}）" -f $target)
        if ($a1) { $target = $a1.Trim() }
        $a2 = Read-Host ("  端口（回车默认 {0}）" -f $port)
        if ($a2) { $port = [int]$a2 }
    }
    if (-not (Confirm-Action ("沿路径逐跳测试 {0}:{1} 的 TCP 端口？" -f $target, $port))) { Out-Warn '已取消'; return }

    Out-Step '第一步：ICMP 路由追踪（取路径 IP）'
    $raw = @(& tracert.exe -d -h 20 -w 800 $target 2>&1)
    $hops = New-Object System.Collections.ArrayList
    foreach ($line in $raw) {
        if ($line -match '^\s*(\d{1,2})\s+.*?(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\s*$') {
            [void]$hops.Add([pscustomobject]@{ Hop = [int]$Matches[1]; IP = $Matches[2] })
        }
    }
    if ($hops.Count -eq 0) { Out-Warn '没有解析到路径 IP（可能被防火墙全拦或目标在本机）'; return }
    Out-Info ("路径共 {0} 跳" -f $hops.Count)

    Out-Step ("第二步：逐跳测试 TCP {0} 端口" -f $port)
    Write-C ''
    Write-C ("  {0,3}  {1,-18} {2,-10} {3,8}" -f 'Hop', 'IP', 'Port', 'RTT') 'Cyan'
    Write-C ('  ' + ('-' * 46)) 'DarkGray'
    $reachable = 0
    foreach ($h in $hops) {
        $r = Test-TcpPortFast -TargetIp $h.IP -Port $port -TimeoutMs 800
        if ($r.Open) {
            $reachable++
            Write-C ("  {0,3}  {1,-18} {2,-10} {3,8}" -f $h.Hop, $h.IP, 'open', ("{0} ms" -f $r.Ms)) 'Green'
        } else {
            Write-C ("  {0,3}  {1,-18} {2,-10} {3,8}" -f $h.Hop, $h.IP, 'closed', '-') 'DarkGray'
        }
    }
    Write-C ('  ' + ('-' * 46)) 'DarkGray'
    Out-Ok ("端口开放 {0} / {1} 跳（通常只有目标主机开放）" -f $reachable, $hops.Count)
    Out-Info '说明：中间跳显示 closed 多为设备不响应端口探测，不代表路径断开'
}

function Start-SadpScan {
    Ensure-ToolDir
    $dest = Join-Path $Script:ToolDir 'sadp_scan.exe'
    $url = 'https://f.xbta.cc/ai/win/toolbox/bin/sadp_scan.exe'
    if (Test-Path -LiteralPath $dest) {
        Out-Ok ("已存在：{0}" -f $dest)
    } else {
        Out-Info '下载 sadp_scan.exe（自研海康 SADP 扫描器，约 6.5 MB）…'
        $f = Invoke-Download -Url $url -OutFile $dest -Sha256 '1e4834b62b3180e98b2c4ab9cfacb83f5c7e7e34dd93461f92c67dc79e98715a' -NoProxy
        Test-PeFile -Path $dest
        Out-Ok ("已下载：{0:N0} 字节" -f $f.Length)
    }
    Out-Info 'SADP 发现阶段不需要设备密码，可直接读型号 / 序列号 / 固件 / 端口'
    Push-Location $Script:ToolDir
    try {
        & $dest
    } finally {
        Pop-Location
    }
}

# ============================================================================
# 端口扫描矩阵 / 端口占用 / 搜索 / 日志
# ============================================================================

function Expand-PortList {
    param([string]$Spec)
    $list = New-Object System.Collections.ArrayList
    foreach ($raw in ($Spec -split '[,;，\s]+')) {
        $t = $raw.Trim()
        if (-not $t) { continue }
        if ($t -match '^(\d{1,5})-(\d{1,5})$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            foreach ($x in $a..$b) { if ($x -ge 1 -and $x -le 65535) { [void]$list.Add($x) } }
        } elseif ($t -match '^\d{1,5}$') {
            $x = [int]$t
            if ($x -ge 1 -and $x -le 65535) { [void]$list.Add($x) }
        }
    }
    return @($list | Sort-Object -Unique)
}

function Invoke-PortMatrix {
    $spec = Get-DefaultTargetSpec
    $portSpec = '80,443,554,8000,8443,37777'
    if (-not $Script:Yes) {
        $a1 = Read-Host ("  目标（网段/列表，回车默认 {0}）" -f $spec)
        if ($a1) { $spec = $a1.Trim() }
        $a2 = Read-Host ("  端口（逗号或区间，回车默认 {0}）" -f $portSpec)
        if ($a2) { $portSpec = $a2.Trim() }
    }
    $hosts = @(Expand-TargetList -Spec $spec)
    $ports = @(Expand-PortList -Spec $portSpec)
    if ($hosts.Count -eq 0 -or $ports.Count -eq 0) { Out-Warn '目标或端口为空'; return }
    $total = $hosts.Count * $ports.Count
    if ($total -gt 4000) { Out-Warn ("探测数 {0} 过大（上限 4000），请缩小范围" -f $total); return }
    if ($ports.Count -gt 16) { Out-Warn ("端口多于 16 个，表格会很宽（{0} 列）" -f $ports.Count) }
    Out-Info ("{0} 个目标 × {1} 个端口 = {2} 次探测" -f $hosts.Count, $ports.Count, $total)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $openMap = @{}
    foreach ($h in $hosts) { $openMap[$h] = New-Object System.Collections.ArrayList }

    $queue = New-Object System.Collections.ArrayList
    foreach ($h in $hosts) { foreach ($p in $ports) { [void]$queue.Add([pscustomobject]@{ Host = $h; Port = $p }) } }

    $batch = 160
    for ($start = 0; $start -lt $queue.Count; $start += $batch) {
        $end = [Math]::Min($start + $batch - 1, $queue.Count - 1)
        $slice = @($queue[$start..$end])
        $pending = New-Object System.Collections.ArrayList
        foreach ($q in $slice) {
            $client = New-Object System.Net.Sockets.TcpClient
            try {
                $task = $client.ConnectAsync($q.Host, $q.Port)
                [void]$pending.Add([pscustomobject]@{ Host = $q.Host; Port = $q.Port; Client = $client; Task = $task })
            } catch {
                try { $client.Close() } catch { }
            }
        }
        # 同一批共享 700ms 截止时间（逐个 Wait 会把等待时间叠成 批大小×700ms）
        $deadline = [DateTime]::UtcNow.AddMilliseconds(700)
        foreach ($x in $pending) {
            if ($x.Task.IsCompleted) {
                if ($x.Task.Status -eq 'RanToCompletion') { [void]$openMap[$x.Host].Add($x.Port) }
            } else {
                $remain = [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds
                if ($remain -gt 0) {
                    try { if ($x.Task.Wait($remain)) { [void]$openMap[$x.Host].Add($x.Port) } } catch { }
                }
            }
            try { $x.Client.Close() } catch { }
        }
    }
    $sw.Stop()

    Write-C ''
    $head = ("  {0,3}  {1,-16}" -f '#', 'IP / Host')
    foreach ($p in $ports) { $head += ("{0,-6}" -f $p) }
    $head += '  开放'
    Write-C $head 'Cyan'
    Write-C ('  ' + ('-' * 64)) 'DarkGray'
    for ($i = 0; $i -lt $hosts.Count; $i++) {
        $h = $hosts[$i]
        if ($Script:NoColor) { Write-Host ("  {0,3}  {1,-16}" -f ($i + 1), $h) -NoNewline }
        else { Write-Host ("  {0,3}  {1,-16}" -f ($i + 1), $h) -NoNewline -ForegroundColor Gray }
        foreach ($p in $ports) {
            if ($openMap[$h].Contains($p)) {
                if ($Script:NoColor) { Write-Host ("{0,-6}" -f 'o') -NoNewline }
                else { Write-Host ("{0,-6}" -f 'o') -NoNewline -ForegroundColor Green }
            } else {
                if ($Script:NoColor) { Write-Host ("{0,-6}" -f '.') -NoNewline }
                else { Write-Host ("{0,-6}" -f '.') -NoNewline -ForegroundColor DarkGray }
            }
        }
        if ($Script:NoColor) { Write-Host ("  {0}" -f $openMap[$h].Count) }
        else { Write-Host ("  {0}" -f $openMap[$h].Count) -ForegroundColor White }
    }
    Write-C ('  ' + ('-' * 64)) 'DarkGray'

    $anyOpen = $false
    foreach ($h in $hosts) {
        if ($openMap[$h].Count -gt 0) {
            $anyOpen = $true
            Out-Info ("{0} → {1}" -f $h, (($openMap[$h] | Sort-Object) -join ', '))
        }
    }
    if (-not $anyOpen) { Out-Warn '没有发现开放的端口' }
    Out-Ok ("完成，耗时 {0:N1} 秒（o=开放，.=关闭/超时）" -f $sw.Elapsed.TotalSeconds)
}

function Get-PortOwner {
    $port = 8080
    if (-not $Script:Yes) {
        $ans = Read-Host ("  端口（回车默认 {0}）" -f $port)
        if ($ans) { $port = [int]$ans }
    }
    Out-Step ("查询端口 {0} 的占用进程" -f $port)
    $found = $false
    $tcp = @(Get-NetTCPConnection -LocalPort $port -ErrorAction SilentlyContinue)
    foreach ($c in $tcp) {
        $found = $true
        $proc = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        $pname = if ($proc) { $proc.ProcessName } else { '?' }
        Out-Info ("TCP {0,-12} 本地 {1,-22} PID {2,-6} {3}" -f $c.State, ("{0}:{1}" -f $c.LocalAddress, $c.LocalPort), $c.OwningProcess, $pname)
        if ($proc -and $proc.Path) { Out-Info ("      路径：{0}" -f $proc.Path) }
    }
    $udp = @(Get-NetUDPEndpoint -LocalPort $port -ErrorAction SilentlyContinue)
    foreach ($u in $udp) {
        $found = $true
        $proc = Get-Process -Id $u.OwningProcess -ErrorAction SilentlyContinue
        $pname = if ($proc) { $proc.ProcessName } else { '?' }
        Out-Info ("UDP {0,-12} 本地 {1,-22} PID {2,-6} {3}" -f 'listen', ("{0}:{1}" -f $u.LocalAddress, $u.LocalPort), $u.OwningProcess, $pname)
    }
    if (-not $found) {
        Out-Warn ("没有进程占用 {0} 端口" -f $port)
        $raw = @(& netstat.exe -ano 2>$null | Select-String -Pattern (":{0}\b" -f $port))
        if ($raw.Count -gt 0) {
            Out-Info 'netstat 结果：'
            $raw | ForEach-Object { Out-Info $_.Line.Trim() }
        }
    }
}

function Get-LogPath {
    $dir = Join-Path $env:LOCALAPPDATA 'xbta-toolbox'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return (Join-Path $dir 'actions.log')
}

function Write-ActionLog {
    param([string]$Id, [string]$Result, [double]$Seconds, [string]$ErrorText = '')
    if ($Script:NoLog) { return }
    try {
        $line = '{0} | {1,-12} | {2,-4} | {3,6:N1}s | {4}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Id, $Result, $Seconds, $ErrorText
        Add-Content -LiteralPath (Get-LogPath) -Value $line -Encoding UTF8
    } catch { }
}

function Show-ActionLog {
    $path = Get-LogPath
    Out-Step '最近 40 条执行记录'
    if (-not (Test-Path -LiteralPath $path)) { Out-Warn '还没有日志（执行任意动作后自动生成）'; return }
    Get-Content -LiteralPath $path -Tail 40 | ForEach-Object { Write-C ("  {0}" -f $_) 'Gray' }
    Out-Info ("日志文件：{0}" -f $path)
}

function Search-Actions {
    param([string]$Keyword)
    $kw = $Keyword.Trim()
    $hits = @($Script:Actions | Where-Object { $_.Id -like "*$kw*" -or $_.Name -like "*$kw*" -or $_.Group -like "*$kw*" })
    if ($hits.Count -eq 0) { Out-Warn ("没有匹配「{0}」的动作" -f $kw); return }
    Write-C ''
    Write-C ("搜索「{0}」：{1} 项" -f $kw, $hits.Count) 'Cyan'
    for ($i = 0; $i -lt $hits.Count; $i++) {
        $h = $hits[$i]
        Write-C ("  {0,2}. [{1}] {2}{3}    ({4})" -f ($i + 1), $h.Group, $h.Name, (Format-ActionFlags $h), $h.Id) 'Gray'
    }
    Write-C '   0. 返回' 'DarkGray'
    $ch = Read-Host '  请输入编号'
    if ($ch -eq '' -or $ch -eq '0' -or $ch -eq 'q') { return }
    $n = 0
    if (-not [int]::TryParse($ch, [ref]$n)) { Out-Warn '输入无效'; return }
    if ($n -lt 1 -or $n -gt $hits.Count) { Out-Warn '编号超出范围'; return }
    $target = $hits[$n - 1]
    $pos = -1
    for ($k = 0; $k -lt $Script:Actions.Count; $k++) {
        if ($Script:Actions[$k].Id -eq $target.Id) { $pos = $k; break }
    }
    Invoke-Chosen -Index ($pos + 1)
}

# ============================================================================
# 系统维护
# ============================================================================

function Show-SysInfo {
    $os  = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    Out-Step '系统信息'
    if ($os) {
        Out-Info ("系统      ：{0}" -f $os.Caption)
        Out-Info ("版本      ：{0}（Build {1}）" -f $os.Version, $os.BuildNumber)
        $up = (Get-Date) - $os.LastBootUpTime
        Out-Info ("已运行    ：{0} 天 {1} 小时" -f $up.Days, $up.Hours)
        Out-Info ("内存      ：{0:N1} GB 可用 / {1:N1} GB 总计" -f ($os.FreePhysicalMemory/1MB), ($os.TotalVisibleMemorySize/1MB))
    }
    if ($cpu) { Out-Info ("处理器    ：{0}" -f $cpu.Name.Trim()) }
    $disks = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction SilentlyContinue
    foreach ($d in $disks) {
        Out-Info ("磁盘 {0}  ：{1:N1} GB 可用 / {2:N1} GB" -f $d.DeviceID, ($d.FreeSpace/1GB), ($d.Size/1GB))
    }
    Out-Info ("当前用户  ：{0}\{1}（管理员：{2}）" -f $env:USERDOMAIN, $env:USERNAME, $Script:IsAdmin)
    Out-Step '激活状态（只读）'
    & cscript.exe //nologo "$env:SystemRoot\System32\slmgr.vbs" /xpr 2>&1 | ForEach-Object { Out-Info $_ }
}

function Test-NtpServer {
    $server = '203.107.6.88'
    if (-not $Script:Yes) {
        $ans = Read-Host ("  NTP 服务器地址（回车用默认 {0}）" -f $server)
        if ($ans) { $server = $ans.Trim() }
    }
    if (-not (Confirm-Action ("对 {0} 发 5 个时间样本？" -f $server))) { Out-Warn '已取消'; return }
    Out-Info ("w32tm /stripchart /computer:{0}" -f $server)
    & w32tm /stripchart /computer:$server /samples:5 /dataonly
    if ($LASTEXITCODE -ne 0) { Out-Warn '请求失败：可能被网络/防火墙拦截 UDP 123，或地址不可用' }
    Out-Info '本机时间源：w32tm /query /status'
}

function Start-NtpServerTool {
    $url = 'https://f.xbta.cc/ai/win/ntp-server/ntp-server.bat'
    $dest = Join-Path $env:TEMP 'ntp-server.bat'
    Invoke-Download -Url $url -OutFile $dest -NoProxy
    Out-Info ("已下载 NTP 服务器开关：{0}" -f $dest)
    if (-not (Confirm-Action '立即运行 ntp-server.bat（会打开交互菜单）？')) { Out-Info ('可稍后手动双击：' + $dest); return }
    Start-Process -FilePath 'cmd.exe' -ArgumentList ('/c "{0}"' -f $dest)
}

function Repair-SystemFiles {
    Out-Step '第一步：只读扫描（ScanHealth，不改任何东西）'
    & dism.exe /Online /Cleanup-Image /ScanHealth
    if (-not (Confirm-Action '扫描结束。是否继续修复（RestoreHealth + sfc /scannow，可能 10~30 分钟）？')) {
        Out-Warn '已停留在扫描结果，未做修改'
        return
    }
    Out-Step '第二步：DISM 修复（联网）'
    & dism.exe /Online /Cleanup-Image /RestoreHealth
    Out-Step '第三步：sfc /scannow'
    & sfc.exe /scannow
    Out-Ok '修复流程结束，建议重启后再复查'
}

function Invoke-NetDiag {
    Out-Step 'DNS 缓存'
    & ipconfig.exe /flushdns | ForEach-Object { Out-Info $_ }
    Out-Step '端口连通性测试'
    $hostName = 'www.baidu.com'
    if (-not $Script:Yes) {
        $h = Read-Host ("  目标主机（回车默认 {0}）" -f $hostName)
        if ($h) { $hostName = $h.Trim() }
        $p = Read-Host '  端口（回车默认 443）'
    } else { $p = '' }
    $port = 443
    if ($p) { $port = [int]$p }
    try {
        $r = Test-NetConnection -ComputerName $hostName -Port $port -WarningAction SilentlyContinue
        Out-Info ("{0}:{1} 连通：{2}" -f $hostName, $port, $r.TcpTestSucceeded)
    } catch { Out-Warn $_.Exception.Message }

    Out-Step '重置 Winsock（会提示需重启）'
    if (Confirm-Action '要重置 Winsock 吗？（修复疑难网络问题，执行后需重启）') {
        & netsh.exe winsock reset | ForEach-Object { Out-Info $_ }
        Out-Warn '已重置，重启后生效'
    } else { Out-Info '已跳过' }
}

function Start-BiosReboot {
    Out-Warn '此操作会立即重启并尝试进入 UEFI/BIOS 设置界面。'
    Out-Info '前提：主板支持 UEFI、系统以 UEFI 方式安装、已关闭「快速启动」，否则只会普通重启。'
    if (-not (Confirm-Action '确认要重启吗？')) { Out-Warn '已取消'; return }
    if (-not (Confirm-Danger '最后确认：将重启并进入 BIOS 设置。' 'BIOS')) { Out-Warn '已取消'; return }
    Out-Info '5 秒后重启，若要取消请立刻执行：shutdown /a'
    & shutdown.exe /r /fw /t 5
    if ($LASTEXITCODE -ne 0) { Out-Warn '命令返回失败：可能不支持 /fw（需 UEFI 固件），可改用 shutdown /r /t 5' }
}

# ============================================================================
# 我的开源项目
# ============================================================================

function Get-OpenSourceItem {
    param([string]$Name)
    $map = @{
        'ntp-server'  = @{ Url = 'https://f.xbta.cc/ai/win/ntp-server/ntp-server.bat'; File = 'ntp-server.bat' }
        'rpm-centos7' = @{ Url = 'https://f.xbta.cc/ai/win/rpm-centos7/rpm-centos7.ps1'; File = 'rpm-centos7.ps1' }
    }
    return $map[$Name]
}

function Install-OpenSourceItem {
    param([string]$Name, [string]$Hint = '')
    $item = Get-OpenSourceItem -Name $Name
    if (-not $item) { throw ('未知项目：' + $Name) }
    Ensure-ToolDir
    $dest = Join-Path $Script:ToolDir $item.File
    Out-Info ("下载：{0}" -f $item.Url)
    Invoke-Download -Url $item.Url -OutFile $dest | Out-Null
    Out-Ok ("已下载到 {0}" -f $dest)
    if ($Hint) { Out-Info $Hint } else { Out-Info ("用法：查看 https://github.com/rentianyu/ai 中对应 README") }
}

# ============================================================================
# 动作注册
# ============================================================================

function Register-Action {
    param(
        [string]$Id, [string]$Group, [string]$Name,
        [bool]$Admin = $false, [string]$Risk = '低', [bool]$ReadOnly = $false,
        [scriptblock]$Run, [scriptblock]$Installed = $null, [string]$Note = ''
    )
    [void]$Script:Actions.Add([pscustomobject]@{
        Id = $Id; Group = $Group; Name = $Name; Admin = $Admin
        Risk = $Risk; ReadOnly = $ReadOnly; Run = $Run; Installed = $Installed; Note = $Note
    })
}

function Register-AllActions {
    # ---- 基础工具 ----
    Register-Action -Id 'jq' -Group '基础工具' -Name '安装 jq（JSON 处理）' -Run {
        Install-Jq
    } -Installed { Test-Path (Join-Path $Script:ToolDir 'jq.exe') }

    Register-Action -Id 'busybox' -Group '基础工具' -Name '安装 busybox（常用 Unix 命令）' -Run {
        Install-Busybox
    } -Installed { Test-Path (Join-Path $Script:ToolDir 'busybox.exe') }

    Register-Action -Id 'tcping' -Group '基础工具' -Name '安装 tcping（TCP 探测）' -Run {
        Install-Tcping
    } -Installed { Test-Path (Join-Path $Script:ToolDir 'tcping.exe') }

    Register-Action -Id 'telnet' -Group '基础工具' -Name '启用 Telnet 客户端' -Admin $true -Run {
        Install-TelnetClient
    } -Installed {
        try { (Get-WindowsCapability -Online -Name 'Telnet.Client*').State -eq 'Installed' } catch { $false }
    }

    Register-Action -Id 'openssh' -Group '基础工具' -Name '安装 OpenSSH 客户端' -Admin $true -Run {
        Install-OpenSSHClient
    } -Installed {
        try { (Get-WindowsCapability -Online -Name 'OpenSSH.Client*').State -eq 'Installed' } catch { $false }
    }

    # ---- 网络工具 ----
    Register-Action -Id 'batch-ping' -Group '网络工具' -Name '批量 Ping（支持网段/列表，彩色结果）' -ReadOnly $true -Run {
        Invoke-BatchPing
    }

    Register-Action -Id 'trace-route' -Group '网络工具' -Name 'IP 路由追踪（tracert）' -ReadOnly $true -Run {
        Invoke-TraceRoute
    }

    Register-Action -Id 'port-trace' -Group '网络工具' -Name '端口路由追踪（路径 + 逐跳端口）' -ReadOnly $true -Run {
        Invoke-PortTraceRoute
    }

    Register-Action -Id 'port-matrix' -Group '网络工具' -Name '端口扫描矩阵（多主机 × 多端口）' -ReadOnly $true -Run {
        Invoke-PortMatrix
    }

    # ---- 系统维护 ----
    Register-Action -Id 'sysinfo' -Group '系统维护' -Name '系统信息（版本/内存/磁盘/激活）' -ReadOnly $true -Run {
        Show-SysInfo
    }

    Register-Action -Id 'ntp-test' -Group '系统维护' -Name '测试 NTP 时间服务' -ReadOnly $true -Run {
        Test-NtpServer
    }

    Register-Action -Id 'ntp-server' -Group '系统维护' -Name 'NTP 服务器开关（我的开源项目）' -Admin $true -Run {
        Start-NtpServerTool
    }

    Register-Action -Id 'repair' -Group '系统维护' -Name '系统文件修复（DISM + sfc）' -Admin $true -Risk '中' -Run {
        Repair-SystemFiles
    }

    Register-Action -Id 'netdiag' -Group '系统维护' -Name '网络诊断（flushdns / 端口 / winsock）' -Risk '中' -Run {
        Invoke-NetDiag
    }

    Register-Action -Id 'port-owner' -Group '系统维护' -Name '端口占用查询（哪个进程占了端口）' -ReadOnly $true -Run {
        Get-PortOwner
    }

    Register-Action -Id 'bios' -Group '系统维护' -Name '重启并进入 BIOS 设置' -Admin $true -Risk '高' -Run {
        Start-BiosReboot
    }

    # ---- 三方脚本 ----
    Register-Action -Id 'debloat' -Group '三方脚本' -Name 'Win11Debloat（系统精简，官方交互菜单）' -Admin $true -Risk '中' -Run {
        $url = 'https://github.com/Raphire/Win11Debloat/releases/latest/download/Get.ps1'
        $args = @()
        if ($Script:Preview) { $args = @('-Preview') }
        Invoke-RemotePs1 -Url $url -Name 'Win11Debloat' -Risk '中' -Arguments $args
    }

    Register-Action -Id 'fix' -Group '三方脚本' -Name '系统修复命令清单（xbta.cc/fix）' -Admin $true -Risk '中' -Run {
        Invoke-RemoteCommands -Url 'https://xbta.cc/fix' -Name 'fix'
    }

    Register-Action -Id 'act-win' -Group '三方脚本' -Name '激活 Windows（get.activated.win）' -Admin $true -Risk '高' -Run {
        Invoke-RemotePs1 -Url 'https://get.activated.win' -Name 'activate-windows' -Risk '高'
    }

    Register-Action -Id 'act-office' -Group '三方脚本' -Name '激活 Office（get.activated.win）' -Admin $true -Risk '高' -Run {
        Invoke-RemotePs1 -Url 'https://get.activated.win' -Name 'activate-office' -Risk '高'
    }

    Register-Action -Id 'act-idm' -Group '三方脚本' -Name '激活 IDM（is.gd/iAS）' -Admin $true -Risk '高' -Run {
        Invoke-RemotePs1 -Url 'https://is.gd/iAS' -Name 'activate-idm' -Risk '高'
    }

    Register-Action -Id 'act-ide' -Group '三方脚本' -Name '激活 IDE（ckey.run）' -Admin $true -Risk '高' -Run {
        Invoke-RemotePs1 -Url 'https://ckey.run' -Name 'activate-ide' -Risk '高'
    }

    # ---- 我的开源 ----
    Register-Action -Id 'sadp' -Group '我的开源' -Name '海康 SADP 设备搜索（下载并运行 sadp_scan.exe）' -Run {
        Start-SadpScan
    }

    Register-Action -Id 'rpm-centos7' -Group '我的开源' -Name '下载 rpm-centos7（CentOS 7 离线 RPM 下载器）' -Run {
        Install-OpenSourceItem -Name 'rpm-centos7' -Hint '用法：powershell -ExecutionPolicy Bypass -File <路径>\rpm-centos7.ps1 -s nginx'
    }

    # ---- 工具管理 ----
    Register-Action -Id 'status' -Group '工具管理' -Name '查看本机已装工具' -ReadOnly $true -Run {
        Out-Step '工具目录'
        Out-Info $Script:ToolDir
        $names = @('jq.exe', 'busybox.exe', 'tcping.exe')
        foreach ($n in $names) {
            $p = Join-Path $Script:ToolDir $n
            if (Test-Path -LiteralPath $p) {
                $sz = (Get-Item -LiteralPath $p).Length
                Out-Ok ("{0}  {1:N0} 字节" -f $n, $sz)
            } else {
                Out-Warn ("{0}  未安装" -f $n)
            }
        }
        Out-Step 'PATH 检查'
        $procHas = ($env:Path -split ';') -contains $Script:ToolDir
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $userHas = $false
        if ($userPath) {
            $hit = @($userPath -split ';' | Where-Object { $_ -eq $Script:ToolDir })
            $userHas = ($hit.Count -gt 0)
        }
        if ($procHas) { Out-Ok '当前终端已可直接调用（PATH 已生效）' }
        elseif ($userHas) { Out-Ok '已写入用户 PATH，新开的终端生效' }
        else { Out-Warn '未加入 PATH，可执行「把工具目录加入用户 PATH」' }
    }

    Register-Action -Id 'fix-path' -Group '工具管理' -Name '把工具目录加入用户 PATH' -Run {
        Ensure-ToolDir
        if (Add-ToUserPath -Dir $Script:ToolDir) { Out-Ok '已加入用户 PATH（新开的终端生效）' }
        else { Out-Ok '已经在 PATH 中' }
    }

    Register-Action -Id 'view-log' -Group '工具管理' -Name '查看执行日志（最近 40 条）' -ReadOnly $true -Run {
        Show-ActionLog
    }

    Register-Action -Id 'open-dir' -Group '工具管理' -Name '打开工具目录' -ReadOnly $true -Run {
        Ensure-ToolDir
        Start-Process explorer.exe -ArgumentList $Script:ToolDir
        Out-Info ('已打开：' + $Script:ToolDir)
    }
}

# ============================================================================
# 菜单与调度
# ============================================================================

function Show-List {
    Out-Title (("xbta 工具箱  v{0}   ·   更新 {1}" -f $Script:Version, $Script:UpdatedAt))
    for ($i = 0; $i -lt $Script:Actions.Count; $i++) {
        $a = $Script:Actions[$i]
        if ($i -eq 0 -or $Script:Actions[$i - 1].Group -ne $a.Group) {
            Write-C ("`n[{0}]" -f $a.Group) 'Cyan'
        }
        $flags = @()
        if ($a.Admin) { $flags += '需管理员' }
        if ($a.ReadOnly) { $flags += '只读' }
        if ($a.Risk -eq '高') { $flags += '高风险' } elseif ($a.Risk -eq '中') { $flags += '中风险' }
        $tail = if ($flags.Count -gt 0) { '  <' + ($flags -join ' · ') + '>' } else { '' }
        Write-C ("  {0,2}. {1}{2}    ({3})" -f ($i + 1), $a.Name, $tail, $a.Id) 'Gray'
    }
    Write-C "`n用法：.\wins.ps1 -Action <Id>" 'DarkGray'
}

function Get-GroupNames {
    $list = New-Object System.Collections.ArrayList
    foreach ($a in $Script:Actions) {
        if (-not $list.Contains($a.Group)) { [void]$list.Add($a.Group) }
    }
    return @($list)
}

function Format-ActionFlags {
    param($Action)
    $flags = @()
    if ($Action.Admin -and -not $Script:IsAdmin) { $flags += '需管理员' }
    if ($Action.ReadOnly) { $flags += '只读' }
    if ($Action.Risk -eq '高') { $flags += '高风险' }
    if ($flags.Count -eq 0) { return '' }
    return '  (' + ($flags -join '，') + ')'
}

function Show-AllActions {
    Write-C ''
    for ($i = 0; $i -lt $Script:Actions.Count; $i++) {
        $a = $Script:Actions[$i]
        if ($i -eq 0 -or $Script:Actions[$i - 1].Group -ne $a.Group) {
            Write-C ("[{0}]" -f $a.Group) 'Cyan'
        }
        Write-C ("  {0,2}. {1}{2}    ({3})" -f ($i + 1), $a.Name, (Format-ActionFlags $a), $a.Id) 'Gray'
    }
    Write-C ''
    Out-Info '可直接执行：wins.ps1 -Action <Id>'
}

function Show-GroupMenu {
    param([string]$GroupName)
    while ($true) {
        $items = @($Script:Actions | Where-Object { $_.Group -eq $GroupName })
        Write-C ''
        Write-C ("[{0}]" -f $GroupName) 'Cyan'
        for ($i = 0; $i -lt $items.Count; $i++) {
            Write-C ("  {0,2}. {1}{2}" -f ($i + 1), $items[$i].Name, (Format-ActionFlags $items[$i])) 'Gray'
        }
        Write-C '   0. 返回上级' 'DarkGray'
        $ch = Read-Host '  请输入编号'
        if ($ch -eq '0' -or $ch -eq '' -or $ch -eq 'q') { return }
        $n = 0
        if (-not [int]::TryParse($ch, [ref]$n)) { Out-Warn '输入无效'; continue }
        if ($n -lt 1 -or $n -gt $items.Count) { Out-Warn '编号超出范围'; continue }
        $target = $items[$n - 1]
        $pos = -1
        for ($k = 0; $k -lt $Script:Actions.Count; $k++) {
            if ($Script:Actions[$k].Id -eq $target.Id) { $pos = $k; break }
        }
        Invoke-Chosen -Index ($pos + 1)
    }
}

function Show-RootMenu {
    while ($true) {
        $groups = @(Get-GroupNames)
        Write-C ''
        Write-C ("xbta 工具箱  v{0}   ·   更新 {1}" -f $Script:Version, $Script:UpdatedAt) 'White'
        Write-C ("工具目录 {0}" -f $Script:ToolDir) 'DarkGray'
        if (-not $Script:IsAdmin) { Write-C '当前不是管理员：需要管理员的动作会提示提权' 'DarkGray' }
        if ($Script:ToolDirFallback) { Write-C ('原工具目录不可写，已改用：{0}' -f $Script:ToolDir) 'DarkGray' }
        Write-C ''
        for ($i = 0; $i -lt $groups.Count; $i++) {
            $cnt = @($Script:Actions | Where-Object { $_.Group -eq $groups[$i] }).Count
            Write-C ("  {0}. {1}  ({2})" -f ($i + 1), $groups[$i], $cnt) 'Gray'
        }
        Write-C ("  {0}. 查看全部功能" -f ($groups.Count + 1)) 'Gray'
        Write-C '  0. 退出' 'Gray'
        Write-C ''
        $ch = Read-Host '  编号或关键词（如 ping / 端口 / 激活）'
        if ($ch -eq '0' -or $ch -eq '' -or $ch -eq 'q') { return }
        $n = 0
        if (-not [int]::TryParse($ch, [ref]$n)) {
            Search-Actions -Keyword $ch
            continue
        }
        if ($n -eq ($groups.Count + 1)) { Show-AllActions; continue }
        if ($n -lt 1 -or $n -gt $groups.Count) { Out-Warn '编号超出范围'; continue }
        Show-GroupMenu -GroupName $groups[$n - 1]
    }
}

function Invoke-Chosen {
    param([int]$Index)
    $a = $Script:Actions[$Index - 1]
    Write-C ''
    Out-Step $a.Name

    if ($a.Admin -and -not $Script:IsAdmin) {
        Out-Warn '该动作需要管理员权限'
        if (Confirm-Action '以管理员身份重新启动本工具箱并继续？') {
            Restart-Elevated -ActionId $a.Id
            exit 0
        }
        Out-Warn '已取消'
        return
    }

    if (-not $a.ReadOnly) {
        if (-not (Confirm-Action ('执行「{0}」？' -f $a.Name))) { Out-Warn '已取消'; return }
    }
    if ($a.Risk -eq '高') {
        if (-not (Confirm-Danger '高风险操作，确认继续？' 'YES')) { Out-Warn '已取消'; return }
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        & $a.Run
        $sw.Stop()
        Write-ActionLog -Id $a.Id -Result 'OK' -Seconds $sw.Elapsed.TotalSeconds
    } catch {
        $sw.Stop()
        Out-Fail $_.Exception.Message
        if ($_.ScriptStackTrace) { Write-C ($_.ScriptStackTrace) 'DarkGray' }
        Write-ActionLog -Id $a.Id -Result 'FAIL' -Seconds $sw.Elapsed.TotalSeconds -ErrorText ($_.Exception.Message -replace '\s+', ' ')
    }
}

# ============================================================================
# 入口
# ============================================================================

$Script:IsAdmin = Test-Admin
if (-not (Test-WritableDir $Script:ToolDir)) {
    $alt = Join-Path $env:LOCALAPPDATA 'xbta-toolbox\bin'
    if (Test-WritableDir $alt) {
        $Script:ToolDir = $alt
        $Script:ToolDirFallback = $true
    }
}
Register-AllActions

if ($List) {
    Show-List
    return
}

if ($Action) {
    $pos = -1
    for ($i = 0; $i -lt $Script:Actions.Count; $i++) {
        if ($Script:Actions[$i].Id -eq $Action) { $pos = $i; break }
    }
    if ($pos -lt 0) { Out-Fail ("找不到动作：{0}（用 -List 查看）" -f $Action); exit 1 }
    Invoke-Chosen -Index ($pos + 1)
    exit 0
}

Show-RootMenu
