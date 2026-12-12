# S6 비용 — 가용성을 올리면서 늘어난 VM 비용을 노드 수 자동 조절로 줄인다

> 상태: **설계 계산과 정책 시험 완료** / VM 수 변화와 비용 실측 대기(`[측정 필요]`, 배포 후 24시간 이상 기록)
> 증거: `scripts/cost-report.py plan` 출력(아래 3장), `evidence/policy/plan-fixtures.txt`, `evidence/policy/hcl.txt`

## 1. 상황 설정과 대응 목표

| 항목 | 내용 |
|---|---|
| 상황 | S1 대응으로 워커를 1대 → 2대 고정으로 늘리자 VM-시간이 33% 늘었다(2,160 → 2,880 VM-시간/월). 학과 예산 담당자가 "가용성은 유지하되 비용 증가를 줄여 달라"고 요청한다. 동시에, 누군가 실수로 노드를 늘리는 변경(예: 워커 4대, Large 오퍼링)이 들어올 위험도 막아야 한다 |
| 왜 이 서비스에서 의미가 있나 | 스터디룸은 운영 시간이 있다(07~24시 예약, 01~07시 이용 거의 없음). 사용량이 시간대별로 뚜렷해 "항상 최대"로 둘 이유가 없다 |
| 대응 목표 | ① 워커 2대 고정 대비 VM-시간 6% 이상 절감(워커 1대 운영 실효 시간이 하루 최소 5시간 46분 필요) ② 주간(07~01시) 노드 1대 장애 허용 유지 ③ 비용 상한을 넘는 변경은 apply 전에 차단 ④ 매일 자동 전환 |

## 2. 설계

### 왜 파드 축소만으로는 안 되는가
처음 구현(AI 초안)은 야간에 HPA 최소 파드를 2 → 1로만 줄였다. 하지만 **비용은 VM 단위**로 나가므로 파드가 줄어도 워커 VM 2대는 그대로 켜져 있어 절감이 0이었다(ai-log 사례). 12주차 이론 12-2의 구분 그대로, 파드 수는 HPA, **노드 수는 Cluster Autoscaler**의 일이다.

### 구성 (코드 반영 완료)
```mermaid
sequenceDiagram
    autonumber
    participant Cron as CronJob(Asia/Seoul)
    participant Res as node-reserve(pause, 우선순위 -1)
    participant HPA as HPA(studyroom-api)
    participant CA as Cluster Autoscaler(CKS)
    participant VM as 워커 VM
    Note over Cron,VM: 06:30 주간 준비
    Cron->>Res: replicas 0 → 2 (노드별 1개 강제)
    Res-->>CA: 1개 Pending(자리 없음)
    CA->>VM: 워커 1 → 2 (ScaleKubernetesCluster)
    Note over Cron,VM: 07:00 주간
    Cron->>HPA: minReplicas 1 → 2 (새 파드는 분산 규칙으로 새 노드에)
    Note over Cron,VM: 01:00 야간
    Cron->>HPA: minReplicas 2 → 1
    Cron->>Res: replicas 2 → 0
    CA->>VM: 빈 워커 감지(약 10분) → 워커 2 → 1
```

| 구성 요소 | 파일 | 역할 |
|---|---|---|
| CKS 노드 오토스케일링 | `terraform/infra/main.tf` (`autoscaling_enabled`, `min_size = 1`, `max_size = 2`) | 노드 수를 실제로 바꾸는 주체(CloudStack이 클러스터에 Cluster Autoscaler 배포) |
| 노드 예약 파드 | `terraform/platform/scaling.tf` (`node-reserve`, PriorityClass -1, required anti-affinity) | 주간 노드 2대를 "요청"한다. 다른 파드가 필요하면 먼저 밀려난다 |
| 시간대별 CronJob 4개 | 같은 파일 (`reserve-day 06:30`, `hpa-day 07:00`, `hpa-night 01:00`, `reserve-night 01:00`) | 사람 개입 없이 매일 반복. 서비스 계정은 HPA 하나·Deployment 하나만 get/patch |
| 축소를 막는 요소 제거 | `redis.tf`, `addons.tf`, `app.tf` | emptyDir 파드에 `safe-to-evict`, kube-system PDB(coredns, calico), 앱 PDB `max_unavailable = 1` |
| 비용 지표 | `values/kps-values.yaml` (`cost:worker_nodes:ready`) | Grafana에서 시간대별 워커 수 확인, promtool 시험 통과 |
| 비용 가드레일(정책) | `terraform/policy/studyroom.rego` R5, `plan/plan.rego` P1·W1 | 노드 상한 2, 오퍼링 Small·Medium, 컨트롤 1대. 위반 plan은 apply 전에 실패 |

Terraform 변경
```diff
# terraform/infra/terraform.tfvars
- worker_size      = 2          # 가용성만 고려한 고정 2대(구성 B)
+ node_autoscaling = true       # 구성 C
+ node_min_size    = 1
+ node_max_size    = 2
```
`size`는 provider가 매번 실제 노드 수로 덮어쓴다. 오토스케일링 모드에서는 `size = node_max_size`로 두어, 야간에 plan해도 차이가 "늘리는 쪽(1 → 2)"으로만 나게 했다(안전한 방향). 이 경우는 plan 정책 W1이 경고로 알려 준다.

## 3. 계산(설계 비교) — 실측 아님

`python scripts/cost-report.py plan --night-hours 6 --users 3000` (상시 VM 2대 = 컨트롤 + DB, 월 720시간)

| 구성 | 워커-시간/일 | VM-시간/월 | B 대비 | 노드 1대 장애 허용 |
|---|---|---|---|---|
| A. 워커 1 고정 (개선 전) | 24 | 2,160 | -25.0% | 불가(SPOF) |
| B. 워커 2 고정 | 48 | 2,880 | 기준 | 항상 |
| **C. 오토스케일링(1대로 6시간 유지 가정)** | **42** | **2,700** | **-6.25%** | 주간(07~01시) |
| C. 01:00·06:30에 즉시 전환한다고 가정 | 42.5 | 2,715 | -5.73% | 주간(07~01시) |

- 금액: Solid Cloud는 학생에게 과금하지 않으므로 VM-시간을 1차 지표로 쓴다. 비교 단가 P = 0.052 USD/VM-시간(AWS EC2 t3.medium, 2 vCPU·4 GiB, 서울 리전 Linux 온디맨드, DoiT 가격 집계 https://www.doit.com/compute/spot/ap-northeast-2/t3.medium 2026-12-11 조회 — 공식 요금표로 재확인)로 환산하면 A 112.32 / B 149.76 / **C 140.40 USD/월**, 사용자당 **0.0468 USD/월**(3,000명). `python scripts/cost-report.py plan --night-hours 6 --users 3000 --price 0.052 --currency USD`
- 01:00은 축소 요청 시각이며 06:30은 주간을 위한 사전 확장 요청 시각이다. 두 전환이 즉시 완료되어도 워커 1대 구간은 5.5시간이다. 6% 달성 여부는 CloudStack에서 VM이 실제로 늘고 줄어든 시각으로 판정한다.
- 더 큰 절감(A, -25%)은 가용성(2순위)을 버리는 것이라 택하지 않았다. 리포트 1.2 트레이드오프 참고.

## 4. 정책 가드레일 시험(실측, 2026-12-11)

`evidence/policy/plan-fixtures.txt`, `evidence/policy/hcl.txt`

| 입력 | 내용 | 결과 |
|---|---|---|
| 실제 코드(HCL) | infra, platform 전체 | 196/196 통과 |
| `testdata/bad.tf` | 워커 5대, max 4, XLarge, 태그 없음 등 | 11건 실패(기대대로 차단) |
| `testdata/plan-good.json` | 주간 정상 plan | 12/12 통과 |
| `testdata/plan-bad.json` | size 3, max_size 4, Large, 컨트롤 3대, 태그 누락 등 | 11건 실패(기대대로 차단) |
| `testdata/plan-night-drift.json` | 야간 plan(size 1 → 2) | 통과 + 경고 1건(W1) |

실제 plan 검사 순서: `scripts/policy-plan.sh infra` → 통과 시 사람이 `terraform apply tfplan`. CI(`.github/workflows/iac-check.yml`)는 위 시험을 push마다 반복한다.

## 5. 실측 절차와 결과 — 배포 후 수행(하루 이상)

```bash
# 1) 구성 C 적용(주간에): scripts/policy-plan.sh infra → apply, scripts/policy-plan.sh platform → apply
# 2) 하루 이상 기록 (5분 간격)
scripts/node-watch.sh evidence/s6/nodes.csv 300
# 3) 전환 시각 표시
scripts/mark.sh evidence/s6/timeline.csv night "01:00 CronJob 실행 확인"   # kubectl -n studyroom get jobs
# 4) 계산
python scripts/cost-report.py measured evidence/s6/nodes.csv --users 3000 --price 0.052 --currency USD
```
축소가 안 될 때 원인 확인(배포 이름은 `kubectl -n kube-system get deploy`로 확인): `kubectl -n kube-system logs deploy/cluster-autoscaler | grep -i "not be removed\|scale-down"`
(흔한 원인: PDB 여유 0, 로컬 저장소(emptyDir) 파드, kube-system 파드 — 모두 코드로 조치해 두었다)

| 지표 | 구성 B(계산) | 구성 C 실측 | 출처 |
|---|---|---|---|
| 평균 워커 수(하루) | 2.00(고정 기준) | `[측정 필요]` | 노드 관측값과 CloudStack VM 이력 |
| 월 환산 VM-시간 | 2,880(고정 기준) | `[측정 필요]` | cost-report measured 및 VM 이력 |
| 월 비교 비용 / 사용자당 비용 | 149.76 USD / 0.0499 USD(비교 단가 기준) | `[측정 필요]` | 같은 출력 |
| 야간 축소 완료 시각(01:00 기준 지연) | — | `[측정 필요]` | nodes.csv |
| 주간 확장 완료 시각(06:30 기준 지연) | — | `[측정 필요]` (07:00 전 완료 목표) | nodes.csv |
| 주간 SLO 영향(전환 구간 실패 요청) | — | `[측정 필요]` | probe.sh |

## 6. 포스트모템

**근본 원인**: 비용 단위(VM)와 조절 단위(파드)가 어긋났다. 파드를 줄이는 것은 "비용을 줄이는 것처럼 보이는" 조치였다. 또한 노드 수 상한이 사람의 주의에만 맡겨져 있었다.

**재발 방지**
| 조치 | 상태 |
|---|---|
| 노드 수를 조절하는 주체(Cluster Autoscaler)를 켜고, 축소를 막는 요소(PDB·로컬 저장소)를 제거 | 완료 |
| 비용 지표(`cost:worker_nodes:ready`)를 대시보드에 — "파드 수"가 아니라 "VM 수"를 본다 | 완료 |
| 비용 상한 정책을 plan 단계에서 자동 검사(apply 전 차단) | 완료 |
| 하루 이상 실측으로 계산값 확인 | 배포 후 |

**남은 위험과 다음 단계**
- 06:30 확장이 실패하면(예: VM 한도·CloudStack 오류) 주간에 워커 1대로 운영된다 → node-reserve 파드가 Pending으로 남으므로 알림 대상(다음 개선: `kube_pod_status_phase{phase="Pending"}` 15분 지속 ticket).
- CKS 오토스케일러는 CloudStack이 관리하는 구성 요소라 세부 설정(축소 대기 시간 등)을 Terraform으로 바꿀 수 없다 → 리포트 3장 "provider 미지원 항목"에 기재.
- 이용 통계가 쌓이면 주말·방학 일정에 맞춰 CronJob 일정을 늘려 절감 폭을 키울 수 있다.
