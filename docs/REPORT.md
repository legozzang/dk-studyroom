# dk-studyroom — 학내 스터디룸 예약 서비스 인프라 설계·구축 리포트

인프라 설계 및 구축 (2026-2) 최종 과제 · 32222871 유지훈

- 우선순위: **1순위 비용 효율, 2순위 가용성**
- 환경: Solid Cloud(Apache CloudStack) · CKS 쿠버네티스 1.32.5 · Terraform(cloudstack 0.5.0, kubernetes 2.38.0, helm 2.17.0)
- 저장소: README 참고 / 수치 표기 원칙: 실측값은 근거 파일을 함께 적고, 클러스터 배포 후 측정할 값은 `[측정 필요]`로 남겼다(지어낸 수치 없음).

---

## 0. 요약

| 구분 | 내용 |
|---|---|
| 문제 | 학과 스터디룸 10실을 종이·메신저로 예약해 중복·노쇼·시험 기간 혼잡이 반복된다 |
| 해결 | 웹 예약 서비스 + 작은 예산으로 운영할 수 있는 쿠버네티스 인프라(VM 3~4대) |
| 비용 설계 | 주간 워커 2대·야간 1대로 **노드 수 자체를 자동 조절**(CKS 오토스케일링 + 노드 예약 파드 + 시간대별 CronJob), 비용 상한을 Policy as Code로 apply 전에 차단 |
| 가용성 설계 | 주간 노드 1대 장애 허용(파드 분산·PDB·빠른 재스케줄), DB 장애 시 **조회 유지**(stale 캐시, 5주차 Graceful Degradation), 15분 백업 + 오프사이트 사본 |
| 보안 | NetworkPolicy 기본 차단, DB·SSH 접근 대역 최소화, 비루트·읽기 전용 컨테이너, 이미지·Action 다이제스트/SHA 고정, 의존성 해시 고정 |
| 검증(실측, 로컬) | 기능 점검 18/18 · DB 정지 시 빈 방 조회 0/20 → 20/20 · 이미지 조치 가능 취약점 12 → 0 · Checkov 실패 6 → 0 · 정책 HCL 196/196, 위반 코드 11건 차단 · 알림 규칙 단위 시험 통과 |
| 시나리오 | S1(워커 노드 장애), S1-b(DB VM 장애·복원), S5(긴급 취약점 — 실측 완료), S6(비용) |

---

## 1. 기획: 서비스, 고객, 우선순위, 요구사항

### 1.1 문제와 사용자
| 사용자 | 규모 | 하는 일 | 불편(현재) |
|---|---|---|---|
| 재학생 | 약 3,000명(소프트웨어융합·법정 계열 학과 가정) | 빈 방 조회, 1시간 단위 예약·취소 | 빈 방을 알려면 직접 가 보거나 단톡방에 묻는다. 중복 예약 분쟁 |
| 학과 사무실 관리자 | 2~3명 | 예약 현황 확인, 장애 시 문의 응대 | 수기 장부 관리, 시험 기간 문의 폭주 |

서비스 범위(앱 `app/main.py`): 2개 건물 10실, 09~21시 시작 1시간 단위 13칸/일, 오늘부터 14일 뒤까지 예약. 같은 방·날짜·시간은 DB 유일 제약으로 한 건만(동시 요청도 409). 지난 시간·범위 밖 날짜는 422.

### 1.2 우선순위와 트레이드오프
| 순위 | 선택 | 이유 |
|---|---|---|
| 1 | **비용 효율** | 학과 예산으로 운영하는 교내 서비스. 사용량이 시간대별로 뚜렷하다(야간 거의 0) → "필요할 때만 켜는" 설계가 효과적 |
| 2 | **가용성** | 예약 오픈(자정)·시험 기간에 멈추면 분쟁이 생긴다. 다만 결제·안전 서비스가 아니므로 99.9%가 아닌 99.5% |
| 양보 | 성능은 SLO(p95 300 ms)를 지키는 선까지만. 보안 규제 수준(감사 로그 12개월 등)은 범위 밖 |

얻은 것과 잃은 것
- 야간(01~07시)에는 워커 1대 → 그 시간 노드 장애는 전면 중단으로 이어진다. 이용이 거의 없는 시간이라 오류 예산으로 수용(S1 포스트모템).
- 99.5%(월 216분 중단 허용) → 노드 이중화는 주간만, DB는 복제 없이 백업·복원(RTO 30분)으로 충분하다고 판단. 99.9%(43분)였다면 DB 복제가 필요해 VM 한도를 넘는다.
- 컨트롤 플레인 1대(SPOF) 수용: 한도(VM 4대) 안에서 워커 이중화가 더 큰 효과.

### 1.3 수치 목표 (SLO와 목표)
| 지표 | 목표 | 측정 방법 |
|---|---|---|
| 가용성 SLI | `/api/*` 요청 중 5xx가 아닌 비율 **≥ 99.5% / 30일** (오류 예산 216분) | Prometheus 기록 규칙 `sli:availability:ratio_rate*` |
| 지연 SLI | `/api/*` **p95 < 300 ms** | `sli:latency_p95:5m` |
| 피크 처리량 | **100 RPS**에서 위 두 SLO 충족 | k6 `PROFILE=peak` |
| 노드 1대 장애(주간) | 살아 있는 진입점 기준 연속 실패 ≤ 60초, 정상 용량 복구 ≤ 5분 | S1 |
| DB 장애 | 조회 성공률 ≥ 99%(stale 응답), 예약은 503 안내 | S1-b |
| RPO / RTO | **15분 / 30분** | 백업 주기, 복원 실측(S1-b) |
| 비용 | 워커 2대 고정 대비 VM-시간 -6% 이상, 사용자당 월 비용 산출 | S6, 7장 |
| 보안 | 수정판 있는 HIGH·CRITICAL 0건, 0.0.0.0/0 인바운드 0건 | Trivy, Conftest |

### 1.4 규모 가정과 산정 근거
| 항목 | 가정 | 산정 |
|---|---|---|
| 일 사용자 | 20% (600명) | 시험 기간 평일 기준 |
| 일 요청 | 600명 × 15요청 = 9,000 | 평균 약 0.1 RPS → 평시엔 최소 사양으로 충분 |
| **피크** | 자정(14일 뒤 날짜가 새로 열림)에 10%(300명)가 30초 안에 방 10곳을 조회 | 300 × 10 ÷ 30 = **100 RPS** |
| 여유 | 피크의 3배(300 RPS)까지 한계 탐색 | k6 `PROFILE=stress` |
| 데이터 | 예약 최대 10실 × 13칸 = 130건/일 → 약 4.7만 행/년 | DB 디스크 20 GB로 수년 충분(1행 < 1 KB) |
| 사용 시간대 | 07~01시 사용, 01~07시 거의 없음 | 야간 축소 근거. 자정 피크가 끝난 01시에 축소 시작 |

자원 산정: 앱 파드 요청 CPU 100m·메모리 128 Mi(상한 500m·256 Mi), HPA 2~6개(CPU 60%). Medium 워커(2 vCPU) 1대에 앱 6개 + Redis + 모니터링이 들어가지만, 가용성을 위해 주간에는 2대로 나눈다. 실제 피크 CPU 사용률은 `[측정 필요]`(4장).

---

## 2. 인프라 설계

### 2.1 전체 아키텍처
```mermaid
flowchart TB
    U[재학생 브라우저] -->|VPN · HTTP :30080| NP
    subgraph SC[Solid Cloud · Shared Network]
      subgraph K8S[CKS 클러스터 · 컨트롤 1 + 워커 1~2 · Medium]
        NP[NodePort Service studyroom-api<br/>모든 노드에서 수신, kube-proxy 분산]
        NP --> A1[api 파드 · 노드 A]
        NP --> A2[api 파드 · 노드 B]
        HPA[HPA 2~6 · CPU 60%] -.-> A1
        PDB[PDB maxUnavailable 1] -.-> A1
        A1 & A2 --> R[(Redis 7.4<br/>캐시 + stale 사본)]
        RES[node-reserve 파드<br/>우선순위 -1 · 노드별 1개] -.주간 노드 2대 유지.-> CA[Cluster Autoscaler · CKS]
        CRON[CronJob 06:30/07:00/01:00<br/>scaler SA · 최소 권한] -.-> RES & HPA
        MON[kube-prometheus-stack<br/>SLO 기록 규칙 · 번레이트 알림]
      end
      DB[(DB VM · MariaDB 10.11<br/>ufw · 15분 백업 · node_exporter)]
      A1 & A2 -->|3306 · NetworkPolicy /32| DB
      MON -->|9100 백업·디스크 지표| DB
    end
    DB -.backup-pull.sh 15분.-> PC[관리자 PC · 오프사이트 사본]
    ADM[관리자 · VPN] -->|SSH 22 admin_cidr만| DB
    ADM -->|kubectl port-forward| MON
```

1~7주차 설계 요소의 위치
| 주차 | 요소 | 이 설계에서 |
|---|---|---|
| 3주차 이중화 | 활성-활성 다중 인스턴스 | api 파드 2개 이상, 주간 노드 2대에 분산 |
| 4주차 부하 분산·헬스 체크 | L4 분산, readiness로 제외 | NodePort/kube-proxy, startup·readiness·liveness 분리 |
| 5주차 캐시 | 캐시 어사이드, TTL, 무효화, Graceful Degradation | Redis 30초 TTL + 예약 시 무효화, DB 장애 시 stale 사본 |
| 6주차 운영·관측 | 지표·대시보드·알림, Shared Network 특성 | Prometheus/Grafana, 번레이트 알림, Shared Network 비분리 → ufw·NetworkPolicy |
| 7주차 보안 | 최소 권한, 네트워크 분리, 시크릿 | 8장 |
| 9~14주차 | Terraform·컨테이너·쿠버네티스·관측·장애 대응 | 3장, 4장, 6장 |

### 2.2 워크플로우

**(1) 요청 처리 흐름 — 빈 방 조회**
```mermaid
sequenceDiagram
    participant B as 브라우저
    participant S as NodePort/kube-proxy
    participant P as api 파드
    participant R as Redis
    participant D as MariaDB VM
    B->>S: GET /api/rooms/{id}/availability?date=
    S->>P: Ready 파드 중 하나
    P->>R: GET avail:{id}:{date}
    alt 캐시 HIT (30초 TTL)
        R-->>P: 값
        P-->>B: 200 · X-Cache: HIT
    else MISS
        P->>D: SELECT 예약된 칸
        alt DB 정상
            D-->>P: 행
            P->>R: SETEX 정상(30초) + stale 사본(1시간)
            P-->>B: 200 · X-Cache: MISS
        else DB 장애 (DEGRADED_MODE)
            P->>R: GET stale:avail:{id}:{date}
            P-->>B: 200 · X-Cache: STALE (화면에 "최신이 아닐 수 있음") / 사본 없으면 503
        end
    end
```
예약(POST)은 DB 유일 제약으로 중복을 막고(409), 성공하면 해당 방·날짜 캐시를 지운다. Redis가 죽으면 서킷 브레이커(5초)로 캐시를 건너뛰고 DB로 직접 간다.

**(2) 배포 흐름 — 코드에서 클러스터까지**
```mermaid
flowchart LR
    DEV[코드 변경] --> CI{GitHub Actions<br/>push마다}
    CI --> T1[fmt · validate · Checkov<br/>Conftest HCL·자체 시험·plan fixture<br/>trivy config]
    CI --> T2[이미지 빌드 · 기능 점검 18항목<br/>DB 장애 비교 · trivy image · shellcheck]
    CI --> T3[promtool 규칙 시험]
    CI --> T4[gitleaks 이력 포함]
    T1 & T2 & T3 & T4 --> OK{모두 통과?}
    OK -->|예| PLAN[VPN 안 PC: scripts/policy-plan.sh<br/>plan → JSON → Conftest plan 정책]
    PLAN -->|통과| HUMAN[사람이 plan 읽고<br/>terraform apply tfplan]
    HUMAN --> ROLL[롤링 업데이트<br/>maxUnavailable 0 · maxSurge 1 · preStop 5초]
    OK -->|아니오| FIX[수정]
    PLAN -->|실패| FIX
```
apply는 자동화하지 않는다(안내서 권장: 사람이 plan 확인). CI 러너는 VPN 밖이라 실제 plan은 PC에서 같은 정책으로 검사한다.

**(3) 장애 대응 흐름 — 알림에서 포스트모템까지**
```mermaid
flowchart LR
    AL[알림<br/>FastBurn·NoReadyPods = page<br/>SlowBurn·Stale·DBDown·Disk·Backup = ticket] --> TRI[분류: 범위·영향<br/>Grafana SLI, kubectl get nodes/pods]
    TRI --> MIT[완화<br/>자동: 엔드포인트 제외·재스케줄·stale 응답<br/>수동: VM 재시작·복원 runbook]
    MIT --> REC[복구 확인<br/>readyz·SLI 정상, 용량 2개]
    REC --> PM[포스트모템<br/>타임라인 mark.sh · 근본 원인 · 재발 방지 → Terraform 변경]
```
runbook: `scenarios/S1-node-failure.md`, `scenarios/S1b-db-failure.md` (알림 annotation에 연결).

### 2.3 단일 장애점(SPOF)과 대응
| 구성 요소 | 개선 전 | 개선 후 | 남은 위험 |
|---|---|---|---|
| 워커 노드 | 1대에 모든 파드 → SPOF | 주간 2대 + 노드별 분산 + PDB + 재스케줄 30초 | 야간 1대(수용), 진입 노드 IP 의존 |
| api 파드 | 2개지만 같은 노드 | 노드 분산, readiness, 무중단 롤링 | — |
| DB VM | 장애 시 readiness 실패 → **전 파드 제외** | 조회는 stale 사본, 예약만 503. 백업 15분 + 오프사이트, IP 고정 옵션 | 복제 없음(VM 한도). RTO 30분 |
| Redis | 단일, 장애 시 지연 | 서킷 브레이커로 DB 직접 조회(기능 유지) | 단일(캐시라 수용, 장애 시 DB 부하 증가) |
| 컨트롤 플레인 | 1대 | 1대 | **수용**: 죽으면 새 스케줄링·오토스케일링 중단(떠 있는 파드는 동작) |
| 진입점 | 노드 IP 하나 | 모든 노드 IP에서 수신(NodePort) | LoadBalancer 미지원(11주차) → 사용자가 다른 IP로 접속해야 함 |
| 이미지 레지스트리 | `Always` pull → 재스케줄 시 Docker Hub 의존 | 다이제스트 + `IfNotPresent` | 새 노드 첫 기동은 여전히 pull 필요 |
| 백업 저장소 | DB와 같은 디스크 | + PC 오프사이트 사본(3-2-1 중 2·1) | 클라우드 밖 두 번째 매체는 수동 |

### 2.4 대안 비교와 선택
| 결정 | 대안 | 선택 | 근거(우선순위 기준) |
|---|---|---|---|
| 워크로드 | VM + Nginx LB(1~7주차 방식) / **쿠버네티스(CKS)** | CKS | 파드 수·노드 수 자동 조절(비용), 자가 치유·롤링(가용성). VM 방식은 LB VM이 추가 SPOF·추가 비용 |
| DB 위치 | 클러스터 안 StatefulSet / **별도 VM** | VM | 장애 영역 분리(노드 축소·교체와 무관), 14주차 백업·복원 패턴 그대로, 볼륨 프로비저너 의존 없음 |
| DB 가용성 | Primary-Replica 복제 / **백업 15분 + 복원 + 조회 유지** | 백업 | 복제는 VM 1대 추가(한도 초과). 99.5% 목표에서 RTO 30분이면 충분, 조회는 stale로 유지 |
| 노드 수 | 1 고정 / 2 고정 / **오토스케일 1~2** | 오토스케일 | 1 고정: 가장 싸지만 SPOF(-25%). 2 고정: 안전하지만 야간 낭비. 오토스케일: 주간 안전 + 야간 절감(-6.2%) |
| 주간 2대 보장 방법 | 분산 규칙 DoNotSchedule / **노드 예약 파드(우선순위 -1)** | 예약 파드 | DoNotSchedule은 노드 장애 중 대체 파드를 막는다(ai-log 사례 8) |
| 진입 | LoadBalancer / Ingress(+NodePort) / **NodePort** | NodePort | LoadBalancer는 이 환경에서 `<pending>`(11주차). Ingress도 결국 NodePort가 필요해 구성 요소만 늘어난다 |
| 캐시 | 파드 내부 메모리 / **Redis** | Redis | 파드가 여러 개라 메모리 캐시는 무효화가 안 맞는다(예약 직후 다른 파드가 옛 값). stale 사본 공유 |
| 관측 노출 | NodePort / **port-forward** | port-forward | Prometheus·Alertmanager UI는 인증이 없고 Shared Network는 분리되지 않는다(6주차) |

---

## 3. 구축: Terraform 구성과 재현

### 3.1 구성
2단계로 나눴다. 클러스터가 있어야 kubernetes provider가 동작하기 때문이다(11주차와 같은 구조).

| 단계 | 디렉터리 | 만드는 것 |
|---|---|---|
| infra | `terraform/infra` | SSH 키쌍, CKS 클러스터(컨트롤 1, 워커 1~2, 오토스케일링), DB VM(cloud-init: MariaDB·ufw·백업 cron·node_exporter) |
| platform | `terraform/platform` | 네임스페이스, Secret·ConfigMap, api Deployment·Service·HPA·PDB, Redis, NetworkPolicy 5개, 노드 예약 파드·PriorityClass·CronJob 4개·RBAC, metrics-server·kube-prometheus-stack(Helm), kube-system PDB |

- 변수 `variables.tf`(유효성 검사 포함: 노드 상한 2, 0.0.0.0/0 금지, 이미지 태그+다이제스트 형식), 출력 `outputs.tf` 분리. 실제 값은 `terraform.tfvars`(git 제외), 예시는 `terraform.tfvars.example`.
- platform은 infra의 출력(DB IP, 노드 오토스케일링 여부, 주간 노드 수)을 `terraform_remote_state`로 읽는다.
- provider 버전 고정(`versions.tf`, `.terraform.lock.hcl` 커밋).

Provider가 지원하지 않아 스크립트로 대체한 것
| 항목 | 사유 | 대체 |
|---|---|---|
| kubeconfig 받기 | cloudstack provider에 kubeconfig 데이터 소스 없음 | `scripts/get-kubeconfig.sh`(저장소 밖, 권한 600) |
| Cluster Autoscaler 세부 설정(축소 대기 시간 등) | CKS가 배포·관리, provider에 항목 없음 | 기본값 사용, 동작은 S6에서 측정 |
| 앱 이미지 빌드·푸시 | 인프라 자원이 아님 | `docker build/push`, 다이제스트를 tfvars에 |

### 3.2 재현 방법 (destroy 후 재생성 포함)
README의 "재현 방법"과 같다. 요지:
```bash
cd terraform/infra && terraform init && ../../scripts/policy-plan.sh infra && terraform apply tfplan
scripts/get-kubeconfig.sh <컨트롤 노드 IP>
cd terraform/platform && terraform init && ../../scripts/policy-plan.sh platform && terraform apply tfplan
python -I tests/smoke/smoke_test.py http://<노드 IP>:30080      # 18/18 확인
terraform -chdir=terraform/platform destroy && terraform -chdir=terraform/infra destroy
```
| 확인 항목 | 결과 |
|---|---|
| `terraform fmt -check -recursive` | 통과 (2026-12-11) |
| `terraform validate` infra / platform | 통과 / 통과 |
| apply 소요 시간(infra / platform) | `[측정 필요]` |
| destroy → apply 재생성 후 기능 점검 | `[측정 필요]` (18/18 기대) |
| 첫 배포 후 클러스터 기능 점검 | **18/18 통과** (2026-12-11, 워커 1대 고정, `evidence/cluster/smoke-test.txt`) |
| 서비스 동작(readyz, 파드·HPA) | readyz 200(db·redis·init 모두 true), api 2/2·redis 1/1·재시작 0, HPA `cpu 4%/60%` (`evidence/cluster/readyz.txt`, `platform-status.txt`). Grafana 화면 캡처 `[측정 필요]` |
| 멱등성(apply 직후 다시 plan) | infra·platform 모두 `No changes`, exit 0 (`evidence/cluster/infra-idempotent.txt`, `platform-idempotent.txt`) |
| 첫 배포 중 발견한 결함 | 컨테이너 `run_as_non_root` 누락으로 restricted PSA가 파드 거부 → 수정·정책 R2b 추가 (ai-log 사례 17) |

### 3.3 로컬 검증 환경
클러스터 없이 같은 이미지를 검증하려고 `app/docker-compose.yml`(MariaDB 10.11 — VM과 같은 계열, Redis 7.4.12, 다이제스트 고정)을 둔다. 기능 점검 `tests/smoke/smoke_test.py`(표준 라이브러리만 사용, 18항목)를 로컬·CI·클러스터에서 똑같이 실행한다.

---

## 4. 검증과 수치

### 4.1 로컬 실측 (2026-12-11, docker compose)
| 시험 | 결과 | 근거 |
|---|---|---|
| 기능 점검 18항목(조회, 예약 201·중복 409·없는 방 404·범위 밖 422·지난 시간 422, 캐시 HIT·무효화, 타인 취소 404, 지표) | **18/18** | `evidence/local/smoke-test.txt` |
| DB 정지 시 동작(20회) — 개선 전 / 후 | readyz 0/20 → 20/20, 빈 방 조회 **0/20 → 20/20(STALE)**, 예약 0/20 → 0/20(의도한 503) | `evidence/local/degrade-summary.md` |
| DB 없이 앱 시작 | 8초 뒤 healthz 200·readyz 503·재시작 0, DB 시작 5초 뒤 readyz 200 | `evidence/local/late-db-start.txt` |
| 알림 규칙 단위 시험 | 오류율 10% → FastBurn·SlowBurn 발생, 1% → 없음, 백업 40분 경과 → BackupStale, 디스크 → DBDiskHigh, 비용 지표 = 2 | `tests/prometheus/rules_test.yaml` (promtool 통과) |

### 4.2 부하 테스트와 병목 분석 (클러스터)
도구: k6 2.4.0(`tests/k6/load.js`), 시나리오: 조회 80%·예약 20%, `peak` 100 RPS 5분, `stress` 300 RPS까지 증가. 개선 전후 비교는 캐시(Redis) 유무로 한다(`enable_redis = false`면 캐시 없는 기준선).

| 지표 | 캐시 없음 | 캐시 있음 | 목표 |
|---|---|---|---|
| 100 RPS p95 | `[측정 필요]` | `[측정 필요]` | < 300 ms |
| 100 RPS 오류율 | `[측정 필요]` | `[측정 필요]` | < 0.5% |
| 최대 처리 RPS(p95 < 300 ms 유지) | `[측정 필요]` | `[측정 필요]` | ≥ 100 |
| 캐시 히트율 | — | `[측정 필요]` | — |
| 병목 지점(CPU: api 파드 / DB VM / 네트워크) | `[측정 필요]` | `[측정 필요]` | — |
| HPA 확장(파드 2 → ?) | `[측정 필요]` | `[측정 필요]` | — |

병목 판정 방법: 실행 중 `kubectl top pods/nodes`, Grafana의 DB VM CPU(node_exporter), k6 `dropped_iterations`(0보다 크면 부하 발생기 한계이므로 서버 병목으로 해석하지 않는다).

### 4.3 장애 주입과 페일오버
| 시험 | 지표 | 개선 전 | 개선 후 | 근거 |
|---|---|---|---|---|
| 워커 1대 정지(S1) | 연속 실패 최장 | `[측정 필요]` | `[측정 필요]` | `evidence/s1/` |
| | 정상 용량 복구 | `[측정 필요]` | `[측정 필요]` | |
| DB VM 정지(S1-b) | 빈 방 조회 성공률 | 로컬 0% | 로컬 100% / 클러스터 `[측정 필요]` | `evidence/local/`, `evidence/s1b/` |

### 4.4 SLI·SLO
| SLO | 정의(PromQL 기록 규칙) | 측정 기간 결과 | 달성 |
|---|---|---|---|
| 가용성 ≥ 99.5% | `sli:availability:ratio_rate*` (`/api/*`, 5xx 제외 비율) | `[측정 필요]` | `[측정 필요]` |
| p95 < 300 ms | `sli:latency_p95:5m` | `[측정 필요]` | `[측정 필요]` |

알림(13주차 다중 윈도 번레이트): page = 1시간·5분 모두 14.4배(예산 2%를 1시간에 소진), ticket = 6시간·30분 모두 6배. 그 밖에 NoReadyPods(page), LatencyP95High·ServingStale·DBNodeDown·DBDiskHigh(70%)·BackupStale(30분)·(ticket).

### 4.5 백업·복구와 RPO·RTO
| 항목 | 설계 | 실측 |
|---|---|---|
| 백업 | DB VM cron 15분 `mysqldump --single-transaction` + gzip + sha256 + 메타(행 수), 로컬 보존 2일, 성공 시각·크기·행 수를 지표로 | 백업 스크립트 `bash -n` 통과, 실행 `[측정 필요]` |
| 오프사이트 | `scripts/backup-pull.sh --every 15` → PC | `[측정 필요]` |
| 복원 | `scripts/restore.sh`, `scripts/rpo-rto.sh`로 계산 | RPO `[측정 필요]` (목표 ≤ 15분), RTO `[측정 필요]` (목표 ≤ 30분), 잃은 행 수 `[측정 필요]` |

---

## 5. 보안·DevSecOps

### 5.1 접근 제어·최소 권한·네트워크 분리
| 계층 | 조치 |
|---|---|
| 클러스터 네트워크 | NetworkPolicy 기본 차단(Ingress·Egress) → api: 8000 수신, Redis 6379·DB 3306(/32)·DNS만 송신. Redis: api에서만 수신. scaler: API 서버만 |
| DB VM(ufw) | 22번은 `admin_cidr`(VPN)만. 3306·9100은 `db_client_cidrs`(노드 /32 목록, 미지정 시 Shared Network 대역). 6주차: Shared Network는 다른 사용자와 분리되지 않으므로 호스트 방화벽이 필수 |
| DB 계정 | 앱 전용 계정: `studyroom` DB에만 DML + 스키마 생성·변경 권한(앱이 시작 시 테이블 생성), 접속 호스트는 Shared Network 대역으로 제한. 백업은 VM 안 root 로컬 소켓 접속(원격 root 없음). 다음 단계: 스키마 권한을 마이그레이션 전용 계정으로 분리 |
| 컨테이너 | 비루트(UID 10001), 읽기 전용 루트, capabilities 전부 제거, 권한 상승 금지, seccomp RuntimeDefault, SA 토큰 미마운트, requests/limits 필수 |
| RBAC | CronJob SA는 HPA 1개·Deployment 1개에 get/patch만(resourceNames) |
| 관리 UI | Prometheus·Alertmanager ClusterIP(port-forward), Grafana는 비밀번호(tfvars, sensitive) |

### 5.2 Terraform 정적 분석과 조치
| 도구 | 개선 전 | 개선 후 | 근거 |
|---|---|---|---|
| Checkov 3.2.334 | 실패 6 (다이제스트 2, pull 정책 2, 태그 1, Redis liveness 1) | **실패 0**, 통과 86, skip 7(코드에 사유) | `evidence/static/checkov-before.txt`, `checkov-after-v2.txt` |
| Trivy config 0.58.1 | 0건 | 0건 | 아래 주의 |

Trivy의 Terraform 규칙은 AWS·GCP·Azure 위주라 `cloudstack_*`·`kubernetes_*`를 거의 검사하지 않는다. "0건 = 안전"이 아니라 "검사 대상 아님"이므로 Checkov를 주 도구로 쓰고 Trivy는 Dockerfile·이미지 검사에 쓴다(ai-log 사례 3).

조치하지 않은(skip) 항목과 사유
| 규칙 | 대상 | 사유 |
|---|---|---|
| CKV_K8S_15 pull 정책 Always | api, Redis, node-reserve | 다이제스트 고정으로 같은 이미지 보장. Always는 노드 장애 재스케줄을 레지스트리 가용성에 묶는다(ai-log 사례 12) |
| CKV_K8S_14/43 | api | 이미지가 변수라 정적 분석이 값을 모름. 변수 validation과 Conftest R3·P3가 태그+다이제스트를 강제 |
| CKV_K8S_8/9 | node-reserve | pause 컨테이너는 트래픽·상태가 없다 |

### 5.3 Policy as Code와 파이프라인
직접 정한 규칙(Conftest/OPA): HCL 정책 `terraform/policy/studyroom.rego`(R1~R6), plan 정책 `terraform/policy/plan/plan.rego`(P1~P6, W1)

| 규칙 | 내용 | 이유 |
|---|---|---|
| R1/P3 | 컨테이너 requests·limits 필수 | 노드 과밀·비용 예측 |
| R2 | 비루트, 권한 상승 금지 | 7주차 최소 권한 |
| R2b | 컨테이너 수준에도 `run_as_non_root = true` | provider가 생략 값을 false로 보내 파드 값을 덮어씀 → restricted가 파드 거부(첫 배포 장애, ai-log 사례 17) |
| R3/P3 | `:latest` 금지, 태그+다이제스트 | 10주차 공급망 |
| R4/P4 | 0.0.0.0/0 금지(변수 기본값, NetworkPolicy) | 노출 최소화 |
| R5/P1 | 노드 수 ≤ 2, 오퍼링 Small·Medium, 컨트롤 1대 | **비용 상한·학생 한도** |
| R6/P2 | 인스턴스 필수 태그 project·owner·env | 비용 귀속·정리 |
| P5 | NodePort는 studyroom-api만 | 관리 UI 노출 방지 |
| P6 | Helm 차트 버전 고정 | 재현성 |
| W1(경고) | 오토스케일링 중 size 변경 | 드리프트(ai-log 사례 7) |

시험 결과(2026-12-11): 실제 코드 HCL **196/196 통과**, 위반 시험 코드 `bad.tf` **11건 차단**, plan fixture 정상 12/12·위반 11건 차단·야간 드리프트 경고 1건 (`evidence/policy/`).

파이프라인 `.github/workflows/iac-check.yml`(push·PR마다, apply 없음): terraform(fmt·validate·Checkov·Conftest 3종·trivy config), app(빌드·기능 점검·DB 장애 비교·trivy image·shellcheck), observability(promtool), secrets(gitleaks, 이력 포함). Action은 커밋 SHA, 도구 이미지는 태그+다이제스트로 고정(12주차 12-7, 2026-03 trivy-action 태그 변조 사례). 워크플로 문법은 actionlint 1.7.7로 확인. 실제 GitHub 실행 결과 `[측정 필요: 저장소 공개 후 Actions 캡처]`.

### 5.4 시크릿 관리와 라이선스
- 시크릿(API 키, DB·Grafana 비밀번호)은 `terraform.tfvars`(git 제외)에만, 변수는 `sensitive = true`, 클러스터에는 Secret으로. kubeconfig는 저장소 밖(`~/.kube`, 600). plan JSON은 평문 sensitive 값이 들어 있어 `policy-plan.sh`가 저장소 밖 임시 경로에 만들고 지운다.
- 제출 압축은 `scripts/package.sh`: 커밋된 파일만 `git archive`로 묶고, 그 전에 gitleaks를 저장소·압축 대상 양쪽에 실행. 결과 `[측정 필요: 제출 직전 실행 결과]`.
- 오픈소스 이름·버전·라이선스·출처: `THIRD_PARTY.md`(GPL·AGPL은 수정·재배포 없이 사용).
- 남은 위험: DB 전송 구간 TLS 미적용(같은 Shared Network 안 평문). 다음 단계로 MariaDB `require_secure_transport` + 앱 `ssl` 옵션.

### 5.5 이미지 취약점 (S5)
| | 전 | 후 |
|---|---|---|
| HIGH·CRITICAL 합계 | 59 | 47 |
| 수정판 있는 항목 | **12** (starlette 3, OS 9) | **0** |
남은 47건은 Debian이 수정판을 내지 않은 항목(대부분 컨테이너 안에서 쓰지 않는 util-linux·login 등)이며 비루트·capabilities 제거로 전제 조건이 없다. 근거 `evidence/static/trivy-image-summary.md`.

---

## 6. 시나리오 대응

| 카드 | 문서 | 상태 | 핵심 전후 |
|---|---|---|---|
| **S1** 장애 — 워커 노드 정지 | `scenarios/S1-node-failure.md` | 설계·코드·절차 완료, 측정 대기(VM 4대 승인 필요) | 워커 1 → 주간 2, 재스케줄 300 → 30초, 연속 실패 `[측정 필요]` |
| **S1-b** 장애 — DB VM 정지·소실 | `scenarios/S1b-db-failure.md` | 앱 개선 로컬 실측 완료, 클러스터 측정 대기 | 빈 방 조회 0/20 → 20/20, RPO·RTO `[측정 필요]` |
| **S5** 긴급 취약점 | `scenarios/S5-vulnerability.md` | **실측 완료**(롤링 배포 무중단만 대기) | 조치 가능 취약점 12 → 0, 탐지→재검증 약 10분, 기능 18/18 |
| **S6** 비용 | `scenarios/S6-cost.md` | 계산·정책 시험 완료, 노드 수 실측 대기 | VM-시간 2,880 → 2,700(-6.2%), 비용 초과 plan 차단 |

각 문서는 안내서 요구 5항목(상황·목표, 분 단위 타임라인, 조치·Terraform 변경, 전후 수치, 포스트모템)으로 구성했다. 타임라인은 `scripts/mark.sh`(UTC·KST 동시 기록), 클라이언트 측 SLI는 `scripts/probe.sh`(1초 간격, IP 대신 순번 기록), 노드 수는 `scripts/node-watch.sh`로 남긴다.

---

## 7. 비용과 상용화

### 7.1 비용 구조
Solid Cloud는 학생에게 과금하지 않으므로 **VM-시간**을 1차 지표로 쓴다(모든 VM이 Medium으로 같은 사양). 금액은 비교 단가 P를 넣어 환산한다.

| 구성 | VM 수(주간/야간) | VM-시간/월 | 워커 2 고정 대비 | 월 비용 | 사용자당(3,000명) |
|---|---|---|---|---|---|
| A. 워커 1 고정 | 3 / 3 | 2,160 | -25.0% | 2,160 × P | 0.72 × P |
| B. 워커 2 고정 | 4 / 4 | 2,880 | 기준 | 2,880 × P | 0.96 × P |
| **C. 오토스케일(채택)** | 4 / 3 | **2,700** | **-6.2%** | 2,700 × P | 0.90 × P |
| C 실측 | | `[측정 필요]` | | | |

- 계산: `python scripts/cost-report.py plan --night-hours 6` (상시 컨트롤·DB 2대 + 워커). 실측: `cost-report.py measured`(node-watch 기록 적분).
- 단가 P: `[2 vCPU·4 GiB급 퍼블릭 클라우드 온디맨드 단가와 출처·조회일 기입 필요]`. P가 바뀌어도 구성 간 비율은 같다.
- 비용을 더 줄이는 선택지와 거절 이유: A(-25%)는 주간 SPOF, 컨트롤 Small은 모니터링 스택을 함께 못 버틴다(`[측정 필요: 컨트롤 노드 메모리 사용률]`), DB를 클러스터 안으로 옮기면 VM 1대가 줄지만 노드 축소 때 DB가 함께 흔들린다.

### 7.2 차별점
- **시간대별 노드 수 조절**: 파드가 아니라 VM 수를 줄이는 설계(교내 서비스의 뚜렷한 시간대 패턴 이용), 그리고 그 과정에서 생기는 함정(PDB·드리프트·분산 규칙)을 모두 코드로 처리했다.
- **DB 장애 중에도 조회 유지**: "멈춤"과 "최신이 아님"을 구분해, 사용자는 빈 방을 계속 볼 수 있고 화면이 이를 알려 준다.
- **비용 가드레일**: 노드·오퍼링 상한을 plan 단계에서 자동 검사.

### 7.3 규모가 커질 때(예: 전교 3만 명, 10배)
| 바뀌는 점 | 대응 | 위험 |
|---|---|---|
| 피크 1,000 RPS | 워커 상한 상향(정책 R5·P1 함께 변경), HPA 상한 상향, 예약 오픈 시각 분산(학과별) | 자정 피크에 오토스케일 확장 지연(수 분) → 오픈 전 예약 파드로 미리 확장 |
| DB 쓰기·연결 수 | 커넥션 풀 조정, 읽기 복제본, 관리형 DB | 단일 VM DB가 첫 병목 후보(4.2 측정으로 확인) |
| 진입점 | 실제 L4/L7 로드 밸런서·도메인·TLS(학교 인증서) | 현재 NodePort·VPN 구조는 교내 시범 운영까지만 적합 |
| 가용성 목표 99.9% | DB 복제, 컨트롤 플레인 3대, 야간에도 워커 2대 | 비용 약 2배 — 1순위(비용)와 충돌하므로 이용 데이터로 판단 |
| 개인정보 | 학번 연동(SSO), 접근 기록 보존 | 개인정보 처리 방침·보존 기간 필요(S3 규제 카드 영역) |

---

## 8. AI 활용
상세: `ai-log.md`, 작업 규칙: `CLAUDE.md`

| 항목 | 내용 |
|---|---|
| 도구·방식 | Claude Code(에이전트형). 사람이 주제·우선순위·한도·통과 조건을 먼저 정하고, AI는 `CLAUDE.md` 규칙(시크릿 금지, apply 금지, 통과 조건, 0.0.0.0/0 금지, 태그 고정, 오류 기록) 안에서 코드·문서 초안 작성 |
| 확인 방법 | 정적 검사(fmt·validate·Checkov·Conftest·shellcheck·actionlint), 일부러 틀린 입력으로 정책 시험, 실행 시험(기능 점검 18항목·DB 장애 비교·promtool·helm template·cloud-init 렌더링), provider 소스 코드 확인 |
| AI가 틀린 사례 | **16건** 기록. 대표: 파드만 줄여 비용 절감 0(사례 5), PDB가 노드 축소를 막음(6), provider size 드리프트(7), 가용성용 분산 규칙이 장애 복구를 막음(8), DB 늦은 시작 시 CrashLoop(9), UTC 날짜(10), SSH를 Shared Network 전체에 개방(11), 취약 버전 고정(13), 시험 코드 자체 결함(14), 첫 배포 키페어 충돌·교체 예측 오류(15), CI에서 glob이 호스트에서 펼쳐짐(16) |
| 교훈 | AI는 "그럴듯한 개별 조치"를 잘 만들지만 **조치 사이의 상호작용**(가용성 규칙 ↔ 비용 축소, 보안 권고 ↔ 가용성)을 놓쳤다. 상호작용은 사람이 우선순위로 판단하고 시험으로 확인해야 했다 |

---

## 9. 회고
- 잘한 점: 우선순위(비용 > 가용성)를 설계 결정마다 기준으로 썼다. 측정 전 수치를 지어내지 않고, 로컬에서 검증 가능한 것은 모두 실측으로 남겼다.
- 아쉬운 점: 수업 실습 일정상 클러스터 측정(부하·장애·비용)을 리포트 작성 시점에 끝내지 못했다. 절차·스크립트·빈칸을 미리 준비해 측정 즉시 채울 수 있게 했다.
- 배운 점: (1) 비용은 VM 단위 — 조절 단위를 비용 단위에 맞춰야 한다. (2) readiness는 "공통 의존성"을 검사하면 오히려 가용성을 낮춘다. (3) 버전 고정은 재현성을 주지만 취약점도 고정한다 — 검사가 갱신을 알려 주는 구조가 필요하다.

## 부록
- A. 증빙 파일 목록: `evidence/local/`(앱 실측), `evidence/static/`(Checkov·Trivy), `evidence/policy/`(Conftest), `evidence/s1`·`s1b`·`s5`·`s6`(배포 후)
- B. 스크립트: `scripts/` — policy-plan, probe·probe-summary, mark, node-watch, backup-pull·restore·rpo-rto, cost-report, lock-deps, extract-rules, package
- C. 참고 강의: 3주차(SPOF), 4주차(헬스 체크), 5주차 실습 8(stale 캐시), 6주차(Shared Network), 7주차(최소 권한·암호화), 9주차(드리프트), 10주차(다이제스트), 11주차(LoadBalancer pending), 12주차 12-2·12-7(HPA vs Cluster Autoscaler, SHA 고정), 13주차 13-2(번레이트 알림), 14주차(워커 1 → 2 + PDB, RPO·RTO, 3-2-1, 포스트모템)
