// dk-studyroom 부하 테스트 (k6)
// 실행(본인 PC, VPN):
//   docker run --rm -i -v "$PWD/tests/k6:/s" grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 \
//     run -e BASE=http://<노드IP>:30080 -e PROFILE=peak --summary-export /s/out/peak-cache.json /s/load.js
//   (tests/k6/out/은 .gitignore 대상. 요약 수치만 evidence/load/에 옮긴다. 출력에 노드 IP가 보이면 가린다)
// 병목 확인: 실행 중 kubectl top nodes / kubectl top pods -n studyroom, Grafana의 DB VM CPU(db-node), k6의 dropped_iterations
//   dropped_iterations > 0 이면 부하 발생기(PC·VPN)가 목표 RPS를 못 만든 것이므로 서버 한계로 해석하지 않는다
// PROFILE: smoke(1분 확인) | peak(목표 100 RPS 유지) | stress(300 RPS까지 올려 한계 탐색)
import http from 'k6/http';
import { check } from 'k6';

const BASE = __ENV.BASE || 'http://localhost:8000';
const PROFILE = __ENV.PROFILE || 'smoke';

// 409(이미 예약됨)는 정상 업무 응답으로 본다
http.setResponseCallback(http.expectedStatuses(200, 201, 409));

const profiles = {
  smoke: { executor: 'constant-arrival-rate', rate: 10, timeUnit: '1s', duration: '1m', preAllocatedVUs: 10, maxVUs: 50 },
  peak: {
    executor: 'ramping-arrival-rate', startRate: 10, timeUnit: '1s', preAllocatedVUs: 50, maxVUs: 300,
    stages: [
      { target: 100, duration: '1m' },  // 시험기간 피크(규모 가정: 동시 300명 × 3초당 1요청)
      { target: 100, duration: '3m' },
      { target: 0, duration: '30s' },
    ],
  },
  stress: {
    executor: 'ramping-arrival-rate', startRate: 20, timeUnit: '1s', preAllocatedVUs: 100, maxVUs: 800,
    stages: [
      { target: 100, duration: '1m' },
      { target: 200, duration: '1m' },
      { target: 300, duration: '1m' },
      { target: 400, duration: '1m' },
      { target: 0, duration: '30s' },
    ],
  },
};

export const options = {
  scenarios: { main: profiles[PROFILE] },
  thresholds: {
    'http_req_duration{kind:api}': ['p(95)<300'], // 지연 SLO
    http_req_failed: ['rate<0.005'],               // 가용성 SLO 99.5%
  },
  summaryTrendStats: ['avg', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

function day(offset) {
  const d = new Date(Date.now() + 9 * 3600 * 1000 + offset * 86400 * 1000); // KST
  return d.toISOString().slice(0, 10);
}

export default function () {
  const r = Math.random();
  const room = 1 + Math.floor(Math.random() * 10);
  const date = day(Math.floor(Math.random() * 7));
  let res;
  if (r < 0.8) {
    res = http.get(`${BASE}/api/rooms/${room}/availability?date=${date}`, { tags: { kind: 'api', name: 'availability' } });
  } else if (r < 0.9) {
    res = http.get(`${BASE}/api/rooms`, { tags: { kind: 'api', name: 'rooms' } });
  } else {
    const slot = 9 + Math.floor(Math.random() * 13);
    const user = `load_${__VU}_${Math.floor(Math.random() * 1000)}`;
    res = http.post(`${BASE}/api/reservations`, JSON.stringify({ room_id: room, date, slot, user_id: user }), {
      headers: { 'Content-Type': 'application/json' }, tags: { kind: 'api', name: 'reserve' },
    });
  }
  check(res, { 'status ok': (x) => [200, 201, 409].includes(x.status) });
}
