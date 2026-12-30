#!/usr/bin/env bash
# Debian/Ubuntu VPS setup: UFW + VoWiFi + LXC-safe sysctl + Xray Vision/REALITY
set -Eeuo pipefail

XRAY_SCRIPT_URL="https://raw.githubusercontent.com/zouyxing/Xray-script/refs/heads/main/install.sh"
XRAY_SCRIPT_PATH="/root/Xray-script.sh"
XRAY_PROTOCOL_PORT=""       # Set a fixed port here, or leave empty for random selection
ENABLE_XRAY_UDP_DNAT="0"    # Usually unnecessary for VLESS+Vision+REALITY
APT_LOCK_TIMEOUT="300"
EXPECT_TIMEOUT="1800"

log(){ printf '\n\033[1;36m%s\033[0m\n' "$*"; }
ok(){ printf '\033[1;32m✓ %s\033[0m\n' "$*"; }
warn(){ printf '\033[1;33m⚠ %s\033[0m\n' "$*" >&2; }
die(){ printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die '请使用 root 运行。'
for cmd in ip awk sed grep systemctl sysctl ss; do command -v "$cmd" >/dev/null 2>&1 || die "缺少命令：$cmd"; done
[[ -r /etc/os-release ]] || die '无法识别系统。'
. /etc/os-release
case "${ID:-}" in debian|ubuntu) ;; *) die '仅支持 Debian/Ubuntu。' ;; esac

MAIN_INTERFACE="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')"
[[ -n "$MAIN_INTERFACE" ]] || MAIN_INTERFACE="$(ip route show default | awk 'NR==1{print $5}')"
[[ -n "$MAIN_INTERFACE" ]] || die '无法检测默认网卡。'
SSH_PORT=22
if command -v sshd >/dev/null 2>&1; then
  DETECTED_SSH_PORT="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2;exit}')" || true
  [[ "$DETECTED_SSH_PORT" =~ ^[0-9]+$ ]] && SSH_PORT="$DETECTED_SSH_PORT"
fi
port_is_free(){ ! ss -H -lntu 2>/dev/null | awk '{print $5}' | grep -Eq "(:|\\])${1}$"; }
if [[ -z "$XRAY_PROTOCOL_PORT" ]]; then
  for _ in {1..100}; do candidate=$((40001 + RANDOM % 25535)); if port_is_free "$candidate"; then XRAY_PROTOCOL_PORT="$candidate"; break; fi; done
fi
[[ "$XRAY_PROTOCOL_PORT" =~ ^[0-9]+$ ]] || die 'Xray 端口无效。'
(( XRAY_PROTOCOL_PORT > 40000 && XRAY_PROTOCOL_PORT <= 65535 )) || die 'Xray 端口必须大于 40000 且不超过 65535。'

log 'VPS 自动配置开始'
printf '系统：%s\n网卡：%s\nSSH 端口：%s（同时保留 22/tcp）\nXray 端口：%s\n' "${PRETTY_NAME:-unknown}" "$MAIN_INTERFACE" "$SSH_PORT" "$XRAY_PROTOCOL_PORT"

log '[1/6] 更新系统并安装依赖'
export DEBIAN_FRONTEND=noninteractive
apt-get -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}" update
apt-get -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}" install -y ca-certificates curl wget expect iproute2 net-tools iptables ufw jq
ok '基础依赖安装完成'

log '[2/6] 配置 UFW（SSH、Xray、VoWiFi）'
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
ok 'UFW 已启用；已放行 SSH、Xray 和 VoWiFi 端口'

log '[3/6] 配置 IPv4 转发（LXC 兼容）'
mkdir -p /etc/sysctl.d
printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/99-vps-forward.conf
# Apply only the required key; never run sysctl --system in containers.
if sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 && [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)" == 1 ]]; then
  ok 'IPv4 转发已启用（配置文件已写入）'
else
  warn '当前容器不能修改 IPv4 转发；已写入配置文件，需宿主机允许后才会生效。继续安装。'
fi

log '[4/6] 配置 NAT 规则'
if iptables -t nat -C POSTROUTING -o "$MAIN_INTERFACE" -j MASQUERADE 2>/dev/null; then :; else
  iptables -t nat -A POSTROUTING -o "$MAIN_INTERFACE" -j MASQUERADE || warn '当前容器无权添加 MASQUERADE，跳过 NAT。'
fi
if [[ "$ENABLE_XRAY_UDP_DNAT" == 1 ]]; then
  iptables -t nat -C PREROUTING -p udp --dport "$XRAY_PROTOCOL_PORT" -j DNAT --to-destination 127.0.0.1 2>/dev/null || \
    iptables -t nat -A PREROUTING -p udp --dport "$XRAY_PROTOCOL_PORT" -j DNAT --to-destination 127.0.0.1 || warn 'UDP DNAT 添加失败。'
fi
mkdir -p /etc/iptables
if iptables-save > /etc/iptables/rules.v4 2>/dev/null; then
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
  systemctl enable iptables-restore.service >/dev/null 2>&1 || warn '无法启用 iptables 开机恢复服务。'
  ok 'NAT 规则已保存（如容器允许 iptables）'
else
  warn '当前 LXC 容器不允许保存 iptables 规则，跳过持久化。'
fi

log '[5/6] 配置 TCP BBR + fq（不执行全局 sysctl）'
AVAILABLE_CC="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
if ! grep -qw bbr <<< "$AVAILABLE_CC" && command -v modprobe >/dev/null 2>&1; then modprobe tcp_bbr 2>/dev/null || true; AVAILABLE_CC="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"; fi
if grep -qw bbr <<< "$AVAILABLE_CC"; then
  printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > /etc/sysctl.d/99-vps-network.conf
  BBR_OK=1
  sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || BBR_OK=0
  sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || BBR_OK=0
  ACTIVE_CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  ACTIVE_QDISC="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
  if [[ "$ACTIVE_CC" == bbr && "$ACTIVE_QDISC" == fq ]]; then ok 'BBR + fq 已生效'; else warn "BBR 配置已写入但内核未确认生效（CC=${ACTIVE_CC:-unknown}, qdisc=${ACTIVE_QDISC:-unknown}）。继续安装 Xray。"; fi
else
  warn '当前内核未提供 BBR，跳过 BBR 设置；继续安装 Xray。'
fi

log '[6/6] 备份旧 Xray 并重新安装 VLESS + Vision + REALITY'
BACKUP_DIR="/root/xray-before-reinstall-$(date +%Y%m%d-%H%M%S)"
if [[ -x /usr/local/bin/xray || -d /usr/local/xray-script || -d /usr/local/etc/xray || -f /etc/systemd/system/xray.service ]]; then
  mkdir -p "$BACKUP_DIR"
  for item in /usr/local/etc/xray /usr/local/xray-script /root/.xray-script /etc/systemd/system/xray.service /etc/systemd/system/xray.service.d /usr/local/bin/xray /usr/local/bin/xray-*; do
    [[ -e "$item" ]] && cp -a "$item" "$BACKUP_DIR/" || true
  done
  systemctl stop xray >/dev/null 2>&1 || true
  systemctl disable xray >/dev/null 2>&1 || true
  rm -rf /usr/local/etc/xray /usr/local/xray-script /root/.xray-script /etc/systemd/system/xray.service /etc/systemd/system/xray.service.d /usr/local/bin/xray /usr/local/bin/xray-* /etc/systemd/system/multi-user.target.wants/xray.service
  systemctl daemon-reload
  warn "旧 Xray 已备份并清理：${BACKUP_DIR}"
else
  mkdir -p "$BACKUP_DIR"
  warn '未检测到旧 Xray 安装，按全新安装继续。'
fi

curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 "$XRAY_SCRIPT_URL" -o "$XRAY_SCRIPT_PATH"
[[ -s "$XRAY_SCRIPT_PATH" ]] || die 'Xray-script 下载文件为空。'
chmod 700 "$XRAY_SCRIPT_PATH"
export XRAY_PROTOCOL_PORT XRAY_SCRIPT_PATH EXPECT_TIMEOUT
expect <<'EXPECT_EOF'
set timeout $env(EXPECT_TIMEOUT)
log_user 1
set menu_step 0
set got_bt 0; set got_cn 0; set got_ads 0; set got_port 0
set got_uuid 0; set got_target 0; set got_shortid 0
spawn bash $env(XRAY_SCRIPT_PATH) --lang=zh
expect {
  -re {是否更新.*\[Y/n\]|是否更新} { send "Y\r"; exp_continue }
  -re {请选择你的语言|中文.*English} { send "1\r"; exp_continue }
  -re {请选择操作} {
    incr menu_step
    if {$menu_step == 1} {send "1\r"} elseif {$menu_step == 2} {send "2\r"} elseif {$menu_step == 3} {send "2\r"} elseif {$menu_step == 4} {send "2\r"} else {puts stderr "出现意外菜单：$menu_step"; exit 2}
    exp_continue
  }
  -re {是否重置路由规则} {send "y\r"; exp_continue}
  -re {是否开启[[:space:]]*bittorrent[[:space:]]*屏蔽|bittorrent 屏蔽} {set got_bt 1; send "n\r"; exp_continue}
  -re {是否开启国内[[:space:]]*ip[[:space:]]*屏蔽|国内 ip 屏蔽} {set got_cn 1; send "n\r"; exp_continue}
  -re {是否开启广告屏蔽|广告屏蔽} {set got_ads 1; send "y\r"; exp_continue}
  -re {请输入.*监听端口.*} {set got_port 1; send "$env(XRAY_PROTOCOL_PORT)\r"; exp_continue}
  -re {请输入[[:space:]]*UUID} {set got_uuid 1; send "\r"; exp_continue}
  -re {请输入.*REALITY[[:space:]]*目标} {set got_target 1; send "\r"; exp_continue}
  -re {请输入[[:space:]]*shortId} {set got_shortid 1; send "\r"; exp_continue}
  eof {
    set result [wait]; set exit_code [lindex $result 3]
    if {$menu_step < 4 || !$got_bt || !$got_cn || !$got_ads || !$got_port || !$got_uuid || !$got_target || !$got_shortid} {puts stderr "安装流程未完成：menu=$menu_step bt=$got_bt cn=$got_cn ads=$got_ads port=$got_port uuid=$got_uuid target=$got_target shortId=$got_shortid"; exit 3}
    if {$exit_code != 0} {puts stderr "Xray-script 退出码：$exit_code"; exit $exit_code}
  }
  timeout {puts stderr "等待 Xray-script 超时；最近输出：$expect_out(buffer)"; exit 4}
}
EXPECT_EOF

[[ -s /usr/local/etc/xray/config.json ]] || die 'Xray 配置不存在或为空。'
jq empty /usr/local/etc/xray/config.json || die 'Xray config.json 不是有效 JSON。'
for _ in {1..30}; do systemctl is-active --quiet xray && break; sleep 2; done
if ! systemctl is-active --quiet xray; then systemctl status xray --no-pager -l || true; journalctl -u xray -n 80 --no-pager || true; die 'Xray 服务未正常运行。'; fi
log '全部配置完成'
ok 'Xray 服务正在运行'
printf '\nXray 端口：%s\nSSH 端口：%s（同时保留 22/tcp）\n旧配置备份目录：%s\n' "$XRAY_PROTOCOL_PORT" "$SSH_PORT" "$BACKUP_DIR"
printf '\n检查命令：\n  ufw status verbose\n  systemctl status xray --no-pager\n  ss -lntup | grep ":%s"\n' "$XRAY_PROTOCOL_PORT"

