#!/usr/bin/env bash
# 장애 주입 중 1초마다 서비스 상태를 기록한다(클라이언트 측 SLI, 페일오버 시간·다운타임 측정용).
# 진입점이 노드 IP이므로 장애 노드와 살아 있는 노드를 함께 재야 "진입점 장애"와 "파드 페일오버"를 구분할 수 있다.
# 사용: scripts/probe.sh <out.csv> <base_url> [base_url2 ...]
#   예: scripts/probe.sh evidence/s1/probe.csv http://<컨트롤IP>:30080 http://<워커1IP>:30080 http://<워커2IP>:30080
# PROBE_PATH를 설정하면 대상 HTTP 경로를 바꿀 수 있다(기본 /api/info).
# 출력 CSV: utc,target,http_code,latency_s,pod   (target은 1,2,3… 순번이라 IP가 기록되지 않는다)
# 요약: scripts/probe-summary.py <out.csv>
set -uo pipefail
OUT="${1:?사용: $0 <out.csv> <base_url> [base_url2 ...]}"; shift
[ $# -ge 1 ] || { echo "base_url이 하나 이상 필요하다"; exit 2; }
PROBE_PATH="${PROBE_PATH:-/api/info}"
case "$PROBE_PATH" in /*) ;; *) echo 'PROBE_PATH는 /로 시작해야 한다.' >&2; exit 2 ;; esac
mkdir -p "$(dirname "$OUT")"
echo "utc,target,http_code,latency_s,pod" > "$OUT"
trap 'echo "중지: $OUT"; exit 0' INT TERM

sample() {
  local url="$1" target="$2" utc result code latency pod
  utc=$(date -u +%FT%TZ)
  result=$(curl -s -m 2 -w '\n%{http_code} %{time_total}' -- "${url%/}$PROBE_PATH" 2>/dev/null)
  read -r code latency <<< "${result##*$'\n'}"
  pod=$(printf '%s' "$result" | sed -nE 's/.*"pod":"([^"]*)".*/\1/p')
  printf '%s,%s,%s,%s,%s\n' "$utc" "$target" "${code:-000}" "${latency:-2}" "${pod:-none}" | tee -a "$OUT"
}

while true; do
  i=0
  for URL in "$@"; do
    i=$((i + 1))
    sample "$URL" "$i" &
  done
  wait
  sleep 1
done
