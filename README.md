# dk-studyroom

[![iac-check](https://github.com/legozzang/dk-studyroom/actions/workflows/iac-check.yml/badge.svg)](https://github.com/legozzang/dk-studyroom/actions/workflows/iac-check.yml)

학내 스터디룸 예약 서비스를 **Apache CloudStack(Solid Cloud) 위 쿠버네티스**에 올리고, 인프라 전체를 Terraform으로 관리하는 프로젝트입니다.
「인프라 설계 및 구축」(2026-2) 최종 과제로 만들었습니다.

설계 우선순위는 **① 비용 효율 → ② 가용성** 순서입니다. 사람이 거의 없는 새벽에는 노드를 줄이고 낮에는 노드 1대가 죽어도 서비스가 이어지도록 하는 것이 핵심 목표이며, 그 결과를 실제 장애·부하 시험으로 측정했습니다.

| | |
|---|---|
| 앱 | Python 3.12 · FastAPI · MariaDB 10.11 · Redis 7.4 |
| 플랫폼 | CloudStack Kubernetes Service(CKS) · Kubernetes 1.32 · Calico |
| IaC | Terraform(인프라 / 클러스터 내부 2계층) · Conftest 정책 · Checkov · Trivy |
| 관측 | kube-prometheus-stack(Prometheus · Grafana · Alertmanager) · k6 |
| CI | GitHub Actions — 정적 분석 · 기능 점검 · 이미지 스캔 · 시크릿 스캔 · 이미지 발행 |

---

## 목차

1. [아키텍처](#아키텍처)
2. [설계 결정](#설계-결정)
3. [측정 결과](#측정-결과)
4. [알려진 한계](#알려진-한계)
5. [로컬에서 실행하기](#로컬에서-실행하기)
6. [클라우드에 배포하기](#클라우드에-배포하기)
7. [CI/CD](#cicd)
8. [저장소 구조](#저장소-구조)
9. [관련 문서](#관련-문서)

---

## 아키텍처

```mermaid
flowchart TB
    user["재학생 브라우저"] -- "VPN" --> np["NodePort :30080<br/>(모든 노드에서 수신)"]

    subgraph k8s["CKS 클러스터 · 워커 1~2대 (노드 오토스케일링)"]
        np --> api["studyroom-api 파드 × 2~6<br/>HPA(CPU 60%) · PDB · 노드별 분산"]
        api --> redis["Redis<br/>캐시 30초 + stale 사본 1시간"]
        cron["CronJob<br/>01:00 축소 · 06:30 노드 확보 · 07:00 확장"] -.-> api
        mon["kube-prometheus-stack<br/>SLO 기록 규칙 · 번레이트 알림"] -.-> api
    end

    api -- "3306 (NetworkPolicy로 이 경로만 허용)" --> db[("DB VM · MariaDB 10.11<br/>클러스터 밖 · ufw · 15분 백업")]
    db -- "논리 백업" --> off["오프사이트 사본<br/>(운영자 PC)"]
```

**시간대별 노드 수**

| 시간 (KST) | 동작 | 워커 |
|---|---|---|
| 01:00 | HPA 최소 파드 수 1, 노드 예약 파드 해제 → 오토스케일러가 축소 | 1대 |
| 06:30 | 노드 예약 파드 배치 → 오토스케일러가 1대 추가 | 2대 |
| 07:00 | HPA 최소 파드 수 2 (노드마다 1개씩 분산) | 2대 |

노드 예약 파드는 우선순위가 낮은 자리 맡기용 파드입니다. 클러스터 오토스케일러는 Pending 파드가 생겨야 노드를 늘리므로, 이용자가 몰리기 전에 일부러 Pending을 만들어 출근 시간대 전에 2대를 확보합니다.

## 설계 결정

| 결정 | 이유 | 대가 |
|---|---|---|
| DB는 클러스터 밖 VM 1대 | 쿠버네티스 노드 장애나 클러스터 재생성과 데이터 수명을 분리한다. 백업·복원 절차가 단순하다. | DB VM 자체는 단일 장애점이다. |
| DB 복제(이중화) 안 함 | 비용 1순위: VM-시간이 약 26.7% 늘어난다. 대신 15분 백업과 오프사이트 사본으로 RPO를 관리한다. | DB 장애 중에는 쓰기가 불가능하다. |
| Redis 캐시 + stale 사본 | DB 부하를 줄이고, DB가 멈춰도 빈 방 조회는 1시간 이내의 마지막 값으로 응답한다(`DEGRADED_MODE`). | stale 응답은 최신이 아닐 수 있다(`X-Cache: STALE` 헤더로 표시). |
| 노드 오토스케일링 1~2대 + 시간대 CronJob | 밤에는 1대로 비용을 줄이고 낮에는 노드 1대 장애를 견딘다. | 축소·확장 전환에 수 분이 걸린다. |
| NetworkPolicy 기본 차단 | api 파드는 Redis 6379, DB 3306(/32), DNS로만 나갈 수 있다. | 새 의존성마다 정책을 추가해야 한다. |
| plan을 정책으로 검사한 뒤 사람이 apply | `scripts/policy-plan.sh`가 plan JSON을 Conftest로 검사하고, 통과한 plan만 사람이 읽고 적용한다. CI는 apply 권한이 없다. | 배포에 사람 손이 필요하다. |
| 모든 이미지·Action 고정 | 컨테이너 이미지는 `태그@sha256:다이제스트`, GitHub Action은 커밋 SHA로 고정한다(태그 변조 대응). | 갱신을 직접 해야 한다. |

## 측정 결과

모든 수치는 실제 클러스터 또는 로컬 스택에서 잰 값입니다. 장애 시나리오의 절차·타임라인·판정은 [`scenarios/`](scenarios/)에 있습니다. 원시 로그와 캡처는 IP 등 민감정보 때문에 저장소에 넣지 않았습니다.

**가용성 (S1 · S1-b)**

| 항목 | 개선 전 | 개선 후 |
|---|---|---|
| 워커 노드 1대 정지 | 워커 1대 고정: 360초 전면 중단, VM 재시작 후에야 복구 | 워커 2대: 실패 최장 8초(완화까지 53초), 1분 33초 만에 자동 복구, 데이터 손실 0 |
| DB 정지 중 빈 방 조회 (로컬) | 0/20 | 20/20 (stale 응답) |
| 전체 재구축 (`destroy` → `apply`) | — | RPO 55초(잃은 행 3), RTO 실행 시간 합계 약 10분 9초 · 재생성 후 기능 점검 18/18 (목표 RPO 15분 · RTO 30분) |

**비용 (S6)**

| 항목 | 값 |
|---|---|
| 월 VM-시간 | 고정 2대 기준 2,880 → 설계 2,700(−6.25%) → **실측 전환 시간 반영 약 2,720(−5.5%)** |
| 전환 시간 | 야간 축소 12분 48~58초, 주간 확장 2분 42초~3분 41초, 전환 중 실패 요청 0 |
| 월 비용 · 사용자당 | 약 141.47 USD · 0.0472 USD/명 (비교 단가: AWS t3.medium 서울 0.052 USD/시간) |

**성능 (k6)**

| 항목 | 캐시 사용 | 캐시 없음 |
|---|---|---|
| 피크 100 RPS p95 | 28.1 ms | 45.9 ms |
| SLO를 지킨 최대 부하 | 800 RPS 이상 (시험 상한) | 400 RPS 이상 (시험 상한) |
| 400 RPS에서 DB CPU | 3.5% | 9.8% |

캐시 적중률은 99.1%입니다. 시험한 범위에서는 병목에 닿지 않았고, 캐시의 효과는 응답 지연보다 **DB·앱 부하 감소**로 나타났습니다.

**보안 · 품질**

| 항목 | 결과 |
|---|---|
| 기능 점검 | 18/18 (로컬, 클러스터) |
| 이미지 취약점 (수정판이 있는 HIGH·CRITICAL) | 12 → 0 (S5, Starlette 0.41.3 → 1.10.0 등) |
| Checkov | 실패 6 → 0 (통과 86, 사유를 적은 skip 7) |
| Conftest | HCL 210/210 통과 · 일부러 위반한 시험 코드 12건, plan 11건 모두 검출 |
| gitleaks | 커밋 이력 전체 유출 0건 |

## 알려진 한계

측정 중 확인했지만 고치지 않고 남긴 문제입니다. 자세한 분석은 각 시나리오 문서에 있습니다.

- **DB VM 정지 시 조회 가용성 81.82%** (목표 99%, 클러스터 실측). `/readyz`가 DB 응답을 기다리느라 프로브 제한 시간(2초)을 넘겨 처음 44~45초 동안 모든 파드가 NotReady가 됩니다. DB 서킷 브레이커가 없어 stale 응답에도 0.7~2.7초가 걸립니다. → [S1-b](scenarios/S1b-db-failure.md)
- **비용 절감 −5.5%**로 목표 6%에 미달했습니다. 축소에 13분 가까이 걸리기 때문이며, 그대로 수용했습니다. → [S6](scenarios/S6-cost.md)
- **시간대 동작은 재현값입니다.** 01:00·06:30 전환은 CronJob을 수동으로 실행해 재현했고, 실제 하루 동안 기록하지는 않았습니다.
- **S5 롤아웃 중 실패 요청**은 클러스터에서 측정하지 않았습니다(로컬에서 탐지·조치·재검증까지만 실측).
- CKS가 기본 설치하는 클러스터 오토스케일러는 1.24 alpha 빌드라서 PDB(v1beta1)를 읽지 못합니다. metrics-server에 `safe-to-evict` 주석을 달아 축소를 막지 않도록 우회했습니다.
- etcd 저장 데이터 암호화는 CKS 기본값(미설정) 그대로입니다. Prometheus는 emptyDir를 쓰므로 노드를 교체하면 지표가 사라집니다.

## 로컬에서 실행하기

클러스터 없이 Docker만으로 앱·MariaDB·Redis를 띄울 수 있습니다.

```bash
cd app && docker compose up -d --build && cd ..
# http://localhost:8000 에서 예약 화면 확인

python -I tests/smoke/smoke_test.py            # 기능 점검 18/18
python -I tests/smoke/degrade_test.py both     # DB 장애 시 개선 전/후 비교

cd app && docker compose down -v
```

| 엔드포인트 | 설명 |
|---|---|
| `GET /` | 예약 화면 |
| `GET /api/rooms` · `GET /api/rooms/{id}/availability` | 스터디룸 목록 · 빈 시간 조회 |
| `POST /api/reservations` · `GET /api/reservations` · `DELETE /api/reservations/{id}` | 예약 생성 · 조회 · 취소 |
| `GET /healthz` · `GET /readyz` | 생존 · 준비 프로브 |
| `GET /metrics` | Prometheus 지표 |

## 클라우드에 배포하기

**사전 준비:** Solid Cloud VPN 연결 · CloudStack API 키 · Terraform 1.5 이상 · kubectl · Docker · SSH 키

Terraform은 두 계층으로 나뉩니다. `infra`는 VM(클러스터와 DB)을, `platform`은 클러스터 안의 모든 자원을 만듭니다.

```bash
# 1) 앱 이미지를 준비한다 (또는 아래 CI가 발행한 이미지를 사용)
docker build -t <DockerHub ID>/dk-studyroom:1.1.0 app
docker push <DockerHub ID>/dk-studyroom:1.1.0      # 출력된 digest를 기록

# 2) infra: CKS 클러스터 + DB VM
cp terraform/infra/terraform.tfvars.example terraform/infra/terraform.tfvars   # 값 입력
terraform -chdir=terraform/infra init
bash scripts/policy-plan.sh infra                  # plan → 정책 검사
terraform -chdir=terraform/infra apply tfplan      # plan을 읽고 직접 적용

# 3) kubeconfig를 저장소 밖(~/.kube, 권한 600)에 받기
bash scripts/get-kubeconfig.sh '<컨트롤 노드 IP>'

# 4) platform: 앱 · Redis · NetworkPolicy · HPA · CronJob · 모니터링
cp terraform/platform/terraform.tfvars.example terraform/platform/terraform.tfvars
#    app_image = "docker.io/<ID>/dk-studyroom:1.1.0@sha256:<digest>"
terraform -chdir=terraform/platform init
bash scripts/policy-plan.sh platform
terraform -chdir=terraform/platform apply tfplan

# 5) 확인
python -I tests/smoke/smoke_test.py 'http://<노드 IP>:30080'   # 18/18
terraform -chdir=terraform/platform output monitoring_access   # Grafana(:30030) 등 접속 방법

# 정리 (역순)
terraform -chdir=terraform/platform destroy
terraform -chdir=terraform/infra destroy
```

- tfvars 파일과 Terraform 상태 파일은 `.gitignore` 대상입니다. 변수 설명은 각 `terraform.tfvars.example`의 주석을 참고하세요.
- 노드 오토스케일링을 켠 상태에서는 **워커가 2대인 낮 시간에** plan·apply하세요. 밤에 plan하면 `size 1 -> 2` 변경이 보이며, plan 정책(W1)이 경고로 알려 줍니다.
- Windows Git Bash에서는 `scripts/_docker.sh`가 경로 변환(`MSYS_NO_PATHCONV`, `cygpath`)을 처리합니다.

## CI/CD

[`.github/workflows/iac-check.yml`](.github/workflows/iac-check.yml)이 push와 PR마다 실행됩니다. CI는 클러스터에 접근하지 않으며, 실제 배포는 위의 plan 검사 절차로 사람이 합니다.

| 작업 | 내용 |
|---|---|
| `terraform` | `fmt` · `validate` · Checkov · Conftest(HCL 정책, 위반 시험 코드가 반드시 실패하는지까지) · Trivy config |
| `app` | 이미지 빌드 → MariaDB·Redis와 함께 기동 → 기능 점검 18항목 · DB 장애 비교 · Trivy image · shellcheck |
| `observability` | SLO 기록 규칙·알림 단위 시험(promtool) |
| `secrets` | gitleaks — 커밋 이력 전체 |
| `publish` | `main` push에서 위 작업이 모두 통과하면, **검증한 바로 그 이미지**를 `docker.io/<ID>/dk-studyroom:<앱 버전>-build.<실행 번호>`로 발행하고 Summary에 다이제스트를 남긴다 |

`publish`를 쓰려면 저장소 **Settings → Secrets and variables → Actions**에 변수 `DOCKERHUB_USERNAME`과 시크릿 `DOCKERHUB_TOKEN`을 등록하세요. 발행된 `app_image` 값을 platform tfvars에 넣고 4단계를 다시 실행하면 무중단 롤링 업데이트가 됩니다.

## 저장소 구조

```
app/                  FastAPI 앱, Dockerfile, 로컬용 docker-compose, 해시 고정 requirements
terraform/
  infra/              CKS 클러스터(노드 오토스케일링) + DB VM(cloud-init)
  platform/           앱 · Redis · NetworkPolicy · HPA · PDB · 노드 예약 파드 · CronJob · 모니터링
  policy/             Conftest 정책(HCL · plan JSON)과 위반 시험 데이터
tests/
  smoke/              기능 점검 18항목, DB 장애 개선 전후 비교
  k6/                 부하 시험(smoke · peak · capacity)
  prometheus/         SLO 알림 규칙 단위 시험
scenarios/            장애·운영 시나리오 기록(S1, S1-b, S5, S6)
scripts/              운영·측정 스크립트(아래)
.github/workflows/    CI
```

<details>
<summary><b>scripts/ 목록</b></summary>

| 스크립트 | 용도 |
|---|---|
| `policy-plan.sh <infra\|platform>` | plan → JSON(저장소 밖 임시 파일) → Conftest plan 정책 검사 |
| `get-kubeconfig.sh` | kubeconfig를 `~/.kube`에 권한 600으로 받기 |
| `load-test.sh <smoke\|peak\|capacity> <주소> [label]` | k6 부하 시험과 같은 시각의 자원 사용률을 함께 기록하고, 구간별 RPS·p95·SLO 판정 표를 만든다 |
| `probe.sh` · `probe-summary.py` | 1초 간격 클라이언트 측 SLI 기록 · 가용성과 실패 구간 요약 |
| `node-watch.sh` | 워커 수 · Pending 파드 · HPA 최소값 기록(S6) |
| `mark.sh` | 시험 타임라인 기록(UTC · KST) |
| `backup-pull.sh` · `db-logical-backup.sh` · `restore.sh` · `rpo-rto.sh` | 오프사이트 백업 · 논리 백업/복원 · 복원 · RPO/RTO 계산 |
| `cost-report.py` | VM-시간 · 월 비용 · 사용자당 비용(설계 계산과 실측) |
| `lock-deps.sh` | Python 의존성 해시 고정 |
| `extract-rules.py` | Helm 값에서 알림 규칙 추출(promtool 시험용) |
| `package.sh <제출자료 폴더>` | 과제 제출용 ZIP 생성(필수 파일·제외 경로·시크릿 검사 포함) |

</details>

## 관련 문서

| 문서 | 내용 |
|---|---|
| [`scenarios/S1-node-failure.md`](scenarios/S1-node-failure.md) | 워커 노드 장애 — 개선 전후 타임라인과 가용성 |
| [`scenarios/S1b-db-failure.md`](scenarios/S1b-db-failure.md) | DB 장애 · 전체 재구축 RPO/RTO |
| [`scenarios/S5-vulnerability.md`](scenarios/S5-vulnerability.md) | 긴급 취약점 대응 절차 |
| [`scenarios/S6-cost.md`](scenarios/S6-cost.md) | 주·야간 노드 축소와 비용 계산 |
| [`ai-log.md`](ai-log.md) | AI 도구 사용 기록 — AI가 틀린 사례와 바로잡은 과정 포함 |
| [`CLAUDE.md`](CLAUDE.md) | AI 코딩 도우미에게 준 작업 규칙 |
| [`THIRD_PARTY.md`](THIRD_PARTY.md) | 사용한 오픈소스와 라이선스 |

---

인프라 설계 및 구축 2026-2 최종 과제 · 32222871 유지훈
