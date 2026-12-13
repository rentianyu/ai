# ntp-server — Windows NTP 时间服务器开关

把一台 Windows 电脑变成局域网 NTP 服务器（让摄像头、录像机、工控机、交换机、离线设备都来对时），
或者关掉这个能力恢复成普通客户端。所有操作都是可逆的，状态直接读系统，不写任何状态文件。

**单文件批处理**：只有一个 `.bat`，双击运行，自动申请管理员权限，不依赖 PowerShell 脚本。

| 项 | 值 |
|---|---|
| 脚本 | [ntp-server.bat](ntp-server.bat) |
| 版本 | 1.0.0 |
| 运行环境 | Windows 7 及以上（cmd，无需安装任何东西） |
| 下载 | `https://f.xbta.cc/ai/win/ntp-server/ntp-server.bat` |
| 变更记录 | [CHANGELOG.md](CHANGELOG.md) |

## 用法

**双击 `ntp-server.bat`**，会弹出 UAC 请求管理员权限，确认后进入菜单：

```
Windows NTP Server Switch v1.0.0

当前配置
----------------------------------------------------------------
  NtpServer\Enabled        : 0          --
  AnnounceFlags            : 10         --
  W32Time service          : RUNNING    [OK]
  Firewall UDP/123 inbound : 0          --
----------------------------------------------------------------
  结论：本机仅作为 NTP 客户端，未对外提供时间

  1  开启 NTP 服务器（让局域网设备来对时）
  2  关闭 NTP 服务器（恢复为普通客户端）
  3  刷新状态
  0  退出
```

也可以在命令行指定动作：

```cmd
ntp-server.bat status      :: 只看状态，不需要管理员
ntp-server.bat enable      :: 开启
ntp-server.bat disable     :: 关闭
ntp-server.bat enable -no-upstream   :: 开启但不动上游时间源
```

| 参数 | 说明 |
|---|---|
| 无参数 | 交互菜单（默认） |
| `status` | 只显示状态，只读、不提权 |
| `enable` / `on` | 开启 NTP 服务器 |
| `disable` / `off` | 关闭（恢复普通客户端） |
| `-no-upstream` | 开启时不改上游时间源（默认会写 `ntp.aliyun.com` + `ntp.tencent.com`） |

## 它到底改了什么

Windows 默认只做 NTP 客户端：向外部对时，但不响应别人的对时请求。开启 NTP 服务器需要三处同时成立：

| 位置 | 开启时 | 关闭时（Windows 默认） |
|---|---|---|
| `HKLM\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpServer` → `Enabled` | `1` | `0` |
| `HKLM\SYSTEM\CurrentControlSet\Services\W32Time\Config` → `AnnounceFlags` | `5`（bit0 = 宣告本机是时间服务器） | `10` |
| Windows 防火墙 | 入站 UDP 123 放行（规则名 `NTP Server (UDP 123)`） | 删除该规则 |

另外，服务每次改配置后会重启 `W32Time`，并执行一次 `w32tm /resync` 让本机立即对时。

**关闭不会停掉 Windows Time 服务**——本机仍然继续向外部对时，只是不再对别人提供时间服务。这是 Windows 的默认形态。

## 改了什么（相对最初的双击 .bat）

1. **修掉一个致命 bug**：原脚本用 `set "IS_ENABLED=0"  :: 注释` 把注释写在赋值行尾，cmd 会把 `0"  :: 注释` 整段当成变量值的一部分，导致 `!IS_ENABLED!` 恒为空、`if "!IS_ENABLED!" equ "1"` 永远不成立——**脚本每次运行都会走「关闭」分支**，从没真正开启过。
2. **不再用状态文件判断状态**：原脚本靠脚本目录下的 `ntp_service_status.txt` 是否存在来区分开/关，文件被删、被杀软清理、换机器拷贝、手工改过注册表都会误判。现在直接读注册表 + 服务状态 + 防火墙规则四项真实值来判定。
3. **从「双击即切换」改为显式动作**：菜单里 `1 开启` / `2 关闭` / `3 刷新`，命令行也支持 `enable` / `disable` / `status`，不会手滑把正在服务的机器关掉。
4. **启用时配置上游时间源**：本机自己时间不准，对外服务的时间就不可信。默认指向国内公共 NTP（阿里、腾讯）；内网有时间源时用 `-no-upstream` 保留现有设置。
5. **防火墙只加一条入站规则**：原脚本加的出站规则没有意义（出站默认允许）。现在先删后建，重复执行不会堆出多条规则。
6. **每一步都报结果**：注册表、上游配置、服务重启、强制同步、防火墙五项分别给出 `[OK]` / `[警告]` / `[失败]`，结束打印状态表与给局域网客户端用的命令。
7. **中文编码按 Windows 控制台处理**：文件本体存 GBK，运行时 `chcp 936` 保证中文不乱码，退出时还原原来的代码页。

## 局域网客户端怎么指过来

开启成功后脚本会打印本机 IP 和一条现成命令，在**客户端**上执行即可：

```cmd
w32tm /config /manualpeerlist:"192.0.2.10,0x9" /syncfromflags:manual /reliable:no /update
w32tm /resync
```

Linux / 摄像头 / 交换机这类设备，把 NTP 服务器地址填成本机 IP 即可（端口用默认 123）。

在本机验证服务是否响应：

```cmd
w32tm /stripchart /computer:127.0.0.1
```

## 风险提示

- **只在内网使用**：UDP 123 是典型的反射放大攻击端口，不要把这个端口直接映射到公网。
- **本机时间源不通时**，对外服务的时间会漂移。脚本在 `w32tm /resync` 失败时会明确告警；企业网络常封 UDP 123，此时可换用内网时间源。
- 关闭后 `AnnounceFlags` 恢复为 `10`（Windows 默认值）。如果这台机器原本是域成员且被组策略改过该值，以组策略为准。

## License

MIT，见 [../LICENSE](../LICENSE)。
