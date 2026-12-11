#!/usr/bin/env bash
# 백업·복원 시험의 RPO·RTO를 계산한다(14주차 Part B6와 같은 정의).
#   RPO = 사고 시각(T0) - 마지막 백업 시각(.meta의 backup_utc)   → 잃은 데이터의 시간 범위
#   RTO = 서비스 정상화 시각(T1: 앱 /readyz 200·예약 성공) - T0  → 쓰지 못한 시간
# 사용: scripts/rpo-rto.sh <backups/studyroom-*.sql.gz.meta> <T0 UTC ISO> <T1 UTC ISO> [사고 직전 행 수]
#   예: scripts/rpo-rto.sh backups/studyroom-20261215T051500Z.sql.gz.meta 2026-12-15T05:21:40Z 2026-12-15T05:29:02Z 12
set -euo pipefail
META="${1:?meta 파일}"; T0="${2:?T0}"; T1="${3:?T1}"; BEFORE="${4:-}"
B=$(grep '^backup_utc=' "$META" | cut -d= -f2)   # 20261215T051500Z
ROWS=$(grep '^rows=' "$META" | cut -d= -f2)
BISO="${B:0:4}-${B:4:2}-${B:6:2}T${B:9:2}:${B:11:2}:${B:13:2}Z"
s() { date -u -d "$1" +%s; }
RPO=$(( $(s "$T0") - $(s "$BISO") )); RTO=$(( $(s "$T1") - $(s "$T0") ))
fmt() { printf '%d분 %02d초' $(( $1 / 60 )) $(( $1 % 60 )); }
echo "마지막 백업: $BISO (행 $ROWS)"
echo "사고(T0):   $T0"
echo "복구(T1):   $T1"
echo "RPO = $(fmt "$RPO")  (목표 15분)"
echo "RTO = $(fmt "$RTO")"
if [ -n "$BEFORE" ]; then echo "잃은 행 수 = $(( BEFORE - ROWS )) (사고 직전 $BEFORE - 백업 $ROWS)"; fi
