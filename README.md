# dk-studyroom — 학내 스터디룸 예약 서비스 인프라

인프라 설계 및 구축 2026-2 최종 과제 · 32222871 유지훈

- 우선순위: **1순위 비용 효율 / 2순위 가용성**
- 환경: Solid Cloud(Apache CloudStack) · CKS 쿠버네티스 1.32 · Terraform
- 리포트: [`docs/REPORT.md`](docs/REPORT.md) / `docs/REPORT.pdf`
- GitHub: `[공개 저장소 주소 기입 — 공개 전 scripts/package.sh의 gitleaks 결과 확인]`
- 시연 영상: `[링크 기입(선택)]`

## 구성
```
[재학생 브라우저] --VPN--> NodePort :30080 (모든 노드에서 수신, kube-proxy 분산)
                              │
           studyroom-api 파드 × 2~6 (HPA CPU 60%, 노드별 분산, PDB, 무중단 롤링)
                 │  NetworkPolicy 기본 차단: Redis 6379, DB 3306(/32), DNS만
        ┌────────┴─────────┐
   Redis(캐시 30초 + stale 사본 1시간)     DB VM: MariaDB 10.11 (클러스터 밖, ufw, 15분 백업, node_exporter)
                                                └─ scripts/backup-pull.sh → PC 오프사이트 사본
노드 수: CKS 오토스케일링 워커 1~2 — 06:30 노드 예약 파드로 2대 확보, 07:00 HPA 최소 2, 01:00 최소 1·예약 해제 → 야간 워커 1대
관측: kube-prometheus-stack(Grafana :30030, Prometheus·Alertmanager는 port-forward) — SLO 기록 규칙, 번레이트 알림, 백업·디스크·비용 지표
```
상세 도식(요청·배포·장애 대응 흐름)은 리포트 2장.

## 주요 수치
| 항목 | 값 | 근거 |
|---|---|---|
| 기능 점검 | 18/18 (로컬, 클러스터) | `evidence/local/smoke-test.txt`, `evidence/cluster/smoke-test.txt` |
| DB 정지 중 빈 방 조회 | 개선 전 0/20 → 후 20/20 (stale 응답, 로컬) | `evidence/local/degrade-summary.md` |
| 이미지 취약점(수정판 있는 HIGH·CRITICAL) | 12 → 0 | `evidence/static/trivy-image-summary.md` |
| Checkov | 실패 6 → 0 (통과 86, 사유 기재 skip 7) | `evidence/static/checkov-*.txt` |
| Policy as Code | 실제 코드 196/196 통과, 위반 코드 11건 차단, plan fixture 위반 11건 차단 | `evidence/policy/` |
| VM-시간(설계 계산) | 워커 2 고정 2,880 → 오토스케일 2,700/월 (-6.2%) | `scripts/cost-report.py plan` |
| 피크 RPS · p95 · 캐시 히트율 | `[측정 필요]` | `evidence/load/` |
| 노드 장애 연속 실패 · 복구 시간 | `[측정 필요]` | `scenarios/S1-node-failure.md` |
| RPO · RTO | `[측정 필요]` (목표 15분 · 30분) | `scenarios/S1b-db-failure.md` |
| 월 비용 · 사용자당 비용 | 2,700 × 단가 / 3,000명 — `[단가 기입]` | 리포트 7장 |

## 디렉터리
| 경로 | 내용 |
|---|---|
| `app/` | FastAPI 앱, Dockerfile, 로컬 검증용 docker-compose, `requirements.in`(직접 의존성) → `requirements.txt`(해시 고정) |
| `terraform/infra` | CKS 클러스터(노드 오토스케일링) + DB VM(cloud-init) |
| `terraform/platform` | 앱·Redis·NetworkPolicy·HPA·PDB·노드 예약 파드·시간대별 CronJob·모니터링 |
| `terraform/policy` | Conftest 정책: HCL(`studyroom.rego`), plan JSON(`plan/plan.rego`), 위반 시험 데이터(`testdata/`) |
| `tests/smoke` | 기능 점검 18항목, DB 장애 개선 전후 비교 |
| `tests/prometheus` | SLO 알림 규칙 단위 시험(promtool) |
| `tests/k6` | 부하 테스트(smoke·peak·stress) |
| `scripts/` | 아래 표 |
| `scenarios/` | S1 노드 장애, S1-b DB 장애, S5 긴급 취약점, S6 비용 |
| `evidence/` | 원시 출력·캡처(IP·키 가림) |
| `.github/workflows` | push마다 점검(아래), apply 없음 |

| 스크립트 | 용도 |
|---|---|
| `get-kubeconfig.sh` | kubeconfig를 저장소 밖(`~/.kube`, 600)에 받기 |
| `policy-plan.sh <infra\|platform>` | plan → JSON(저장소 밖 임시) → Conftest plan 정책. 통과해야 사람이 `apply tfplan` |
| `probe.sh` · `probe-summary.py` | 1초 간격 클라이언트 측 SLI 기록 · 가용성·실패 구간 요약 |
| `mark.sh` | 타임라인 기록(UTC·KST) |
| `node-watch.sh` | 워커 수·Pending 파드·HPA 최소값 기록(S6) |
| `backup-pull.sh` · `restore.sh` · `rpo-rto.sh` | 오프사이트 사본 · 복원 · RPO/RTO 계산 |
| `cost-report.py` | VM-시간·월 비용·사용자당 비용(설계 계산/실측) |
| `lock-deps.sh` | Python 의존성 해시 고정 |
| `extract-rules.py` | Helm 값에서 알림 규칙 추출(promtool 시험용) |
| `package.sh` | gitleaks 검사 후 커밋된 파일만 제출용 zip으로 |

## 재현 방법
사전: VPN 연결, Terraform ≥ 1.5, kubectl, Docker, SSH 키

```bash
# 0) 앱 이미지 (Docker Hub 공개 저장소)
docker build -t <id>/dk-studyroom:1.1.0 app && docker push <id>/dk-studyroom:1.1.0
# push 출력의 digest를 platform tfvars의 app_image에 "…:1.1.0@sha256:…"로 적는다

# 1) VM 계층: 클러스터 + DB VM  (오토스케일링·DB 대역 옵션은 tfvars.example 주석 참고)
cd terraform/infra
cp terraform.tfvars.example terraform.tfvars   # 값 채우기(커밋 금지)
terraform init
../../scripts/policy-plan.sh infra             # plan + 정책 검사
terraform apply tfplan                         # 사람이 plan을 읽고 실행

# 2) kubeconfig
../../scripts/get-kubeconfig.sh <컨트롤 노드 IP>

# 3) 클러스터 내부 계층
cd ../platform
cp terraform.tfvars.example terraform.tfvars
terraform init && ../../scripts/policy-plan.sh platform && terraform apply tfplan

# 4) 확인
python -I ../../tests/smoke/smoke_test.py http://<노드 IP>:30080     # 18/18
terraform output monitoring_access   # Grafana 주소, Prometheus·Alertmanager port-forward 명령

# 정리 (역순)
terraform -chdir=terraform/platform destroy && terraform -chdir=terraform/infra destroy
```
노드 오토스케일링 모드에서는 **주간(워커 2대일 때)** plan·apply한다. 야간 plan의 `size 1 -> 2`는 정책 W1이 경고로 알려 준다(리포트 5.3).

로컬(클러스터 없이):
```bash
cd app && docker compose up -d --build && cd ..
python -I tests/smoke/smoke_test.py            # 18/18
python -I tests/smoke/degrade_test.py both     # DB 장애 개선 전/후 비교
```

## 점검 (CI `.github/workflows/iac-check.yml`과 같은 명령)
도구 이미지는 모두 태그+다이제스트로 고정한다(워크플로 `env` 참고). 아래는 요지.
```bash
terraform fmt -check -recursive terraform
terraform -chdir=terraform/infra validate && terraform -chdir=terraform/platform validate
docker run --rm -v "$PWD:/src" "$CHECKOV_IMAGE" -d /src/terraform --framework terraform --skip-path /src/terraform/policy/testdata
(cd terraform && docker run --rm -v "$PWD:/project" -w /project "$CONFTEST_IMAGE" test --parser hcl2 -p policy infra/*.tf platform/*.tf)
docker run --rm -v "$PWD/terraform/policy:/p" -w /p "$CONFTEST_IMAGE" test --namespace plan -p plan testdata/plan-good.json
docker run --rm -v "$PWD:/src" "$TRIVY_IMAGE" config --severity HIGH,CRITICAL /src
docker save dk-studyroom:1.1.0-local -o app.tar && docker run --rm -v "$PWD:/in:ro" "$TRIVY_IMAGE" image --input /in/app.tar --severity HIGH,CRITICAL
```
Windows Git Bash에서는 `scripts/_docker.sh`가 경로 변환(`MSYS_NO_PATHCONV`, `cygpath`)을 처리한다.

## 제출
```bash
scripts/package.sh     # 깨끗한 작업 트리 확인 → gitleaks(이력·압축 대상) → git archive로 ../32222871_유지훈_최종과제.zip
```
`.terraform/`, `*.tfstate`, `terraform.tfvars`, `tfplan`, kubeconfig, 백업 덤프는 `.gitignore` 대상이라 압축에 들어가지 않는다. 반대로 커밋된 파일만 들어가므로 `docs/REPORT.pdf`와 `evidence/` 캡처는 커밋한 뒤 실행한다.
