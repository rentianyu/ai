# wins — xbta 工具箱（Windows）

交互式菜单：安装常用工具、执行系统维护、调用本仓库的自研项目。
单文件 PowerShell 脚本，Windows 10/11 自带 PowerShell 5.1 直接可用。

| 项 | 值 |
|---|---|
| 脚本 | [wins.ps1](wins.ps1) |
| 版本 | 1.4.2 |
| 运行环境 | Windows 7 SP1+ / Windows PowerShell 5.1 或 PowerShell 7 |
| 入口 | `irm https://xbta.cc/wins \| iex` |
| 下载 | `https://f.xbta.cc/ai/win/toolbox/wins.ps1` |

## 用法

```powershell
# 直接进菜单（推荐）
irm https://xbta.cc/wins | iex

# 启动页（简洁版）：
#   xbta 工具箱  v1.4.1   ·   更新 2026-12-16 12:29
#   工具目录 C:\Tools\bin
#
#     1. 基础工具  (5)
#     2. 网络工具  (4)
#     ...
#     7. 查看全部功能   ← 一次性列出所有动作与 Id
#     0. 退出
#
#   编号或关键词（如 ping / 端口 / 激活）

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
| `-NoLog` | 不写执行日志（默认写 `%LOCALAPPDATA%\xbta-toolbox\actions.log`） |

## 菜单与加载

- **两级菜单**：一级选分类，二级选动作；`0` 返回上级
- **启动页**：标题行显示版本号与该脚本的更新时间（`$Script:UpdatedAt`，发版时同步更新），下面只列分组与「查看全部功能」
- **「查看全部功能」**：一级菜单最后一项，列出全部动作、所属分组、Id 与风险标记
- **非管理员 / `irm | iex` 运行**：需要管理员的动作会提示并以管理员身份重开一个新窗口继续该动作（`irm | iex` 场景没有脚本路径，新窗口会自动重新下载脚本再执行）；工具目录不可写时自动回退到 `%LOCALAPPDATA%\xbta-toolbox\bin`
- **加载不检测环境**：进入菜单时不检查任何命令是否已安装（不跑 `Get-WindowsCapability` 等），实测 `-List` 约 300 ms；需要看已装情况用「工具管理 → 查看本机已装工具」

## 动作清单

| 分组 | 动作 | 需管理员 | 风险 |
|---|---|---|---|
| 基础工具 | jq 1.8.2（f.xbta.cc 镜像 + SHA256 校验 + 装到 `C:\Tools\bin` + 写用户 PATH） | 否 | 低 |
| | busybox（f.xbta.cc 镜像，SHA256 校验） | 否 | 低 |
| | tcping（f.xbta.cc 镜像，SHA256 校验） | 否 | 低 |
| | Telnet 客户端（`dism` 启用，`pkgmgr` 已废弃） | 是 | 低 |
| | OpenSSH 客户端（`Add-WindowsCapability`） | 是 | 低 |
| 网络工具 | 批量 Ping（网段 / 列表，并发探测，网格表格结果 + 汇总） | 否 | 只读 |
| | IP 路由追踪（`tracert -d`，最多 30 跳） | 否 | 只读 |
| | 端口路由追踪（先取路径 IP，再逐跳测指定 TCP 端口） | 否 | 只读 |
| | 端口扫描矩阵（多主机 × 多端口，一次性出表） | 否 | 只读 |
| 系统维护 | 系统信息（版本 / 内存 / 磁盘 / 激活状态） | 否 | 只读 |
| | 测试 NTP 时间服务（`w32tm /stripchart`，默认 203.107.6.88） | 否 | 只读 |
| | NTP 服务器开关（调用本仓库 `ntp-server`） | 是 | 低 |
| | 系统文件修复（先 ScanHealth 只读扫描，再 DISM + sfc） | 是 | 中 |
| | 网络诊断（flushdns / 端口连通 / winsock reset） | 否 | 中 |
| | 端口占用查询（端口被哪个进程/PID 占用，含路径） | 否 | 只读 |
| | 重启并进入 BIOS（`shutdown /r /fw`，双重确认） | 是 | 高 |
| 三方脚本 | Win11Debloat（官方 release，先看片段再执行） | 是 | 中 |
| | 系统修复命令清单（`xbta.cc/fix`，逐条展示后执行） | 是 | 中 |
| | 激活 Windows / Office / IDM / IDE | 是 | 高 |
| 我的开源 | 海康 SADP 设备搜索（下载并运行 `sadp_scan.exe`，无需设备密码读型号/序列号） | 否 | 低 |
| | rpm-centos7（CentOS 7 离线 RPM 下载器） | 否 | 低 |
| 工具管理 | 已装工具检查、修复 PATH、查看执行日志、打开工具目录 | 否 | 只读 |

## 网络工具说明

- **批量 Ping**：目标支持 `192.168.1.1-254`、`192.168.1.0/24`、`192.168.1.1,8.8.8.8` 或主机名；**回车默认是当前在线网卡（默认路由出口）的 /24**；单批 64 并发；同一 /24 的结果按 10 列网格表格输出（每格是 IP 末段，在线为绿底白字，离线为灰字），非同一 /24 或主机名时回退为列表，末尾汇总在线/离线、耗时与在线主机明细
- **IP 路由追踪**：`tracert -d`（不解析域名，快），最多 30 跳
- **端口路由追踪**：先用 ICMP 取路径 IP，再对每一跳测试指定 TCP 端口（超时 800 ms），用于判断「从哪一跳开始端口不通」。中间跳显示 closed 多为设备不响应端口探测，不代表断链
- **SADP**：下载本仓库 `go/sadp_scan` 交叉编译的 `sadp_scan.exe`（Release `sadp_scan-v2.2.0`），校验 PE 头后运行；海康设备的发现阶段不需要密码

## 搜索与日志

- **动作搜索**：一级菜单直接输入关键词（如 `ping` / `端口` / `激活`），按名称、Id、分组匹配，选中即可执行
- **执行日志**：每次动作执行自动追加一行（时间 / Id / OK 或 FAIL / 耗时 / 错误），默认写 `%LOCALAPPDATA%\xbta-toolbox\actions.log`；「工具管理 → 查看执行日志」看最近 40 条，`-NoLog` 可关闭
- **端口扫描矩阵**：目标（回车默认在线网卡 /24）支持网段/列表，端口支持 `80,443` 或 `1-1024`，单次上限 4000 次探测，结果按主机一行、端口一列输出（`o` 开放 / `.` 关闭），并列出每台主机的开放端口

## 安全设计

- 远程脚本**先下载到临时文件**，显示来源、大小和开头 12 行，确认后才执行；不使用裸 `irm | iex`
- 工具二进制（jq / busybox / tcping / sadp_scan）统一从 `https://f.xbta.cc/ai/win/toolbox/bin/` 下载（R2 镜像），下载校验 HTTP 状态、字节数、PE 头与内置 SHA256；不再直连 GitHub / 第三方站点（三方脚本类动作除外）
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
