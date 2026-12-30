# opsq — Linux 统一运维查询入口

把「先查端口、再查进程、再查服务、再看日志」这几步合成一条命令。
核心设计是 **一个开关 + 一个值**，选项少到不用记；参数顺序不限。
纯 POSIX sh、零第三方依赖，Debian/Ubuntu 全功能，OpenWrt busybox 自动降级。

| 项 | 值 |
|---|---|
| 脚本 | [opsq.sh](opsq.sh) |
| 版本 | 1.8.6 |
| 兼容 | Debian / Ubuntu（dash）、OpenWrt（busybox ash） |
| 分发 | `https://f.xbta.cc/ai/sh/opsq/opsq.sh` |
| 安装 | `curl -fsSL https://f.xbta.cc/ai/sh/install/install.sh \| sh -s opsq` |
| 更新 | `opsq --update`（自动从分发地址拉新版并原子替换） |

---

把「先查端口、再查进程、再查服务、再看日志」这几步合成一条命令。核心设计是 **一个开关 + 一个值**，选项少到不用记。

## 安装

```bash
curl -fsSL https://f.xbta.cc/ai/sh/install/install.sh | sh -s opsq
opsq --update        # 已安装的后续更新
```

也可直接下载单文件：`https://f.xbta.cc/ai/sh/opsq/opsq.sh`

## 用法

```bash
# 参数顺序不限（全局选项可放任意位置，开关前后的值都能识别）
opsq -p 8080         # 端口：谁在监听 + 连接数 + 来源 IP + 进程全貌
opsq 8080 -p         # 与上面等价
opsq -d 5 -b 1234    # 与 opsq -b 1234 -d 5 等价
opsq -u 1000         # 用户：UID 或用户名均可，档案 + 全部进程 + 占用端口
opsq -i 1234         # 进程：cmdline / exe / cwd / 父子 / systemd 归属 / 端口
opsq -c nginx        # 进程名或命令行关键字，表格 + 前 3 个详情
opsq -f /var/log/x   # 文件：谁打开着它
opsq -b 1234         # 带宽：该进程实时 RX/TX（TCP）
opsq -b              # 带宽排行：全部进程 Top 10
opsq -b 1234 -d 5    # 5 秒平均 + 峰值（秒数用 -d）
opsq -b --cum        # 累计流量排行
opsq -io             # 磁盘 IO 排行（实际落盘字节）
opsq -io 1234 -d 5   # 单进程 IO 5 秒平均
opsq -s nginx        # systemd 服务：状态 + 进程 + 端口 + 日志尾
opsq -s              # 全部服务一览：运行 / 失败 / 未运行（失败标红）
opsq -t              # 定时任务：systemd timer + crontab 全部列出
opsq -t backup       # 单个任务：调度 + 上次结果 + 日志
opsq -r 1.2.3.4      # 反查：某 IP/域名被本机哪个进程连着
opsq --audit         # 暴露面巡检：哪些端口对外暴露、归属哪个服务
opsq -n              # 笔记本：查看全部笔记
opsq -n add 部署完了  # 记一笔（自动加时间戳）
opsq -n edit         # 用编辑器打开笔记
opsq -n tail 20      # 最后 20 条
opsq -n search 报错   # 关键词搜索（行号:内容）
opsq -n del 3        # 删除第 3 行
opsq -g 报错          # 日志：全局按关键词检索
opsq -g 报错 -s nginx --since 10min --lines 100   # 限定服务 + 时间窗 + 条数
opsq --snapshot save # 快照：保存端口/进程/服务基线
opsq --snapshot diff # 快照：与基线比差异（谁新开、谁消失）
opsq --selfcheck     # 自检：依赖组件、降级档位、运行环境
opsq -S              # 系统信息：硬件 + 占用（CPU / 内存 / 磁盘 / 网络 / TOP 进程）
opsq -p 80,443       # 批量：端口/PID 可逗号分隔一次查多个
opsq -p 2-3,4-6,7    # 端口段：单端口 / 逗号 / a-b 区间 可混写
opsq -p              # 全部端口：不带端口 = 全部，按 对外 / 对内 分两类（含进程与服务）
opsq --json ...      # 任意命令输出结构化 JSON（位置随意）
```

速记：`p`=port `u`=user `i`=pid `c`=cmd `f`=file `b`=bandwidth `io`=disk io `s`=service `t`=timer `r`=reverse `n`=note `g`=log `S`=sysinfo

各子命令还有独立帮助：`opsq -b -h`、`opsq -io -h`、`opsq -g -h`、`opsq -n -h`、`opsq --snapshot -h`。
颜色支持 `--no-color`、`NO_COLOR` 环境变量与配置 `COLOR=0`，非 TTY / `--json` 下自动无色。

裸数字等价于端口查询：`opsq 8080` = `opsq -p 8080`。

## 交互菜单

终端里不带参数直接运行（或 `opsq menu`）会进交互菜单——每项只是把对应命令行参数逐个问出来，
执行时调用的仍是同一批函数，**输出与直接敲命令完全一致**（等价命令写在菜单右侧）：

```
==  opsq 1.8.6 交互菜单  ==   root@host · 2026-12-30 15:30
   每项只是把对应命令行参数问出来（等价命令写在右侧）；熟了可直接敲 opsq -p 8080 这类命令

[ 查询 ]
   1   端口查询   -p           谁在监听 + 连接来源 + 进程全貌（支持 2-3,4-6 段；回车看全部）
   2   进程详情   -i           PID 全貌（cmdline/cwd/父子/服务/端口）
   3   进程名称   -c           按关键字匹配，表格 + 前 3 个详情
   4   用户查询   -u           UID 或用户名 → 档案 + 进程 + 端口
   5   文件占用   -f           谁打开着它
   6   监听一览   -l           当前所有监听端口
[ 系统 ]
   7   服务状态   -s           systemd 状态 + 进程 + 端口 + 日志尾（回车 = 全部服务）
   8   定时任务   -t           systemd timer + crontab（含下次执行；回车 = 全部）
   9   日志检索   -g           关键词检索（journal / logread / 文件回退）
  10   反查连接   -r           某 IP 或域名被本机哪个进程连着
  11   端口暴露   --audit      哪些端口对外暴露（含归属服务）
[ 性能 ]
  12   带宽统计   -b           实时带宽 / 带宽榜 / 累计榜
  13   磁盘读写   -io          进程读写排行 / 单进程
[ 工具 ]
  14   快照对比   --snapshot   save / diff / list
  15   笔记记录   -n           查看 / 记一笔 / 搜索 / 删除
  16   环境自检   --selfcheck  依赖组件、降级档位、运行环境
  17   在线更新   --update     从 f.xbta.cc 拉新版并自替换
  18   系统信息   -S           硬件 + 占用：CPU / 内存 / 磁盘 / 网络 / TOP 进程

   0   退出

opsq> 输入编号（0 退出）: 
```

约定：

- 选完编号后按提示填值；**可选项直接回车 = 用提示里的默认值**；查询项输入 `0` = 返回菜单
- `1` 端口 / `7` 服务 / `8` 定时任务：**直接回车 = 查全部**（1 全端口分对外/对内、7 全部服务一览、8 全部定时任务），`0` 返回菜单
- 执行完按回车返回**当前所在的那一层菜单**（看清结果再继续）；留空取消 / 输入错误时直接重显当前菜单、不显示「回车返回」
- 主菜单输 `0`（或 `q` / Ctrl-D）退出；**子菜单里输 `0` 返回主菜单**
- 子命令出错只报错、不会把菜单整个退掉（执行放在子 shell 里，`die` 只结束子 shell）
- 带值的项里各项用逗号分隔，与命令行一致：端口支持 `1`、`1,2`、`2-3,4-6,7`（区间会展开逐端口看），
  直接回车（或命令行 `opsq -p` 不带端口）列全部端口——按 对外（0.0.0.0 / :: / *）/ 对内（127.0.0.1 / ::1 / 内网地址）分两类，含 PID、进程、服务；PID 用 `1,1234`
- 非终端（管道 / 脚本 / 重定向 / `--json`）下不带参数仍是打印帮助，原有行为不变
- 子菜单：`14` 快照（save / diff / list）、`15` 笔记（查看 / 记一笔 / 搜索 / 最近 N 条 / 删除某行 / 切换文件 / 编辑）；
  在子菜单里执行完按回车**回到该子菜单**（不是回主菜单），子菜单内输 `0` 才返回主菜单

## 输出示例

```
$ opsq -p 8080
--[ 端口 8080 ]----------------------------------------------------
  监听状态 :
    tcp   0.0.0.0:8080                nginx (pid 1234)
--[ 连接情况 ]----------------------------------------------------
  连接数   : 24 条  (ESTAB 20 / TIME-WAIT 4)
  暴露面   : 对外可访问
  来源 TOP : 198.51.100.7       × 12
--[ 关联进程 ]----------------------------------------------------
PID     PPID    USER          CPU%      RSS    UPTIME S  COMMAND
1234    1       www-data       0.3      18M  12d04h01m S  nginx: worker process
--[ 进程 1234 ]----------------------------------------------------
  命令行   : nginx: worker process
  工作目录 : /
  父进程   : 1201  nginx: master process /usr/sbin/nginx
  所属服务 : nginx.service
  监听端口 :
    tcp   0.0.0.0:8080
```

端口全量一览（`opsq -p`，不带端口即全部，对外 / 对内分两类）：

```
$ opsq -p
--[ 全部监听端口 · 按访问范围分两类 ]------------------
  对外端口  9 个   任何来源可达（绑定 0.0.0.0 / :: / *）
  对内端口  10 个   仅本机 / 内网可达（绑定 127.0.0.1 / ::1 / 内网地址）

--[ 对外端口（任何来源可达） ]----------------------------
  PROTO PORT   BIND               PID      进程           服务
  ----- ------ ------------------ -------- -------------- --------------
  tcp   3000   *                  3853024  new-api        new-api.service
  tcp   22201  *                  691      frps           frps.service
  tcp   60022  0.0.0.0            1015     sshd           ssh.service
  tcp   60443  0.0.0.0            2891732  nginx          nginx.service

--[ 对内端口（仅本机 / 内网） ]----------------------------
  PROTO PORT   BIND               PID      进程           服务
  ----- ------ ------------------ -------- -------------- --------------
  tcp   5244   127.0.0.1          697      openlist       openlist.service
  tcp   8789   127.0.0.1          372849   node           tams.service
  tcp   61879  127.0.0.1          699      python3        token-usage-api.service
```

服务器信息（`opsq -S`，硬件 + 占用，CPU 使用率取 0.4s 两次采样的差值）：

```
$ opsq -S
--[ 服务器信息 · hwy ]------------------------------------------
  系统       Debian GNU/Linux 12 (bookworm) x86_64
  内核       6.1.0-54-amd64
  虚拟化     kvm
  运行时间   69 天 19 小时 42 分（启动于 2026-10-21 18:57）
  负载       0.00 / 0.00 / 0.00   （1 / 5 / 15 分钟）
  进程       214 个（运行 1）   登录用户 1

--[ CPU ]-------------------------------------------------------------
  型号       General Purpose Processor
  核心       2 核 · 2450 MHz
  使用率     0.0%   用户 0.0%  系统 0.0%  IO等待 0.0%  空闲 100.0%

--[ 内存 ]----------------------------------------------------------
  物理内存   总计 1.9G   已用 608M (30%)   可用 1.3G   缓存 1.2G
  交换分区   总计 2.0G   已用 0K (0%)   可用 2.0G

--[ 磁盘（按使用率降序，最多 12 个） ]------------------
  设备                 类型     总容量   已用     可用     使用率  挂载点
  /dev/vda1            ext4        39.3G     7.5G    30.0G    21%  /

--[ 网络（累计流量） ]------------------------------------------
  接口     地址                RX 累计    TX 累计
  eth0       172.31.15.8             9.56 GB      5.01 GB

--[ 内存占用 TOP 5 ]----------------------------------------------
  PID      进程                      RSS  占比
  249      systemd-journal            112M    5.7%
  3853024  new-api                    109M    5.5%
```

## JSON 输出

所有模式支持 `--json`，统一结构 `{query, time, count, items}`，便于接监控脚本：

```bash
opsq -p 8080 --json | jq '.items[0].service'
opsq -p --json | jq '.summary'           # {exposed, internal}
opsq -s --json | jq '.summary'           # {running, failed, other, not_found}
opsq --audit --json | jq '.summary'
opsq -t --json | jq '.crontab[] | select(.command | contains("backup"))'
```

## 笔记本

运维过程随手记一条，不用切工具。笔记与配置统一放 `/opt/opsq/`：

| 文件 | 用途 |
|---|---|
| `/opt/opsq/opsq-note.txt` | 笔记正文（默认） |
| `/opt/opsq/opsq.conf` | 配置，记录当前笔记文件路径 |

```bash
opsq -n                   # 查看全部笔记
opsq -n add 部署完了       # 追加一条，自动带时间戳
opsq -n 部署完了           # 同上（简写）
opsq -n edit              # 用 $EDITOR / vi / nano / editor 打开编辑
opsq -n tail 20           # 最后 20 条（默认取 LINES 配置）
opsq -n search 报错        # 关键词搜索，输出「行号:内容」（正则匹配）
opsq -n del 3             # 删除第 3 行，回显被删内容
opsq -n file              # 显示当前笔记文件
opsq -n file /root/x.txt  # 切换到别的笔记文件
```

写入格式：`[2026-10-21 09:04:15] 部署完了`（中国时间，UTC+8）。

**笔记文件**：首次使用自动创建 `opsq-note.txt`（默认 `/opt/opsq/`）；文件已存在就直接沿用，不做二次询问。
要换文件用 `opsq -n file <路径>`（路径写入 `opsq.conf`）；目录可用环境变量 `OPSQ_DIR` 整体改到别处。

## 参数顺序与去重

**顺序不限**：入口先剥离全局选项（`--json`、`--no-color`），再扫描出第一个功能开关，
把开关前面的参数挪到后面重新分发——因此：

```bash
opsq 8080 -p              # 等同 opsq -p 8080
opsq -d 5 -b 1234         # 等同 opsq -b 1234 -d 5
opsq --json -t            # 全局选项可在任意位置
opsq 测试条目 -n add       # 等同 opsq -n add 测试条目
```

一旦锁定功能开关，之后出现的同名串一律按**值**处理：`opsq -n add -p 8080` 里的
`-p` 是笔记内容，不会被当成端口查询。

**开关不重复**（一个开关只有一种含义，短选项只在一处生效）：

| 开关 | 归属 | 说明 |
|---|---|---|
| `-n` | 仅笔记本 | `-b`/`-io` 的采样秒数改为 `-d` |
| `-c` | 仅进程名查询 | `-b` 的累计榜改为 `--cum` |
| `--lines` | 日志条数 | 去掉与 `-l` 易混的 `-L` |
| `-s` | 服务 / 日志限定服务 | 两处语义相同，均为「服务」 |

> **破坏性变更（v1.7.0）**：`opsq -b 1234 -n 5` → `opsq -b 1234 -d 5`、
> `opsq -b -c` → `opsq -b --cum`、`opsq -g x -L 5` → `--lines 5`。
> 旧写法不会静默出错，会直接报错并给出新写法。

## 日志检索 `-g`

```bash
opsq -g 报错                       # 全局按关键词（扩展正则）
opsq -g 报错 -s nginx              # 只看某个服务
opsq -g 报错 --since 10min         # 时间窗（journalctl --since 语法）
opsq -g 报错 --lines 100           # 返回条数（默认取 LINES 配置）
opsq -g -s nginx                   # 关键词可省：服务最近日志
opsq -g 报错 --file /var/log/x.log # 指定日志文件
```

日志源优先级：`--file` > `journalctl` > `logread`（OpenWrt/busybox）> `/var/log/{syslog,messages,kern.log}`。
关键词按 `journalctl -g` / `grep -E` 的扩展正则语义。

## 快照对比 `--snapshot`

谁新开的端口、谁起的进程、哪个服务没了——用基线对比一目了然：

```bash
opsq --snapshot save   # 保存当前 端口/进程/服务 为基线（上一份留为 base.prev.txt）
opsq --snapshot diff   # 当前 vs 基线：新增了什么、消失了什么
opsq --snapshot list   # 基线摘要（构成 + 保存时间）
```

典型流程：变更前 `save`，变更后 `diff`。基线文件在 `$OPSQ_DIR/snap/base.txt`。

- 记录维度：`PORT <地址> <进程>` / `PROC <进程名>` / `SVC <服务名>`
- 与系统无关的**工具进程不入快照**（脚本自身子进程、管道里的 `grep`/`tail` 等），避免 `opsq --snapshot diff | grep xxx` 把 grep 自己算成"新增进程"
- 后台启动的真实业务进程正常纳入

## 自检 `--selfcheck`

```bash
opsq --selfcheck
opsq --selfcheck --json | jq .grade
```

输出依赖组件状态（ss / netstat / lsof / systemctl / journalctl / logread / python3 / curl / /proc / 笔记目录）、
运行环境（系统、架构、身份、配置文件）与**功能档位**（完整功能 / 降级原因）——降级时立刻知道是缺哪个组件。

## 配置文件

`$OPSQ_DIR/opsq.conf`（默认 `/opt/opsq/opsq.conf`），`KEY=VALUE` 格式，按行解析、**不 source**（配置被改也不会导致命令执行）：

| 键 | 作用 | 示例 |
|---|---|---|
| `NOTE_FILE` | 笔记文件路径 | `NOTE_FILE=/root/便签.txt` |
| `LINES` | `-g` 与 `-n tail` 默认条数 | `LINES=50` |
| `BW_N` | `-b` / `-io` 默认采样秒数（1-60） | `BW_N=5` |
| `COLOR=0` | 禁用颜色（等价 `NO_COLOR=1`） | `COLOR=0` |
| `AUTO_UPDATE=0` | 关掉启动自更新检查（等价 `OPSQ_NO_AUTO_UPDATE=1`） | `AUTO_UPDATE=0` |
| `AUTO_UPDATE_TTL` | 启动自更新的检查间隔（秒，默认 21600 = 6 小时） | `AUTO_UPDATE_TTL=43200` |

笔记操作会**合并更新**配置（只刷新 `OPSQ_DIR`/`NOTE_FILE`），不会冲掉其它键。

## 定时任务的下次执行时间

`opsq -t` 的 crontab 列表带 `NEXT` 列，单条查询（`opsq -t <关键字>`）也有「下次」行：

```
  USER      SCHEDULE       NEXT                 来源         COMMAND
  root      @daily         10-22 00:00（14小时4分后） cron.daily  /etc/cron.daily/apt-compat
```

支持 `*`、`a-b`、`*/n`、逗号列表、`@daily/@hourly/@weekly/@monthly/@yearly/@reboot`、
英文周名（`sun`）、日/周同时指定的 OR 语义。分/时先用算术哈希过滤、命中后才查日历，16 条 cron 约 0.06s。
扫描窗口 32 天，超出显示「32天内无」（如 `0 0 29 2 *`）。

## 兼容性

| 环境 | 状态 |
|---|---|
| Debian / Ubuntu（systemd + iproute2） | 完整功能 |
| OpenWrt / busybox（无 systemd、无 ss） | 核心功能：`-p -i -c -u -f -l -t -io -g --audit --snapshot -n` 可用（自动回退 netstat 与 `/proc` 解析；`-g` 走 `logread` 或 `/var/log`）；`-b`（带宽）与 `-r`（反查）依赖 `ss`，会明确提示 |

## 依赖

全部为系统自带命令，无第三方包：

- **必须**：`/proc` 文件系统、`awk`、`sed`、`grep`、`sort`、`tr`、`cut`、`mktemp`
- **强烈建议**：`ss`（iproute2）—— 端口与连接查询最快最准；缺失时自动回退 `netstat` 或直接解析 `/proc/net/{tcp,tcp6,udp,udp6}`
- **可选**：`lsof`（加速文件查询）、`systemctl`（服务与 timer 查询）、`journalctl`/`logread`（`-g` 日志源）、`python3`（timer 一览的 JSON 解析）、`curl`（`--update`）

## 实现要点

- 性能：`ss` 全量结果缓存到单个临时文件复用；进程遍历用一次 `awk` 扫 `/proc/*/status`；进程名匹配用一次 `grep -laF` 扫 `/proc/*/cmdline`。120 进程环境下 `-c` 约 0.03s、`-u root` 约 0.4s、`-t` 约 0.09s。
- 带宽与 IO 用两次采样求差（间隔 1 秒），`-n N` 取 N 秒平均与峰值。
- 临时文件均带 `$$` 后缀并在 `trap EXIT` 中清理，不残留。
- 只读工具：除 `--update` 替换自身与 `-n` 写笔记文件外，不修改系统任何状态。
- 笔记本：路径选择按 KEY=VALUE 解析 `opsq.conf`（不 source，避免配置被写入命令）；建文件用子 shell 包裹重定向（`(: > file)`），否则 dash/busybox 下特殊内建命令重定向失败会中止整个脚本。
- 快照进程采集用**单 awk** 完成（不走 `| sort | sed` 并发管道，会扫到自身子进程造成 save/diff 时序噪声），并按「父 PID + 工具白名单」排除自身与管道兄弟。
- 日志检索用 `set --` 构造 journalctl 参数（不拼接字符串，避免关键词/服务名注入）。

## 已知边界

- `-b` 只统计 TCP（`ss -tinp` 的 tcp_info），UDP 无此统计；累计值随连接关闭清零。
- `-io` 只统计实际落盘字节，走 page cache 的读取不计入。
- `-t` 的 crontab 下次执行时间为 32 天窗口内计算，超窗（如每年一次）显示「32天内无」；systemd timer 由 systemctl 给出精确时间。
- 非 root 运行时他人进程与 socket 信息可能不可见，会给出提示。
- 交互菜单需要终端（TTY）：`opsq menu` 在非终端下会明确报错；无参数在非终端下仍打印帮助。
- `-n` 在非 root 下若 `/opt/opsq` 不可写会明确报错，可用 `OPSQ_DIR` 或 `opsq -n file <路径>` 改到可写位置。

---

## 更新机制

- **手动**：`opsq --update` 默认从 `https://f.xbta.cc/ai/sh/opsq/opsq.sh` 拉取，下载后先 `sh -n` 语法校验再原子替换；
  可用 `OPSQ_URL=<URL>` 指定别的来源；更新成功后**直接启动新版本**（TTY 下 exec 进新版交互菜单，非 TTY 只打印新版本号）
- **启动自更新**（终端交互启动时自动做，不占时间）：
  - 后台子进程执行，**主进程立即返回**，网络慢/不通都不会卡住（探测 connect 2s / 总 4s，下载 connect 3s / 总 20s，stdout/stderr 全丢 `/dev/null`）
  - 只读远端文件前 4KB（Range）比对 `VERSION`；有新版才整包下载 → `sh -n` + 版本号双校验 → 原子替换（`.opsq.new.$$` → `mv`）
  - 当前这次运行仍用旧版；**下次启动生效**，并在 stderr 提示一行 `[opsq] 已自动更新 1.8.6 -> 1.8.7`（只提示一次）
  - 节流：默认 6 小时查一次（`$OPSQ_DIR/.update-check` 记时间戳，连不上也计时、不反复重试），可用 `AUTO_UPDATE_TTL` 调
  - 只在终端交互时触发：管道 / 脚本 / `--json` / `-h` / `-v` / `--update` 一律不查；`AUTO_UPDATE=0` 或 `OPSQ_NO_AUTO_UPDATE=1` 可关闭
  - 失败静默放弃（下载不全、语法不过、替换失败都不影响本次运行）
- 目录重构前的旧地址 `https://f.xbta.cc/ai/sh/opsq.sh` 仍可用（同步流程保留为兼容别名），老版本 `--update` 不会断

## License

MIT，见 [../LICENSE](../LICENSE)。
