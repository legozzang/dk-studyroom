# dk-studyroom — 학내 스터디룸 예약 서비스 인프라

인프라 설계 및 구축 2026-2 최종 과제 · 32222871 유지훈

- 우선순위: **1순위 비용 효율 / 2순위 가용성**
- 환경: Solid Cloud(Apache CloudStack) · CKS 쿠버네티스 1.32 · Terraform
- 보고서 초안·도식·기존 증빙은 저장소 밖의 `../기말과제_참고자료/`에 보관한다. 최종 보고서는 아래 측정과 검증을 마친 뒤 작성한다.
- GitHub: https://github.com/legozzang/dk-studyroom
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
상세 도식은 로컬 참고 폴더의 `docs/REPORT.md` 2장에서 확인할 수 있다.

## 주요 수치
표의 기존 실측 로그는 로컬 참고 폴더의 `evidence/`에 있다. 새 측정 로그는 각 절차에 따라 저장소 안의 로컬 `evidence/`에 기록한다.

| 항목 | 값 | 근거 |
|---|---|---|
| 기능 점검 | 18/18 (로컬, 클러스터) | `evidence/local/smoke-test.txt`, `evidence/cluster/smoke-test.txt` |
| DB 정지 중 빈 방 조회 | 개선 전 0/20 → 후 20/20 (stale 응답, 로컬) | `evidence/local/degrade-summary.md` |
| 이미지 취약점(수정판 있는 HIGH·CRITICAL) | 12 → 0 | `evidence/static/trivy-image-summary.md` |
| Checkov | 실패 6 → 0 (통과 86, 사유 기재 skip 7) | `evidence/static/checkov-*.txt` |
| Policy as Code | HCL 210/210 통과, HCL 위반 12건·plan fixture 위반 11건 검출 | `evidence/policy/` |
| VM-시간 | 설계 2,880 → 2,700/월(-6.25%, 6시간 가정) · **재현 실측 전환 시간 기준 약 2,720/월(-5.5%)**: 야간 축소 12분 48~58초, 주간 확장 2분 42초~3분 41초, 전환 중 실패 0 | `scenarios/S6-cost.md` 5.1 |
| 피크 RPS · p95 · 캐시 히트율 | 100 RPS p95 28.1 ms(캐시 없음 45.9 ms), 오류 0% · SLO 충족 최대 800 RPS 이상(캐시 없음 400 이상, 둘 다 시험 상한) · 히트율 99.1% · 400 RPS에서 DB CPU 9.8% → 3.5% | `evidence/load/` |
| 노드 장애 연속 실패 · 복구 시간 | 워커 1대: 360초 전면 중단, VM 재시작 후 복구 → 주간 2대: 최장 8초(완화 53초), 1분 33초 자동 복구, 손실 0 | `scenarios/S1-node-failure.md` |
| RPO · RTO | 전체 destroy → apply 재구축 실측: RPO 55초·잃은 행 3, RTO 실행 합계 약 10분 9초(사람 대기 제외, 연속 경과 49분), 재생성 후 18/18 (목표 15분 · 30분) | `scenarios/S1b-db-failure.md` 4.2 |
| 월 비용 · 사용자당 비용 | 설계 140.40 USD · 0.0468 USD/명, 재현 기준 141.47 USD · 0.0472 USD/명 (비교 단가 AWS t3.medium 서울 0.052 USD/시간) | `scripts/cost-report.py plan`, `scenarios/S6-cost.md` |

## 디렉터리
| 경로 | 내용 |
|---|---|
| `app/` | FastAPI 앱, Dockerfile, 로컬 검증용 docker-compose, `requirements.in`(직접 의존성) → `requirements.txt`(해시 고정) |
| `terraform/infra` | CKS 클러스터(노드 오토스케일링) + DB VM(cloud-init) |
| `terraform/platform` | 앱·Redis·NetworkPolicy·HPA·PDB·노드 예약 파드·시간대별 CronJob·모니터링 |
| `terraform/policy` | Conftest 정책: HCL(`studyroom.rego`), plan JSON(`plan/plan.rego`), 위반 시험 데이터(`testdata/`) |
| `tests/smoke` | 기능 점검 18항목, DB 장애 개선 전후 비교 |
| `tests/prometheus` | SLO 알림 규칙 단위 시험(promtool) |
| `tests/k6` | 부하 테스트(smoke·peak·capacity) — `scripts/load-test.sh`로 실행 |
| `scripts/` | 아래 표 |
| `scenarios/` | S1 노드 장애, S1-b DB 장애, S5 긴급 취약점, S6 비용 |
| `evidence/` | 새 원시 출력·마스킹한 캡처를 기록하는 로컬 폴더(Git 제외) |
| `.github/workflows` | push마다 점검(아래), apply 없음 |

| 스크립트 | 용도 |
|---|---|
| `get-kubeconfig.sh` | kubeconfig를 저장소 밖(`~/.kube`, 600)에 받기 |
| `policy-plan.sh <infra\|platform>` | plan → JSON(저장소 밖 임시) → Conftest plan 정책. 통과해야 사람이 `apply tfplan` |
| `load-test.sh <smoke\|peak\|capacity> <주소> [label]` | k6 부하 테스트 + 같은 시각 자원 사용률 기록(병목 근거). 구간별 RPS·p95·SLO 판정 표 생성 |
| `probe.sh` · `probe-summary.py` | 1초 간격 클라이언트 측 SLI 기록 · 가용성·실패 구간 요약 |
| `mark.sh` | 타임라인 기록(UTC·KST) |
| `node-watch.sh` | 워커 수·Pending 파드·HPA 최소값 기록(S6) |
| `backup-pull.sh` · `restore.sh` · `rpo-rto.sh` | 오프사이트 사본 · 복원 · RPO/RTO 계산 |
| `cost-report.py` | VM-시간·월 비용·사용자당 비용(설계 계산/실측) |
| `lock-deps.sh` | Python 의존성 해시 고정 |
| `extract-rules.py` | Helm 값에서 알림 규칙 추출(promtool 시험용) |
| `package.sh <제출자료 폴더>` | 커밋된 코드와 로컬 최종 보고서·증빙을 검사해 제출용 ZIP 생성 |

## 재현 방법
사전: VPN 연결, Terraform ≥ 1.5, kubectl, Docker, SSH 키

### GitHub Actions로 검증한 이미지 발행

1. Docker Hub에 공개 저장소 `<사용자명>/dk-studyroom`을 준비한다. GitHub 저장소의 **Settings → Secrets and variables → Actions**에서 `DOCKERHUB_USERNAME`을 변수로, 해당 Docker Hub 저장소에 푸시할 수 있는 `DOCKERHUB_TOKEN`을 시크릿으로 등록한다.
2. 이미지 변경이 `main`에 반영되면 `iac-check`가 `app/Dockerfile`로 빌드하고 스모크 테스트와 Trivy 검사를 실행한다. 모든 CI 작업을 통과하면 `publish`가 같은 이미지를 `docker.io/<사용자명>/dk-studyroom:<앱 버전>-build.<Actions 실행 번호>`로 발행한다. 태그 예시는 `1.1.0-build.12`이며, 앱 버전은 빌드된 이미지의 `APP_VERSION`을 사용한다.
3. 해당 Actions 실행의 **Summary**에서 `app_image` 값을 복사해 로컬 `terraform/platform/terraform.tfvars`에 반영한다. VPN에 연결해 `bash scripts/policy-plan.sh platform`을 실행하고, 계획을 검토한 뒤 `terraform -chdir=terraform/platform apply tfplan`으로 적용한다.
4. `kubectl --kubeconfig "$HOME/.kube/studyroom.config" -n studyroom rollout status deployment/studyroom-api`로 업데이트를 확인한다.

### 수동 재현

```bash
# 0) 앱 이미지 (Docker Hub 공개 저장소)
docker build -t <id>/dk-studyroom:1.1.0 app && docker push <id>/dk-studyroom:1.1.0
# push 출력의 digest를 platform tfvars의 app_image에 "…:1.1.0@sha256:…"로 적는다

# 1) VM 계층: 클러스터 + DB VM  (오토스케일링·DB 대역 옵션은 tfvars.example 주석 참고)
test -f terraform/infra/terraform.tfvars || cp terraform/infra/terraform.tfvars.example terraform/infra/terraform.tfvars
# terraform/infra/terraform.tfvars에 실제 값을 입력한다.
terraform -chdir=terraform/infra init
bash scripts/policy-plan.sh infra
terraform -chdir=terraform/infra apply tfplan  # 사람이 plan을 읽고 실행

# 2) kubeconfig
bash scripts/get-kubeconfig.sh '<컨트롤 노드 IP>'

# 3) 클러스터 내부 계층
test -f terraform/platform/terraform.tfvars || cp terraform/platform/terraform.tfvars.example terraform/platform/terraform.tfvars
# terraform/platform/terraform.tfvars에 실제 값을 입력한다.
terraform -chdir=terraform/platform init
bash scripts/policy-plan.sh platform
terraform -chdir=terraform/platform apply tfplan

# 4) 확인
python -I tests/smoke/smoke_test.py 'http://<노드 IP>:30080'     # 18/18
terraform -chdir=terraform/platform output monitoring_access

# 정리 (역순)
terraform -chdir=terraform/platform destroy && terraform -chdir=terraform/infra destroy
```
노드 오토스케일링 모드에서는 **주간(워커 2대일 때)** plan·apply한다. 야간 plan의 `size 1 -> 2`는 `terraform/policy/plan/plan.rego`의 W1이 경고로 알려 준다.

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

## 남은 작업

1. LMS에서 마감일을 확인한다. 안내서 기준은 14주차 수업일 12:00(KST)이며, 당일 23:59까지 지각 제출 시 총점에서 20% 감점된다.
2. Solid Cloud VPN에서 Terraform 검사와 실제 plan 정책 검사를 실행한다. 클러스터와 DB를 재생성하는 시험은 오프사이트 사본과 대상 자원을 확인한 뒤 진행한다. 기존 apply의 변경 없음 로그에 재생성 후 기능 점검 18/18과 소요 시간을 추가한다.
3. S1 워커 정지를 개선 전후 같은 조건에서 재현해 타임라인, 진입점별 가용성, 연속 실패 시간과 용량 복구 시간을 남긴다. S5는 로컬 Trivy 탐지·조치·재검증까지 실측했고, 클러스터 롤아웃 중 실패 요청은 측정하지 않았다. 제출용 두 카드는 S1과 S6이며(S6 전환은 CronJob 수동 실행으로 재현), S1-b는 같은 S1 카드의 DB 시험, S5는 보안 절차 추가 증빙이다.
4. 캐시 전후 k6 `peak`·`capacity`를 실행하고 p95·실패율·처리량·자원 사용률로 병목을 비교한다. Grafana의 관측 기간과 단기 SLI를 기록하고, DB 복원 시험에서 RPO·RTO와 잃은 행 수를 잰다.
5. S6은 고정 2대 기준과 비교해 주·야간 1회 이상을 포함한 24시간 이상의 워커 VM 수와 상태를 기록한다. CloudStack에서 VM 생성·삭제 시각을 확인해 월 VM-시간과 사용자당 비용을 갱신한다.
6. Checkov 결과와 각 클러스터 시험의 핵심 화면을 마스킹해 `evidence/`에 저장한다. 앞 단계가 끝나면 실제 증빙으로 최종 보고서를 작성하고 같은 Markdown을 PDF로 내보낸다. 시연 영상은 선택이다.

## 제출

측정을 마친 뒤 저장소 옆에 `기말과제_제출자료/`를 만들고 `docs/REPORT.md`, `docs/REPORT.pdf`, 보고서에서 쓰는 `docs/figures/`, 마스킹한 `evidence/`를 넣는다. 기존 참고 자료와 새 측정 결과 중 보고서에 필요한 증빙을 여기에 모은다. 코드를 커밋한 뒤 저장소 루트에서 실행한다.

```bash
bash scripts/package.sh '../기말과제_제출자료'
```
스크립트는 커밋된 코드와 지정한 로컬 보고서·증빙을 임시 폴더에 모아 검사한다. 필수 파일 누락, 제외 경로 포함, 시크릿 검출 시 압축 생성이 중단된다. 마스킹한 이미지와 PDF는 육안으로 최종 확인하고, 생성된 `32222871_유지훈_최종과제.zip` 1개를 LMS에 업로드한다.
