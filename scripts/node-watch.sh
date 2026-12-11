#!/usr/bin/env bash
# 노드 수·HPA 상태를 주기적으로 기록한다(S6 비용: 실제 워커-시간 산출, S1: 노드 장애·복구 시각).
# 사용: scripts/node-watch.sh <out.csv> [간격초, 기본 60]   (KUBECONFIG=~/.kube/studyroom.config)
# 출력 CSV: utc,kst,ready_workers,total_workers,pending_pods,hpa_min,hpa_current
# 워커-시간 = Σ(ready_workers × 간격) / 3600  →  scripts/cost-report.py 가 계산한다.
set -uo pipefail
OUT="${1:?사용: $0 <out.csv> [interval]}"; IV="${2:-60}"
NS=studyroom
mkdir -p "$(dirname "$OUT")"
[ -f "$OUT" ] || echo "utc,kst,ready_workers,total_workers,pending_pods,hpa_min,hpa_current" > "$OUT"
trap 'echo "중지: $OUT"; exit 0' INT TERM
while true; do
  UTC=$(date -u +%FT%TZ); KST=$(TZ=KST-9 date +%F' '%T)
  # 컨트롤 플레인 레이블이 없는 노드 = 워커
  W=$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' --no-headers 2>/dev/null)
  TOTAL=$(printf '%s\n' "$W" | grep -c . || true)
  READY=$(printf '%s\n' "$W" | awk '$2=="Ready"' | grep -c . || true)
  PEND=$(kubectl -n "$NS" get pods --field-selector=status.phase=Pending --no-headers 2>/dev/null | grep -c . || true)
  HPA=$(kubectl -n "$NS" get hpa studyroom-api -o jsonpath='{.spec.minReplicas},{.status.currentReplicas}' 2>/dev/null || echo ",")
  echo "$UTC,$KST,$READY,$TOTAL,$PEND,$HPA" | tee -a "$OUT"
  sleep "$IV"
done
