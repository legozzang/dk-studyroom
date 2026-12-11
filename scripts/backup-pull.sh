#!/usr/bin/env bash
# 오프사이트 사본(3-2-1의 "1", 14주차): DB VM의 최신 백업을 본인 PC로 가져와 sha256을 검증한다.
# DB VM은 cron으로 15분마다 로컬 백업을 만든다(terraform/infra/templates/db-cloud-init.yaml.tftpl).
# 로컬 백업은 DB와 같은 디스크에 있으므로 VM을 잃으면 함께 사라진다 → VM 소실에 대한 실제 RPO는 "마지막 pull 이후 시간"이다.
# --every로 주기 실행하면 VM 소실 RPO도 pull 주기 이내로 줄어든다(측정 기간 동안 PC에서 실행).
#
# 사용: scripts/backup-pull.sh <db_ip> [--now] [--every 분] [--keep 개수] [저장 디렉터리, 기본 ./backups]
#   예: scripts/backup-pull.sh <db_ip> --now                # 즉시 백업 1회 + 가져오기
#       scripts/backup-pull.sh <db_ip> --every 15 --keep 96 # 15분마다 가져오기, PC에는 최근 96개(1일) 보존
# 출처: 14주차 backup.sh(dku-infra-course/lab1)를 이 서비스 스키마에 맞게 고쳤다.
set -euo pipefail
DB_IP="${1:?사용: $0 <db_ip> [--now] [--every 분] [--keep N] [dir]}"; shift
NOW=0; EVERY=0; KEEP=0; DEST=./backups
while [ $# -gt 0 ]; do
  case "$1" in
    --now) NOW=1; shift ;;
    --every) EVERY="${2:?분}"; shift 2 ;;
    --keep) KEEP="${2:?개수}"; shift 2 ;;
    *) DEST="$1"; shift ;;
  esac
done
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519_final}"
SSH=(ssh -i "$SSH_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "ubuntu@$DB_IP")
mkdir -p "$DEST"

pull_once() {
  [ "$NOW" = 1 ] && "${SSH[@]}" 'sudo /usr/local/bin/studyroom-backup.sh'
  local latest base
  latest=$("${SSH[@]}" 'ls -1t /var/backups/studyroom/studyroom-*.sql.gz | head -1')
  base=$(basename "$latest")
  if [ -f "$DEST/$base" ]; then echo "$(date -u +%FT%TZ) 이미 있음: $base"; return 0; fi
  for ext in "" .sha256 .meta; do "${SSH[@]}" "sudo cat $latest$ext" > "$DEST/$base$ext"; done
  ( cd "$DEST" && sha256sum -c "$base.sha256" )
  echo "$(date -u +%FT%TZ) 가져옴: $base ($(tr '\n' ' ' < "$DEST/$base.meta"))"
  if [ "$KEEP" -gt 0 ]; then
    # 오래된 사본 정리(파일 3개 1세트 단위)
    find "$DEST" -maxdepth 1 -name 'studyroom-*.sql.gz' -printf '%T@ %p\n' | sort -rn | tail -n +$((KEEP + 1)) | cut -d' ' -f2- |
      while read -r f; do rm -f "$f" "$f.sha256" "$f.meta"; done
  fi
}

if [ "$EVERY" -gt 0 ]; then
  trap 'echo "중지"; exit 0' INT TERM
  while true; do pull_once || echo "$(date -u +%FT%TZ) 가져오기 실패(다음 주기에 재시도)"; NOW=0; sleep $((EVERY * 60)); done
else
  pull_once
fi
