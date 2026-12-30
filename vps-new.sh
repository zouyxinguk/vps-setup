#!/usr/bin/env bash
# Backup and remove the existing Xray/Xray-script installation, then reinstall
# VLESS + Vision + REALITY. Designed to avoid sysctl --system in LXC containers.
set -Eeuo pipefail

XRAY_PORT="37569"                 # Change this if you want another port
XRAY_INSTALL_URL="https://raw.githubusercontent.com/zouyxing/Xray-script/refs/heads/main/install.sh"
XRAY_INSTALL_FILE="/root/Xray-script-reinstall.sh"
EXPECT_TIMEOUT="1800"

log(){ printf '\n\033[1;36m%s\033[0m\n' "$*"; }
ok(){ printf '\033[1;32m✓ %s\033[0m\n' "$*"; }
warn(){ printf '\033[1;33m⚠ %s\033[0m\n' "$*" >&2; }
die(){ printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die '请使用 root 运行。'
[[ -f /etc/debian_version ]] || die '此脚本目前仅支持 Debian/Ubuntu。'
for c in systemctl curl ss awk grep ip; do command -v "$c" >/dev/null 2>&1 || die "缺少命令：$c"; done
[[ "$XRAY_PORT" =~ ^[0-9]{1,5}$ ]] && ((XRAY_PORT >= 1 && XRAY_PORT <= 65535)) || die 'Xray端口无效。'

log 'Xray 清理重装开始'
printf '系统：%s\n新端口：%s/tcp\n' "$(. /etc/os-release; echo "$PRETTY_NAME")" "$XRAY_PORT"

log '[1/5] 安装所需依赖'
export DEBIAN_FRONTEND=noninteractive
apt-get -o DPkg::Lock::Timeout=300 update
apt-get -o DPkg::Lock::Timeout=300 install -y ca-certificates curl wget expect iproute2 jq
ok '依赖已就绪'

log '[2/5] 备份并卸载旧 Xray'
BACKUP_DIR="/root/xray-before-reinstall-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"

# Backup known Xray configuration, script state, binary and service definitions.
for p in \
  /usr/local/etc/xray \
  /usr/local/share/xray \
  /usr/local/bin/xray \
  /usr/local/xray-script \
  /root/.xray-script \
  /etc/systemd/system/xray.service \
  /etc/systemd/system/xray.service.d \
  /lib/systemd/system/xray.service \
  /usr/lib/systemd/system/xray.service; do
  if [[ -e "$p" || -L "$p" ]]; then
    cp -a --parents "$p" "$BACKUP_DIR/"
  fi
done

# Also preserve a non-default project path recorded by Xray-script, but do not
# recursively delete arbitrary custom paths. The installer will use its default path
# after the script-state directory is moved into the backup.
CUSTOM_PROJECT=""
if [[ -s /root/.xray-script/config.json ]] && command -v jq >/dev/null 2>&1; then
  CUSTOM_PROJECT="$(jq -r '.path // empty' /root/.xray-script/config.json 2>/dev/null || true)"
  if [[ -n "$CUSTOM_PROJECT" && "$CUSTOM_PROJECT" != '/usr/local/xray-script' && -d "$CUSTOM_PROJECT" ]]; then
    warn "检测到自定义项目目录：$CUSTOM_PROJECT；已保留原目录，未擅自删除。"
  fi
fi

systemctl disable --now xray.service >/dev/null 2>&1 || true
systemctl stop xray >/dev/null 2>&1 || true
rm -f /etc/systemd/system/multi-user.target.wants/xray.service
rm -f /etc/systemd/system/xray.service /lib/systemd/system/xray.service /usr/lib/systemd/system/xray.service
rm -rf /etc/systemd/system/xray.service.d
rm -f /usr/local/bin/xray
rm -rf /usr/local/etc/xray /usr/local/share/xray /usr/local/xray-script /root/.xray-script
systemctl daemon-reload
systemctl reset-failed xray.service >/dev/null 2>&1 || true
ok "旧 Xray 已停止并清理；备份位于：$BACKUP_DIR"

log '[3/5] 配置端口与防火墙'
# Do not flush firewall rules or change unrelated UFW rules.
if command -v ufw >/dev/null 2>&1; then
  ufw allow 22/tcp >/dev/null || true
  ufw allow "${XRAY_PORT}/tcp" comment 'Xray' >/dev/null || true
  ufw status | head -n 2
else
  warn '未检测到 UFW；请在服务商防火墙/安全组放行该 TCP 端口。'
fi

# In LXC, the container may not be allowed to change host kernel sysctls.
# IPv4 forwarding is not required for a normal VLESS + Vision + REALITY inbound.
if sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; then
  ok 'IPv4 forwarding 已设置'
else
  warn '容器无权修改 net.ipv4.ip_forward，已跳过；普通 VLESS+Vision+REALITY 入站不依赖此项。'
fi
# Deliberately do NOT run sysctl --system and do NOT force BBR in an LXC guest.

log '[4/5] 下载 Xray-script 安装器'
curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 "$XRAY_INSTALL_URL" -o "$XRAY_INSTALL_FILE"
[[ -s "$XRAY_INSTALL_FILE" ]] || die '安装器下载失败或文件为空。'
chmod 700 "$XRAY_INSTALL_FILE"
ok '安装器下载完成'

log "[5/5] 自动安装稳定版 VLESS + Vision + REALITY（端口 ${XRAY_PORT}）"
export XRAY_PORT XRAY_INSTALL_FILE EXPECT_TIMEOUT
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
spawn bash $env(XRAY_INSTALL_FILE) --lang=zh
expect {
  -re {是否更新.*\[Y/n\]|是否更新} { send "Y\r"; exp_continue }
  -re {请选择你的语言|中文.*English} { send "1\r"; exp_continue }
  -re {请选择操作} {
    incr menu_step
    if {$menu_step == 1} { send "1\r" } elseif {$menu_step == 2} { send "2\r" } elseif {$menu_step == 3} { send "2\r" } elseif {$menu_step == 4} { send "2\r" } else { puts stderr "意外菜单次数：$menu_step"; exit 2 }
    exp_continue
  }
  -re {是否重置路由规则} { send "y\r"; exp_continue }
  -re {是否开启[[:space:]]*bittorrent[[:space:]]*屏蔽|bittorrent 屏蔽} { set got_bt 1; send "n\r"; exp_continue }
  -re {是否开启国内[[:space:]]*ip[[:space:]]*屏蔽|国内 ip 屏蔽} { set got_cn 1; send "n\r"; exp_continue }
  -re {是否开启广告屏蔽|广告屏蔽} { set got_ads 1; send "y\r"; exp_continue }
  -re {请输入.*监听端口.*} { set got_port 1; send "$env(XRAY_PORT)\r"; exp_continue }
  -re {请输入[[:space:]]*UUID} { set got_uuid 1; send "\r"; exp_continue }
  -re {请输入.*REALITY[[:space:]]*目标} { set got_target 1; send "\r"; exp_continue }
  -re {请输入[[:space:]]*shortId} { set got_shortid 1; send "\r"; exp_continue }
  eof {
    set result [wait]
    set exit_code [lindex $result 3]
    if {$menu_step < 4 || !$got_bt || !$got_cn || !$got_ads || !$got_port || !$got_uuid || !$got_target || !$got_shortid} {
      puts stderr "安装流程未走完：menu=$menu_step bt=$got_bt cn=$got_cn ads=$got_ads port=$got_port uuid=$got_uuid target=$got_target shortId=$got_shortid"
      exit 3
    }
    if {$exit_code != 0} { puts stderr "安装器退出码：$exit_code"; exit $exit_code }
  }
  timeout { puts stderr "等待安装交互超时，最近输出：$expect_out(buffer)"; exit 4 }
}
EXPECT_EOF

[[ -s /usr/local/etc/xray/config.json ]] || die '安装结束但 config.json 不存在或为空。'
jq empty /usr/local/etc/xray/config.json || die 'Xray 配置 JSON 格式无效。'
for _ in {1..30}; do systemctl is-active --quiet xray && break; sleep 2; done
if ! systemctl is-active --quiet xray; then
  systemctl status xray --no-pager -l || true
  journalctl -u xray -n 80 --no-pager || true
  die 'Xray 服务没有正常启动。'
fi

ok 'Xray 已重新安装并处于 active 状态'
printf '\n端口：%s/tcp\n备份目录：%s\n检查命令：systemctl status xray --no-pager\n' "$XRAY_PORT" "$BACKUP_DIR"
