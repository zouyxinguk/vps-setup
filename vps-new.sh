#!/usr/bin/env bash
# VPS one-click setup: Debian/Ubuntu + UFW + VoWiFi + BBR + Xray-script Vision/REALITY
set -Eeuo pipefail

# -----------------------------
# User-adjustable settings
# -----------------------------
XRAY_SCRIPT_URL="https://raw.githubusercontent.com/zouyxing/Xray-script/refs/heads/main/install.sh"
XRAY_SCRIPT_PATH="/root/Xray-script.sh"
XRAY_PROTOCOL_PORT=""                 # Empty = choose a free random TCP/UDP port
ENABLE_XRAY_UDP_DNAT="0"               # Keep 0 for normal VLESS+Vision+REALITY
APT_LOCK_TIMEOUT="300"
EXPECT_TIMEOUT="1800"

log()  { printf '\n\033[1;36m%s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m⚠ %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

[[ ${EUID} -eq 0 ]] || die "请先切换到 root 用户再运行。"

for cmd in ip awk sed grep systemctl sysctl; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令：$cmd"
done

MAIN_INTERFACE="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
[[ -n "$MAIN_INTERFACE" ]] || MAIN_INTERFACE="$(ip route show default | awk 'NR==1 {print $5}')"
[[ -n "$MAIN_INTERFACE" ]] || die "无法检测默认网络接口。"

# Read effective sshd port where possible; preserve 22 as a safety fallback.
SSH_PORT="22"
if command -v sshd >/dev/null 2>&1; then
  DETECTED_SSH_PORT="$(sshd -T 2>/dev/null | awk '$1=="port" {print $2; exit}')" || true
  [[ "$DETECTED_SSH_PORT" =~ ^[0-9]+$ ]] && SSH_PORT="$DETECTED_SSH_PORT"
fi

# Select a currently unused port if one was not explicitly supplied.
port_is_free() {
  local p="$1"
  ! ss -H -lntu 2>/dev/null | awk '{print $5}' | grep -Eq "(:|\\])${p}$"
}
if [[ -z "$XRAY_PROTOCOL_PORT" ]]; then
  for _ in {1..100}; do
    candidate=$((30000 + RANDOM % 35001))
    if port_is_free "$candidate"; then XRAY_PROTOCOL_PORT="$candidate"; break; fi
  done
fi
[[ "$XRAY_PROTOCOL_PORT" =~ ^[0-9]+$ ]] || die "Xray 端口不是有效数字。"
(( XRAY_PROTOCOL_PORT >= 1 && XRAY_PROTOCOL_PORT <= 65535 )) || die "Xray 端口必须在 1-65535 之间。"

log "VPS 自动配置开始"
printf '系统：%s\n网卡：%s\nSSH 端口：%s（同时保留 22/tcp）\nXray 端口：%s\n' \
  "$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")" \
  "$MAIN_INTERFACE" "$SSH_PORT" "$XRAY_PROTOCOL_PORT"

# -----------------------------
# 1. Packages and apt lock handling
# -----------------------------
log "[1/6] 更新系统并安装依赖"
export DEBIAN_FRONTEND=noninteractive
if command -v apt-get >/dev/null 2>&1; then
  apt-get -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}" update
  apt-get -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}" install -y \
    ca-certificates curl wget expect iproute2 net-tools iptables ufw jq
else
  die "此版本脚本目前面向 Debian/Ubuntu。"
fi
ok "基础依赖安装完成"

# -----------------------------
# 2. Firewall: allow SSH before enabling UFW
# -----------------------------
log "[2/6] 配置 UFW（SSH、Xray、VoWiFi）"
ufw allow 22/tcp comment 'SSH safety rule' >/dev/null
ufw allow "${SSH_PORT}/tcp" comment 'Detected SSH port' >/dev/null
ufw allow 500/udp >/dev/null
ufw allow 4500/udp >/dev/null
ufw allow 5060:5061/udp >/dev/null
ufw allow 10000:60000/udp >/dev/null
ufw allow "${XRAY_PROTOCOL_PORT}/tcp" comment 'Xray' >/dev/null
ufw allow "${XRAY_PROTOCOL_PORT}/udp" comment 'Xray UDP' >/dev/null
ufw --force enable
ufw reload >/dev/null
ok "UFW 已启用；已放行 SSH、Xray 和 VoWiFi 端口"

# -----------------------------
# 3. IPv4 forwarding
# -----------------------------
log "[3/6] 配置 IPv4 转发"
cat > /etc/sysctl.d/99-vps-forward.conf <<'SYSCTL_FORWARD'
net.ipv4.ip_forward = 1
SYSCTL_FORWARD
sysctl --system >/dev/null
[[ "$(sysctl -n net.ipv4.ip_forward)" == "1" ]] || die "IPv4 转发启用失败。"
ok "IPv4 转发已启用并持久化"

# -----------------------------
# 4. NAT persistence
# -----------------------------
log "[4/6] 配置 NAT 规则"
iptables -t nat -C POSTROUTING -o "$MAIN_INTERFACE" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -o "$MAIN_INTERFACE" -j MASQUERADE

# UDP DNAT to loopback is not required by ordinary VLESS+Vision+REALITY.
# Enable explicitly only if a separate routing design needs it.
if [[ "$ENABLE_XRAY_UDP_DNAT" == "1" ]]; then
  iptables -t nat -C PREROUTING -p udp --dport "$XRAY_PROTOCOL_PORT" -j DNAT --to-destination 127.0.0.1 2>/dev/null || \
    iptables -t nat -A PREROUTING -p udp --dport "$XRAY_PROTOCOL_PORT" -j DNAT --to-destination 127.0.0.1
  warn "已按设置添加 Xray UDP DNAT；普通 Vision/REALITY 通常不需要此规则。"
fi

mkdir -p /etc/iptables
iptables-save > /etc/iptables/rules.v4
cat > /etc/systemd/system/iptables-restore.service <<'UNIT'
[Unit]
Description=Restore saved iptables rules
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target ufw.service
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/sbin/iptables-restore /etc/iptables/rules.v4
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable iptables-restore.service >/dev/null
ok "MASQUERADE 规则已保存并设置开机恢复"

# -----------------------------
# 5. Native BBR + fq (no external cnm.sh dependency)
# -----------------------------
log "[5/6] 配置 TCP BBR 和 fq 拥塞控制"
if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
  if command -v modprobe >/dev/null 2>&1; then modprobe tcp_bbr 2>/dev/null || true; fi
fi
AVAILABLE_CC="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
if grep -qw bbr <<< "$AVAILABLE_CC"; then
  cat > /etc/sysctl.d/99-vps-network.conf <<'SYSCTL_BBR'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
SYSCTL_BBR
  sysctl --system >/dev/null
  ACTIVE_CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  ACTIVE_QDISC="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
  if [[ "$ACTIVE_CC" == "bbr" && "$ACTIVE_QDISC" == "fq" ]]; then
    ok "BBR 已启用；拥塞控制=${ACTIVE_CC}，默认队列=${ACTIVE_QDISC}"
  else
    warn "已写入 BBR 配置，但内核未确认生效（CC=${ACTIVE_CC:-unknown}, qdisc=${ACTIVE_QDISC:-unknown}）。"
  fi
else
  warn "当前内核未提供 BBR，已跳过 BBR 设置；其他配置继续执行。"
fi

# -----------------------------
# 6. Xray-script install/configuration via Expect
# -----------------------------
log "[6/6] 下载并自动配置 Xray-script（稳定版 + VLESS Vision REALITY）"
if [[ -x /usr/local/bin/xray || -d /usr/local/xray-script || -f /usr/local/etc/xray/config.json ]]; then
  warn "检测到已有 Xray/Xray-script。此版本不会粗暴删除旧配置或服务；将由 Xray-script 自身处理安装/更新。"
  BACKUP_DIR="/root/xray-backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR"
  for item in /usr/local/etc/xray /usr/local/xray-script /root/.xray-script /etc/systemd/system/xray.service /etc/systemd/system/xray.service.d; do
    if [[ -e "$item" ]]; then cp -a "$item" "$BACKUP_DIR/"; fi
  done
  ok "已有 Xray 配置/脚本已备份到：$BACKUP_DIR"
fi

curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 \
  "$XRAY_SCRIPT_URL" -o "$XRAY_SCRIPT_PATH"
[[ -s "$XRAY_SCRIPT_PATH" ]] || die "Xray-script 下载文件为空。"
chmod 700 "$XRAY_SCRIPT_PATH"

export XRAY_PROTOCOL_PORT XRAY_SCRIPT_PATH EXPECT_TIMEOUT
expect <<'EXPECT_EOF'
set timeout $env(EXPECT_TIMEOUT)
log_user 1
set menu_step 0
set got_bt 0
set got_cn 0
set got_ads 0
set got_port 0
set got_uuid 0
set got_target 0
set got_shortid 0

spawn bash $env(XRAY_SCRIPT_PATH) --lang=zh

expect {
    -re {是否更新.*\[Y/n\]|是否更新} {
        send "Y\r"
        exp_continue
    }
    -re {请选择你的语言|中文.*English} {
        send "1\r"
        exp_continue
    }
    -re {请选择操作} {
        incr menu_step
        if {$menu_step == 1} {
            send "1\r" ;# 完整安装
        } elseif {$menu_step == 2} {
            send "2\r" ;# 自定义配置
        } elseif {$menu_step == 3} {
            send "2\r" ;# 稳定版
        } elseif {$menu_step == 4} {
            send "2\r" ;# VLESS+Vision+REALITY
        } else {
            puts stderr "错误：出现了预期之外的菜单（第 $menu_step 次）。"
            exit 2
        }
        exp_continue
    }
    -re {是否重置路由规则} {
        send "y\r"
        exp_continue
    }
    -re {是否开启[[:space:]]*bittorrent[[:space:]]*屏蔽|bittorrent 屏蔽} {
        set got_bt 1
        send "n\r"
        exp_continue
    }
    -re {是否开启国内[[:space:]]*ip[[:space:]]*屏蔽|国内 ip 屏蔽} {
        set got_cn 1
        send "n\r"
        exp_continue
    }
    -re {是否开启广告屏蔽|广告屏蔽} {
        set got_ads 1
        send "y\r"
        exp_continue
    }
    -re {请输入.*监听端口.*} {
        set got_port 1
        send "$env(XRAY_PROTOCOL_PORT)\r"
        exp_continue
    }
    -re {请输入[[:space:]]*UUID} {
        set got_uuid 1
        send "\r" ;# 让脚本自动生成 UUID
        exp_continue
    }
    -re {请输入.*REALITY[[:space:]]*目标} {
        set got_target 1
        send "\r" ;# 使用脚本默认/随机目标域名
        exp_continue
    }
    -re {请输入[[:space:]]*shortId} {
        set got_shortid 1
        send "\r" ;# 让脚本自动生成 shortId
        exp_continue
    }
    eof {
        set result [wait]
        set exit_code [lindex $result 3]
        if {$menu_step < 4 || !$got_bt || !$got_cn || !$got_ads || !$got_port || !$got_uuid || !$got_target || !$got_shortid} {
            puts stderr "错误：Xray-script 提前结束，未完成全部配置提示。"
            puts stderr "菜单=$menu_step bt=$got_bt cn=$got_cn ads=$got_ads port=$got_port uuid=$got_uuid target=$got_target shortId=$got_shortid"
            exit 3
        }
        if {$exit_code != 0} {
            puts stderr "错误：Xray-script 退出码为 $exit_code。"
            exit $exit_code
        }
    }
    timeout {
        puts stderr "错误：等待 Xray-script 输入提示超时。"
        puts stderr "当前菜单步骤=$menu_step；最近输出：$expect_out(buffer)"
        exit 4
    }
}
EXPECT_EOF

# Verify service and config rather than printing success unconditionally.
[[ -s /usr/local/etc/xray/config.json ]] || die "Xray 配置文件不存在或为空。"
if command -v jq >/dev/null 2>&1; then
  jq empty /usr/local/etc/xray/config.json || die "Xray config.json 不是有效 JSON。"
fi

for _ in {1..30}; do
  systemctl is-active --quiet xray && break
  sleep 2
done
if ! systemctl is-active --quiet xray; then
  systemctl status xray --no-pager -l || true
  journalctl -u xray -n 80 --no-pager || true
  die "Xray 服务没有正常运行，请根据上面的日志排查。"
fi

log "全部配置完成"
ok "Xray 服务正在运行"
printf '\n检查命令：\n  ufw status verbose\n  sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc\n  systemctl status xray --no-pager\n  ss -lntup | grep ":%s"\n' "$XRAY_PROTOCOL_PORT"
printf '\nXray 端口：%s\nSSH 端口：%s（同时保留 22/tcp）\n' "$XRAY_PROTOCOL_PORT" "$SSH_PORT"
