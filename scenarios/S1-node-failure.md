# S1 장애 — 워커 노드 1대 정지

> 상태: **설계·코드·절차 완료 / 측정 대기**(클러스터 배포 후 아래 절차대로 측정하고 `[측정 필요]` 칸을 채운다)
> 14주차 실습 Part A(worker 1 → 2, 분산 + PDB, 같은 장애 다시 주입)를 이 서비스에 적용했다.

## 1. 상황 설정과 대응 목표

| 항목 | 내용 |
|---|---|
| 상황 | 시험 기간 평일 오전, 워커 VM 1대가 멈춘다(하이퍼바이저 장애·OOM 등을 콘솔 "정지"로 재현) |
| 사용자 영향(개선 전 예상) | 워커가 1대뿐이라 앱·Redis가 모두 그 노드에 있다 → **전면 중단**, VM을 다시 켤 때까지 계속 |
| 대응 목표 | ① 클라이언트 측 연속 실패 ≤ 60초(살아 있는 진입점 기준) ② 데이터 손실 0(DB는 클러스터 밖) ③ 5분 안에 정상 용량(파드 2개) 복구 ④ 사람 개입 없이 완화 |
| 오류 예산 관점 | 99.5%/30일의 시간 환산 예산은 216분(균일 요청 가정). 장애 구간의 요청 성공률과 연속 실패 시간을 각각 기록한다 |

## 2. 개선 전후 구성

| 구분 | 개선 전 (기준선) | 개선 후 |
|---|---|---|
| 워커 | 1대 고정 (`worker_size = 1`) | 주간 2대·야간 1대 (`node_autoscaling = true`, min 1, max 2) — 주간 2대는 노드 예약 파드로 보장 |
| 앱 파드 배치 | 같은 노드에 2개 | 노드별 1개(topology spread, ScheduleAnyway) |
| 노드 장애 시 재스케줄 | 기본 300초 대기 | 30초(`toleration_seconds = 30`) |
| 이미지 | 태그 + `Always` pull(레지스트리 의존) | 태그 + 다이제스트 + `IfNotPresent` |
| PDB | `min_available = 1` (파드 1개일 때 drain 불가) | `max_unavailable = 1` |
| 진입점 | 노드 IP 하나 | 노드 IP 여러 개(아래 측정은 살아 있는 노드·컨트롤 노드로 들어간 경로를 따로 기록) |

Terraform 변경(코드에 반영 완료, 값만 바꿔 적용)
```hcl
# terraform/infra/terraform.tfvars  (개선 전: worker_size = 1)
node_autoscaling = true
node_min_size    = 1
node_max_size    = 2
```
```diff
# terraform/platform/app.tf (요지)
-          image_pull_policy = "Always"
+          image_pull_policy = "IfNotPresent"          # 이미지는 …@sha256:… 로 고정
+        toleration { key = "node.kubernetes.io/unreachable" … toleration_seconds = 30 }
# PDB
-    min_available = "1"
+    max_unavailable = "1"
# terraform/platform/scaling.tf: node-reserve(우선순위 -1 pause 파드, 노드별 1개) + reserve-day 06:30 / reserve-night 01:00
```
plan 확인: `size` 변경이 `~ update in-place`인지 본다. `-/+`(replace)면 apply하지 않는다(14주차 A1 주의 사항과 같다).

## 3. 사전 준비 (측정 당일)
```bash
export KUBECONFIG=~/.kube/studyroom.config
mkdir -p evidence/s1
kubectl get nodes -o wide                 # 워커 2대 Ready 확인(주간)
kubectl -n studyroom get pods -o wide     # 앱 파드가 서로 다른 노드인지 확인
# 터미널 1: 클라이언트 측 SLI (진입점 3개: 컨트롤 노드, 워커1, 워커2)
bash scripts/probe.sh evidence/s1/after-probe.csv http://<CP_IP>:30080 http://<W1_IP>:30080 http://<W2_IP>:30080
# 터미널 2: 노드·파드 상태
bash scripts/node-watch.sh evidence/s1/after-nodes.csv 5
# 터미널 3: 이벤트
kubectl -n studyroom get pods -o wide -w | tee evidence/s1/after-pods.log
```

## 4. 절차 (개선 전 → 개선 후 각각 1회)
| 단계 | 명령 / 행동 | 기록 |
|---|---|---|
| 주입 | 콘솔 > 인스턴스 > 앱 파드가 있는 워커 VM **정지** | `scripts/mark.sh evidence/s1/after-timeline.csv inject "<워커 이름> 정지"` |
| 감지 | probe에서 첫 실패(000/5xx), `kubectl get nodes`에서 NotReady | `mark.sh … detect` |
| 완화 | (개선 후) 실패가 멈추고 살아 있는 노드의 파드만 응답 | `mark.sh … mitigate` |
| 복구 | 대체 파드 Running·Ready → 파드 2개(정상 용량) | `mark.sh … recover` |
| 원상 복구 | VM 다시 시작, 노드 Ready | `mark.sh … verify` |

개선 전 측정은 `node_autoscaling = false`, `worker_size = 1`로 같은 절차를 진행하고 `evidence/s1/before-*`에 남긴다. 두 시험에 같은 컨트롤 노드 진입점을 포함하고, 진입점 순번과 워커의 역할을 기록한다. 워커 수 외 다른 설정도 바꿨다면 변경 목록을 기재한다. 정지·재시작 이벤트, API 파드 배치와 Ready 복구 시각의 캡처를 남긴다.

## 5. 예상 동작과 측정 항목

예상(쿠버네티스 동작 기준, 측정으로 확인한다)
1. VM 정지 → kubelet 하트비트 끊김 → 노드 NotReady까지 약 40~50초(node-monitor-grace-period, 버전에 따라 다름)
2. 그동안 죽은 파드 IP가 엔드포인트에 남아 일부 요청이 실패한다(kube-proxy가 무작위로 고르므로 약 절반)
3. NotReady가 되면 파드가 엔드포인트에서 빠짐 → 실패 멈춤(= 완화)
4. 30초 뒤(toleration) 파드 축출 → 남은 노드에 대체 파드 → Ready(= 복구)
5. 노드 예약 파드는 남은 노드에 자리를 못 잡아 Pending → 오토스케일러는 최대(2대)에 걸려 대기, VM이 돌아오면 해소

| 지표 | 개선 전 | 개선 후 | 출처 |
|---|---|---|---|
| 연속 실패 최장(살아 있는 진입점) | `[측정 필요]` | `[측정 필요]` (목표 ≤ 60초) | `python scripts/probe-summary.py evidence/s1/before-probe.csv`, after 파일도 별도 실행 |
| 장애 구간 가용성(probe 성공률) | `[측정 필요]` | `[측정 필요]` | 같은 출력 |
| 감지까지(주입 → 첫 실패/NotReady) | `[측정 필요]` | `[측정 필요]` | timeline |
| 완화까지(주입 → 실패 멈춤) | `[측정 필요]` | `[측정 필요]` | timeline + probe |
| 정상 용량 복구(주입 → 파드 2개 Ready) | VM 재시작 후 `[측정 필요]` | `[측정 필요]` (목표 ≤ 5분) | pods.log |
| 데이터 손실 | `[측정 필요]` | `[측정 필요]` (목표 0건) | 같은 테스트 예약의 장애 전후 존재 여부 |
| 시간 기준 오류 예산 소진율(%) | `[측정 필요]` | `[측정 필요]` | (다운타임 분 ÷ 216분) × 100 |

## 6. 포스트모템 (측정 후 완성)

**요약**: `[측정 후 1~2문장: 언제, 무엇이, 얼마 동안, 몇 %의 요청이 실패]`

**타임라인**: `evidence/s1/after-timeline.csv`를 표로 옮긴다(분 단위).

**근본 원인(설계)**
- 워커 1대에 모든 상태 없는 파드가 몰려 있어 노드가 SPOF였다(리포트 2.3 SPOF 표).
- 비용 1순위라 워커를 1대로 두었지만, 주간(이용 시간)과 야간을 구분하지 않아 "항상 싸게 = 항상 위험"이었다.

**재발 방지(적용)**
- 주간 워커 2대 + 노드별 분산, 야간 1대(비용 유지): CKS 노드 오토스케일링 + 노드 예약 파드 + 시간대별 CronJob
- 노드 장애 시 재스케줄 30초, 이미지 다이제스트·IfNotPresent(레지스트리 장애와 무관하게 재시작)
- 알림: `StudyroomNoReadyPods`(page), 오류 예산 빠른 소진(page)

**남은 위험**
- 컨트롤 플레인 1대(SPOF): 컨트롤 노드가 죽으면 새 스케줄링·오토스케일링이 멈춘다(이미 떠 있는 파드는 계속 동작). 3대로 늘리면 주간 12 vCPU로 자원 한도(10 vCPU)를 넘어 수용(리포트 1.2).
- 야간(01~07시)에는 워커 1대라 노드 장애 시 전면 중단 — 이용이 거의 없는 시간대의 오류 예산으로 수용(리포트 1.2 트레이드오프).
- 진입점이 노드 IP라 사용자가 접속한 노드가 죽으면 그 사용자는 다른 IP로 바꿔야 한다(LoadBalancer 미지원, 11주차). 리포트 2.4 대안 비교 참고.
