# 공통: Git Bash(Windows)에서도 docker 볼륨 경로가 깨지지 않게 한다. 다른 스크립트가 source 한다.
# shellcheck shell=bash
host_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi
}
export MSYS_NO_PATHCONV=1
CONFTEST_IMAGE="openpolicyagent/conftest:v0.56.0@sha256:9204b38318a7b4be4e49403d81a6c53ed81a99d0c3dd770a216a65edb9a412c7"
GITLEAKS_IMAGE="zricethezav/gitleaks:v8.21.2@sha256:0e99e8821643ea5b235718642b93bb32486af9c8162c8b8731f7cbdc951a7f46"
export CONFTEST_IMAGE GITLEAKS_IMAGE
