# Windows 脚本

Windows 端脚本：PowerShell 与批处理（`.bat`），均单文件、无第三方依赖（不装模块、不引 CDN）；`.bat` 双击运行，`status` 之类只读动作不需要管理员权限。

一个项目一个目录：

| 项目 | 功能 | 版本 | 目录 |
|---|---|---|---|
| **rpm-centos7** | CentOS 7 离线 RPM 包及全部依赖下载器：解析镜像 `repodata`，把目标包与全部传递依赖一次性下载到本地，并生成 `install.sh` | 2.0.2 | [rpm-centos7/](rpm-centos7/) |
| **ntp-server** | Windows NTP 时间服务器开关（单文件 `.bat`，双击运行）：把本机变成局域网 NTP 服务器（启用 NtpServer 提供者、配置上游对时、放行 UDP 123），或恢复为普通客户端；状态直读注册表，不写状态文件 | 1.0.0 | [ntp-server/](ntp-server/) |
| **toolbox** | xbta 工具箱（Windows，交互式菜单）：装 jq / busybox / tcping / Telnet / OpenSSH，网络工具（批量 ping / IP 与端口路由追踪）、系统维护（NTP 测试 / 系统修复 / 进 BIOS / Win11Debloat），调用本仓库项目；`irm https://xbta.cc/wins \| iex` 一条命令进入 | 1.4.2 | [toolbox/](toolbox/) |

## 分发机制

- push 后同步到 `https://f.xbta.cc/ai/win/`，路径与仓库一致
- 目录重构前的旧地址 `ai/win/rpm-centos7.ps1` 保留为兼容别名

## License

MIT，见 [LICENSE](LICENSE)。
