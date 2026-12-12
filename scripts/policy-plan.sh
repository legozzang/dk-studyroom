#!/usr/bin/env bash
# plan → 정책 검사 → (통과하면) 사람이 apply. 과제 안내서 2장 "직접 정한 규칙으로 plan 결과를 검사".
# 사용(저장소 루트, VPN): scripts/policy-plan.sh infra|platform [terraform plan 추가 인자...]
#   예: 캐시 끔 기준선 측정 → scripts/policy-plan.sh platform -var enable_redis=false (tfvars는 그대로 두고 일시 변경)
#   1) terraform plan -out terraform/<단계>/tfplan   (tfplan은 .gitignore 대상)
#   2) terraform show -json → 저장소 밖 임시 파일(plan JSON에는 sensitive 값이 평문으로 들어 있다) → 검사 후 삭제
#   3) conftest --namespace plan (terraform/policy/plan/plan.rego). 결과는 evidence/policy/에 남는다(값이 아닌 규칙 메시지만)
#   4) 통과하면 안내만 출력한다. apply는 사람이 plan 출력을 읽고 직접 실행한다(CLAUDE.md 2번).
set -euo pipefail
STAGE="${1:?사용: $0 infra|platform [plan 인자...]}"
shift
case "$STAGE" in infra|platform) ;; *) echo "infra 또는 platform"; exit 2;; esac
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/_docker.sh
. "$ROOT/scripts/_docker.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
OUT="$ROOT/evidence/policy"; mkdir -p "$OUT"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"

# Git Bash의 경로를 Windows Terraform 실행 파일에 넘기지 않는다.
(
  cd "$ROOT/terraform/$STAGE"
  terraform plan -input=false -out=tfplan "$@"
  terraform show -json tfplan > "$TMP/plan.json"
)

set +e
docker run --rm -v "$(host_path "$TMP"):/in:ro" -v "$(host_path "$ROOT/terraform/policy"):/policy:ro" \
  "$CONFTEST_IMAGE" test --no-color --namespace plan -p /policy/plan /in/plan.json | tee "$OUT/plan-$STAGE-$STAMP.txt"
RC=${PIPESTATUS[0]}
set -e
if [ "$RC" -ne 0 ]; then
  echo "정책 위반: apply하지 않는다. 결과 $OUT/plan-$STAGE-$STAMP.txt"; rm -f "$ROOT/terraform/$STAGE/tfplan"; exit "$RC"
fi
echo "정책 통과. plan 출력을 읽고 직접 실행: terraform -chdir=terraform/$STAGE apply tfplan"
