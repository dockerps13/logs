#!/usr/bin/env bash
# 一键部署：仅每日05:00自动清理 /var/log + 磁盘告急守护
set -euo pipefail
export LC_ALL=C
PATH=/sbin:/usr/sbin:/bin:/usr/bin:$PATH

KEEP_DAYS=1
MAX_SIZE_MB=200
VACUUM_DAYS=3
DISK_PCT=90
GUARD_INTERVAL=300
RUN_HOUR=05
RUN_MIN=00

log(){ echo "[$(date '+%F %T')] $*"; }

# 1) 清理脚本
tee /usr/local/sbin/cleanup-logs.sh >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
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
find /var/log -xdev -type f \
  \( -name '*.log.*' -o -name '*.gz' -o -name '*.xz' -o -name '*.old' -o -regex '.*/[A-Za-z0-9._-]+\.1$' \) \
  -mtime +"$KEEP_DAYS" -print -delete
find /var/log -xdev -type f -name '*.log' -size +"${MAX_SIZE_MB}"M -print -exec truncate -s 0 {} \;
for f in /var/log/wtmp /var/log/btmp /var/log/lastlog; do [ -e "$f" ] && : > "$f"; done
command -v journalctl >/dev/null 2>&1 && journalctl --vacuum-time="${VACUUM_DAYS}d" || true
find /var/log -xdev -type f \( -name '*.tmp' -o -name '*-??????' \) -mtime +"$KEEP_DAYS" -print -delete
chown -R root:adm /var/log 2>/dev/null || true; chmod -R go-rwx /var/log 2>/dev/null || true
log "清理完成。当前 / 使用率：$(df -hP / | awk 'NR==2{print $5}')"
EOF
chmod +x /usr/local/sbin/cleanup-logs.sh

# 2) systemd service（仅供 timer 调用，不 enable）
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

# 3) 定时器，每日05:00执行，不Persistent
tee /etc/systemd/system/log-clean.timer >/dev/null <<EOF
[Unit]
Description=Daily /var/log cleanup at ${RUN_HOUR}:${RUN_MIN}
[Timer]
OnCalendar=*-*-* ${RUN_HOUR}:${RUN_MIN}:00
Unit=log-clean.service
[Install]
WantedBy=timers.target
EOF

# 4) 守护脚本
tee /usr/local/bin/log-clean-guard.sh >/dev/null <<'EOF'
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
EOF
chmod +x /usr/local/bin/log-clean-guard.sh

tee /etc/systemd/system/log-clean-guard.service >/dev/null <<EOF
[Unit]
Description=Guard for /var/log cleanup timer (root)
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

systemctl daemon-reload
systemctl enable --now log-clean.timer log-clean-guard.service
log "✅ 部署完成：仅每日 05:00 自动清理 /var/log（本地时区），磁盘≥${DISK_PCT}% 时立即清理。"
systemctl list-timers | grep log-clean
