#!/usr/bin/env bash
# 제출 압축 파일 만들기: 시크릿 검사 → 커밋된 파일만 zip (과제 안내서 4장 "제외할 것" 자동 준수)
# 사용(저장소 루트): scripts/package.sh            → ../32222871_유지훈_최종과제.zip
#  - git archive는 커밋된 파일만 담으므로 .terraform/, *.tfstate, terraform.tfvars, 키, kubeconfig,
#    .github/modernize/.runtime(에디터 확장 파일) 같은 무시 대상이 자동으로 빠진다.
#  - gitleaks로 작업 폴더(dir)와 커밋 이력(git)을 모두 검사한다. 하나라도 걸리면 중단한다.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/_docker.sh
. "$ROOT/scripts/_docker.sh"
NAME="$(basename "$ROOT")"
cd "$ROOT"
[ -z "$(git status --porcelain)" ] || { echo "커밋되지 않은 변경이 있다. 먼저 커밋한다."; git status --short; exit 1; }
for f in docs/REPORT.md docs/REPORT.pdf; do git ls-files --error-unmatch "$f" >/dev/null 2>&1 || echo "경고: $f 가 커밋되어 있지 않다"; done

echo "== gitleaks: 커밋 이력"
docker run --rm -v "$(host_path "$ROOT"):/repo" "$GITLEAKS_IMAGE" git /repo --redact --no-banner
echo "== gitleaks: 제출될 파일(git archive 결과)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
git archive --format=tar HEAD | tar -x -C "$TMP"
docker run --rm -v "$(host_path "$TMP"):/src" "$GITLEAKS_IMAGE" dir /src --redact --no-banner

git archive --format=zip --prefix="$NAME/" -o "../$NAME.zip" HEAD
echo "생성: $(cd .. && pwd)/$NAME.zip ($(du -h "../$NAME.zip" | cut -f1))"
echo "확인: 아래 목록에 .terraform, tfstate, tfvars(예시 제외), 키 파일이 없어야 한다"
unzip -l "../$NAME.zip" | grep -E '\.terraform/|tfstate|terraform\.tfvars$|\.pem$|kubeconfig' || echo "  (없음)"
