#!/usr/bin/env bash
# app/requirements.in → app/requirements.txt (전이 의존성 포함, sha256 해시 고정). 베이스 이미지와 같은 Python으로 계산한다.
# 사용(저장소 루트): scripts/lock-deps.sh   → 이후 이미지 재빌드, trivy image, tests/smoke 확인
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/_docker.sh
. "$ROOT/scripts/_docker.sh"
PY="python:3.12.16-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016"
docker run --rm -v "$(host_path "$ROOT/app"):/app" -w /app "$PY" sh -c \
  'pip install -q pip-tools==7.5.2 && pip-compile --quiet --generate-hashes --strip-extras --allow-unsafe --no-header -o requirements.txt requirements.in'
grep -E '^[a-zA-Z]' "$ROOT/app/requirements.txt"
