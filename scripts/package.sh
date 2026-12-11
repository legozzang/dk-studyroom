#!/usr/bin/env bash
# 사용(저장소 루트): bash scripts/package.sh ../기말과제_제출자료
# 커밋된 코드와 지정한 폴더의 최종 보고서·증빙을 합쳐 검사한 뒤 ZIP으로 묶는다.
set -euo pipefail
if [ "$#" -gt 1 ]; then
  echo "사용: bash scripts/package.sh [제출자료 폴더]" >&2
  exit 2
fi
MATERIALS=""
if [ "$#" -eq 1 ]; then
  MATERIALS="$(cd -- "$1" && pwd -P)"
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/_docker.sh
. "$ROOT/scripts/_docker.sh"
NAME="$(basename "$ROOT")"
cd "$ROOT"
[ -z "$(git status --porcelain)" ] || { echo "커밋되지 않은 변경이 있다. 먼저 커밋한다."; git status --short; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
RELEASE="$TMP/$NAME"
mkdir -p "$RELEASE"
git archive --format=tar HEAD | tar -x -C "$RELEASE"
if [ -n "$MATERIALS" ]; then
  for file in docs/REPORT.md docs/REPORT.pdf; do
    if [ ! -s "$MATERIALS/$file" ]; then
      printf '제출자료 폴더에 필수 파일 누락: %s\n' "$file" >&2
      exit 1
    fi
  done
  if [ ! -d "$MATERIALS/evidence" ]; then
    echo '제출자료 폴더에 evidence/를 넣는다.' >&2
    exit 1
  fi
  if [ -n "$(find "$MATERIALS/docs" "$MATERIALS/evidence" -type l -print -quit)" ] ||
     [ -n "$(find "$RELEASE" -type l -print -quit)" ]; then
    echo '제출할 파일은 심볼릭 링크 대신 실제 파일로 준비한다.' >&2
    exit 1
  fi
  mkdir -p "$RELEASE/docs" "$RELEASE/evidence"
  cp -- "$MATERIALS/docs/REPORT.md" "$MATERIALS/docs/REPORT.pdf" "$RELEASE/docs/"
  if [ -d "$MATERIALS/docs/figures" ]; then
    cp -R -- "$MATERIALS/docs/figures" "$RELEASE/docs/"
  fi
  cp -R -- "$MATERIALS/evidence/." "$RELEASE/evidence/"
fi
for file in docs/REPORT.md docs/REPORT.pdf; do
  if [ ! -s "$RELEASE/$file" ]; then
    printf '제출 필수 파일 누락: %s\n' "$file" >&2
    exit 1
  fi
done
if [ ! -d "$RELEASE/evidence" ] || [ -z "$(find "$RELEASE/evidence" -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.webp' \) -size +0c -print -quit)" ]; then
  echo '제출 자료의 evidence/에 마스킹한 증빙 캡처를 넣는다.' >&2
  exit 1
fi

while IFS= read -r -d '' path; do
  relative="${path#"$RELEASE"/}"
  normalized="${relative,,}"
  if [ -L "$path" ]; then
    printf '제출 제외 경로(심볼릭 링크): %s\n' "$relative" >&2
    exit 1
  fi
  case "/$normalized" in
    */.terraform/*|*/node_modules/*|*/backups/*|*.tfstate|*.tfstate.*|*.tfvars|*.tfvars.json|*.tfplan|*/tfplan*|*.pem|*.key|*/id_*|*/kubeconfig*|*.kubeconfig|*/studyroom.config|*.sql.gz)
      printf '제출 제외 경로: %s\n' "$relative" >&2
      exit 1
      ;;
    */.env.example) ;;
    */.env|*/.env.*)
      printf '제출 제외 경로: %s\n' "$relative" >&2
      exit 1
      ;;
  esac
done < <(find "$RELEASE" \( -type f -o -type l \) -print0)

echo "== gitleaks: 커밋 이력"
docker run --rm -v "$(host_path "$ROOT"):/repo:ro" "$GITLEAKS_IMAGE" git /repo --redact --no-banner
echo "== gitleaks: 제출 파일"
docker run --rm -v "$(host_path "$RELEASE"):/src:ro" "$GITLEAKS_IMAGE" dir /src --redact --no-banner

(cd "$TMP" && python -I -m zipfile -c "$NAME.zip" "$NAME")
mv -- "$TMP/$NAME.zip" "../$NAME.zip"
echo "생성: $(cd .. && pwd)/$NAME.zip ($(du -h "../$NAME.zip" | cut -f1))"
