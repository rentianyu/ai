# lins — xbta 工具箱（Linux）

交互式菜单：安装常用工具、调用本仓库的自研项目、做系统维护。
单文件 bash 脚本，支持 Debian / Ubuntu / CentOS / RHEL / Alpine。

| 项 | 值 |
|---|---|
| 脚本 | [lins.sh](lins.sh) |
| 版本 | 1.1.0 |
| 运行环境 | bash 4+（Debian/Ubuntu/CentOS/RHEL/Alpine） |
| 入口 | `curl -fsSL https://xbta.cc/lins \| bash` |
| 下载 | `https://f.xbta.cc/ai/sh/toolbox/lins.sh` |

## 用法

```bash
# 推荐：下载后运行（可复用、可审计）
curl -fsSL https://xbta.cc/lins -o /tmp/lins.sh && bash /tmp/lins.sh

# 菜单是两级的：先选分类，再选动作
#   1. 基础工具（4 项）
#   2. 系统（5 项）
#   ...
#   5. 查看全部功能   ← 一次性列出所有动作与 Id
#   0. 退出

# 管道直跑（交互输入从 /dev/tty 读，不影响管道）
curl -fsSL https://xbta.cc/lins | bash

# 非交互
bash /tmp/lins.sh -l                 # 列出动作
bash /tmp/lins.sh -a sysinfo         # 执行指定动作
bash /tmp/lins.sh -y                 # 跳过确认（慎用）
```

需要 root 的动作，脚本会提示用 `sudo` 重跑：

```bash
sudo bash /tmp/lins.sh
```

> 不适用于 OpenWrt（无 glibc / 无 bash 环境）；检测到 `/etc/openwrt_release` 会直接退出。

## 动作清单

| 分组 | 动作 | 需 root |
|---|---|---|
| 基础工具 | 批量安装 curl / git / jq / htop / tree / ripgrep / ncdu / tmux / unzip | 是 |
| | 单独装 jq、aria2，或输入任意包名安装 | 是 |
| 系统 | 系统信息（发行版 / 内核 / 内存 / 磁盘 / 负载） | 否 |
| | 时间同步状态（timedatectl / chrony / ntpd） | 否 |
| | 设置时区、查看监听端口、检查并升级系统包 | 部分是 |
| 我的开源 | 安装 opsq（运维查询）、adl（多源下载器） | 是 |
| | centos-ntp（仅 RHEL 系，执行前展示脚本片段） | 是 |
| 工具管理 | 查看已装工具、环境探测（包管理器 / 发行版 / root） | 否 |

## 菜单与加载

- **两级菜单**：一级选分类，二级选动作；`0` 返回上级
- **「查看全部功能」**：列出全部动作、分组、Id
- **加载不检测环境**：进菜单只打印列表，不扫描已装命令

## 实现说明

- **发行版自适应**：读 `/etc/os-release` 与命令存在性，自动选 `apt / dnf / yum / pacman / apk`
- **管道交互**：`curl | bash` 时 stdin 是脚本本身，所有输入改从 `/dev/tty` 读，不会吃掉脚本内容；没有终端时按「取消」处理
- **下载**：GitHub 域名自动走 `p.xbta.cc` 代理，带 3 次重试与连接超时；下载到 `.part` 再原子改名
- **不静默 sudo**：需要 root 的动作在非 root 下只提示，不偷偷调 `sudo`
- **高风险动作**（系统升级）需要输入 `UPGRADE` 二次确认

## 自己加动作

1. 写一个 `run_xxx()` 函数
2. 在「注册」区加一行：

```bash
add_act "xxx" "我的开源" "我的工具" "root"
```

## License

MIT，见 [../LICENSE](../LICENSE)。
