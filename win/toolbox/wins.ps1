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
    [switch]$NoColor
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:Version = '1.1.0'
$Script:ToolDir = $ToolDir
$Script:Proxy   = $Proxy
$Script:Yes     = [bool]$Yes
$Script:Preview = [bool]$Preview
$Script:NoColor = [bool]$NoColor
$Script:IsAdmin = $false
$Script:Actions = New-Object System.Collections.ArrayList
$Script:GroupOrder = @('基础工具', '系统维护', '第三方脚本', '我的开源', '工具管理')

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
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
    if ($ActionId) { $argLine += (' -Action "{0}"' -f $ActionId) }
    if ($Script:Yes) { $argLine += ' -Yes' }
    if ($Script:Preview) { $argLine += ' -Preview' }
    if ($Script:ToolDir -ne 'C:\Tools\bin') { $argLine += (' -ToolDir "{0}"' -f $Script:ToolDir) }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -Verb RunAs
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

    if (-not (Confirm-Action '确认下载并执行这个第三方脚本？')) { Out-Warn '已取消'; return }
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
    $ver  = 'jq-1.8.2'
    $exe  = 'jq-windows-amd64.exe'
    $url  = "https://github.com/jqlang/jq/releases/download/$ver/$exe"
    Out-Info ("下载 jq {0} …" -f $ver)

    $hash = $null
    try {
        $sumUrl = "https://github.com/jqlang/jq/releases/download/$ver/sha256sum.txt"
        $txt = (Invoke-WebRequest -Uri (Resolve-Url $sumUrl) -UseBasicParsing -TimeoutSec 60).Content
        $line = @($txt -split "`n" | Where-Object { $_ -match [regex]::Escape($exe) }) | Select-Object -First 1
        if ($line) { $hash = ($line -split '\s+')[0] }
        if ($hash) { Out-Info ("官方 SHA256：{0}" -f $hash) }
    } catch { Out-Warn '未能获取官方校验值，改为校验文件头' }

    $dest = Join-Path $Script:ToolDir 'jq.exe'
    $f = Invoke-Download -Url $url -OutFile $dest -Sha256 $hash
    Test-PeFile -Path $dest
    Out-Ok ("jq 已安装：{0}（{1:N0} 字节）" -f $dest, $f.Length)
    $v = & $dest --version 2>$null
    if ($v) { Out-Ok ("版本：{0}" -f $v) }
    if (Add-ToUserPath -Dir $Script:ToolDir) { Out-Ok ("已加入用户 PATH：{0}（新开的终端生效）" -f $Script:ToolDir) }
}

function Install-Busybox {
    Ensure-ToolDir
    $dest = Join-Path $Script:ToolDir 'busybox.exe'
    $urls = @(
        'https://frippery.org/files/busybox/busybox.exe',
        'https://p.xbta.cc/https://frippery.org/files/busybox/busybox.exe'
    )
    $ok = $false
    foreach ($u in $urls) {
        try {
            Out-Info ("尝试：{0}" -f $u)
            $f = Invoke-Download -Url $u -OutFile $dest -NoProxy
            Test-PeFile -Path $dest
            Out-Ok ("busybox 已安装：{0}（{1:N0} 字节）" -f $dest, $f.Length)
            $ok = $true
            break
        } catch { Out-Warn $_.Exception.Message }
    }
    if (-not $ok) { throw '所有下载源都失败，请手动下载 busybox.exe 放到工具目录' }
    if (Add-ToUserPath -Dir $Script:ToolDir) { Out-Ok "已加入用户 PATH（新开的终端生效）" }
}

function Install-Tcping {
    Ensure-ToolDir
    $dest = Join-Path $Script:ToolDir 'tcping.exe'
    $f = Invoke-Download -Url 'https://elifulkerson.com/projects/tcping.exe' -OutFile $dest -NoProxy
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

    Register-Action -Id 'bios' -Group '系统维护' -Name '重启并进入 BIOS 设置' -Admin $true -Risk '高' -Run {
        Start-BiosReboot
    }

    # ---- 第三方脚本 ----
    Register-Action -Id 'debloat' -Group '第三方脚本' -Name 'Win11Debloat（系统精简，官方交互菜单）' -Admin $true -Risk '中' -Run {
        $url = 'https://github.com/Raphire/Win11Debloat/releases/latest/download/Get.ps1'
        $args = @()
        if ($Script:Preview) { $args = @('-Preview') }
        Invoke-RemotePs1 -Url $url -Name 'Win11Debloat' -Risk '中' -Arguments $args
    }

    Register-Action -Id 'fix' -Group '第三方脚本' -Name '系统修复命令清单（xbta.cc/fix）' -Admin $true -Risk '中' -Run {
        Invoke-RemoteCommands -Url 'https://xbta.cc/fix' -Name 'fix'
    }

    Register-Action -Id 'act-win' -Group '第三方脚本' -Name '激活 Windows（get.activated.win）' -Admin $true -Risk '高' -Run {
        Invoke-RemotePs1 -Url 'https://get.activated.win' -Name 'activate-windows' -Risk '高'
    }

    Register-Action -Id 'act-office' -Group '第三方脚本' -Name '激活 Office（get.activated.win）' -Admin $true -Risk '高' -Run {
        Invoke-RemotePs1 -Url 'https://get.activated.win' -Name 'activate-office' -Risk '高'
    }

    Register-Action -Id 'act-idm' -Group '第三方脚本' -Name '激活 IDM（is.gd/iAS）' -Admin $true -Risk '高' -Run {
        Invoke-RemotePs1 -Url 'https://is.gd/iAS' -Name 'activate-idm' -Risk '高'
    }

    Register-Action -Id 'act-ide' -Group '第三方脚本' -Name '激活 IDE（ckey.run）' -Admin $true -Risk '高' -Run {
        Invoke-RemotePs1 -Url 'https://ckey.run' -Name 'activate-ide' -Risk '高'
    }

    # ---- 我的开源 ----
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
    Out-Title (("xbta 工具箱（Windows）v{0}" -f $Script:Version))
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
        Write-C ('=' * 70) 'DarkGray'
        Out-Title ("  xbta 工具箱（Windows）v{0}    工具目录：{1}" -f $Script:Version, $Script:ToolDir)
        Write-C ('=' * 70) 'DarkGray'
        Write-C ''
        for ($i = 0; $i -lt $groups.Count; $i++) {
            $cnt = @($Script:Actions | Where-Object { $_.Group -eq $groups[$i] }).Count
            Write-C ("  {0}. {1}（{2} 项）" -f ($i + 1), $groups[$i], $cnt) 'Gray'
        }
        Write-C ("  {0}. 查看全部功能" -f ($groups.Count + 1)) 'Gray'
        Write-C '  0. 退出' 'Gray'
        $ch = Read-Host '  请输入编号'
        if ($ch -eq '0' -or $ch -eq '' -or $ch -eq 'q') { return }
        $n = 0
        if (-not [int]::TryParse($ch, [ref]$n)) { Out-Warn '输入无效'; continue }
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

    try {
        & $a.Run
    } catch {
        Out-Fail $_.Exception.Message
        if ($_.ScriptStackTrace) { Write-C ($_.ScriptStackTrace) 'DarkGray' }
    }
}

# ============================================================================
# 入口
# ============================================================================

$Script:IsAdmin = Test-Admin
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

Write-C ''
Write-C ("xbta 工具箱（Windows）v{0}" -f $Script:Version) 'White'
if (-not $Script:IsAdmin) { Write-C '当前不是管理员：需要管理员的动作会提示提权。' 'DarkGray' }
Show-RootMenu
