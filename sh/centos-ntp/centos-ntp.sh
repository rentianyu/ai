#!/bin/bash
# CentOS 服务器 NTP 校时脚本（chrony）
#
# 作用：把时区设为 Asia/Shanghai，用指定的 NTP 服务器重写 chrony 配置，
#       启动 / 重载 chronyd，并强制把系统时间同步一次到硬件时钟。
# 适用：CentOS 7 / 8、RHEL 及同源发行版（Rocky / AlmaLinux），即使用
#       chrony + systemd 的环境。需要 root 权限。
#
# 用法：
#   ./centos-ntp.sh [NTP服务器地址 ...]
#   ./centos-ntp.sh -s <NTP服务器地址> [-s <地址> ...]
#   ./centos-ntp.sh -h
# 不传任何参数时，使用内置的国内 NTP 服务器列表。
#
# 作者：小贝塔
# 版本：1.0.0
# 许可：MIT
# 仓库：https://github.com/rentianyu/ai

# 内置默认 NTP 服务器（阿里云公共 NTP 服务地址，可替换为任意可达的 NTP 服务器）
DEFAULT_NTP_SERVERS=(
  "203.107.6.88"
  "121.199.69.55"
  "106.55.184.199"
  "47.96.149.233"
)

# 解析命令行参数
CUSTOM_SERVERS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      echo "用法: $0 [NTP服务器地址 ...]"
      echo "      $0 -s <NTP服务器地址> [-s <地址> ...]"
      echo "示例: $0 203.107.6.88"
      echo "      $0 -s ntp.aliyun.com -s 120.25.115.20"
      echo "不传参数时使用默认国内NTP服务器。"
      exit 0
      ;;
    -s|--server)
      shift
      if [ "$#" -eq 0 ]; then
        echo "错误：-s/--server 后需要指定NTP服务器地址"
        exit 1
      fi
      CUSTOM_SERVERS+=("$1")
      ;;
    -*)
      echo "错误：未知选项 $1（使用 -h 查看用法）"
      exit 1
      ;;
    *)
      CUSTOM_SERVERS+=("$1")
      ;;
  esac
  shift
done

# 未指定服务器时使用默认列表，保证原有行为不变
if [ "${#CUSTOM_SERVERS[@]}" -eq 0 ]; then
  CUSTOM_SERVERS=("${DEFAULT_NTP_SERVERS[@]}")
fi

echo "本次将使用的NTP服务器: ${CUSTOM_SERVERS[*]}"

# 确保以 root 权限运行
if [ "$EUID" -ne 0 ]; then
  echo "错误：请使用 root 用户或 sudo 权限运行此脚本"
  exit 1
fi

# 检查 chrony 是否已安装
if ! command -v chronyc &>/dev/null; then
  echo "错误：chrony 未安装，请先安装 chrony 后再运行此脚本"
  exit 1
fi

# 检测并解除 chronyd 屏蔽状态
if systemctl is-enabled chronyd 2>/dev/null | grep -q masked; then
  echo "检测到 chronyd 服务被屏蔽，正在解除屏蔽..."
  systemctl unmask chronyd
fi

# 设置时区为上海
timedatectl set-timezone Asia/Shanghai

# 备份原始配置文件
BACKUP_FILE="/etc/chrony.conf.bak_$(date +%Y%m%d_%H%M%S)"
cp /etc/chrony.conf "$BACKUP_FILE"
echo "已备份配置文件至: $BACKUP_FILE"

# 清理本脚本之前写入的配置块，保证多次运行不累积
while grep -q '^# Custom NTP Servers$' /etc/chrony.conf; do
  sed -i '/^# Custom NTP Servers$/,/^rtcsync$/d' /etc/chrony.conf
done

# 注释原有的 server / pool / makestep / rtcsync 行，
# 避免与下面写入的配置重复（原内容保留在备份文件里）
sed -i '/^server/s/^/# /g' /etc/chrony.conf
sed -i '/^pool/s/^/# /g' /etc/chrony.conf
sed -i '/^makestep/s/^/# /g' /etc/chrony.conf
sed -i '/^rtcsync/s/^/# /g' /etc/chrony.conf

# 写入指定的NTP服务器及关键参数（无 allow，纯客户端模式）
{
  echo ""
  echo "# Custom NTP Servers"
  for srv in "${CUSTOM_SERVERS[@]}"; do
    echo "server $srv iburst"
  done
  echo "makestep 1.0 3"
  echo "rtcsync"
} >> /etc/chrony.conf

# 验证配置文件语法
# 注意：chronyd 的 -t 是"超时秒数"而非"测试配置"，原写法 -t -f 会被解析为
# "超时=-f"，从而报 Invalid argument -f。改用 -Q -t 2 短时校验：
# 只拦截真正的解析错误；内网 NTP 不通导致的超时不算语法错误，不回滚。
CHECK_OUTPUT=$(chronyd -Q -t 2 -f /etc/chrony.conf 2>&1)
# 若当前 chronyd 不认识 -Q/-t 等参数，属于版本差异而非配置错误，跳过校验
if echo "$CHECK_OUTPUT" | grep -Eqi "Invalid argument|unrecognized option|unknown option"; then
  echo "警告：当前 chronyd 不支持 -Q 校验参数，跳过语法检查（不影响后续配置）"
else
  if echo "$CHECK_OUTPUT" | grep -Eqi "Fatal error|Syntax error|Unknown directive|Invalid directive|error in.*line"; then
    echo "错误：配置文件语法错误，正在恢复备份..."
    echo "----- chronyd 校验错误详情 -----"
    echo "$CHECK_OUTPUT"
    echo "----- 本次写入的配置片段 -----"
    grep -A 20 '^# Custom NTP Servers' /etc/chrony.conf
    echo "--------------------------------"
    cp "$BACKUP_FILE" /etc/chrony.conf
    exit 1
  fi
fi

# 重载 systemd 服务配置
systemctl daemon-reload

# 设置开机自启并立即启动
systemctl enable --now chronyd

# 等待服务初始化后强制同步时间，并写入硬件时钟
sleep 2
chronyc -a makestep
if ! hwclock --systohc 2>/dev/null; then
  echo "警告：无法写入硬件时钟（不影响系统时间同步）"
fi

# 等待 NTP 同步收敛（最多 30 秒），避免刚启动就输出 ? 状态误导
echo "等待 NTP 同步收敛..."
for i in $(seq 1 15); do
  LEAP_STATUS=$(chronyc tracking 2>/dev/null | awk -F': *' '/Leap status/{print $2}')
  [ "$LEAP_STATUS" = "Normal" ] && break
  sleep 2
done

# 输出最终状态：以 chronyd 自身状态为准
# timedatectl 的 NTP 字段只反映 systemd-timesyncd，用 chronyd 时会显示 no，故不再输出
echo "===== 配置完成 ====="
chronyc sources -v
echo
chronyc tracking
echo "时区: $(timedatectl show -p Timezone --value 2>/dev/null)"
