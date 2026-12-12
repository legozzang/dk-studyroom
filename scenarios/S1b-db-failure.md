# S1-b 장애 — DB VM 정지와 소실 (부분 장애 대응 + 백업 복원 RPO·RTO)

> 상태: **앱 동작 개선은 로컬 실측 완료**(아래 3장) / 클러스터·VM 단위 측정 대기(`[측정 필요]`)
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

### B. DB VM 소실 → 복원 (RPO·RTO)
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
| A. DB 정지 중 빈 방 조회 성공률 | `[측정 필요]` | `[측정 필요]` (목표 ≥ 99%) | 조회 경로 probe 요약, STALE 응답 헤더 |
| A. DB 정지 중 화면(/) 접근 | `[측정 필요]` | `[측정 필요]` | probe |
| A. DB 복구 후 정상화까지 | `[측정 필요]` | `[측정 필요]` | timeline |
| B. RPO (T0 − 마지막 백업) | — | `[측정 필요]` (목표 ≤ 15분) | rpo-rto.sh |
| B. 잃은 행 수 | — | `[측정 필요]` | rpo-rto.sh |
| B. RTO (T1 − T0) | DB IP 바뀜 → platform 재적용 포함 `[측정 필요]` | IP 고정 시 `[측정 필요]` (목표 ≤ 30분) | rpo-rto.sh |

## 5. 포스트모템 (측정 후 완성)

**근본 원인(설계)**
- readiness가 공통 의존성(DB)을 검사해, DB 하나의 장애가 "모든 파드 제외"로 번졌다. readiness는 "이 파드가 요청을 받을 수 있는가"를 묻는 것인데, 모든 파드가 똑같이 실패하는 조건으로 빼면 오히려 남은 기능(조회)까지 잃는다.
- 백업이 DB와 같은 디스크에만 있어 VM 소실 시 함께 사라졌다(3-2-1 위반). 오프사이트 사본은 수동이었다.
- 앱 시작이 DB 연결을 기다리며 프로브 시간을 넘겼다(동기 초기화).

**재발 방지(적용)**: 위 2장 표. 알림: `StudyroomServingStale`, `StudyroomDBNodeDown`, `StudyroomBackupStale`, `StudyroomDBDiskHigh`(ticket), 예약 실패로 인한 오류 예산 소진(page).

**남은 위험**: DB는 여전히 단일 VM(복제 없음). 복제(Primary-Replica)는 자원 한도(10 vCPU) 안에 들어가지만 상시 VM 1대가 늘어 VM-시간 +26.7%(2,700 → 3,420/월)라 비용(1순위) 때문에 택하지 않았다 → 리포트 2.4 대안 비교. 전송 구간 암호화(DB TLS) 미적용 → 리포트 5.4.
