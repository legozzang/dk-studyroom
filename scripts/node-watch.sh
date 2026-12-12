#!/usr/bin/env bash
# 노드 수·HPA 상태를 주기적으로 기록한다(S6 비용: 실제 워커-시간 산출, S1: 노드 장애·복구 시각).
# 사용: scripts/node-watch.sh <out.csv> [간격초, 기본 60]   (KUBECONFIG=~/.kube/studyroom.config)
# 출력 CSV: utc,kst,ready_workers,total_workers,pending_pods,hpa_min,hpa_current
# 워커-시간은 등록된 total_workers로 추정한다. 실제 VM 생성·삭제 시각은 CloudStack에서 교차 확인한다.
set -uo pipefail
OUT="${1:?사용: $0 <out.csv> [interval]}"; IV="${2:-60}"
NS=studyroom
mkdir -p "$(dirname "$OUT")"
[ -f "$OUT" ] || echo "utc,kst,ready_workers,total_workers,pending_pods,hpa_min,hpa_current" > "$OUT"
trap 'echo "중지: $OUT"; exit 0' INT TERM
while true; do
  UTC=$(date -u +%FT%TZ); KST=$(TZ=KST-9 date +%F' '%T)
  # 컨트롤 플레인 레이블이 없는 노드 = 워커
  READY=""; TOTAL=""
  if W=$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' --request-timeout=5s --no-headers 2>/dev/null); then
    TOTAL=$(printf '%s\n' "$W" | grep -c . || true)
    READY=$(printf '%s\n' "$W" | awk -F '[[:space:],]+' '$2=="Ready" {n++} END{print n+0}')
  fi
  PEND=$(kubectl -n "$NS" get pods --field-selector=status.phase=Pending --no-headers 2>/dev/null | grep -c . || true)
  HPA=$(kubectl -n "$NS" get hpa studyroom-api -o jsonpath='{.spec.minReplicas},{.status.currentReplicas}' 2>/dev/null || echo ",")
  echo "$UTC,$KST,$READY,$TOTAL,$PEND,$HPA" | tee -a "$OUT"
  sleep "$IV"
done
