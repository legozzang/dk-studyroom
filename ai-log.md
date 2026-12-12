# AI 활용 기록 (ai-log.md)

- 도구: Claude Code (에이전트형, 모델 Claude Opus 5.5), 본인 PC(Windows)에서 실행
- 원칙: 사람이 먼저 범위를 정하고(주제·우선순위·환경·마감), AI는 `CLAUDE.md`의 지침과 통과 조건 안에서 작업한다.
- AI에게 맡기지 않은 것: `terraform apply/destroy`, 시크릿 값 입력(tfvars, kubeconfig는 AI가 읽지 않음), 최종 수치 판단
- 이 문서의 기존 실측 증빙은 저장소 옆 `../기말과제_참고자료/evidence/`에서 확인할 수 있다.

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
| 정책(Rego, HCL) | 정적 HCL 로그와 계획 JSON fixture 로그를 각각 대조 | HCL 210/210 통과·위반 코드 12건 검출, plan 위반 fixture 11건 검출 (`evidence/policy/`) |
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

### 사례 18. 과제 요구에 맞지 않고 실행 조건에 따라 결과가 바뀌는 부하 테스트 → 재작성
- AI 초안(`tests/k6/load.js`): 오늘~6일 뒤 날짜에 요청을 고르게 흩뿌리고, `peak`(100 RPS 고정)·`stress`(단계 증가) 프로필의 결과를 실행 전체 하나로 요약했다. 예약 사용자는 `load_<VU>_<난수>`로 만들고 정리하지 않았다. 리포트 4.2에는 요청 구성을 "조회 80%·예약 20%"로 적었다(코드는 80/10/10).
- 문제 1 (과제 요구 미충족): 안내서는 "피크 RPS와 p95, 병목 지점(CPU·DB·네트워크)"을 요구한다. 단계별 집계가 없어 stress 결과로는 **몇 RPS까지 SLO를 지켰는지 알 수 없었고**, 자원 사용률을 남기지 않아 병목 근거가 없었다.
- 문제 2 (설계와 불일치): 리포트 1.4의 피크는 "자정에 새로 열린 날짜(오늘+14일)로 300명이 몰림"인데, 스크립트는 7일에 고르게 흩어져 캐시 키·예약 경쟁 모두 다른 상황을 쟀다.
- 문제 3 (실행 시각 의존): 오늘 날짜의 지난 시각 예약은 422(실패로 집계). 밤에 실행하면 예약 10% × 1/7 ≈ 1.4%가 422가 되어 **서버가 정상이어도 실패율 기준 0.5%를 넘었다.**
- 문제 4 (실행 순서 의존): 예약이 쌓여 두 번째 실행부터 409 비율·캐시 무효화 빈도가 달라져 개선 전후 비교 조건이 같지 않았다.
- 발견: 사용자가 "실제 시간대가 아니어도 측정할 수 있게" 재검토를 요청 → 코드 재검토로 문제 3·4 발견 → 사용자가 "과제 안내에 부합하는가"를 물어 안내서 원문(1장 측정 수치, 6장 평가 ④)과 대조해 문제 1·2 발견(2026-12-11).
- 재작성: 프로필을 peak(1.4 피크 재현)·capacity(단계별 최대 RPS)·smoke로 바꾸고, 요청마다 구간(phase) 태그를 붙여 구간별 실측 RPS·p95·p99·실패율·캐시 히트율·SLO 판정 표를 만든다. `scripts/load-test.sh`가 같은 시각의 api 파드 CPU·HPA·노드 CPU·DB VM CPU를 CSV로 남긴다. 날짜는 서버 기준 오늘+14일, 부하용 사용자 예약은 시작 전·종료 후 정리, 종료 시 "예약 성공 = 예약된 칸 = 정리 수 ≤ 130"으로 중복 예약 없음을 확인한다.
- 재작성 중 AI가 다시 틀린 부분(로컬 시험으로 발견):
  1. 구간 경계를 벽시계(`exec.scenario.startTime`)로 계산 → 50 RPS 30초 유지 구간의 요청이 1,500건이 아니라 1,386건만 집계되어 "목표 미달"로 잘못 판정. 실행기 진행률(`exec.scenario.progress`)로 바꾼 뒤 정확히 1,500건.
  2. 목표 RPS를 못 채운 구간을 모두 "부하 발생기 한계"로 분류 → 실제로는 서버가 느려져(p95 6초) 가상 사용자가 모두 대기한 **서버 포화**였다. 지연이 SLO를 넘으면 서버 포화(미달), 지연이 정상일 때만 발생기 한계로 나누도록 수정.
- 검증(로컬 docker compose, 22시대 — 오늘 칸이 모두 지난 시각): peak(50 RPS 축소판) 실측 50.0 RPS·p95 8.6 ms·중복 예약 없음, capacity(50·150·300) 50 충족 / 150 미달 / 300 미달(서버 포화), smoke 충족. 연속 실행 모두 "부하용 예약 0건"에서 시작. 로컬 수치는 스크립트 검증용이며 리포트 수치로 쓰지 않는다. shellcheck(`-x -S warning`) 통과.
- 교훈: 측정 스크립트는 ① 과제가 요구하는 수치를 **구간별로** 직접 내놓는지, ② 설계 문서의 가정을 그대로 재현하는지, ③ 언제 몇 번 실행해도 같은 시작 조건인지를 먼저 확인한다. 판정 로직(발생기 한계 vs 서버 포화)도 실제로 포화시켜 보기 전까지는 믿지 않는다.

### 사례 19. 부하 판정과 비용 추정이 관측 범위를 넘었다

- AI 초안은 지연이 정상인 구간의 목표 부하 미달을 발생기 한계로 판정했고, Ready 워커 수로 VM-시간을 계산했다.
- 확인 방법은 k6 집계 입력, 노드 관측 CSV의 Ready·등록 전체 개수, Terraform CronJob의 01:00·06:30 전환 요청 시각을 대조하는 것이었다. 서버와 부하 발생기 지표가 있어야 부하 미달 원인을 좁힐 수 있으며, 등록되었지만 NotReady인 VM도 가동 비용이 발생할 수 있다.
- 조치로 k6에서 목표 부하 미달의 원인 판정을 보류하고, 등록 워커 수를 VM-시간의 추정 입력으로 사용했다. 6시간 가정과 예약 시각 기준 5.5시간 계산을 별도로 제시하고 생성·삭제 이력을 실측 근거로 지정했다.

### 사례 20. 부하 테스트가 클러스터에 접속하지 못해 자원 기록을 조용히 건너뜀

- 상황(2026-12-12, 첫 클러스터 부하 측정): `scripts/load-test.sh smoke`가 "클러스터에 접근할 수 없어 자원 기록 없이 실행한다"를 출력했다. 같은 터미널에서 `kubectl get nodes`는 정상이었다.
- 원인: AI가 만든 공통 파일 `scripts/_docker.sh`가 docker 볼륨 경로를 지키려고 `MSYS_NO_PATHCONV=1`을 켠다. 이 설정은 Git Bash가 `KUBECONFIG=/c/Users/...` 값을 Windows 경로로 바꾸는 것까지 막아, Windows용 kubectl이 설정 파일을 찾지 못하고 기본값 `localhost:8080`으로 접속했다.
- 놓친 이유: 사례 18의 로컬 검증은 클러스터 없이 docker compose로만 했다. 그래서 "접속 불가 → k6만 실행" 경로가 **기대한 동작**으로 보였다. 대체 경로가 있어 실패가 경고 한 줄로 끝났다.
- 확인 방법: 같은 조회(`kubectl -n studyroom get hpa studyroom-api`)를 세 조건에서 비교했다. 기본은 성공, `MSYS_NO_PATHCONV=1`이면 `localhost:8080` 거부, Windows 경로(`cygpath -w`)와 함께 주면 성공.
- 조치: `load-test.sh`가 KUBECONFIG를 `host_path`(cygpath -w)로 바꿔 넘긴다. `_docker.sh`를 불러오면서 kubectl을 쓰는 스크립트는 `load-test.sh`뿐임을 grep으로 확인했다(S1·S1b 측정 스크립트는 해당 없음). shellcheck 통과, 스크립트와 같은 조건에서 접속 확인. 영향받은 실행은 smoke 1회이며 자원 기록이 필요 없는 확인용이었다.
- 교훈: 환경 변수 하나를 전역으로 켜는 공통 파일은 그 파일을 불러오는 **모든 도구**에 영향을 준다. "대상이 없으면 건너뛴다" 같은 대체 경로는 실제 대상이 있는 환경에서 한 번은 성공 경로를 확인해야 검증이 끝난다.

### 사례 21. 재부팅 후 실행 환경을 점검하지 않고 측정을 시작 → 실패한 실행이 "결과:" 안내로 끝남

- 상황(2026-12-12, PC 멈춤 후 재부팅): 끊긴 고부하 측정(`capacity` 400~800 RPS)을 AI가 다시 실행했다. 스크립트는 "자원 기록 시작"을 출력하고 자원 CSV를 쓰다가, k6 컨테이너 단계에서 `failed to connect to the docker API`로 실패했다. 그런데도 마지막 줄은 평소처럼 `결과: tests/k6/out/capacity-cache-on-high.md (.json)…`였다.
- 원인: (1) AI가 재부팅 후 Docker Desktop이 꺼져 있는지 확인하지 않았다(kubectl·Prometheus 포트포워드만 확인). (2) 사례 18에서 AI가 쓴 `load-test.sh`가 k6 실행 전에 Docker를 확인하지 않았고, 결과 파일이 실제로 만들어졌는지 보지 않은 채 안내를 출력했다.
- 놓친 이유: 실패 원인인 Docker 오류는 출력 중간 한 줄뿐이었다. 결과 md를 열려다 "파일 없음"이 나와서야 알았다. 측정값을 잘못 쓴 것은 없고 서버에는 부하가 가지 않았다.
- 확인 방법: Docker Desktop을 켠 뒤 같은 명령을 다시 실행해 결과(400·500·600·800 RPS 모두 SLO 충족)를 얻었다. 수정 후에는 Docker에 닿지 않는 조건(`DOCKER_HOST`를 없는 파이프로)에서 실행해 "Docker 엔진에 연결할 수 없다"와 종료 코드 3을 확인했다. shellcheck 통과.
- 조치: `load-test.sh`에 사전 점검을 추가했다. `docker info`가 실패하거나 `PROM_URL`이 응답하지 않으면 시작하지 않는다. 끝날 때 이번 실행의 결과 md가 시작 시각보다 새로 만들어졌는지 확인하고, 아니면 "결과 파일이 만들어지지 않았다"를 출력하고 0이 아닌 코드로 끝낸다.
- 교훈: 재부팅·중단 뒤에는 상태(잠금·남은 데이터)뿐 아니라 도구가 의존하는 데몬도 다시 확인한다. 스크립트는 "끝까지 돌았다"를 산출물로 확인한 뒤에만 성공 안내를 출력한다.

### 사례 22. 검색 범위에 상태 파일을 넣어 tfstate 내용을 출력함 (지침 1번 위반)

- 상황(2026-12-12): SLI 기록 규칙의 정의를 찾으려고 AI가 `grep -rn … terraform/platform/`을 실행했다. 이 경로에 `terraform.tfstate`·`terraform.tfstate.backup`이 있어 Helm 릴리스 값(kube-prometheus-stack values)과 DB VM 내부 IP 1개가 출력됐다.
- 원인: CLAUDE.md 1번은 tfstate를 읽거나 출력하지 않는다고 정했다. 그런데 AI가 "규칙 파일(values/kps-values.yaml)만 걸릴 것"이라고 가정하고 디렉터리 전체를 검색했다. `.gitignore`가 상태 파일을 커밋에서 빼 준다고 해서 로컬 검색에서도 빠지는 것은 아니다.
- 영향: 출력은 AI 대화 안에만 남았다. 비밀번호는 `set_sensitive`라 상태 출력에 없었다. 파일·커밋·증빙에는 옮기지 않았다(IP는 증빙에서 가리는 대상).
- 확인 방법: 출력에서 비밀번호·토큰 키가 없음을 확인했다. 이후 같은 정의는 `terraform/platform/values/kps-values.yaml`을 직접 지정해 읽는다.
- 조치·교훈: terraform 디렉터리를 검색할 때는 `--exclude='*.tfstate*' --exclude='*.tfvars' --exclude-dir=.terraform`을 붙이거나 대상 파일을 직접 지정한다. 시크릿 규칙은 "커밋하지 않는다"뿐 아니라 "도구 출력에 나오지 않게 한다"까지 지켜야 한다.

### 사례 23. 관리형 Cluster Autoscaler의 실제 동작을 확인하지 않고 설계했고, 측정 중에는 로그 1분 반을 보고 "확장 불가"라고 성급히 결론냄

- 상황(2026-12-12, S6 재현): 노드 예약 파드 + 시간대별 CronJob 설계를 수동 트리거로 재현했다. 야간 축소(2 → 1)는 성공했다. 주간 트리거(06:46:00) 뒤 예약 파드 1개가 Pending이 됐다. 오토스케일러는 1분 48초 동안 `No expansion options`를 반복했다.
- AI의 오판: 이 1분 반의 로그만 보고 AI가 사용자에게 "확장은 구조적으로 불가, 워커 2대 고정을 추천"이라고 보고했다. 실제로는 06:47:48에 확장(1 → 2)이 결정됐고, 06:49:41에 새 노드가 Ready가 됐다(트리거 후 3분 53초, 응답 실패 0). AI는 사용자가 다시 설명을 요청한 뒤 노드 목록을 다시 조회하다가 이를 발견했다.
- 실제 원인 1(확장 지연): CKS 오토스케일러(`apache/cloudstack-kubernetes-autoscaler:latest`, 로그상 1.24.0-alpha.2)는 컨트롤 노드까지 같은 노드 그룹으로 본다. 새 노드를 흉내 낼 템플릿을 컨트롤 노드로 만든 동안에는 `control-plane` taint 때문에 "새 노드에도 못 들어간다"고 판정했다(`predicate checking error … had taint`). 템플릿이 워커 노드로 바뀐 뒤 확장했다. 템플릿을 고르는 규칙은 이 빌드의 소스로 확인하지 못했다.
- 실제 원인 2(축소 보장 안 됨): 같은 오토스케일러는 PDB를 `policy/v1beta1`로 읽는데, 1.32 클러스터에는 이 API가 없다. 그래서 AI가 축소를 위해 추가한 kube-system PDB(`coredns-ca` 등)가 오토스케일러에게 보이지 않는다. 이번 축소는 PDB 없는 kube-system 파드(metrics-server)가 마침 남는 노드에 있어서 된 것이다.
- 놓친 이유: (1) 설계 때 업스트림 문서의 동작(Pending → 확장, PDB 존중)을 그대로 가정했고, 버전과 공급자 구현을 확인하지 않았다. 로그의 `lastScaleUpTime=04:38:13`도 확장 이력으로 여겼으나, 이는 프로세스 시작 1시간 전으로 넣는 초기값이었다. (2) 측정 중에는 진행 중인 현상을 짧은 구간만 보고 결론을 냈다.
- 확인 방법: 노드 목록(새 노드 생성 06:49:27), 오토스케일러 로그(`Final scale-up plan … 1->2`, `scaleKubernetesCluster size=2`), node-watch CSV(06:49:41 Ready 2), probe(확장 중 실패 0)를 대조했다.
- 조치: 잘못된 "2대 고정 추천"을 철회하고 사용자에게 정정했다. 확장 지연과 PDB 미인식은 설정으로 고치는 방향을 제안한다(S6 문서).
- 교훈: 관리형 구성 요소는 문서가 아니라 실제 버전과 로그로 동작을 확인한 뒤 설계의 전제로 삼는다. 진행 중인 현상은 끝까지(또는 정해 둔 시간 제한까지) 지켜본 뒤 결론을 낸다. "실패" 판단 전에는 결과 지표(노드 수)를 다시 조회한다.

### 사례 24. "DB 장애에도 Ready 유지"를 로컬에서만 검증 → 클러스터에서는 readiness가 DB를 기다리다 시간 초과로 모든 파드가 빠짐

- 상황(2026-12-12, S1b A-1): DB VM을 콘솔에서 정지하자 08:03:10~08:03:55(45초) 동안 api 파드 2개가 모두 NotReady가 됐다. DB와 무관한 화면(`/`)까지 응답하지 않았다(`StudyroomNoReadyPods` pending). 그 뒤 조회는 200 STALE로 돌아왔지만 요청마다 0.7~2.7초가 걸렸다(`StudyroomLatencyP95High` firing).
- 원인: AI가 쓴 `/readyz`는 `DEGRADED_MODE`에서도 응답 전에 DB 연결을 시험한다(`SELECT 1`, connect 3초·read 5초 제한). 결과와 관계없이 Ready로 답하도록 했지만, 답이 나오기 전에 readiness 프로브 제한 시간(2초)이 먼저 끝났다. 조회 경로도 DB 장애를 기억하지 않아, 요청마다 DB를 먼저 시도하고 실패한 뒤에야 stale 사본으로 응답했다.
- 놓친 이유: 로컬 시험(`degrade_test.py`)은 DB **컨테이너**를 멈췄다. 그러면 연결이 즉시 거부되어(RST) 제한 시간이 드러나지 않는다. 클라우드에서 VM을 멈추면 패킷에 응답이 없어 제한 시간을 끝까지 기다린다. "멈춤"을 흉내 내는 방식이 실제 장애와 달랐다.
- 확인 방법: Prometheus `kube_pod_status_ready`(Ready 파드 2 → 0 → 2), `up{job="db-node"}`, `ALERTS` 이력, 같은 경로를 10초 제한으로 다시 잰 지연(0.7~1.9초), readyz 코드와 프로브 설정(timeout 2초)을 대조했다.
- 조치: 사용자에게 보고하고 앱 수정(readiness는 DB를 기다리지 않음 + DB 서킷 브레이커)을 제안했다. 사용자가 일정상 적용하지 않기로 결정 → S1b·리포트에 남은 위험으로 기록.
- 교훈: 장애 주입은 실제 장애와 같은 **실패 방식**(거부인지, 무응답인지)으로 해야 한다. 프로브가 의존성을 검사하면 그 의존성의 제한 시간이 프로브 제한 시간보다 짧은지 확인한다.

### 사례 25. 확인하지 않은 배치를 근거로 "컨트롤 Small은 모니터링 스택을 못 버틴다"고 씀
- 상황: 리포트 7장의 비용 대안 거절 이유에 위 문장을 넣고, 메모리 사용률은 `[측정 필요]`로 남겼다.
- 실제: destroy 전에 Prometheus로 재 보니 Prometheus·Alertmanager·Grafana·operator·kube-state-metrics가 모두 **워커**에 있었다. 컨트롤 노드에는 node-exporter(DaemonSet)뿐이고 메모리는 최대 약 1.55 GiB(40.5%)였다.
- 원인: 파드가 어느 노드에 뜨는지 확인하지 않고 "컨트롤에 모니터링이 함께 있다"고 가정했다.
- 확인 방법: `kubectl -n monitoring get pods -o wide`, `1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes`(`evidence/cluster/control-memory-backup.txt`).
- 조치: 거절 이유를 실측에 맞게 고쳤다(Small 사양의 여유는 확인하지 않았고, 컨트롤 1대라 시험하지 않음).
- 교훈: 거절 이유도 주장이다. 배치처럼 바로 확인할 수 있는 사실은 문장을 쓰기 전에 확인한다.

### 사례 26. 값을 확인하지 않은 환경 변수로 임시 파일 경로를 만들고, 위치를 틀리게 설명
- 상황: 재구축 뒤 멱등성 확인에서 plan 출력을 `"$TMP/plan-<단계>.txt"`에 저장했다. `$TMP`는 이 셸에서 정한 적이 없는 변수다.
- 문제: 정리하려고 사용자에게 알리지 않고 `rm`을 실행하려다 거절당했다. 이유를 물었을 때 "빈 값이라 Git 최상위 폴더에 생겼다"고 설명했는데, 실제로는 Git Bash가 `TMP`를 Windows 사용자 임시 폴더로 정해 두어 그곳에 있었다. plan 출력 전체(IP 포함 가능)가 저장소 밖에 남았다.
- 확인 방법: `echo "$TMP"`, `ls`로 실제 위치를 확인한 뒤 사용자 동의를 받고 두 파일만 지웠다. 증빙은 IP를 가린 요약(`evidence/rebuild/idempotency.txt`)만 남겼다.
- 교훈: 경로에 쓰는 변수는 직접 만들거나(`mktemp -d`) 값을 먼저 확인한다. 정리용이라도 삭제는 무엇을 왜 지우는지 먼저 말한다. 원인을 설명할 때도 추측 대신 확인한 사실만 말한다.

<!-- 클러스터 배포·측정 중 발견되는 사례를 계속 추가한다 -->
