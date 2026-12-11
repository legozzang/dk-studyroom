# DB 장애 시 동작 비교 (로컬 docker compose)

- 측정 시각(UTC): 2026-12-11 06:47
- 방법: 캐시를 데운 뒤 DB 컨테이너 정지 → 정상 캐시 TTL(5초) 만료 후 1초 간격 20회 요청
- 주의: 로컬 단일 앱 컨테이너 기준이다. 쿠버네티스에서는 readyz 503이면 파드가 Service에서 빠져 모든 요청이 연결 실패가 된다(개선 전의 실제 영향은 아래 표보다 크다).

| 모드 | 엔드포인트 | 성공/전체 | 응답 코드 | STALE 응답 |
|---|---|---|---|---|
| 개선 전 (DEGRADED_MODE=false) | readyz | 0/20 | 503 | 0 |
| 개선 전 (DEGRADED_MODE=false) | availability | 0/20 | 503 | 0 |
| 개선 전 (DEGRADED_MODE=false) | rooms | 20/20 | 200 | 0 |
| 개선 전 (DEGRADED_MODE=false) | reserve | 0/20 | 503 | 0 |
| 개선 후 (DEGRADED_MODE=true) | readyz | 20/20 | 200 | 0 |
| 개선 후 (DEGRADED_MODE=true) | availability | 20/20 | 200 | 20 |
| 개선 후 (DEGRADED_MODE=true) | rooms | 20/20 | 200 | 0 |
| 개선 후 (DEGRADED_MODE=true) | reserve | 0/20 | 503 | 0 |
