#!/usr/bin/env bash
# 새 DB VM에 백업을 복원하고 행 수를 검증한다. RTO 측정용으로 시작·끝 시각(UTC)을 출력한다.
# 사용: scripts/restore.sh <새 db_ip> <backups/studyroom-*.sql.gz>
set -euo pipefail
DB_IP="${1:?사용: $0 <db_ip> <file.sql.gz>}"
FILE="${2:?사용: $0 <db_ip> <file.sql.gz>}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519_final}"
SSH=(ssh -i "$SSH_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 "ubuntu@$DB_IP")
echo "restore_start_utc=$(date -u +%FT%TZ)"

( cd "$(dirname "$FILE")" && sha256sum -c "$(basename "$FILE").sha256" )
EXPECT=$(grep '^rows=' "$FILE.meta" | cut -d= -f2)

ssh-keygen -R "$DB_IP" >/dev/null 2>&1 || true
for i in $(seq 1 60); do "${SSH[@]}" true 2>/dev/null && break; [ "$i" = 60 ] && { echo "SSH 실패"; exit 1; }; sleep 5; done
"${SSH[@]}" 'cloud-init status --wait >/dev/null 2>&1 || true'
"${SSH[@]}" 'sudo mysql' < <(gunzip -c "$FILE")
ROWS=$("${SSH[@]}" "sudo mysql -N -e 'SELECT COUNT(*) FROM studyroom.reservations'")
echo "rows: expected=$EXPECT restored=$ROWS"
[ "$ROWS" = "$EXPECT" ] || { echo "행 수 불일치"; exit 1; }
echo "restore_end_utc=$(date -u +%FT%TZ)  (앱 /readyz 200 확인 시각을 T1로 기록)"
