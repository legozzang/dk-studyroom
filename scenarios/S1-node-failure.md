# S1 장애 — 워커 노드 1대 정지

> 상태: **측정 완료**(2026-12-12 클러스터, 개선 전 05:20~05:30 UTC · 개선 후 06:02~06:26 UTC). 결과는 5장 표, 원자료는 `evidence/s1/`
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
| 연속 실패 최장(살아 있는 진입점) | **360초**(05:22:59~05:28:59 UTC). 살아 있는 진입점(1 = 컨트롤 노드)도 같은 시간 실패: 파드가 모두 정지한 워커에 있었음 | **8초**(입구 3 = 살아 있는 워커) · 21초(입구 1 = 컨트롤 노드), 목표 ≤ 60초 **충족**. 정지한 노드의 입구 2는 VM 복구까지 557초(노드 IP 진입점의 한계, 아래 남은 위험) | `python scripts/probe-summary.py evidence/s1/before-probe.csv`, after 파일도 별도 실행 |
| 장애 구간 가용성(probe 성공률) | 39.53%(05:22~05:30 UTC 집계 창, 진입점별 172회 중 68회 성공. 실패 104회는 전부 장애 구간) | 주입~완화(06:16:26~06:17:19) 살아 있는 입구 1·3 각각 10/16(62.5%), 06:16~06:26 전체 창 96.94%(196회 중 190회) | 같은 출력 |
| 감지까지(주입 → 첫 실패/NotReady) | 첫 실패 즉시(05:22:59), NotReady 약 43초(05:23:42 표본) | 첫 실패 즉시(06:16:26), NotReady 약 51초(파드 Ready=false 06:17:17, node-watch 06:17:19 표본) | timeline |
| 완화까지(주입 → 실패 멈춤) | 완화 없음: 05:24:16에 api 파드가 축출됐지만 대체 파드 2개가 갈 노드가 없어 Pending. VM을 다시 켤 때까지 중단 | **약 53초**(06:17:19 이후 입구 1·3 실패 0). NotReady로 죽은 파드가 엔드포인트에서 빠진 시점 | timeline + probe |
| 정상 용량 복구(주입 → 파드 2개 Ready) | 6분 1초(05:29:00). VM을 4분 30초 뒤(05:27:29) 시작한 경우 → VM 시작 후 노드 Ready 47초, 서비스 응답 90초. **복구 시간 = 사람이 VM을 되살리는 시간 + 약 1분 30초** | **1분 33초, 자동**(06:17:52 축출 → 대체 파드 lksb9가 …7b3에서 06:17:59 Ready). 목표 ≤ 5분 충족. 사람 개입 없음 | pods.log |
| 데이터 손실 | 0건(시험 예약 id 49706이 장애 전후 모두 존재, `before-dataloss-*.json`). 예약은 클러스터 밖 DB VM에 있다. Redis는 재시작(RESTARTS 1)돼 캐시가 비었지만 캐시라 손실이 아니다 | 0건(시험 예약 id 49707 장애 전후 존재, `after-dataloss-*.json`) | 같은 테스트 예약의 장애 전후 존재 여부 |
| 시간 기준 오류 예산 소진율(%) | 2.78%(6분 ÷ 216분). 정지 시간을 사람이 정했으므로 실제 장애에서는 VM 복구가 늦을수록 커진다 | 약 0.15%(계산값: 부분 장애 53초 × 살아 있는 입구 실패율 37.5% ≈ 20초 ÷ 216분). 개선 전 2.78%의 약 1/18 | (다운타임 분 ÷ 216분) × 100 |

개선 전 측정 기록(2026-12-12 UTC 05:20~05:30, 워커 1대 `worker_size = 1`, `node_autoscaling = false`): `evidence/s1/before-probe.csv`(1 = 컨트롤 노드, 2 = 워커 진입점), `before-nodes.csv`(5초), `before-pods.log`(IP 가림), `before-timeline.csv`, `before-probe-summary.txt`. platform은 개선 후 설정(toleration 30초, 다이제스트·`IfNotPresent`, PDB `max_unavailable = 1`)이 이미 적용된 상태다. 즉 개선 전후의 차이는 **워커 수(1 → 주간 2)** 하나다(4장 "변경 목록" 요구). timeline의 inject(05:23:06)는 사용자 명령이 경로 오류로 실패해 늦게 기록한 값이다. 그래서 주입 시각은 probe 첫 실패(05:22:59) 이전으로 본다.

개선 후 측정 기록(2026-12-12 UTC 06:02~06:26, `node_autoscaling = true`, 워커 2대, api 파드 노드별 1개): `evidence/s1/after-probe.csv`(1 = 컨트롤 노드, 2 = 정지한 워커 …f10, 3 = 살아 있는 워커 …7b3), `after-nodes.csv`, `after-pods.log`, `after-timeline.csv`, `after-probe-summary.txt`. 개선 전과 같은 워커(…f10)를 정지했다. 측정 전 api 파드 2개가 한 노드에 있어 하나를 지워 다시 배치했다(분산 규칙 ScheduleAnyway는 이미 뜬 파드를 옮기지 않는다).

관찰:
- 입구 1이 처음 21초 연속 실패한 것은 서비스가 요청마다 엔드포인트를 무작위로 고르기 때문이다(`sessionAffinity=None`). 실패 요청이 2초 제한 시간을 채워 probe 간격이 약 3.5초로 늘었고, 6회 연속 실패할 확률은 약 1.6%다.
- Redis(…f10)는 기본 toleration 300초 뒤 …7b3에 다시 떴다. 그동안 api는 캐시 없이 DB로 응답했고 5xx는 없었다(probe 실패는 모두 연결 시간 초과 000).
- **CKS 노드 VM은 콘솔에서 개별 시작 버튼이 없다.** 정지된 노드는 인스턴스 목록 기본 보기에서도 보이지 않았고, Kubernetes 클러스터 화면의 Instances 탭에서만 Stopped로 보였다. 클러스터 상태는 Running → Alert가 됐다. 런북: Kubernetes → 클러스터 → Instances에서 상태 확인 → 클러스터 단위 동작(또는 API `startVirtualMachine`)으로 복구.
- Cluster Autoscaler 로그에 `Removing unregistered node … Unable to find node` 경고가 10초마다 반복됐지만 실제 삭제는 없었다(CloudStack VM ID와 노드 이름 매칭 문제로 보인다).
- VM 복구 뒤에도 api 파드 2개는 …7b3에 남는다(다음 날 07:00 hpa-day나 다음 배포 때 다시 분산). 다음 개선: descheduler(RemovePodsViolatingTopologySpreadConstraint).

## 6. 포스트모템 (측정 후 완성)

**요약**: 2026-12-12 15:16 KST(06:16 UTC) 워커 …f10 VM을 정지했다. 개선 후 구성에서는 살아 있는 입구의 요청이 약 53초 동안 37.5% 실패했다(최장 연속 8~21초). 그 뒤 실패가 멈췄고, 1분 33초 뒤 사람 개입 없이 파드 2개로 복구됐다. 같은 장애가 개선 전(워커 1대)에는 360초 전면 중단이었고 VM을 다시 켤 때까지 복구되지 않았다. 데이터 손실은 두 경우 모두 0건이다.

**타임라인**(개선 후, UTC. 원자료 `evidence/s1/after-*`)

| 시각 | 경과 | 사건 |
|---|---|---|
| 06:16:26 | 0:00 | 워커 …f10 VM 정지 → 첫 실패(모든 입구, 요청이 죽은 파드로 감) |
| 06:17:17 | 0:51 | 노드 NotReady, 죽은 파드 Ready=false |
| 06:17:19 | 0:53 | 살아 있는 입구 1·3 실패 멈춤(완화) |
| 06:17:52 | 1:26 | toleration 30초 경과 → api 파드 축출, 대체 파드 생성(…7b3) |
| 06:17:59 | 1:33 | 대체 파드 Ready → 정상 용량 2개(복구, 자동) |
| 06:22:24 | 5:58 | Redis·모니터링 파드 축출(기본 toleration 300초) → …7b3에 재생성 |
| 06:24:40 | 8:14 | 클러스터 단위로 VM 재시작 시작(콘솔에 노드 개별 Start 없음) |
| 06:25:23 | 8:57 | 노드 …f10 Ready |
| 06:25:43 | 9:17 | 입구 2 응답 복구 |
| 06:26:06 | 9:40 | 옛 파드 정리 완료. 이후 클러스터 상태 Alert → Running(`terraform plan -refresh-only` 변경 없음으로 확인) |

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
- 측정으로 확인: 정지한 노드의 입구(2)는 VM 복구까지 557초 동안 응답하지 않았다. 다른 입구로 바꾼 사용자는 53초 뒤부터 정상 응답을 받는다.
- CKS 노드 VM은 콘솔에서 개별 시작이 안 되고, 정지 상태에서는 인스턴스 기본 목록에서도 보이지 않는다. 복구 절차(Kubernetes → 클러스터 → Instances, 클러스터 단위 동작 또는 API)를 런북에 둔다.
- 노드 복구 뒤 api 파드가 한 노드에 남는다(재분산 없음). 다음 개선: descheduler.
