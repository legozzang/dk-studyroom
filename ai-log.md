# AI 활용 기록 (ai-log.md)

- 도구: Claude Code (에이전트형, 모델 Claude Opus 5.5), 본인 PC(Windows)에서 실행
- 원칙: 사람이 먼저 범위를 정하고(주제·우선순위·환경·마감), AI는 `CLAUDE.md`의 지침과 통과 조건 안에서 작업한다.
- AI에게 맡기지 않은 것: `terraform apply/destroy`, 시크릿 값 입력(tfvars, kubeconfig는 AI가 읽지 않음), 최종 수치 판단

## 1. 사전 설계와 지침
| 단계 | 사람이 정한 것 | AI에게 맡긴 것 |
|---|---|---|
| 기획 | 주제(스터디룸 예약), 우선순위(비용 효율 > 가용성), 환경(Solid Cloud CKS), 마감(12/12) | 과제 안내서 요약, 주제 후보 3개 비교 |
| 설계 | 학생 한도(Medium 3대) 안에서 설계, DB는 VM 분리(14주차 패턴) | 아키텍처 초안, SPOF 목록, 대안 비교 초안 |
| 구현 | 통과 조건: fmt·validate·Checkov·Conftest·로컬 /readyz 200 | FastAPI 앱, Terraform 2단계 코드, k6 스크립트, Rego 정책, CI |
| 검증 | 측정은 직접 실행하고 수치는 원시 출력으로 확인 | 출력 해석, 리포트 초안 |

작업 규칙 파일: [`CLAUDE.md`](CLAUDE.md) — 시크릿 금지, apply는 사람만, 통과 조건, 한도, 0.0.0.0/0 금지, 오류 기록 의무.

## 2. AI 결과를 확인한 방법
| 산출물 | 확인 방법 | 결과 |
|---|---|---|
| 앱(main.py) | `docker compose up` 후 curl로 정상(201)/중복(409)/없는 방(404)/캐시 무효화 확인 | 통과 (evidence 참고) |
| 앱 장애 내성 | Redis 컨테이너를 정지하고 응답 코드·지연 측정 | 기능은 통과, **지연 결함 발견(오류 사례 1)** |
| Terraform | `terraform fmt -check`, `terraform validate` (infra, platform) | 통과 |
| Terraform 보안 | Checkov 3.2.334: 개선 전 6건 실패 → 조치 후 0건(86 통과, 7건은 코드에 사유 기재 skip) | `evidence/static/checkov-*.txt` |
| 정책(Rego, HCL) | 일부러 규칙을 어긴 `policy/testdata/bad.tf`로 모두 검출되는지 시험 | 11건 검출, 실제 코드 196/196 통과 (`evidence/policy/hcl.txt`) |
| 정책(Rego, plan JSON) | 정상·위반·야간 드리프트 plan 3종(fixture)으로 시험 | 정상 12/12, 위반 11건 검출, 드리프트 경고 1건 (`evidence/policy/plan-fixtures.txt`) |
| 앱 기능 | 표준 라이브러리만 쓰는 점검 스크립트 `tests/smoke/smoke_test.py`(18항목: 날짜 경계, 과거 슬롯, 캐시 HIT·무효화, 타인 예약 취소 등) | 18/18 (`evidence/local/smoke-test.txt`) |
| 앱 DB 장애 동작 | `tests/smoke/degrade_test.py`로 DB 정지 후 개선 전/후 모드 각 20회 | 전: 빈 방 조회 0/20, 후: 20/20(STALE) (`evidence/local/degrade-summary.md`) |
| SLO 알림 규칙 | promtool `check rules` + `test rules`(오류율 10%면 두 알림, 1%면 무알림 등 5개 시험) | 통과 (`tests/prometheus/rules_test.yaml`) |
| Helm 값 | `helm template`으로 실제 렌더링해 서비스 타입·어노테이션·알림 개수 확인 | Prometheus·Alertmanager ClusterIP, 알림 8개 |
| cloud-init 템플릿 | 더미 값으로 렌더링 → YAML 파싱, ufw 규칙 확인, 백업 스크립트 `bash -n` | 통과 |
| 셸 스크립트 | shellcheck 0.10.0 (`-x -S warning`) | 통과 |
| 이미지 취약점 | Trivy `image`(docker save 파일 검사) | 조치 가능 12건 → 0건 (`evidence/static/trivy-image-summary.md`) |
| CI 워크플로 문법 | actionlint 1.7.7 | 통과 |
| k6 스크립트 | 로컬 앱 대상 smoke(10 RPS, 1분) 실행 | 600요청 실패 0, p95 20ms |
| 시크릿 | gitleaks 8.21.2 | 프로젝트 파일 0건(`.terraform/` 캐시의 provider README 예시 2건은 git 미포함) |

## 3. AI가 틀린 사례
### 사례 1. "연결 타임아웃 0.2초면 Redis 장애 시 빠르게 우회한다"는 가정
- AI 코드: `redis.Redis(socket_connect_timeout=0.2)` + 오류 후 5초 우회(서킷 브레이커)
- 실제: Redis 컨테이너를 멈추자 **첫 요청이 4.08초** 걸렸다(이후 요청은 0.01초).
- 원인: 연결 타임아웃은 TCP 연결 단계만 제한하고, 그 앞의 **호스트 이름 DNS 조회 지연**은 포함하지 않는다(Docker 내장 DNS가 멈춘 컨테이너 이름을 외부 DNS로 넘기며 대기).
- 확인 방법: `docker compose stop redis` 후 curl `-w %{time_total}` 3회 측정.
- 조치/판단: 쿠버네티스에서는 Redis 파드가 죽어도 Service(ClusterIP)와 DNS 레코드가 남아 즉시 connection refused가 나므로 증상이 다를 것으로 예상 → **클러스터에서 재측정해 리포트에 기록**한다(TODO). 서킷 브레이커 덕분에 영향은 "백오프 주기마다 1요청"으로 제한됨을 확인.

### 사례 2. 정책 시험용 위반 코드를 CI 정적 분석이 그대로 스캔하도록 구성
- AI 초안: CI에서 Checkov가 `terraform/` 전체를 스캔 → 일부러 규칙을 어긴 `policy/testdata/bad.tf`까지 검사해 **항상 실패하는 파이프라인**이 된다.
- 확인 방법: 워크플로를 읽으며 스캔 경로와 testdata 위치를 대조(리뷰 단계에서 발견).
- 조치: `skip_path: terraform/policy/testdata` 추가, 대신 Conftest가 testdata를 **반드시 실패시키는지** 확인하는 self-test 단계를 넣었다.

### 사례 3. 정적 분석 도구 선택: Trivy만으로 충분하다고 본 판단
- AI는 처음에 Trivy(`trivy config`)를 주 도구로 실행했으나, Terraform 결과가 **0건**이었다.
- 원인: Trivy의 Terraform 규칙은 AWS/GCP/Azure 자원 위주라 `cloudstack_*`, `kubernetes_*` 자원은 검사 대상이 거의 없다. "0건 = 안전"이 아니라 "검사 안 함"이었다. 또 Trivy 0.58.1이 최신 체크 번들의 AWS 규칙을 파싱하지 못하는 오류 로그도 나왔다.
- 확인 방법: 같은 코드에 Checkov를 돌려 비교 → 6건 검출(이미지 다이제스트, pull 정책, Redis liveness probe 등).
- 조치: Checkov를 Terraform 주 도구로, Trivy는 Dockerfile 검사용으로 역할을 나눴다.

### 사례 4. 측정 도구를 태그 없이 실행 (사람이 검토 중 발견)
- AI는 배포 이미지에는 `:latest`를 막는 검증(variables.tf validation, Conftest R3)을 넣었지만, 로컬 부하 테스트는 `docker run grafana/k6`처럼 **태그 없이** 실행했다. 이렇게 하면 사실상 `latest`를 받는다. CI 러너도 `ubuntu-latest`였다.
- 문제: 측정 도구의 버전이 기록되지 않아 수치를 재현할 수 없다. 또 정책이 Terraform 코드만 검사하므로 스크립트·문서 속 `docker run`은 정책 검사를 빠져나간다.
- 확인 방법: 사용자가 "latest 이미지가 쓰였는가"를 물어 전체 저장소를 검색 → 받은 이미지가 `grafana/k6:latest`임을 확인. `grafana/k6:2.4.0`을 받아 `k6 version`을 비교해 같은 빌드(v2.4.0, commit dd93959)임을 확인했으므로 기존 smoke 결과는 유효하다.
- 조치: `grafana/k6:2.4.0`, `runs-on: ubuntu-24.04`로 고정. CLAUDE.md 7번 규칙("항상 버전 태그 명시")을 사용자 지침으로 추가했다.

### 사례 5. 야간 "축소"가 비용을 전혀 줄이지 않았다
- AI 초안: 비용 효율을 위해 01시에 HPA 최소 파드를 2 → 1로 줄이는 CronJob. 리포트 초안에 "야간 비용 절감"이라고 적었다.
- 실제: 비용은 VM 단위로 나간다. 파드가 1개로 줄어도 워커 VM 수(고정 `size`)는 그대로라 **절감 0**이다. 12주차 이론 12-2(HPA는 파드 층, 노드 수는 Cluster Autoscaler)와 어긋난다.
- 확인 방법: 사용자가 "노드 수를 조절하는 기능이 있어야 비용 효율"이라고 지적 → `scripts/cost-report.py`로 VM-시간을 계산해 파드 축소만으로는 VM-시간이 같음을 확인, provider 0.5.0 소스에서 `autoscaling_enabled`·`min_size`·`max_size`가 ScaleKubernetesCluster API로 전달됨을 확인.
- 조치: CKS 노드 오토스케일링 + 노드 예약 파드 + 시간대별 CronJob 4개(S6). 계산상 워커 2 고정 대비 -6.2%.

### 사례 6. 가용성용 PDB가 노드 축소를 막는다
- AI 초안: 앱 PDB `min_available = 1`. 주간(파드 2개)에는 문제없지만, 야간에 파드가 1개가 되면 **허용 중단 0** → 오토스케일러가 그 노드를 비울 수 없다. Redis(emptyDir)와 PDB 없는 kube-system 파드(coredns 등)도 같은 이유로 축소를 막는다.
- 확인 방법: Cluster Autoscaler FAQ의 "노드 제거를 막는 파드" 조건과 각 파드의 설정을 대조(문서 검토). 클러스터 실측은 S6 절차의 "not be removed" 로그로 확인할 예정.
- 조치: `max_unavailable = 1`, Redis·Prometheus 등에 `safe-to-evict` 어노테이션, coredns·calico-kube-controllers PDB, metrics-server 차트 PDB.

### 사례 7. 오토스케일링을 켜도 Terraform이 노드 수를 되돌릴 수 있다(드리프트)
- AI 초안: `size = var.worker_size`(1)와 `autoscaling_enabled = true`를 함께 둠.
- 실제: provider 소스를 읽어 보니 `size`는 Computed가 아니고 Read 때 실제 노드 수로 덮어쓰며, 값이 다르면 Update에서 Scale API를 그 값으로 호출한다. 주간(노드 2대)에 plan하면 **2 → 1로 줄이는 diff**가 생겨 apply 한 번에 가용성 설계가 무너진다(9주차 드리프트).
- 확인 방법: `cloudstack/cloudstack` v0.5.0 `resource_cloudstack_kubernetes_cluster.go`의 스키마·Update 흐름 검토, plan JSON fixture(`plan-night-drift.json`)로 정책 W1이 경고하는지 시험.
- 조치: 오토스케일링 모드에서 `size = node_max_size` → 차이가 생겨도 늘리는 방향만. 운영 규칙 "주간에 plan·apply", 정책 W1 경고.

### 사례 8. 주간 노드 2대를 강제하려던 분산 규칙이 노드 장애 때 대체 파드를 막는다
- AI 초안: topology spread를 `DoNotSchedule` + `min_domains = 2`로 바꿔, 노드가 1대면 두 번째 파드가 Pending → 오토스케일러가 노드를 늘리게 함.
- 실제: 노드 장애 중에는 죽은 노드도 도메인으로 남아(파드 0개) 살아 있는 노드에 두 번째 파드를 놓으면 차이가 2가 된다 → **대체 파드가 Pending**, 노드가 돌아올 때까지 용량 절반. S1(가용성)을 위해 넣은 규칙이 S1을 악화시킨다.
- 확인 방법: 스케줄러의 skew 계산(도메인별 일치 파드 수의 최대-최소 ≤ maxSkew)을 장애 상황에 대입해 검토(분석). 클러스터 S1 측정의 "정상 용량 복구 시간"으로 확인할 예정.
- 조치: 분산 규칙은 `ScheduleAnyway`로 되돌리고, 주간 노드 2대는 우선순위 -1의 노드 예약 파드(밀려날 수 있는 자리 표시)로 보장. 노드 장애 시 재스케줄 대기 300초 → 30초.

### 사례 9. DB가 늦게 뜨면 앱이 CrashLoopBackOff에 빠진다
- AI 초안: lifespan에서 `init_db()`(테이블 생성·시드)를 동기 실행. DB 연결이 실패하면 재시도하며 기다린다.
- 실제: 그동안 프로세스가 요청을 받지 못해 startup probe(60초)에 걸려 재시작이 반복되고, 재시작 백오프(최대 5분) 때문에 **DB가 돌아와도 복구가 늦어진다**.
- 확인 방법: DB 없이 앱만 띄우는 시험(`evidence/local/late-db-start.txt`): 수정 후 8초 뒤 healthz 200·readyz 503·재시작 0, DB 시작 5초 뒤 readyz 200.
- 조치: 초기화를 백그라운드 스레드(지수 백오프)로, readiness는 초기화 완료 여부로 판단.

### 사례 10. 날짜를 UTC로 계산
- AI 초안: `date.today()`, SQL `CURDATE()`. 컨테이너·DB VM 시계는 UTC라 **한국 시각 00~09시에는 "오늘"이 어제**로 계산된다(예약 가능 범위, 오늘 예약 목록이 틀림). 지난 시간대 예약도 막지 않았다.
- 확인 방법: 코드 검토 후 점검 스크립트에 KST 날짜·어제·15일 뒤·오늘 지난 슬롯(422) 항목 추가 → 18/18.
- 조치: `KST = UTC+9` 헬퍼, SQL에는 앱이 계산한 날짜를 파라미터로 전달.

### 사례 11. DB VM SSH를 클러스터 대역 전체에 열었다
- AI 초안: ufw에서 22번을 관리 대역(VPN)과 "클러스터 대역"에 허용.
- 실제: 클러스터 대역은 Shared Network 전체(/24)이고, 6주차 실습에서 확인했듯 Shared Network는 **다른 수강생 VM·VPN 사용자와 분리되지 않는다**. 앱 파드는 SSH가 필요 없다(최소 권한 위반).
- 확인 방법: 템플릿을 더미 값으로 렌더링해 ufw 규칙을 읽고, 각 포트를 실제로 쓰는 주체와 대조.
- 조치: 22번은 `admin_cidr`만. 3306·9100은 `db_client_cidrs`(노드 IP /32 목록)로 좁힐 수 있게 변수 추가.

### 사례 12. 정적 분석 권고를 그대로 따라 가용성을 낮춤
- AI는 Checkov CKV_K8S_15("pull 정책은 Always")를 조치하려고 `image_pull_policy = "Always"`로 바꿨다.
- 문제: Always면 파드를 새로 띄울 때마다 레지스트리(Docker Hub)에 접속한다. 노드 장애로 파드를 옮길 때 레지스트리 장애·요청 한도가 겹치면 **재스케줄이 실패**한다. 이 권고의 목적(태그 바꿔치기 방지)은 다이제스트 고정으로 이미 달성된다.
- 확인 방법: 권고의 근거(가변 태그)와 현재 이미지 지정 방식(태그+다이제스트, 변수 validation으로 강제) 대조.
- 조치: `IfNotPresent` + 코드에 skip 사유 기재. "도구 0건"이 목표가 아니라 "위험 감소"가 목표.

### 사례 13. 알려진 취약점이 있는 프레임워크 버전을 고정
- AI 초안: `fastapi==0.115.6`(작성 당시 익숙한 버전)을 고정. 전이 의존성 starlette 0.41.3에 수정판이 있는 HIGH 3건.
- 확인 방법: Trivy `image`로 이미지 안 패키지 검사(그전 파이프라인은 IaC만 검사해 놓쳤다).
- 조치: S5 시나리오로 처리 — 0.167.0으로 상향, 전이 의존성 해시 고정, OS 수정판 반영, CI에 이미지 검사 추가. 기능 점검 18/18 유지.

### 사례 14. 검증 스크립트 자체가 틀렸다
- AI가 만든 점검 스크립트가 `X-Cache` 헤더를 찾지 못해(None) 캐시 항목을 실패로 보고했다.
- 원인: uvicorn은 응답 헤더 이름을 소문자로 보내는데, 스크립트가 대소문자를 구분해 dict에서 찾았다. 앱이 아니라 **시험 코드의 결함**이었다.
- 확인 방법: `curl -i`로 실제 헤더(`x-cache: HIT`)를 직접 확인.
- 교훈: 시험이 실패하면 앱보다 시험을 먼저 의심할 수도 있어야 한다. 반대로 시험이 통과해도 시험이 무엇을 보는지 확인해야 한다(사례 3의 "0건 = 검사 안 함"과 같은 교훈).

### 사례 15. 첫 배포에서 겪은 키페어 충돌과 "이름을 바꾸면 VM이 다시 만들어진다"는 잘못된 예측
- 상황(2026-12-11 첫 infra apply): 같은 계정에 W11 실습 클러스터를 남긴 채 배포했다. 이름 충돌을 피하려고 `name_prefix`를 바꿨지만, 이미 만든 plan 파일로 apply해 예전 이름이 쓰였고(사람 실수: 저장된 plan은 tfvars를 다시 읽지 않는다) 키페어 이름이 충돌했다.
- AI 오류 1: 이름만 바꾸면 된다고 안내했다. 실제로 CloudStack은 **같은 공개키**의 중복 등록도 거부했다(`A key pair with key ... already exists`). → 과제 전용 키(`~/.ssh/id_ed25519_final`)를 기본값으로 바꿨다.
- AI 오류 2: 이름이 바뀌면 DB VM이 "must be replaced"가 된다고 예측했다. plan 결과는 `1 to change`(제자리 변경)였다. provider v0.5.0에서 instance `name`은 ForceNew가 아니다. 제자리 변경이면 cloud-init이 다시 실행되지 않아 **새 SSH 키·설정이 VM에 반영되지 않는다.**
- 확인 방법: apply 오류 메시지, plan 요약을 예측과 대조.
- 조치: `terraform plan -replace=cloudstack_instance.db`로 빈 DB VM을 명시적으로 다시 만들었다. 교훈: plan 요약(add/change/destroy 수)을 예측과 비교한 뒤 apply한다.

### 사례 16. CI 단계에서 셸 glob이 컨테이너 안에서 펼쳐진다고 가정
- AI 초안: `docker run … -w /project conftest test infra/*.tf`, `docker run … -w /w/scripts shellcheck ./*.sh`
- 실제: `*`는 컨테이너가 아니라 **러너(호스트) 셸**이 현재 디렉터리 기준으로 펼친다. 저장소 루트에는 `infra/`·`*.sh`가 없어 패턴이 글자 그대로 넘어가 "no such file"로 실패한다. CI가 늘 실패하거나, 일부 도구는 0개 파일을 검사하고 통과할 수 있다.
- 확인 방법: 같은 명령을 로컬에서 그대로 실행해 증거 파일을 만들다가 `stat infra/*.tf: no such file`, `./*.sh: does not exist` 오류로 발견. actionlint로 워크플로 재검사.
- 조치: 해당 단계에 `working-directory`를 지정해 호스트 셸과 컨테이너 작업 경로를 일치시켰다.

### 사례 17. 파드 수준 non-root만 설정 → 첫 배포에서 파드가 하나도 뜨지 않음
- AI 초안: 파드 `security_context`에 `run_as_non_root = true`를 두고, 컨테이너 `security_context`에는 권한 상승 금지·읽기 전용 루트·capability 제거만 적었다. 쿠버네티스 의미상 컨테이너 값이 없으면 파드 값을 상속하므로 맞다고 판단했고, HCL 정책 R2도 파드 수준만 검사했다.
- 실제(2026-12-11 첫 platform apply): hashicorp/kubernetes provider(2.38.0)는 컨테이너 `run_as_non_root`를 생략하면 **`false`를 명시해** API에 보낸다. 컨테이너 값이 파드 값을 덮어써서 네임스페이스의 `restricted` Pod Security가 api·redis 파드 생성을 모두 거부했다(`container "api" must not set securityContext.runAsNonRoot=false`). Deployment는 만들어졌지만 파드는 0개였다.
- 2차 피해: apply가 rollout 완료를 기다리다(최대 10분) 사람이 중단했고, 그 뒤 provider가 state의 리소스 식별 정보를 빈 값으로 남겨 다음 plan이 `Unexpected Identity Change`로 실패했다(provider 결함). `state rm` + `import` 뒤 다시 apply해도 같은 오류가 났다고 사용자가 보고했다(출력 미확인).
- 확인 방법: `kubectl -n studyroom get events`의 `FailedCreate` 메시지. 처음엔 kubectl이 다른 클러스터를 보는지(W11 클러스터 유지 중)부터 배제했다(`config current-context`, `get ns`).
- 조치: 컨테이너 4곳(api, redis, scale CronJob, node-reserve)에 `run_as_non_root = true` 명시. 정책 **R2b**(컨테이너 수준 검사)와 `testdata/bad.tf`의 재현 리소스(`container_override`, R2b만 위반)를 추가해 같은 실수를 apply 전에 막는다.
- 교훈: 정적 분석·정책이 "통과"해도 provider가 실제로 보내는 값(기본값 채움)은 다를 수 있다. 정책은 의도가 아니라 **최종 렌더링 결과**를 기준으로 짜야 한다. 그리고 apply가 오래 멈추면 중단하기 전에 `kubectl get events`부터 본다.

<!-- 클러스터 배포·측정 중 발견되는 사례를 계속 추가한다 -->
