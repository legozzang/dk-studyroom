#!/usr/bin/env bash
# 장애 대응 타임라인 기록(14주차 mark.sh 방식): 단계와 메모를 UTC 시각과 함께 CSV에 추가한다.
# 사용: scripts/mark.sh <timeline.csv> <단계> [메모]
#   단계 예: inject(장애 주입) detect(감지) declare(선언) mitigate(완화) recover(복구) verify(확인)
# 예: scripts/mark.sh scenarios/evidence/s1-timeline.csv inject "worker-2 VM 정지(콘솔)"
set -euo pipefail
OUT="${1:?사용: $0 <timeline.csv> <단계> [메모]}"; STAGE="${2:?단계를 적는다}"; NOTE="${3:-}"
mkdir -p "$(dirname "$OUT")"
[ -f "$OUT" ] || echo "utc,kst,stage,note" > "$OUT"
UTC="$(date -u +%FT%TZ)"; KST="$(TZ=KST-9 date +%F' '%T)"  # POSIX TZ: tzdata 없는 Git Bash에서도 동작
printf '%s,%s,%s,"%s"\n' "$UTC" "$KST" "$STAGE" "${NOTE//\"/\'}" | tee -a "$OUT"
