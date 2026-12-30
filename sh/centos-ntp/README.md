# centos-ntp — CentOS 服务器 NTP 校时

用指定的一组 NTP 服务器重写 chrony 配置，把时区设成 `Asia/Shanghai`，启动 chronyd 并强制同步时间到硬件时钟；跑完直接打印 `chronyc sources -v` 与 `chronyc tracking`，一眼看同步结果。

| 项 | 值 |
|---|---|
| 脚本 | [centos-ntp.sh](centos-ntp.sh) |
| 版本 | 1.0.0 |
| 依赖 | bash、chrony（`chronyc` / `chronyd`）、systemd、root 权限 |
| 兼容 | CentOS 7 / 8、RHEL、Rocky / AlmaLinux（使用 chrony 的发行版） |
| 分发 | `https://f.xbta.cc/ai/sh/centos-ntp/centos-ntp.sh` |

> 本目录是全仓库 `sh/` 下唯一的 bash + systemd 专用脚本（其余脚本为 POSIX sh，兼容 dash / busybox）。因为它要调用 `systemctl`、`timedatectl`，并依赖 chrony 的配置文件路径，无法在 busybox 环境运行，故单独标注。

## 用法

```bash
# 下载
curl -fsSL https://f.xbta.cc/ai/sh/centos-ntp/centos-ntp.sh -o centos-ntp.sh
chmod +x centos-ntp.sh

# 用内置默认服务器（阿里云公共 NTP）
./centos-ntp.sh

# 指定服务器（位置参数与 -s 两种写法等价，可混用）
./centos-ntp.sh 203.107.6.88
./centos-ntp.sh -s ntp.aliyun.com -s 120.25.115.20

# 看帮助
./centos-ntp.sh -h
```

不传参数时使用内置列表：

```
203.107.6.88  121.199.69.55  106.55.184.199  47.96.149.233
```

这些都是阿里云公共 NTP 服务地址，可换成任意网络可达的 NTP 服务器（域名或 IP 均可）。

## 脚本做了什么

1. 校验 root 权限、检查 chrony 是否安装；
2. 若 `chronyd` 处于 masked 状态则先 `systemctl unmask`；
3. `timedatectl set-timezone Asia/Shanghai`；
4. 把 `/etc/chrony.conf` 备份为 `/etc/chrony.conf.bak_YYYYmmdd_HHMMSS`；
5. 先清掉上一次本脚本写入的配置块（`# Custom NTP Servers` 到 `rtcsync`），再注释原有 `server` / `pool` / `makestep` / `rtcsync` 行 —— 所以可重复执行，不会越跑越长、也不会出现重复指令；
6. 追加本次服务器与客户端必要参数：

   ```
   # Custom NTP Servers
   server <你的 NTP> iburst
   makestep 1.0 3
   rtcsync
   ```

   不写 `allow`，即纯客户端模式，不对外提供时间服务；
7. 用 `chronyd -Q -t 2 -f` 做 2 秒短时校验：只拦真正的语法错误并自动回滚备份；`chronyd -Q` 参数不被支持时按版本差异跳过（不是配置错误）；内网 NTP 不通导致的超时不算语法错误，不回滚；
8. `systemctl daemon-reload` → `systemctl enable --now chronyd` → `chronyc -a makestep` → `hwclock --systohc`；
9. 最多等 30 秒等 `Leap status` 变为 `Normal`，再打印 `chronyc sources -v`、`chronyc tracking` 和当前时区。

## 回滚

每次运行都会留下带时间戳的备份，需要恢复时直接覆盖回去并重启服务：

```bash
cp /etc/chrony.conf.bak_20261203_213500 /etc/chrony.conf   # 换成实际备份文件名
systemctl restart chronyd
```

## 注意

- 会**注释掉** `/etc/chrony.conf` 里现有的 `server` / `pool` / `makestep` / `rtcsync` 行（原样保留在备份里），改由参数或默认列表决定时间源；
- 时间大幅跳变（`makestep`）会影响依赖时间连续性的程序，生产环境请自行评估时机；
- 只处理 chrony。若系统用的是 `ntpd` 或 `systemd-timesyncd`，需要先切换时间服务。

## License

MIT，见 [../LICENSE](../LICENSE)。
