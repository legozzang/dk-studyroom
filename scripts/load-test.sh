#!/usr/bin/env bash
# 부하 테스트 실행 + 같은 시각의 자원 사용률 기록(병목 분석 근거). 저장소 루트에서 실행한다.
#
# 사용: scripts/load-test.sh <smoke|peak|capacity> <base_url> [label]
#   예: scripts/load-test.sh peak http://<노드IP>:30080 cache-on
#       scripts/load-test.sh capacity http://<노드IP>:30080 cache-on
#       (개선 전후 비교: platform의 캐시 설정만 바꿔 같은 프로필을 label만 달리해 다시 실행)
#
# 결과(tests/k6/out/, .gitignore 대상 → 확인 후 evidence/load/로 복사):
#   <profile>-<label>.md             구간별 목표·실측 RPS, p95·p99, 실패율, 캐시 히트율, SLO 판정, 중복 예약 확인
#   <profile>-<label>.json           k6 요약 원본
#   <profile>-<label>-resources.csv  10초 간격 자원 사용률(클러스터에 접근할 수 있을 때)
#
# 환경 변수(선택)
#   KUBECONFIG     기본 ~/.kube/studyroom.config. 접근이 안 되면 자원 기록 없이 k6만 실행한다(로컬 compose 등)
#   PROM_URL       Prometheus 주소(예: kubectl -n monitoring port-forward svc/<prometheus> 9090 후 http://localhost:9090)
#                  주면 DB VM CPU(job="db-node")도 기록한다
#   K6_BASE_URL    k6 컨테이너 안에서 쓸 주소(기본: base_url, localhost는 host.docker.internal로 바꾼다)
#   PEAK_RPS, PEAK_HOLD, STEPS, STEP_HOLD   tests/k6/load.js 참고
#   INTERVAL       자원 기록 간격(초, 기본 10)
set -euo pipefail

PROFILE="${1:?사용: $0 <smoke|peak|capacity> <base_url> [label]}"
BASE="${2:?사용: $0 <smoke|peak|capacity> <base_url> [label]}"
LABEL="${3:-run}"
case "$PROFILE" in smoke|peak|capacity) ;; *) echo "profile은 smoke|peak|capacity"; exit 2 ;; esac
case "$LABEL" in *[!A-Za-z0-9_-]*) echo "label은 영문·숫자·_·- 만"; exit 2 ;; esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/_docker.sh
. "$ROOT/scripts/_docker.sh"

K6_IMAGE="grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276"
OUT_DIR="$ROOT/tests/k6/out"
RES_CSV="$OUT_DIR/$PROFILE-$LABEL-resources.csv"
INTERVAL="${INTERVAL:-10}"
NS=studyroom
# _docker.sh가 MSYS_NO_PATHCONV=1을 켜서 Git Bash가 /c/... 경로를 바꿔 주지 않는다.
# 그대로 두면 Windows kubectl이 설정 파일을 못 찾아 localhost:8080으로 접속한다 → Windows 경로로 넘긴다.
KUBECONFIG="$(host_path "${KUBECONFIG:-$HOME/.kube/studyroom.config}")"
export KUBECONFIG
mkdir -p "$OUT_DIR"

K6_BASE="${K6_BASE_URL:-$BASE}"
K6_BASE="${K6_BASE/\/\/localhost/\/\/host.docker.internal}"
K6_BASE="${K6_BASE/\/\/127.0.0.1/\/\/host.docker.internal}"

# ---------- 자원 기록 ----------
# 열: utc, api 파드 수(Running), HPA 현재/목표, api CPU 합·최대(m), api 메모리 합(Mi), redis CPU(m),
#     노드 CPU 최대(%), DB VM CPU(%)
# api 파드 CPU 한도는 platform 변수 app_cpu_limit(기본 500m). 최대값이 한도에 붙으면 앱 CPU 병목,
# DB VM CPU가 높으면 DB 병목, 둘 다 여유인데 p95가 오르면 네트워크·진입점(NodePort) 쪽을 의심한다.
cpu_m() { # "123m" 또는 "1" → 밀리코어
  case "$1" in *m) echo "${1%m}" ;; *) awk -v c="$1" 'BEGIN{print c*1000}' ;; esac
}
mem_mi() { # "100Mi" "1Gi" "2000Ki" → Mi
  case "$1" in *Mi) echo "${1%Mi}" ;; *Gi) awk -v g="${1%Gi}" 'BEGIN{print g*1024}' ;; *Ki) awk -v k="${1%Ki}" 'BEGIN{printf "%d", k/1024}' ;; *) echo 0 ;; esac
}
db_cpu() {
  [ -n "${PROM_URL:-}" ] || { echo ""; return; }
  local q='100*(1-avg(rate(node_cpu_seconds_total{job="db-node",mode="idle"}[1m])))'
  curl -s --max-time 3 --get "$PROM_URL/api/v1/query" --data-urlencode "query=$q" 2>/dev/null \
    | python -I -c 'import json,sys
try:
    r = json.load(sys.stdin)["data"]["result"]
    print("%.1f" % float(r[0]["value"][1]) if r else "")
except Exception:
    print("")' 2>/dev/null || echo ""
}
observe() {
  echo "utc,api_pods,hpa_current,hpa_desired,api_cpu_m_sum,api_cpu_m_max,api_mem_mi_sum,redis_cpu_m,node_cpu_pct_max,db_cpu_pct" > "$RES_CSV"
  while true; do
    local utc pods hpa sum=0 max=0 mem=0 redis=0 node db
    utc=$(date -u +%FT%TZ)
    pods=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=studyroom-api --field-selector=status.phase=Running --no-headers 2>/dev/null | grep -c . || true)
    hpa=$(kubectl -n "$NS" get hpa studyroom-api -o jsonpath='{.status.currentReplicas},{.status.desiredReplicas}' 2>/dev/null || echo ",")
    while read -r _ c m; do
      [ -n "${c:-}" ] || continue
      c=$(cpu_m "$c"); m=$(mem_mi "$m")
      sum=$((sum + c)); mem=$((mem + m)); [ "$c" -gt "$max" ] && max=$c
    done < <(kubectl -n "$NS" top pods -l app.kubernetes.io/name=studyroom-api --no-headers 2>/dev/null || true)
    redis=$(kubectl -n "$NS" top pods -l app.kubernetes.io/name=studyroom-redis --no-headers 2>/dev/null | awk '{print $2}' | head -1 || true)
    redis=$(cpu_m "${redis:-0m}")
    node=$(kubectl top nodes --no-headers 2>/dev/null | awk '{gsub("%","",$3); if ($3+0>m) m=$3+0} END{print m+0}' || true)
    db=$(db_cpu)
    echo "$utc,$pods,$hpa,$sum,$max,$mem,$redis,$node,$db" >> "$RES_CSV"
    sleep "$INTERVAL"
  done
}

# ---------- 사전 점검 ----------
# Docker가 꺼져 있으면 k6 없이 자원 기록만 남고 "결과:" 안내가 출력돼 실패를 놓친다(재부팅 직후 실제로 겪음).
docker info >/dev/null 2>&1 || { echo "Docker 엔진에 연결할 수 없다 — Docker Desktop을 켠 뒤 다시 실행"; exit 3; }
if [ -n "${PROM_URL:-}" ] && ! curl -fsS -m 5 "$PROM_URL/-/ready" >/dev/null 2>&1; then
  echo "PROM_URL($PROM_URL)에 연결할 수 없다 — port-forward를 확인한다(DB VM CPU 열이 비게 된다)"; exit 3
fi
START_MARK="$(mktemp)"

OBS_PID=""
cleanup() { [ -n "$OBS_PID" ] && kill "$OBS_PID" 2>/dev/null || true; rm -f "$START_MARK"; }
trap cleanup EXIT INT TERM

if kubectl -n "$NS" get hpa studyroom-api >/dev/null 2>&1; then
  observe &
  OBS_PID=$!
  echo "자원 기록 시작: $RES_CSV (${INTERVAL}초 간격${PROM_URL:+, DB VM CPU 포함})"
  [ -n "${PROM_URL:-}" ] || echo "  (PROM_URL이 없어 DB VM CPU는 비워 둔다)"
else
  echo "클러스터에 접근할 수 없어 자원 기록 없이 실행한다(KUBECONFIG=$KUBECONFIG)"
fi

# ---------- k6 ----------
set +e
docker run --rm -i \
  -v "$(host_path "$ROOT/tests/k6"):/s" \
  -e BASE="$K6_BASE" -e PROFILE="$PROFILE" -e LABEL="$LABEL" -e OUT=/s/out \
  ${PEAK_RPS:+-e PEAK_RPS="$PEAK_RPS"} ${PEAK_HOLD:+-e PEAK_HOLD="$PEAK_HOLD"} \
  ${STEPS:+-e STEPS="$STEPS"} ${STEP_HOLD:+-e STEP_HOLD="$STEP_HOLD"} \
  "$K6_IMAGE" run -q /s/load.js
RC=$?
set -e

echo
if [ ! "$OUT_DIR/$PROFILE-$LABEL.md" -nt "$START_MARK" ]; then
  echo "이번 실행의 결과 파일이 만들어지지 않았다(k6가 끝까지 돌지 않음). 위 오류를 확인한다."
  [ "$RC" -ne 0 ] || RC=1
  exit "$RC"
fi
echo "결과: tests/k6/out/$PROFILE-$LABEL.md (.json)${OBS_PID:+, $PROFILE-$LABEL-resources.csv}"
echo "k6 종료 코드 $RC (99 = 임계값 미달, peak 프로필에서는 SLO 미충족 또는 부하 발생기 누락)"
exit "$RC"
