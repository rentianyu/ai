# wins — xbta 工具箱（Windows）

交互式菜单：安装常用工具、执行系统维护、调用本仓库的自研项目。
单文件 PowerShell 脚本，Windows 10/11 自带 PowerShell 5.1 直接可用。

| 项 | 值 |
|---|---|
| 脚本 | [wins.ps1](wins.ps1) |
| 版本 | 1.1.0 |
| 运行环境 | Windows 7 SP1+ / Windows PowerShell 5.1 或 PowerShell 7 |
| 入口 | `irm https://xbta.cc/wins \| iex` |
| 下载 | `https://f.xbta.cc/ai/win/toolbox/wins.ps1` |

## 用法

```powershell
# 直接进菜单（推荐）
irm https://xbta.cc/wins | iex

# 菜单是两级的：先选分类，再选动作
#   1. 基础工具（5 项）
#   2. 系统维护（6 项）
#   ...
#   6. 查看全部功能   ← 一次性列出所有动作与 Id
#   0. 退出

# 或下载后本地运行（可复用、可审计）
Invoke-WebRequest https://f.xbta.cc/ai/win/toolbox/wins.ps1 -OutFile wins.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\wins.ps1

# 非交互
.\wins.ps1 -List                    # 列出全部动作（含 Id、是否需要管理员、风险）
.\wins.ps1 -Action jq               # 执行指定动作
.\wins.ps1 -Action debloat -Preview # 只预览
.\wins.ps1 -Action sysinfo -Yes     # 跳过确认（慎用）
```

参数：

| 参数 | 说明 |
|---|---|
| `-List` | 只列动作 |
| `-Action <Id>` | 执行指定动作 |
| `-Yes` | 跳过确认（高风险动作也跳过，仅用于脚本化） |
| `-Preview` | 预览模式（Win11Debloat 传 `-Preview`） |
| `-ToolDir <路径>` | 工具安装目录，默认 `C:\Tools\bin` |
| `-Proxy <前缀>` | GitHub 加速前缀，默认 `https://p.xbta.cc/` |

## 菜单与加载

- **两级菜单**：一级选分类，二级选动作；`0` 返回上级
- **「查看全部功能」**：一级菜单最后一项，列出全部动作、所属分组、Id 与风险标记
- **加载不检测环境**：进入菜单时不检查任何命令是否已安装（不跑 `Get-WindowsCapability` 等），实测 `-List` 约 300 ms；需要看已装情况用「工具管理 → 查看本机已装工具」

## 动作清单

| 分组 | 动作 | 需管理员 | 风险 |
|---|---|---|---|
| 基础工具 | jq 1.8.2（SHA256 校验 + 装到 `C:\Tools\bin` + 写用户 PATH） | 否 | 低 |
| | busybox（frippery.org，失败自动回退代理） | 否 | 低 |
| | tcping（elifulkerson.com） | 否 | 低 |
| | Telnet 客户端（`dism` 启用，`pkgmgr` 已废弃） | 是 | 低 |
| | OpenSSH 客户端（`Add-WindowsCapability`） | 是 | 低 |
| 系统维护 | 系统信息（版本 / 内存 / 磁盘 / 激活状态） | 否 | 只读 |
| | 测试 NTP 时间服务（`w32tm /stripchart`，默认 203.107.6.88） | 否 | 只读 |
| | NTP 服务器开关（调用本仓库 `ntp-server`） | 是 | 低 |
| | 系统文件修复（先 ScanHealth 只读扫描，再 DISM + sfc） | 是 | 中 |
| | 网络诊断（flushdns / 端口连通 / winsock reset） | 否 | 中 |
| | 重启并进入 BIOS（`shutdown /r /fw`，双重确认） | 是 | 高 |
| 第三方脚本 | Win11Debloat（官方 release，先看片段再执行） | 是 | 中 |
| | 系统修复命令清单（`xbta.cc/fix`，逐条展示后执行） | 是 | 中 |
| | 激活 Windows / Office / IDM / IDE | 是 | 高 |
| 我的开源 | rpm-centos7（CentOS 7 离线 RPM 下载器） | 否 | 低 |
| 工具管理 | 已装工具检查、修复 PATH、打开工具目录 | 否 | 只读 |

## 安全设计

- 远程脚本**先下载到临时文件**，显示来源、大小和开头 12 行，确认后才执行；不使用裸 `irm | iex`
- 下载校验 HTTP 状态、字节数、PE 头；jq 额外校验官方 `sha256sum.txt` 的 SHA256
- 写操作一律确认；高风险动作（BIOS、系统精简、激活类）需要再输入 `YES`
- 需要管理员但当前不是管理员时，询问后以管理员身份重启本脚本并继续，不会静默提权

## 关于「激活」类动作

菜单里的激活项执行的是**第三方社区脚本**（`get.activated.win`、`is.gd/iAS`、`ckey.run`），
不是本仓库的代码，本仓库也不对其内容负责。这类工具绕过软件授权校验，
**是否使用、是否合法由你自行判断并承担后果**；商业环境请使用正版授权。
脚本做的是：显示来源 → 确认 → 高风险二次确认 → 执行，不在无声状态下运行。

## 自己加动作

改 `wins.ps1` 的 `Register-AllActions`，追加一条即可：

```powershell
Register-Action -Id 'mytool' -Group '我的开源' -Name '我的工具' -Run {
    # 这里写实现
}
```

## License

MIT，见 [../LICENSE](../LICENSE)。
