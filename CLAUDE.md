# AI 작업 지침 (dk-studyroom 기말과제)

AI 에이전트(Claude Code 등)는 이 저장소에서 아래 규칙 안에서만 작업한다. 과제 안내서 5장 "AI 활용"의 권장(사전 설계·지침·통과 조건)을 따른다.

## 서비스와 우선순위
- 서비스: dk-studyroom — 학내 스터디룸 예약 (타깃: 재학생 약 3,000명, 학과 사무실 관리자)
- 1순위 비용 효율, 2순위 가용성. 성능은 SLO를 지키는 선에서만 추구한다.
- 요구사항 수치는 로컬 참고자료 `../기말과제_참고자료/docs/REPORT.md` 1장에서 확인한다. 검증 목표와 절차는 `README.md`와 `scenarios/`에도 기록한다. 측정을 마친 뒤 최종 보고서를 작성한다.

## 구조
- `app/` FastAPI 앱 (Python 3.12). `/healthz`(liveness), `/readyz`(초기화·DB 확인, `DEGRADED_MODE`면 DB 장애에도 Ready), `/metrics`(Prometheus). 의존성은 `requirements.in` → `scripts/lock-deps.sh` → 해시 고정 `requirements.txt`
- `terraform/infra` Solid Cloud(CloudStack) — CKS 클러스터 + DB VM. provider `cloudstack/cloudstack ~> 0.5.0` 고정
- `terraform/platform` 클러스터 안의 자원 — kubernetes, helm provider. infra의 output을 terraform_remote_state로 읽는다
- `terraform/policy` Conftest(OPA) 정책: `studyroom.rego`(HCL, package main), `plan/plan.rego`(plan JSON, package plan), `testdata/`(위반 시험용 — 정적 분석 대상에서 제외)
- `tests/smoke` 기능 점검·DB 장애 비교, `tests/prometheus` 알림 규칙 단위 시험, `tests/k6` 부하 시험
- `scenarios/` 시나리오 기록(S1, S1b, S5, S6). 새 측정 출력은 로컬 `evidence/`에 기록하고 IP·키를 가린다. 기존 증빙은 `../기말과제_참고자료/evidence/`에 있다.
- `scripts/` 백업·복원·측정 스크립트 (본인 PC에서 실행)

## 반드시 지킬 것
1. 시크릿 금지: terraform.tfvars, *.tfstate, kubeconfig, .env, API 키, 비밀번호를 읽거나 출력하거나 커밋하지 않는다. 예시는 `*.example`에만 둔다.
2. 사람이 확인: `terraform apply`/`destroy`, `kubectl delete`, `helm uninstall`은 AI가 실행하지 않는다. 사람이 plan을 읽고 실행한다.
3. 통과 조건(CI `.github/workflows/iac-check.yml`과 같다)
   - Terraform 변경: `terraform fmt -check -recursive`, `terraform validate`(infra, platform), Checkov, `trivy config`, `conftest test`(HCL + bad.tf 자체 시험 + plan fixture). apply 전에는 `scripts/policy-plan.sh <infra|platform>`
   - 앱 변경: 로컬 `docker compose up` 후 `python -I tests/smoke/smoke_test.py` 18/18, 이미지 `trivy image`(docker save 파일)에서 수정판 있는 HIGH·CRITICAL 0건
   - 관측 규칙 변경: `promtool check rules`·`test rules`(`tests/prometheus/rules_test.yaml`)
   - 스크립트 변경: shellcheck `-x -S warning`
   - 측정값은 지어내지 않는다. 측정 전 칸은 `[측정 필요]`로 둔다.
4. 한도: 이 프로젝트가 쓸 수 있는 자원은 **10 vCPU, 20 GiB RAM, 인스턴스 16대, 주 저장소 180 GiB**다(2026-12-11 Solid Cloud 대시보드 기준).
   - 산정: 현재 사용분(Medium 2 vCPU/4 GiB × 3대 = 컨트롤 1 + 워커 1 + DB 1 → 6 vCPU, 12 GiB, 인스턴스 3, 루트 디스크 60 GiB) + 계정 잔여(4 vCPU, 8 GiB, 인스턴스 13, 주 저장소 120 GiB).
   - 계정 전체 한도(24 vCPU/48 GiB)의 나머지는 다른 실습 자원(W11 클러스터 등)이 쓰고 있으므로 설계에 넣지 않는다.
   - 실질 제약은 vCPU다: Medium VM을 2대까지만 더 만들 수 있다. 오토스케일링으로 워커가 2대가 되면(+2 vCPU, 4 GiB) 남는 여유는 2 vCPU·4 GiB(Medium 1대분)뿐이다.
5. 0.0.0.0/0 인바운드 금지(SSH, DB). 컨테이너는 non-root, 리소스 requests/limits 필수.
6. AI가 틀린 사례와 검증 방법은 `ai-log.md`에 바로 기록한다.
7. 이미지·도구는 항상 버전 태그를 명시한다(사용자 지침). `:latest`와 태그 생략 금지 — 배포 이미지, 로컬 측정 도구(`docker run`), CI 러너(`runs-on`) 모두 해당. 서드파티 배포 이미지는 가능하면 다이제스트까지 고정한다.
8. 오픈소스를 추가하면 `THIRD_PARTY.md`에 이름·버전·라이선스·출처를 적는다.
