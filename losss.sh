#!/usr/bin/env bash
# losss.sh - /var/log 定时清理 + 守护 + 即时安全清空
set -euo pipefail
export LC_ALL=C
PATH=/sbin:/usr/sbin:/bin:/usr/bin:$PATH

KEEP_DAYS="${KEEP_DAYS:-1}"
MAX_SIZE_MB="${MAX_SIZE_MB:-200}"
VACUUM_DAYS="${VACUUM_DAYS:-3}"
DISK_PCT="${DISK_PCT:-90}"
GUARD_INTERVAL="${GUARD_INTERVAL:-300}"
RUN_HOUR="${RUN_HOUR:-05}"
RUN_MIN="${RUN_MIN:-00}"

log(){ echo "[$(date '+%F %T')] $*"; }

# 兼容没 adm 组的系统
_log_group() { getent group adm >/dev/null && echo adm || echo root; }

install_cleanup_script() {
  tee /usr/local/sbin/cleanup-logs.sh >/dev/null <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
PATH=/sbin:/usr/sbin:/bin:/usr/bin:$PATH
KEEP_DAYS="${KEEP_DAYS:-1}"
MAX_SIZE_MB="${MAX_SIZE_MB:-200}"
VACUUM_DAYS="${VACUUM_DAYS:-3}"
DISK_PCT="${DISK_PCT:-90}"
log(){ echo "[$(date '+%F %T')] $*"; }

ROOT_USE=$(df -P / | awk 'NR==2{gsub("%","",$5);print $5}')
if [ "$ROOT_USE" -ge "$DISK_PCT" ]; then
  log "Disk usage ${ROOT_USE}% >= ${DISK_PCT}% -> 紧急清理"
  KEEP_DAYS=0; MAX_SIZE_MB=50; VACUUM_DAYS=1
fi

log "开始清理 /var/log：KEEP_DAYS=$KEEP_DAYS, MAX_SIZE_MB=${MAX_SIZE_MB}MB, VACUUM_DAYS=$VACUUM_DAYS"
find /var/log -xdev -type f \( -name '*.log.*' -o -name '*.gz' -o -name '*.xz' -o -name '*.old' -o -regex '.*/[A-Za-z0-9._-]+\.1$' \) -mtime +"$KEEP_DAYS" -print -delete
find /var/log -xdev -type f -name '*.log' -size +"${MAX_SIZE_MB}"M -print -exec truncate -s 0 {} \;
for f in /var/log/wtmp /var/log/btmp /var/log/lastlog; do [ -e "$f" ] && : > "$f"; done
command -v journalctl >/dev/null 2>&1 && journalctl --vacuum-time="${VACUUM_DAYS}d" || true
find /var/log -xdev -type f \( -name '*.tmp' -o -name '*-??????' \) -mtime +"$KEEP_DAYS" -print -delete
GRP="$(getent group adm >/dev/null && echo adm || echo root)"
chown -R root:"$GRP" /var/log 2>/dev/null || true
chmod -R go-rwx /var/log 2>/dev/null || true
log "清理完成。当前 / 使用率：$(df -hP / | awk 'NR==2{print $5}')"
EOS
  chmod +x /usr/local/sbin/cleanup-logs.sh
}

install_service() {
  tee /etc/systemd/system/log-clean.service >/dev/null <<EOF
[Unit]
Description=Clean /var/log safely (timer-only)
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
Environment=KEEP_DAYS=${KEEP_DAYS}
Environment=MAX_SIZE_MB=${MAX_SIZE_MB}
Environment=VACUUM_DAYS=${VACUUM_DAYS}
Environment=DISK_PCT=${DISK_PCT}
ExecStart=/usr/local/sbin/cleanup-logs.sh
Nice=10
IOSchedulingClass=idle
EOF
}

install_timer() {
  tee /etc/systemd/system/log-clean.timer >/dev/null <<EOF
[Unit]
Description=Daily /var/log cleanup at ${RUN_HOUR}:${RUN_MIN}
[Timer]
OnCalendar=*-*-* ${RUN_HOUR}:${RUN_MIN}:00
Unit=log-clean.service
[Install]
WantedBy=timers.target
EOF
}

install_guard() {
  tee /usr/local/bin/log-clean-guard.sh >/dev/null <<'EOSG'
#!/usr/bin/env bash
set -euo pipefail
PATH=/sbin:/usr/sbin:/bin:/usr/bin:$PATH
INTERVAL="${GUARD_INTERVAL:-300}"
TH="${DISK_PCT:-90}"
while true; do
  systemctl is-enabled log-clean.timer >/dev/null 2>&1 || systemctl enable --now log-clean.timer || true
  systemctl is-active  log-clean.timer >/dev/null 2>&1 || systemctl start  log-clean.timer  || true
  USE=$(df -P / | awk 'NR==2{gsub("%","",$5);print $5}')
  if [ "$USE" -ge "$TH" ]; then
    DISK_PCT="$TH" VACUUM_DAYS=1 KEEP_DAYS=0 MAX_SIZE_MB=50 /usr/local/sbin/cleanup-logs.sh || true
  fi
  sleep "$INTERVAL"
done
EOSG
  chmod +x /usr/local/bin/log-clean-guard.sh

  tee /etc/systemd/system/log-clean-guard.service >/dev/null <<EOF
[Unit]
Description=Guard for /var/log cleanup timer
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
Environment=GUARD_INTERVAL=${GUARD_INTERVAL}
Environment=DISK_PCT=${DISK_PCT}
ExecStart=/usr/local/bin/log-clean-guard.sh
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
}

deploy() {
  install_cleanup_script
  install_service
  install_timer
  install_guard
  systemctl daemon-reload
  systemctl enable --now log-clean.timer log-clean-guard.service
  log "✅ 部署完成：每日 ${RUN_HOUR}:${RUN_MIN} 自动清理 /var/log（本地时区），磁盘≥${DISK_PCT}% 时立即清理。"
  systemctl list-timers | grep log-clean || true
}

clean_now() {
  log "开始【安全清空】/var/log ..."
  find /var/log -type f -exec truncate -s 0 {} \; 2>/dev/null || true
  find /var/log -type f \( -name "*.gz" -o -name "*.xz" -o -name "*.old" -o -regex ".*\\.[0-9]+" \) -print -delete 2>/dev/null || true
  if command -v journalctl >/dev/null 2>&1; then
    journalctl --rotate 2>/dev/null || true
    journalctl --vacuum-time=1s 2>/dev/null || true
  fi
  GRP="$(_log_group)"
  chown -R root:"$GRP" /var/log 2>/dev/null || true
  chmod -R go-rwx /var/log 2>/dev/null || true
  log "完成：/var/log 已安全清空。当前 / 使用率：$(df -hP / | awk 'NR==2{print $5}')"
}

status_cmd() {
  systemctl status log-clean-guard.service --no-pager || true
  systemctl list-timers | grep log-clean || true
}

uninstall_cmd() {
  log "卸载所有组件..."
  systemctl disable --now log-clean-guard.service log-clean.timer 2>/dev/null || true
  rm -f /usr/local/sbin/cleanup-logs.sh /usr/local/bin/log-clean-guard.sh
  rm -f /etc/systemd/system/log-clean.service /etc/systemd/system/log-clean.timer /etc/systemd/system/log-clean-guard.service
  systemctl daemon-reload
  log "已卸载 ✅"
}

case "${1:-deploy}" in
  deploy)    deploy ;;
  clean-now) clean_now ;;
  status)    status_cmd ;;
  uninstall) uninstall_cmd ;;
  *) echo "用法: bash ${0##*/} [deploy|clean-now|status|uninstall]"; exit 1;;
esac
