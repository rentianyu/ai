#!/usr/bin/env bash
# xbta 工具箱（Linux）v1.0.0
# 作者：小贝塔   许可证：MIT
#
# 交互式菜单：装常用工具、调用自研开源项目、做系统维护。
#
# 用法：
#   curl -fsSL https://xbta.cc/lins | bash          # 直接跑（交互走 /dev/tty）
#   curl -fsSL https://xbta.cc/lins -o /tmp/lins.sh && bash /tmp/lins.sh   # 推荐：存下来可复用
#   bash lins.sh -l                                  # 只列动作
#   bash lins.sh -a sysinfo                          # 直接执行
#   bash lins.sh -y                                  # 跳过确认（慎用）
#
# 注意：需要 bash 4+；Debian/Ubuntu/CentOS/RHEL/Alpine 均可。
#      OpenWrt 之类无 glibc 的设备不适用（没有 bash 也跑不了本脚本）。

set -uo pipefail

VERSION="1.1.0"
TOOL_HOME="${XBTA_TOOL_HOME:-$HOME/.xbta-tools}"
PROXY="https://p.xbta.cc/"
ASSUME_YES=0

# ---------------------------------------------------------------- 颜色与输出
if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_CYN=$'\033[36m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_RED=''; C_GRN=''; C_YEL=''; C_CYN=''; C_DIM=''; C_RST=''
fi

info() { printf '  %s\n' "$*"; }
ok()   { printf '  %s[OK]%s   %s\n'   "$C_GRN" "$C_RST" "$*"; }
warn() { printf '  %s[警告]%s %s\n'   "$C_YEL" "$C_RST" "$*"; }
fail() { printf '  %s[失败]%s %s\n'   "$C_RED" "$C_RST" "$*"; }
step() { printf '\n%s>>%s %s\n' "$C_CYN" "$C_RST" "$*"; }
group(){ printf '\n%s[%s]%s\n' "$C_CYN" "$1" "$C_RST"; }

# ---------------------------------------------------------------- 交互
# curl | bash 时 stdin 是脚本本身，必须从 /dev/tty 读输入
ask() {
  local ans=""
  if [ -t 0 ]; then
    read -r ans || true
  else
    # 先重定向 stderr，再打开 /dev/tty：没有终端时不会打印报错
    read -r ans 2>/dev/null < /dev/tty || ans=""
  fi
  printf '%s' "$ans"
}

confirm() {
  [ "$ASSUME_YES" = "1" ] && return 0
  printf '  %s [y/N] ' "$1"
  case "$(ask)" in y|Y|yes|YES|是) return 0 ;; *) return 1 ;; esac
}

confirm_danger() {
  local word="${2:-YES}"
  [ "$ASSUME_YES" = "1" ] && return 0
  printf '  %s\n  输入 %s 继续，其他任意内容取消：' "$1" "$word"
  [ "$(ask)" = "$word" ]
}

# ---------------------------------------------------------------- 环境
need_root() {
  [ "$(id -u)" -eq 0 ] && return 0
  warn "该动作需要 root 权限，请用 sudo 重跑本脚本"
  info "例：curl -fsSL https://xbta.cc/lins -o /tmp/lins.sh && sudo bash /tmp/lins.sh"
  return 1
}

detect_pm() {
  if command -v apt-get >/dev/null 2>&1; then echo apt
  elif command -v dnf     >/dev/null 2>&1; then echo dnf
  elif command -v yum     >/dev/null 2>&1; then echo yum
  elif command -v pacman  >/dev/null 2>&1; then echo pacman
  elif command -v apk     >/dev/null 2>&1; then echo apk
  else echo unknown; fi
}

pkg_install() {
  local pm; pm=$(detect_pm)
  case "$pm" in
    apt)
      apt-get update -qq
      DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" ;;
    dnf)    dnf install -y "$@" ;;
    yum)    yum install -y "$@" ;;
    pacman) pacman -Sy --noconfirm --needed "$@" ;;
    apk)    apk add --no-cache "$@" ;;
    *) fail "无法识别包管理器"; return 1 ;;
  esac
}

pkg_upgrade() {
  local pm; pm=$(detect_pm)
  case "$pm" in
    apt)    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade ;;
    dnf)    dnf -y upgrade ;;
    yum)    yum -y update ;;
    pacman) pacman -Syu --noconfirm ;;
    apk)    apk upgrade ;;
    *) fail "无法识别包管理器"; return 1 ;;
  esac
}

dl() {
  # dl <url> <out> [--no-proxy]
  local url="$1" out="$2" noproxy="${3:-}"
  local target
  if [ -z "$noproxy" ] && printf '%s' "$url" | grep -qE '^https?://(raw\.)?github'; then
    target="${PROXY}${url}"
  else
    target="$url"
  fi
  mkdir -p "$(dirname "$out")"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --connect-timeout 15 -o "$out.part" "$target" || return 1
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$out.part" "$target" || return 1
  else
    fail "没有 curl 或 wget"; return 1
  fi
  [ -s "$out.part" ] || { rm -f "$out.part"; return 1; }
  mv -f "$out.part" "$out"
}

# ---------------------------------------------------------------- 动作表
ACT_ID=(); ACT_GROUP=(); ACT_NAME=(); ACT_FLAGS=()

add_act() {
  ACT_ID+=("$1")
  ACT_GROUP+=("$2")
  ACT_NAME+=("$3")
  ACT_FLAGS+=("$4")
}

# ================================================================ 基础工具
run_jq() {
  need_root || return 1
  info "安装 jq（Debian 可能自带 jq 1.6；要 1.7+ 请装官方包）"
  pkg_install jq && ok "jq: $(jq --version 2>/dev/null)"
}

run_base_pkgs() {
  need_root || return 1
  local pm; pm=$(detect_pm)
  local pkgs="curl git htop tree ripgrep ncdu tmux unzip"
  local extra=""
  case "$pm" in
    apt)    extra="jq fd-find" ;;
    dnf|yum) extra="jq fd-find" ;;
    pacman) extra="jq fd" ;;
    apk)    extra="jq fd" ;;
  esac
  step "将安装：$pkgs $extra"
  confirm "开始安装？" || { warn "已取消"; return 0; }
  if pkg_install $pkgs $extra; then
    ok "基础工具安装完成"
    command -v fdfind >/dev/null 2>&1 && warn "Debian 下 fd 的命令名是 fdfind"
  else
    fail "部分包安装失败，请检查源"
  fi
}

run_custom_pkg() {
  need_root || return 1
  printf '  要安装的包名（空格分隔）：'
  local pkgs; pkgs=$(ask)
  [ -z "$pkgs" ] && { warn "未输入，退出"; return 0; }
  confirm "安装 $pkgs ？" || { warn "已取消"; return 0; }
  pkg_install $pkgs && ok "完成"
}

run_aria2() {
  need_root || return 1
  pkg_install aria2 && ok "aria2c: $(aria2c --version 2>/dev/null | head -1)"
  info "提示：也可以直接用本工具箱的 adl（多源下载器）"
}

# ================================================================ 我的开源
run_opsq() {
  need_root || return 1
  info "安装 opsq（Linux 统一运维查询工具）"
  confirm "从 f.xbta.cc 下载并安装到 /usr/local/bin ？" || { warn "已取消"; return 0; }
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL https://f.xbta.cc/ai/sh/install/install.sh | sh -s opsq
  else
    wget -qO- https://f.xbta.cc/ai/sh/install/install.sh | sh -s opsq
  fi
  command -v opsq >/dev/null 2>&1 && ok "opsq 已安装：$(command -v opsq)" || fail "安装失败"
}

run_adl() {
  need_root || return 1
  info "安装 adl（多源下载器：镜像改写 + 线路探测 + 断点续传）"
  confirm "安装到 /usr/local/bin ？" || { warn "已取消"; return 0; }
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL https://f.xbta.cc/ai/sh/adl/install.sh | sh
  else
    wget -qO- https://f.xbta.cc/ai/sh/adl/install.sh | sh
  fi
  command -v adl >/dev/null 2>&1 && ok "adl 已安装：$(command -v adl)" || fail "安装失败"
}

run_centos_ntp() {
  need_root || return 1
  if [ ! -f /etc/redhat-release ]; then
    warn "该脚本只适用于 CentOS / RHEL 系（当前不是）"
    return 0
  fi
  local f="/tmp/centos-ntp.sh"
  info "下载 centos-ntp.sh"
  dl "https://f.xbta.cc/ai/sh/centos-ntp/centos-ntp.sh" "$f" --no-proxy || { fail "下载失败"; return 1; }
  step "脚本内容前 10 行"
  head -10 "$f" | sed 's/^/    /'
  confirm "执行 NTP 校时脚本？" || { warn "已取消"; return 0; }
  bash "$f"
}

# ================================================================ 系统
run_sysinfo() {
  step "系统信息"
  [ -r /etc/os-release ] && . /etc/os-release && info "系统      ：${PRETTY_NAME:-unknown}"
  info "内核      ：$(uname -r)"
  info "架构      ：$(uname -m)"
  info "主机名    ：$(hostname)"
  info "运行时间  ：$(uptime -p 2>/dev/null || uptime)"
  info "负载      ：$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
  if [ -r /proc/meminfo ]; then
    local mt ma
    mt=$(awk '/^MemTotal:/{printf "%.1f", $2/1048576}' /proc/meminfo)
    ma=$(awk '/^MemAvailable:/{printf "%.1f", $2/1048576}' /proc/meminfo)
    info "内存      ：${ma} GB 可用 / ${mt} GB 总计"
  fi
  info "磁盘      ：$(df -h / | awk 'NR==2{print $3" 已用 / "$2" 总计（"$5"）"}')"
}

run_ntp_status() {
  step "时间同步状态"
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl 2>/dev/null | sed 's/^/  /'
  fi
  if command -v chronyc >/dev/null 2>&1; then
    step "chrony 时间源"
    chronyc sources 2>/dev/null | sed 's/^/  /'
  elif command -v ntpq >/dev/null 2>&1; then
    step "ntpd 时间源"
    ntpq -p 2>/dev/null | sed 's/^/  /'
  else
    warn "未检测到 chrony / ntpd"
  fi
  step "对指定服务器测偏差（默认 203.107.6.88，回车跳过）"
  printf '  服务器地址：'
  local s; s=$(ask)
  if [ -n "$s" ]; then
    if command -v chronyd >/dev/null 2>&1; then
      chronyd -Q "server $s iburst" 2>&1 | sed 's/^/  /'
    else
      warn "当前没有 chronyd，可用：nc -u -w1 $s 123 | xxd | head（或安装 ntpdate/chrony）"
    fi
  else
    info "已跳过"
  fi
}

run_set_tz() {
  need_root || return 1
  info "当前时区：$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null)"
  printf '  新时区（如 Asia/Shanghai，回车取消）：'
  local tz; tz=$(ask)
  [ -z "$tz" ] && { info "已取消"; return 0; }
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone "$tz" && ok "时区已设为 $tz"
  else
    ln -sf "/usr/share/zoneinfo/$tz" /etc/localtime && echo "$tz" > /etc/timezone && ok "时区已设为 $tz"
  fi
}

run_ports() {
  step "监听端口"
  if command -v ss >/dev/null 2>&1; then
    ss -tulnp 2>/dev/null | sed 's/^/  /'
  elif command -v netstat >/dev/null 2>&1; then
    netstat -tulnp 2>/dev/null | sed 's/^/  /'
  else
    fail "没有 ss 或 netstat"
  fi
}

run_update() {
  need_root || return 1
  local pm; pm=$(detect_pm)
  step "检查可升级包（$pm）"
  case "$pm" in
    apt)  apt-get update -qq; apt list --upgradable 2>/dev/null | tail -n +2 | wc -l | xargs -I{} info "可升级：{} 个包" ;;
    dnf|yum) (dnf check-update 2>/dev/null || yum check-update 2>/dev/null) | grep -c '^[a-zA-Z0-9]' | xargs -I{} info "可升级：{} 个包" ;;
    pacman) pacman -Qu 2>/dev/null | wc -l | xargs -I{} info "可升级：{} 个包" ;;
    *) warn "该发行版请手动检查更新" ;;
  esac
  confirm_danger "升级系统包？" "UPGRADE" || { warn "已取消"; return 0; }
  pkg_upgrade && ok "升级完成"
}

# ================================================================ 工具管理
run_status() {
  step "已装工具"
  for c in curl wget git jq htop tree rg fdfind fd ncdu tmux unzip aria2c opsq adl python3; do
    if command -v "$c" >/dev/null 2>&1; then
      printf '  %s[OK]%s   %-10s %s\n' "$C_GRN" "$C_RST" "$c" "$(command -v "$c")"
    fi
  done
  step "工具目录"
  info "$TOOL_HOME"
  [ -d "$TOOL_HOME" ] && find "$TOOL_HOME" -maxdepth 2 -type f | sed 's/^/  /'
}

run_detect() {
  step "环境探测"
  info "包管理器：$(detect_pm)"
  info "发行版  ：$([ -r /etc/os-release ] && . /etc/os-release && echo "$PRETTY_NAME")"
  info "bash    ：$BASH_VERSION"
  info "root    ：$([ "$(id -u)" -eq 0 ] && echo yes || echo no)"
  info "systemd ：$(command -v systemctl >/dev/null 2>&1 && echo yes || echo no)"
}

# ================================================================ 注册
add_act "base-pkgs"  "基础工具" "安装基础工具集（curl/git/jq/htop/tree/rg/ncdu/tmux/…）" "root"
add_act "jq"         "基础工具" "安装 jq"                                             "root"
add_act "aria2"      "基础工具" "安装 aria2（多线程下载）"                             "root"
add_act "custom-pkg" "基础工具" "安装自定义软件包"                                     "root"

add_act "sysinfo"    "系统"     "系统信息（版本/内存/磁盘/负载）"                       "readonly"
add_act "ntp-status" "系统"     "时间同步状态（timedatectl / chrony）"                  "readonly"
add_act "set-tz"     "系统"     "设置时区"                                             "root"
add_act "ports"      "系统"     "查看监听端口"                                         "readonly"
add_act "update"     "系统"     "检查并升级系统包"                                     "root,high"

add_act "opsq"       "我的开源" "安装 opsq（运维查询：端口/进程/服务/定时任务）"         "root"
add_act "adl"        "我的开源" "安装 adl（多源下载器）"                                "root"
add_act "centos-ntp" "我的开源" "centos-ntp（仅 RHEL/CentOS 校时）"                     "root"

add_act "status"     "工具管理" "查看已装工具"                                         "readonly"
add_act "detect"     "工具管理" "环境探测（包管理器/发行版/root）"                       "readonly"

# ================================================================ 菜单
show_list() {
  printf 'xbta 工具箱（Linux）v%s\n' "$VERSION"
  local last=""
  local i
  for i in "${!ACT_ID[@]}"; do
    if [ "${ACT_GROUP[$i]}" != "$last" ]; then
      group "${ACT_GROUP[$i]}"; last="${ACT_GROUP[$i]}"
    fi
    local flags=""
    case "${ACT_FLAGS[$i]}" in
      *root*) flags="  <需 root>" ;;
      *readonly*) flags="  <只读>" ;;
    esac
    case "${ACT_FLAGS[$i]}" in
      *high*) flags="  <需 root · 高风险>" ;;
    esac
    printf '  %2d. %s%s    (%s)\n' "$((i+1))" "${ACT_NAME[$i]}" "$flags" "${ACT_ID[$i]}"
  done
  printf '\n用法：bash lins.sh -a <Id>\n'
}

run_by_index() {
  local idx="$1"
  local i=$((idx-1))
  local id="${ACT_ID[$i]}"
  local flags="${ACT_FLAGS[$i]}"
  local name="${ACT_NAME[$i]}"

  printf '\n%s>>%s %s\n' "$C_CYN" "$C_RST" "$name"

  case "$flags" in
    *readonly*) : ;;
    *) confirm "执行「$name」？" || { warn "已取消"; return 0; } ;;
  esac
  case "$flags" in
    *high*) confirm_danger "高风险操作，确认继续？" "YES" || { warn "已取消"; return 0; } ;;
  esac

  "run_${id//-/_}"
}

show_root() {
  while true; do
    local groups=() last="" i
    for i in "${!ACT_ID[@]}"; do
      if [ "${ACT_GROUP[$i]}" != "$last" ]; then
        groups+=("${ACT_GROUP[$i]}"); last="${ACT_GROUP[$i]}"
      fi
    done

    printf '\n%s%s%s\n' "$C_DIM" "----------------------------------------------------------------------" "$C_RST"
    printf '  xbta 工具箱（Linux）v%s\n' "$VERSION"
    printf '%s%s%s\n' "$C_DIM" "----------------------------------------------------------------------" "$C_RST"
    printf '\n'
    for i in "${!groups[@]}"; do
      local cnt=0 j
      for j in "${!ACT_ID[@]}"; do
        [ "${ACT_GROUP[$j]}" = "${groups[$i]}" ] && cnt=$((cnt+1))
      done
      printf '  %d. %s（%d 项）\n' "$((i+1))" "${groups[$i]}" "$cnt"
    done
    printf '  %d. 查看全部功能\n' "$((${#groups[@]}+1))"
    printf '  0. 退出\n'
    printf '\n  请输入编号：'
    local ch; ch=$(ask)
    case "$ch" in 0|q|"") return 0 ;; esac
    case "$ch" in *[!0-9]*) warn "输入无效"; continue ;; esac
    if [ "$ch" -eq "$((${#groups[@]}+1))" ]; then show_all_actions; continue; fi
    if [ "$ch" -lt 1 ] || [ "$ch" -gt "${#groups[@]}" ]; then warn "编号超出范围"; continue; fi
    show_group "${groups[$((ch-1))]}"
  done
}

show_group() {
  local g="$1"
  while true; do
    local idxs=() i
    for i in "${!ACT_ID[@]}"; do
      [ "${ACT_GROUP[$i]}" = "$g" ] && idxs+=("$i")
    done

    printf '\n[%s]\n' "$g"
    local k
    for k in "${!idxs[@]}"; do
      local idx="${idxs[$k]}"
      local flags=""
      case "${ACT_FLAGS[$idx]}" in
        *high*) flags="  (需 root，高风险)" ;;
        *root*) flags="  (需 root)" ;;
      esac
      printf '  %2d. %s%s\n' "$((k+1))" "${ACT_NAME[$idx]}" "$flags"
    done
    printf '   0. 返回上级\n'
    printf '\n  请输入编号：'
    local ch; ch=$(ask)
    case "$ch" in 0|q|"") return 0 ;; esac
    case "$ch" in *[!0-9]*) warn "输入无效"; continue ;; esac
    if [ "$ch" -lt 1 ] || [ "$ch" -gt "${#idxs[@]}" ]; then warn "编号超出范围"; continue; fi
    local picked="${idxs[$((ch-1))]}"
    run_by_index "$((picked+1))"
  done
}

show_all_actions() {
  local last="" i
  for i in "${!ACT_ID[@]}"; do
    if [ "${ACT_GROUP[$i]}" != "$last" ]; then
      printf '\n[%s]\n' "${ACT_GROUP[$i]}"; last="${ACT_GROUP[$i]}"
    fi
    printf '  %2d. %s    (%s)\n' "$((i+1))" "${ACT_NAME[$i]}" "${ACT_ID[$i]}"
  done
  printf '\n'
  info "可直接执行：bash lins.sh -a <Id>"
}

# ================================================================ 入口
usage() {
  cat <<'EOF'
xbta 工具箱（Linux）v1.0.0

用法：
  curl -fsSL https://xbta.cc/lins | bash              # 直接跑
  curl -fsSL https://xbta.cc/lins -o lins.sh && bash lins.sh   # 推荐：存下来复用
  bash lins.sh -l            # 只列动作
  bash lins.sh -a sysinfo    # 直接执行某个动作
  bash lins.sh -y            # 跳过确认（慎用）

支持 Debian/Ubuntu/CentOS/RHEL/Alpine；不适用于 OpenWrt。
EOF
}

main() {
  local action=""
  local list=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -l|--list) list=1 ;;
      -y|--yes)  ASSUME_YES=1 ;;
      -a|--action) shift; action="${1:-}" ;;
      -h|--help)
        usage
        exit 0 ;;
      *) warn "未知参数：$1" ;;
    esac
    shift
  done

  if [ -f /etc/openwrt_release ]; then
    fail "检测到 OpenWrt：本工具箱依赖 glibc 与 bash，不适用于 OpenWrt"
    info "OpenWrt 请用每日签到/运维脚本的专用方案"
    exit 1
  fi

  if [ "$list" = "1" ]; then show_list; exit 0; fi

  if [ -n "$action" ]; then
    local i
    for i in "${!ACT_ID[@]}"; do
      if [ "${ACT_ID[$i]}" = "$action" ]; then
        run_by_index "$((i+1))"
        exit 0
      fi
    done
    fail "找不到动作：$action（用 -l 查看）"
    exit 1
  fi

  printf '\nxbta 工具箱（Linux）v%s\n' "$VERSION"
  [ "$(id -u)" -eq 0 ] || printf '%s当前不是 root：需要 root 的动作会提示。%s\n' "$C_DIM" "$C_RST"
  show_root
}

main "$@"
