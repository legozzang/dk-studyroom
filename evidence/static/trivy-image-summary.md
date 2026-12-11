# 앱 이미지 취약점 검사 전후 (S5 긴급 취약점 대응)

- 도구: Trivy 0.58.1 (`aquasec/trivy:0.58.1@sha256:ab70a022…`), `trivy image --input <docker save tar> --severity HIGH,CRITICAL --scanners vuln`
  (10주차 권고대로 Docker 소켓을 마운트하지 않고 저장한 이미지 파일을 검사)
- 측정일: 2026-12-11 (UTC), 베이스 `python:3.12.16-slim@sha256:5b5fe805…` (Debian 13.8)
- 원문: `trivy-image-app-1.1.0.txt`(전), `trivy-image-app-1.1.0-after.txt`(후)

| 구분 | 전 (FastAPI 0.115.6, starlette 0.41.3, OS 패치 미적용) | 후 (FastAPI 0.167.0, starlette 1.10.0, apt upgrade, 해시 고정) |
|---|---|---|
| OS 패키지 HIGH/CRITICAL | 56 (수정판 있음 9) | 47 (수정판 있음 0) |
| Python 패키지 HIGH/CRITICAL | 3 (수정판 있음 3) | 0 |
| **합계 / 조치 가능** | **59 / 12** | **47 / 0** |
| CRITICAL | 0 | 0 |

조치한 12건
- starlette CVE-2025-62727(Range 헤더 DoS), CVE-2026-48818(StaticFiles UNC 경로 SSRF), CVE-2026-54283(form 파싱 한도 무시 DoS)
  → FastAPI 0.167.0으로 올려 starlette 1.10.0. 영향 평가: 이 앱은 FileResponse·StaticFiles·form 파싱을 쓰지 않아 실제 악용 경로는 낮았지만,
  수정판이 있는 HIGH는 사유 없이 남기지 않는다는 기준으로 조치했다.
- libc6/libc-bin CVE-2026-136270, libssl3t64/openssl/openssl-provider-legacy CVE-2026-107494·CVE-2026-124709, libzstd1 CVE-2026-124851
  → Dockerfile에 `apt-get -y upgrade` 추가(베이스 이미지 배포 이후 나온 Debian 보안 수정판 반영)

남긴 47건(수용, 사유)
- 모두 Debian 보안팀이 아직 수정판을 내지 않은 항목(status `affected` 46, `fix_deferred` 1): util-linux(mount, nsenter), login, ncurses, perl-base, sqlite 등.
- 컨테이너 안에서 쓰이지 않는 관리 도구이고, 파드는 non-root(UID 10001)·readOnlyRootFilesystem·capabilities drop ALL·권한 상승 금지로 실행되므로
  mount·nsenter 계열 취약점의 전제(특권)가 없다. 수정판이 나오면 CI의 trivy image 단계(조치 가능한 CRITICAL에서 실패)와 재빌드로 반영한다.

재검증: 업그레이드 후 `tests/smoke/smoke_test.py` 18/18, `tests/smoke/degrade_test.py` 결과 동일(evidence/local).
