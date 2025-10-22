#!/usr/bin/env bash
# 一键部署：/var/log 清理（每日05:00）+ 开机自启 + 守护
# 运行环境：root
set -euo pipefail
export LC_ALL=C
PATH=/sbin:/usr/sbin:/bin:/usr/bin:$PATH

# 可调整的默认参数（也可部署后在 service 里改 Environment=）
KEEP_DAYS="${KEEP_DAYS:-1}"        # 删除超过 N 天的已轮转/压缩日志
MAX_SIZE_MB="${MAX_SIZE_MB:-200}"  # *.log 超过该阈值截断
VACUUM_DAYS="${VACUUM_DAYS:-3}"    # journald 保留天数
DISK_PCT="${DISK_PCT:-90}"         # / 分区占用达阈值启用紧急清理
GUARD_INTERVAL="${GUARD_INTERVAL:-300}" # 守护自检间隔(秒)
RUN_HOUR="${RUN_HOUR:-05}"         # 每日小时（本地时区，默认 05）
RUN_MIN="${RUN_MIN:-00}"           # 每日分钟（默认 00）

log(){ echo -e "[$(date +%F' '%T)] $*"; }

write_cleanup_script() {
  log "安装清理脚本 /usr/local/sbin/cleanup-logs.sh"
  tee /usr/local/sbin/cleanup-logs.sh >/dev/null <<'EOF'
#!/usr/bin/env bash
# 安全清理 /var/log（root 版，无 sudo）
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
  KEEP_DAYS=0
  MAX_SIZE_MB=50
  VACUUM_DAYS=1
fi

log "开始清理 /var/log：KEEP_DAYS=$KEEP_DAYS, MAX_SIZE_MB=${MAX_SIZE_MB}MB, VACUUM_DAYS=$VACUUM_DAYS"

# 1) 删除旧的轮转/压缩日志（不碰活动文件）
find /var/log -xdev -type f \
  \( -name '*.log.*' -o -name '*.gz' -o -name '*.xz' -o -name '*.old' -o -regex '.*/[A-Za-z0-9._-]+\.1$' \) \
  -mtime +"$KEEP_DAYS" -print -delete

# 2) 大体积活动日志：截断
find /var/log -xdev -type f -name '*.log' -size +"${MAX_SIZE_MB}"M -print -exec truncate -s 0 {} \;

# 常见二进制日志安全截断
for f in /var/log/wtmp /var/log/btmp /var/log/lastlog; do
  [ -e "$f" ] && : > "$f"
done

# 3) systemd-journald 真空
if command -v journalctl >/dev/null 2>&1; then
  journalctl --vacuum-time="${VACUUM_DAYS}d" || true
fi

# 4) 临时日志
find /var/log -xdev -type f \( -name '*.tmp' -o -name '*-??????' \) -mtime +"$KEEP_DAYS" -print -delete

# 5) 权限兜底
chown -R root:adm /var/log 2>/dev/null || true
chmod -R go-rwx /var/log 2>/dev/null || true

log "清理完成。当前 / 使用率：$(df -hP / | awk 'NR==2{print $5}')"
EOF
  chmod +x /usr/local/sbin/cleanup-logs.sh
}

write_service() {
  log "创建 systemd 服务 log-clean.service"
  tee /etc/systemd/system/log-clean.service >/dev/null <<EOF
[Unit]
Description=Clean /var/log safely (root)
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

[Install]
WantedBy=multi-user.target
EOF
}

write_timer() {
  log "创建定时器 log-clean.timer（每日 ${RUN_HOUR}:${RUN_MIN}）"
  tee /etc/systemd/system/log-clean.timer >/dev/null <<EOF
[Unit]
Description=Daily /var/log cleanup at ${RUN_HOUR}:${RUN_MIN}

[Timer]
OnCalendar=*-*-* ${RUN_HOUR}:${RUN_MIN}:00
Persistent=true
Unit=log-clean.service

[Install]
WantedBy=timers.target
EOF
}

write_guard() {
  log "创建守护脚本 /usr/local/bin/log-clean-guard.sh"
  tee /usr/local/bin/log-clean-guard.sh >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
PATH=/sbin:/usr/sbin:/bin:/usr/bin:$PATH

INTERVAL="${GUARD_INTERVAL:-300}"

while true; do
  # 确认定时器启用与活动
  systemctl is-enabled log-clean.timer >/dev/null 2>&1 || systemctl enable --now log-clean.timer || true
  systemctl is-active  log-clean.timer >/dev/null 2>&1 || systemctl start  log-clean.timer  || true

  # 磁盘阈值监测（默认 90%）
  USE=$(df -P / | awk 'NR==2{gsub("%","",$5);print $5}')
  TH="${DISK_PCT:-90}"
  if [ "$USE" -ge "$TH" ]; then
    DISK_PCT="$TH" VACUUM_DAYS=1 KEEP_DAYS=0 MAX_SIZE_MB=50 /usr/local/sbin/cleanup-logs.sh || true
  fi

  sleep "$INTERVAL"
done
EOF
  chmod +x /usr/local/bin/log-clean-guard.sh

  log "创建守护服务 log-clean-guard.service"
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
}

enable_all() {
  log "重载 systemd"
  systemctl daemon-reload

  log "启用并启动：log-clean.service / log-clean.timer / log-clean-guard.service"
  systemctl enable --now log-clean.service >/dev/null 2>&1 || true
  systemctl enable --now log-clean.timer >/dev/null 2>&1 || true
  systemctl enable --now log-clean-guard.service >/dev/null 2>&1 || true

  log "立即试跑一次清理"
  systemctl start log-clean.service || true

  log "状态检查："
  systemctl list-timers | grep -E 'log-clean\.timer' || true
  systemctl --no-pager --type=service | grep -E 'log-clean(-guard)?\.service' || true
}

main() {
  write_cleanup_script
  write_service
  write_timer
  write_guard
  enable_all
  log "部署完成 ✅  每日 ${RUN_HOUR}:${RUN_MIN} 将自动清理 /var/log（本地时区）。"
  log "如需调整参数：编辑 /etc/systemd/system/log-clean.service 的 Environment= 行后：systemctl daemon-reload && systemctl restart log-clean.timer"
}

main "$@"
