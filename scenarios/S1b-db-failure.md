# S1-b 장애 — DB VM 정지와 소실 (부분 장애 대응 + 백업 복원 RPO·RTO)

> 상태: 로컬 실측 완료(3장) / **A. DB VM 정지는 클러스터 실측 완료(2026-12-12, 4.1장) — 목표 미달, 원인 확인, 수정은 남은 위험으로 둠** / **B는 전체 destroy → apply 재구축으로 실측 완료(2026-12-12, 4.2장): RTO 실행 합계 약 10분 9초, RPO 55초·잃은 행 3, 18/18**
> S1 카드("서버 일부가 멈춰 서비스가 흔들린다")의 두 번째 경우. 워커 수와 관계없이(워커 1대 고정 구성에서도) 할 수 있는 시나리오다.
> 14주차 실습 Part B(백업 → DB 소실 → 복원, RPO·RTO 실측)를 이 서비스에 적용했다.

## 1. 상황 설정과 대응 목표

| 항목 | 내용 |
|---|---|
| 상황 A (정지) | DB VM이 멈춘다(콘솔 정지). 상태를 가진 유일한 계층이자 SPOF |
| 상황 B (소실) | DB VM 디스크까지 잃는다(VM 삭제 후 재생성). 로컬 백업도 함께 사라진다 |
| 대응 목표 | A: DB가 없는 동안 **조회는 계속**(빈 방 조회 성공률 ≥ 99%), 예약은 명확한 안내(503). B: RPO ≤ 15분(백업 주기), RTO ≤ 30분, 잃은 행 수 기록 |

## 2. 개선 전후 설계

| 구분 | 개선 전 | 개선 후 |
|---|---|---|
| readiness | DB 연결 실패 → 503 → **모든 파드가 Service에서 빠짐** → 전면 중단 | 스키마 초기화가 끝난 뒤에는 DB 장애에도 Ready 유지(공통 의존성 장애로 전체를 빼지 않는다) |
| 조회 | DB 필수 | Redis의 stale 사본(수명 1시간)으로 응답, `X-Cache: STALE` + 화면 안내(5주차 Graceful Degradation) |
| 예약·취소 | 처리되지 않은 예외(500) 가능 | 503 + "잠시 후 다시 시도" |
| 앱 시작 | DB가 없으면 초기화가 lifespan을 막아 startup probe(60초)에 걸려 **CrashLoopBackOff** → DB가 돌아와도 백오프만큼 복구 지연 | 초기화를 백그라운드 재시도로 → 프로세스는 바로 뜨고 DB가 오면 수 초 안에 Ready |
| 오프사이트 사본 | 수동 실행 1회 | `scripts/backup-pull.sh --every 15` (PC로 15분마다) |
| 백업 감시 | 없음 | 백업 성공 시각을 node_exporter 지표로 → 30분 넘게 없으면 ticket 알림 |
| DB IP | 재생성 시 바뀜 → platform 다시 apply(ConfigMap·NetworkPolicy) | `db_ip_address`로 고정 가능 → 앱 쪽 변경 없이 복원 |

비교용 스위치: `DEGRADED_MODE=false`면 개선 전 동작(코드는 같고 환경 변수만 다름). 클러스터에서는 platform 변수 `degraded_mode`로 바꾼다.

## 3. 로컬 실측 (docker compose, 2026-12-11) — 완료

`python tests/smoke/degrade_test.py both` → `evidence/local/degrade-summary.md`, `degrade-false.csv`, `degrade-true.csv`
캐시를 데운 뒤 DB 컨테이너 정지 → 정상 캐시 TTL(5초) 만료 후 1초 간격 20회

| 모드 | readyz | 빈 방 조회 | 방 목록 | 예약 |
|---|---|---|---|---|
| 개선 전 (`DEGRADED_MODE=false`) | 0/20 (503) | 0/20 (503) | 20/20 | 0/20 (503) |
| 개선 후 (`DEGRADED_MODE=true`) | 20/20 | **20/20 (전부 STALE)** | 20/20 | 0/20 (503, 의도) |

해석: 쿠버네티스에서는 개선 전 readyz 503이 곧 "모든 파드가 엔드포인트에서 빠짐"이므로, 개선 전의 실제 영향은 표보다 크다(방 목록·화면까지 연결 실패). 클러스터에서 아래 4장으로 다시 잰다.

앱 시작 시험(`evidence/local/late-db-start.txt`): DB 없이 앱만 시작 → 8초 뒤 healthz 200, readyz 503, 재시작 0회 → DB 시작 5초 뒤 readyz 200.

## 4. 클러스터 측정 절차 — 배포 후 수행

### A. DB VM 정지 (부분 장애)
정상 상태에서 두 모드 모두 같은 테스트용 방과 날짜의 빈 방 조회를 한 번 성공시켜 stale 사본을 만든다. DB 정지 뒤 정상 캐시 TTL(클러스터 기본 30초)이 지난 시점부터 1분간 같은 경로를 관측한다. 두 시험의 로그 파일명과 UTC 시작·종료 시각을 구분한다.

```bash
base='http://<노드IP>:30080'
path='/api/rooms/1/availability?date=<서버 기준 유효한 날짜>'
label=after   # 개선 전은 before
mkdir -p evidence/s1b
curl --fail "$base$path"
# 본인 DB VM을 정지하고 즉시 주입 시각 기록
bash scripts/mark.sh "evidence/s1b/$label-timeline.csv" inject "DB VM 정지"
# 다른 터미널에서 각각 실행. 정상 캐시 TTL 경과 후의 같은 구간을 요약한다.
PROBE_PATH="$path" bash scripts/probe.sh "evidence/s1b/$label-availability.csv" "$base"
PROBE_PATH=/ bash scripts/probe.sh "evidence/s1b/$label-screen.csv" "$base"
# TTL 경과 후 curl -i로 조회 응답 상태와 X-Cache: STALE을 확인한다.
# DB를 다시 시작하고 readyz 200 및 테스트 예약 성공이 확인되면 기록한다.
bash scripts/mark.sh "evidence/s1b/$label-timeline.csv" recover "readyz 200, 예약 성공"
```
개선 전 비교: platform tfvars에 `degraded_mode = false` → plan·apply(ConfigMap 체크섬이 바뀌어 파드가 롤링 재시작) 후 같은 절차 반복, 끝나면 `true`로 되돌린다.

### 4.1 A 실측 결과 (개선 후 `DEGRADED_MODE=true`, 2026-12-12 UTC)

증빙: `evidence/s1b/after-timeline.csv`, `after-availability.csv`·`after-screen.csv`(probe, 응답 제한 2초, 진입점 2개), `after-detail.csv`(3초 간격 조회·readyz·예약 시도, 제한 3초), `after-latency-10s-timeout.csv`(제한 10초 표본), `after-probe-summary.txt`. DB VM은 SSH가 닿지 않아 정지·부팅 시각은 Prometheus `up{job="db-node"}`와 `node_boot_time_seconds`로 확인했다.

| 시각(UTC) | 경과 | 관측 |
|---|---|---|
| 08:02:58 | 0:00 | 첫 실패(readyz 응답 없음). 주입 기록(08:03:16)은 늦게 찍혀 첫 실패를 주입 시각으로 쓴다 |
| 08:03:00 | 0:02 | `up{job="db-node"}` = 0 |
| 08:03:10 ~ 08:03:55 | 0:12 ~ 0:57 | **Ready api 파드 2 → 0**(`kube_pod_status_ready`). 화면 `/` 실패 08:03:08~08:03:52(44초) |
| 08:03:26 | 0:28 | `StudyroomDBNodeDown` pending, `StudyroomNoReadyPods` pending(한 번만, firing 전에 회복) |
| 08:03:54 ~ 08:12:14 | ~8분 20초 | 조회 **200 + `X-Cache: STALE`**, 응답 0.7~2.7초. 예약은 503(의도) |
| 08:05:26 / 08:06:26 / 08:09:26 | | `StudyroomDBNodeDown`·`StudyroomServingStale`·`StudyroomLatencyP95High` firing |
| 08:12:01 | 9:03 | DB VM 부팅(`node_boot_time_seconds`) |
| 08:12:14 | 9:16 | readyz `db=true`, 테스트 예약 201 → 회복 |

| 지표 | 결과 | 목표 | 판정 |
|---|---|---|---|
| DB 정지 중 빈 방 조회 성공률(08:02:50~08:12:30, 제한 2초) | **81.82%**(153/187, 진입점 2개 같음), 최장 연속 실패 48초 | ≥ 99% | **미달** |
| 같은 구간, STALE 구간만 제한 3초(detail) | 47회 중 26회 200 STALE, 평균 2.67초 | – | 제한에 걸림 |
| 같은 구간, 제한 10초 표본 | 20/20 200 STALE, 0.68~1.89초 | – | 응답 자체는 됨 |
| 화면 `/` | 96.11%(321/334), 처음 44초만 실패 | – | 전면 중단 44초 |
| 예약 | 503 15회, 응답 없음(000) 2회 | 503 안내 | 대체로 의도대로 |
| DB 복구 후 정상화 | 부팅 후 **13초** | – | 양호 |

**원인(로컬에서 못 본 것, `ai-log.md` 사례 24)**
1. `/readyz`는 DB 장애에도 Ready라고 답하도록 만들었지만, 답하기 **전에** DB에 `SELECT 1`을 시도한다. VM 정지는 패킷에 응답이 없는 장애라 연결 제한 3초·읽기 제한 5초까지 기다리고, readiness probe 제한(2초)을 넘긴다. 두 번 연속 실패로 **두 파드가 동시에** Service에서 빠졌다. 공통 의존성 때문에 전체를 빼지 않겠다는 개선 의도가 시간 초과 경로로 깨졌다.
2. DB에는 Redis 같은 서킷 브레이커가 없어 요청마다 DB를 먼저 시도하고, 실패한 뒤에야 stale 사본으로 응답한다. 그래서 STALE 응답이 1~3초 걸려 probe 제한(2초)에 자주 걸렸다.
3. 로컬 시험은 DB **컨테이너**를 멈춰 연결이 즉시 거부(RST)되므로 1·2가 드러나지 않았다.

**수정 방향(적용하지 않음, 남은 위험)**: readyz는 백그라운드에서 확인해 둔 DB 상태를 바로 돌려주고, DB 실패 뒤 몇 초간은 DB를 시도하지 않고 바로 stale로 응답하는 서킷 브레이커를 둔다. 로컬 시험도 응답 없는 장애(예: 네트워크 차단)로 바꾼다. 마감 일정상 이번 제출에서는 앱을 다시 배포하지 않았다.

**개선 전(A-2) 비교 생략**: 남은 시간을 B(전체 재구축) 측정에 쓰기로 했다. 개선 전 동작(readyz 503 → 전 파드 제외)은 3장 로컬 실측으로만 비교한다.

### B. DB VM 소실 → 복원 (RPO·RTO)

### 4.2 B 실측 결과 — 전체 재구축 (2026-12-12 UTC)

증빙: `evidence/rebuild/summary.md`, `timeline.csv`, `restore.txt`, `rpo-rto-wallclock.txt`, `smoke-after-rebuild.txt`, `idempotency.txt`. RTO 정의: **실행 구간의 합**(사람이 다음 명령을 입력하기까지 기다린 시간 제외). 연속 경과 시간도 함께 적는다.

| 구간 | 실행 시간 |
|---|---|
| platform destroy(28개) | ≤ 39초(T0 10:49:27, 10:50:06에 네임스페이스 삭제 확인) |
| infra destroy(클러스터·DB VM·키페어) | 2분 1초 |
| infra apply | 4분 20초 |
| kubeconfig | 1초 |
| platform apply(28개, 이 사이 오토스케일러가 워커 1 → 2) | 2분 48초 |
| 앱 Ready 확인 + 백업 가져오기(30행) + 예약 201 = T1 | 19초 |
| **RTO(실행 합계)** | **약 10분 9초 — 목표 ≤ 30분 충족** |
| 참고: 연속 경과 T0 → T1 | 49분 6초(사람 응답 대기 약 39분 포함) |

| 항목 | 결과 |
|---|---|
| RPO | **55초**(마지막 백업 10:48:32 → T0). 수동 백업 직후 사고를 낸 시험이라 짧다. 평상시 상한은 백업 주기 15분 |
| 잃은 행 수 | **3**(사고 직전 33 − 백업 30, 백업 뒤 넣은 시험 예약 3건이 정확히 사라짐) |
| 재생성 후 기능 점검 | **18/18** |
| 멱등성 | 재구축 직후 infra·platform plan 모두 `No changes` |

**발견(가장 중요)**: 설계한 오프사이트 사본(`backup-pull.sh --every 15`)은 **한 번도 돌지 않았다**. DB VM 방화벽은 생성 시 `admin_cidr`에서 온 SSH만 받는데, VM이 보는 PC 주소(VPN NAT 뒤 주소)가 그 값과 달랐다. 실제 VM 소실이었다면 VM 안 로컬 백업과 함께 데이터를 모두 잃었다. 백업 감시 알림(`StudyroomBackupStale`)은 VM 안 백업만 보아 이를 알리지 못했다.
- 대응 1: SSH 없이 api 파드에서 앱 계정으로 논리 백업·복원하는 `scripts/db-logical-backup.sh`를 만들어 이번 측정에 썼다(rpo-rto.sh 호환 meta·sha256).
- 대응 2: 재구축 때 `admin_cidr`를 VPN NAT 대역(/24)으로 고쳤다. 새 DB VM은 PC에서 SSH가 된다(cloud-init done, MariaDB active 확인).
- 남은 위험: 오프사이트 사본이 실제로 쌓이는지 감시하지 않는다(PC 쪽 작업이라 클러스터 알림 밖). 다음 단계로 오프사이트 저장소를 클러스터 밖 객체 저장소로 옮기고, 마지막 오프사이트 사본 시각을 지표로 만든다.

> **대체**: 아래 단일 VM 교체 대신, Terraform으로 infra·platform을 **전부 destroy한 뒤 다시 apply**하고 백업으로 복원하는 전체 재구축 시간을 RTO로, 마지막 오프사이트 백업 이후 잃은 데이터를 RPO로 잰다(DB VM 소실을 포함하는 더 넓은 사고). 아래 절차는 원래 계획으로 남긴다.

```bash
scripts/backup-pull.sh <DB_IP> --every 15 --keep 96 &                  # 오프사이트 사본(PC)
# 예약 몇 건 추가(백업 뒤에 생긴 데이터 = 잃을 데이터) 후 사고 직전 행 수 기록
ssh -i ~/.ssh/id_ed25519_final ubuntu@<DB_IP> "sudo mysql -N -e 'SELECT COUNT(*) FROM studyroom.reservations'"
scripts/mark.sh evidence/s1b/timeline.csv T0 "DB VM 삭제·재생성 시작"
terraform -chdir=terraform/infra plan -replace=cloudstack_instance.db -out=tfplan
# DB VM 교체 대상과 오프사이트 사본을 확인한 뒤 본인이 실행
terraform -chdir=terraform/infra apply tfplan
scripts/restore.sh <DB_IP> backups/studyroom-<최신>.sql.gz
# 앱 /readyz 200 + 예약 1건 성공 시각 = T1 (db_ip_address를 고정하지 않았다면 platform apply도 이 사이에 포함)
scripts/mark.sh evidence/s1b/timeline.csv T1 "readyz 200, 예약 성공"
scripts/rpo-rto.sh backups/studyroom-<최신>.sql.gz.meta <T0> <T1> <사고 직전 행 수>
```

| 지표 | 개선 전 | 개선 후 | 출처 |
|---|---|---|---|
| A. DB 정지 중 빈 방 조회 성공률 | 생략(로컬: 0/20) | **81.82%**(목표 ≥ 99% 미달, 4.1) | 조회 경로 probe 요약, STALE 응답 헤더 |
| A. DB 정지 중 화면(/) 접근 | 생략 | 96.11%(처음 44초 전면 중단) | probe |
| A. DB 복구 후 정상화까지 | 생략 | DB 부팅 후 13초 | timeline, Prometheus |
| B. RPO (T0 − 마지막 백업) | — | 55초(목표 ≤ 15분) | rpo-rto.sh |
| B. 잃은 행 수 | — | 3 | rpo-rto.sh, 복원 후 행 수 |
| B. RTO | — | 실행 합계 약 10분 9초(목표 ≤ 30분), 연속 경과 49분 6초 | 4.2, timeline |

## 5. 포스트모템 (A·B 실측 반영)

**근본 원인(설계)**
- readiness가 공통 의존성(DB)을 검사해, DB 하나의 장애가 "모든 파드 제외"로 번졌다. readiness는 "이 파드가 요청을 받을 수 있는가"를 묻는 것인데, 모든 파드가 똑같이 실패하는 조건으로 빼면 오히려 남은 기능(조회)까지 잃는다.
- 백업이 DB와 같은 디스크에만 있어 VM 소실 시 함께 사라졌다(3-2-1 위반). 오프사이트 사본은 수동이었다.
- 앱 시작이 DB 연결을 기다리며 프로브 시간을 넘겼다(동기 초기화).
- (B 실측에서 추가) 오프사이트 사본을 "설정했다"와 "쌓이고 있다"를 구분하지 않았다. 사본 경로(PC → DB VM SSH)가 VPN NAT 주소 때문에 막혀 있었지만 감시가 VM 안 백업만 보아 알 수 없었다.
- (A 실측에서 추가) 개선 후에도 readiness가 DB 응답을 **기다린다**. 응답 없는 장애에서는 시간 초과로 같은 "모든 파드 제외"가 45초간 재현됐다. 실패 판정을 기다리지 않는 장치(DB 서킷 브레이커)가 없어 조회도 느렸다.

**재발 방지(적용)**: 위 2장 표. 알림: `StudyroomServingStale`, `StudyroomDBNodeDown`, `StudyroomBackupStale`, `StudyroomDBDiskHigh`(ticket), 예약 실패로 인한 오류 예산 소진(page).

**남은 위험**: readyz의 DB 대기와 DB 서킷 브레이커 부재(4.1, 수정 방향만 기록, 미적용) → DB 정지 직후 약 45초 전면 중단과 이후 조회 1~3초 지연. DB는 여전히 단일 VM(복제 없음). 복제(Primary-Replica)는 자원 한도(10 vCPU) 안에 들어가지만 상시 VM 1대가 늘어 VM-시간 +26.7%(2,700 → 3,420/월)라 비용(1순위) 때문에 택하지 않았다 → 리포트 2.4 대안 비교. 전송 구간 암호화(DB TLS) 미적용 → 리포트 5.4.
