#!/usr/bin/env bash
#
# 운영 상태 점검. cron 으로 하루 한 번 돈다 (README "상태 점검" 참고).
#
# 왜 만들었나: 2026-12-19 에 두 가지가 한꺼번에 드러났다. TLS 인증서가 갱신됐는데도
# 바깥에는 옛것이 서빙되어 만료 9일 전이었고(KAN-108), Lightsail 자동 스냅샷은 한
# 번도 찍힌 적이 없었다. 둘 다 어려운 문제가 아니었다 — **아무도 안 봐서** 몰랐다.
# 터지기 전까지 신호가 없는 것이 문제였지, 신호를 놓친 것이 아니었다.
#
# 그래서 이 스크립트는 "지금 괜찮은가" 가 아니라 "조용히 썩고 있는 것이 있는가" 를
# 본다. 특히 인증서는 **서빙 중인 것**과 **디스크에 있는 것**을 따로 읽어 대조한다.
# 파일만 보면 KAN-108 을 또 놓친다 — 그때도 파일은 새것이었다.
#
# 종료 코드: 0 정상, 1 경고, 2 심각. 알림 경로가 붙기 전까지는 이 값과 로그가 전부다.
set -uo pipefail
cd "$(dirname "$0")"

DOMAIN="${DOMAIN:-lab-calendar.cloud}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/mysql-backups}"
STATE_DIR="${STATE_DIR:-$HOME/health-checks}"
MOTD_FILE="${MOTD_FILE:-/etc/motd.d/50-lab-calendar}"

# 임계값. 인증서는 certbot 이 만료 30일 전에 갱신하므로, 25일 밑으로 내려왔다는 것은
# 갱신이 실패했거나 갱신본이 서빙에 반영되지 않았다는 뜻이다 — 둘 다 사람이 봐야 한다.
CERT_WARN_DAYS=25
CERT_CRIT_DAYS=10
# 백업은 매일 04:00 이다. 30시간이면 한 번 걸렀다는 뜻이고, 50시간이면 이틀째다.
BACKUP_WARN_HOURS=30
BACKUP_CRIT_HOURS=50
DISK_WARN_PCT=70
DISK_CRIT_PCT=85

mkdir -p "$STATE_DIR"

worst=0
lines=()

note() { # 수준 메시지
  local level="$1" msg="$2"
  case "$level" in
    CRIT) [[ $worst -lt 2 ]] && worst=2 ;;
    WARN) [[ $worst -lt 1 ]] && worst=1 ;;
  esac
  lines+=("$(printf '%-4s %s' "$level" "$msg")")
}

days_until() { # ISO 비슷한 openssl 날짜 → 남은 일수
  local end_epoch now_epoch
  end_epoch="$(date -d "$1" +%s 2>/dev/null)" || return 1
  now_epoch="$(date +%s)"
  echo $(( (end_epoch - now_epoch) / 86400 ))
}

# ── 1. 바깥에서 보이는 인증서 ────────────────────────────────────────────────
# 사용자가 실제로 받는 것. 여기가 진실이다.
served_end=""
if served_end="$(echo | timeout 20 openssl s_client -servername "$DOMAIN" -connect "$DOMAIN:443" 2>/dev/null \
    | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)" && [[ -n "$served_end" ]]; then
  if served_days="$(days_until "$served_end")"; then
    if   [[ $served_days -lt $CERT_CRIT_DAYS ]]; then note CRIT "인증서 만료까지 ${served_days}일 — 서빙 중인 것 기준"
    elif [[ $served_days -lt $CERT_WARN_DAYS ]]; then note WARN "인증서 만료까지 ${served_days}일 — 갱신이 반영되지 않았을 수 있다"
    else note OK "인증서 ${served_days}일 남음 (${served_end})"
    fi
  else
    note WARN "인증서 만료일을 해석하지 못했다: $served_end"
  fi
else
  note CRIT "서빙 중인 인증서를 읽지 못했다 — HTTPS 가 안 떠 있을 수 있다"
fi

# ── 2. 디스크의 인증서와 대조 ────────────────────────────────────────────────
# KAN-108 이 정확히 이 틈이었다. 파일은 갱신됐는데 nginx 가 기동 때 읽은 옛것을 계속
# 들고 있었다. 둘이 다르면 reload 가 안 걸린 것이다 — 파일만 보면 영영 모른다.
disk_end="$(docker compose exec -T certbot \
  openssl x509 -noout -enddate -in "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" 2>/dev/null \
  | cut -d= -f2)"
if [[ -z "$disk_end" ]]; then
  note WARN "디스크의 인증서를 읽지 못했다 (certbot 컨테이너 확인 필요)"
elif [[ -z "$served_end" ]]; then
  : # 서빙 쪽을 못 읽었으면 대조는 의미가 없다. 위에서 이미 CRIT.
elif [[ "$disk_end" != "$served_end" ]]; then
  note CRIT "서빙 중인 인증서가 디스크의 것과 다르다 — nginx reload 가 안 걸렸다 (KAN-108 재발)
       서빙: $served_end
       디스크: $disk_end
       조치: docker compose exec nginx nginx -s reload"
else
  note OK "서빙 중인 인증서가 디스크의 것과 일치"
fi

# ── 3. 백업 ──────────────────────────────────────────────────────────────────
latest="$(ls -t "$BACKUP_DIR"/lab_calendar-*.sql.gz 2>/dev/null | head -1)"
if [[ -z "$latest" ]]; then
  note CRIT "백업 파일이 하나도 없다 ($BACKUP_DIR)"
else
  age_h=$(( ( $(date +%s) - $(stat -c %Y "$latest") ) / 3600 ))
  size_b="$(stat -c %s "$latest")"
  size_h="$(numfmt --to=iec "$size_b" 2>/dev/null || echo "${size_b}B")"

  if   [[ $age_h -gt $BACKUP_CRIT_HOURS ]]; then note CRIT "최신 백업이 ${age_h}시간 전 — 이틀 넘게 안 돌았다"
  elif [[ $age_h -gt $BACKUP_WARN_HOURS ]]; then note WARN "최신 백업이 ${age_h}시간 전 — 한 번 걸렀다"
  else note OK "백업 ${age_h}시간 전, ${size_h} ($(basename "$latest"))"
  fi

  # 크기가 갑자기 줄면 덤프가 중간에 끊겼다는 신호다. 파일이 생겼다는 것만으로는
  # 백업이 됐다고 할 수 없다 — 오늘 받아 보니 2.2MB 였고, 빈 덤프도 gzip 은 된다.
  prev="$(ls -t "$BACKUP_DIR"/lab_calendar-*.sql.gz 2>/dev/null | sed -n 2p)"
  if [[ -n "$prev" ]]; then
    prev_b="$(stat -c %s "$prev")"
    if [[ $prev_b -gt 0 && $(( size_b * 2 )) -lt $prev_b ]]; then
      note WARN "최신 백업이 직전($(numfmt --to=iec "$prev_b" 2>/dev/null || echo "$prev_b"))의 절반 미만 — 덤프가 끊겼을 수 있다"
    fi
  fi

  # gzip 무결성. 복구할 수 없는 백업은 백업이 아니다.
  if ! gzip -t "$latest" 2>/dev/null; then
    note CRIT "최신 백업이 깨졌다 (gzip -t 실패): $(basename "$latest")"
  fi
fi

# ── 4. 디스크 ────────────────────────────────────────────────────────────────
disk_pct="$(df --output=pcent / | tail -1 | tr -dc '0-9')"
if   [[ $disk_pct -gt $DISK_CRIT_PCT ]]; then note CRIT "디스크 ${disk_pct}% 사용 — DB 가 먼저 쓰기를 멈춘다"
elif [[ $disk_pct -gt $DISK_WARN_PCT ]]; then note WARN "디스크 ${disk_pct}% 사용"
else note OK "디스크 ${disk_pct}% 사용"
fi

# ── 5. 컨테이너 ──────────────────────────────────────────────────────────────
for name in mysql backend nginx certbot; do
  cid="$(docker compose ps -q "$name" 2>/dev/null)"
  if [[ -z "$cid" ]]; then
    note CRIT "$name 컨테이너가 없다"
    continue
  fi
  state="$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null)"
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "$cid" 2>/dev/null)"
  if [[ "$state" != "running" ]]; then
    note CRIT "$name 이 running 이 아니다 ($state)"
  elif [[ "$health" != "-" && "$health" != "healthy" ]]; then
    note CRIT "$name 헬스체크가 $health"
  elif [[ "$health" == "-" ]]; then
    note OK "$name $state (헬스체크 없음)"
  else
    note OK "$name $state/$health"
  fi
done

# ── 보고 ─────────────────────────────────────────────────────────────────────
case $worst in
  0) verdict="정상" ;;
  1) verdict="경고" ;;
  2) verdict="심각" ;;
esac
stamp="$(date '+%Y-%m-%d %H:%M:%S %Z')"

report="[$stamp] $verdict
$(printf '%s\n' "${lines[@]}")"

echo "$report"

# 로그인할 때 눈에 띄게 둔다. 알림 경로가 아직 없으므로, 사람이 들어오는 길목에
# 붙여 두는 것이 지금으로서는 가장 확실하다.
printf '%s\n' "$report" > "$STATE_DIR/status.txt"
if [[ -w "$(dirname "$MOTD_FILE")" ]] || sudo -n true 2>/dev/null; then
  printf '%s\n\n' "$report" | sudo -n tee "$MOTD_FILE" >/dev/null 2>&1 || true
fi

# ── 알림 ─────────────────────────────────────────────────────────────────────
# 경로가 정해지면 ALERT_WEBHOOK_URL 만 넣으면 된다. 정상일 때는 보내지 않는다 —
# 매일 "정상" 이 오면 사람은 곧 읽지 않게 되고, 그러면 안 보는 것과 같아진다.
if [[ $worst -gt 0 && -n "${ALERT_WEBHOOK_URL:-}" ]]; then
  payload="$(printf '%s' "$report" | jq -Rs '{text: .}')"
  curl -fsS -m 15 -X POST -H 'Content-Type: application/json' \
    --data-binary "$payload" "$ALERT_WEBHOOK_URL" >/dev/null 2>&1 \
    || echo "경고: 알림 전송에 실패했다" >&2
fi

exit $worst
