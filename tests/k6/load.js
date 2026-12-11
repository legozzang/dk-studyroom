// dk-studyroom 부하 테스트 (k6 2.4.0)
//
// 목적(과제 안내서 1장 "성능과 병목", 평가 ④ 부하 테스트와 병목 분석)
//   1) peak     : 리포트 1.4의 피크(자정에 새로 열린 날짜로 몰림, 100 RPS)에서 SLO(p95 < 300 ms, 실패 < 0.5%)를 지키는가
//   2) capacity : 단계별로 RPS를 올려 "SLO를 지키는 최대 RPS"(피크 처리량)와 그때의 병목을 찾는다
//   3) smoke    : DB 정상 상태에서 실행·집계 1분 확인
//   개선 전후 비교는 같은 프로필을 구성만 바꿔(예: 캐시 끔/켬) LABEL을 달리해 두 번 실행한다.
//
// 실행: bash scripts/load-test.sh <smoke|peak|capacity> <base_url> [label]
//   (k6 컨테이너 실행 + 클러스터 자원 사용률 기록을 함께 한다. 결과: tests/k6/out/<profile>-<label>.{md,json}, -resources.csv)
//
// 언제, 몇 번 실행해도 같은 조건
//   - 날짜: 서버의 "오늘"(/api/info)에서 14일 뒤 = 자정에 새로 열리는 날짜. 실행 시각과 관계없이 항상 예약 가능한 날이다.
//   - 데이터: 부하용 사용자(load_000~)의 예약을 setup에서 지우고 시작한다(이전 실행이 중단된 경우 포함).
//     teardown에서 다시 지우며, 이때 "예약 성공(201) 수 = 지운 예약 수 = 예약된 칸 수 ≤ 130"으로 중복 예약이 없었는지 확인한다.
//   - 정리 요청에는 phase 태그가 없어 SLO 계산에 들어가지 않는다.
//
// 해석 주의
//   - 실측 RPS가 목표의 95% 미만이면 그 단계의 SLO 판정을 보류한다. 부하 발생기와 서버 지표를 대조해 원인을 확인한다.
//   - 결과 파일에는 대상 주소(노드 IP)를 쓰지 않는다.
import http from 'k6/http';
import exec from 'k6/execution';
import { check } from 'k6';
import { Counter, Gauge, Rate } from 'k6/metrics';

const BASE = __ENV.BASE || 'http://localhost:8000';
const PROFILE = __ENV.PROFILE || 'smoke';
const LABEL = (__ENV.LABEL || 'run').replace(/[^A-Za-z0-9_-]/g, '_');
const OUT = __ENV.OUT || '/s/out';

const ROOMS = 10;                          // 시드 방 수(app/main.py SEED_ROOMS)
const SLOTS = 13;                          // 09~21시 시작
const OPEN_OFFSET = 14;                    // app/main.py MAX_DAYS_AHEAD: 자정에 새로 열리는 날짜
const LOAD_USERS = 300;                    // 리포트 1.4: 피크에 몰리는 사용자 300명
const PEAK_RPS = Number(__ENV.PEAK_RPS || 100);
const PEAK_HOLD = Number(__ENV.PEAK_HOLD || 120);   // 초. 정의상 30초 몰림이지만 p95 표본·HPA 반응을 보려고 길게 유지
const STEPS = (__ENV.STEPS || '50,100,150,200,300,400').split(',').map(Number);
const STEP_HOLD = Number(__ENV.STEP_HOLD || 60);    // 초
const RAMP = 10;                                    // 단계 사이 증가 시간(초)

// ---------- 프로필: 구간(phase) 일정을 먼저 만들고 그것으로 k6 stages를 만든다 ----------
// 측정 구간만 결과 표에 들어간다. 증가·평시 구간은 phase 'ramp'로 태그만 붙고 표에서 빠진다.
function buildPlan(profile) {
  const plan = [];
  if (profile === 'smoke') {
    plan.push({ phase: 'smoke', rps: 10, secs: 60, rampFirst: false });
  } else if (profile === 'peak') {
    plan.push({ phase: 'ramp', rps: 10, secs: 30, rampFirst: false });             // 평시(자정 직전)
    plan.push({ phase: 'peak', rps: PEAK_RPS, secs: PEAK_HOLD, rampFirst: true });  // 자정 몰림
  } else if (profile === 'capacity') {
    for (const s of STEPS) plan.push({ phase: `rps${s}`, rps: s, secs: STEP_HOLD, rampFirst: true });
  } else {
    throw new Error(`PROFILE은 smoke|peak|capacity: ${profile}`);
  }
  const windows = [];
  const stages = [];
  let t = 0;
  for (const p of plan) {
    if (p.rampFirst) {
      stages.push({ target: p.rps, duration: `${RAMP}s` });
      windows.push({ phase: 'ramp', from: t, to: t + RAMP });
      t += RAMP;
    }
    stages.push({ target: p.rps, duration: `${p.secs}s` });
    windows.push({ phase: p.phase, from: t, to: t + p.secs, rps: p.rps });
    t += p.secs;
  }
  stages.push({ target: 0, duration: '5s' });
  return { plan, windows, stages, total: t + 5 };
}

const PLAN = buildPlan(PROFILE);
const MEASURED = PLAN.windows.filter((w) => w.phase !== 'ramp');
const MAX_RPS = Math.max(...PLAN.plan.map((p) => p.rps));

// ---------- 임계값 ----------
// 구간별 하위 지표는 임계값이 있어야 요약에 나오므로, capacity는 항상 통과하는 임계값으로 지표만 만든다(판정은 결과 표에서).
const thresholds = {};
for (const w of MEASURED) {
  const sel = `{kind:api,phase:${w.phase}}`;
  const gate = PROFILE !== 'capacity';
  thresholds[`http_req_duration${sel}`] = [gate ? 'p(95)<300' : 'p(95)>=0'];
  thresholds[`http_req_failed${sel}`] = [gate ? 'rate<0.005' : 'rate>=0'];
  thresholds[`http_reqs${sel}`] = ['count>=0'];
  thresholds[`availability_cache_hit{phase:${w.phase}}`] = ['rate>=0'];
}
if (PROFILE === 'peak') thresholds.dropped_iterations = ['count==0']; // 목표 부하를 못 만들면 결과 무효

export const options = {
  scenarios: {
    main: {
      executor: 'ramping-arrival-rate',
      startRate: PLAN.plan[0].rps,
      timeUnit: '1s',
      preAllocatedVUs: Math.min(50, MAX_RPS),
      maxVUs: MAX_RPS * 3,
      stages: PLAN.stages,
    },
  },
  thresholds,
  setupTimeout: '5m',
  teardownTimeout: '5m',
  summaryTrendStats: ['avg', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

// 409(이미 예약됨)는 몰림 상황의 정상 업무 응답이다. 422·5xx는 실패.
http.setResponseCallback(http.expectedStatuses(200, 201, 204, 409));

const cacheHit = new Rate('availability_cache_hit');
const reserveCreated = new Counter('reserve_created');
const reserveConflict = new Counter('reserve_conflict');
const cleanupDeleted = new Counter('cleanup_deleted');
const bookedCells = new Gauge('booked_cells_after');
const startEpoch = new Gauge('test_start_epoch');

// ---------- 공통 ----------
function loadUser(i) {
  return `load_${String(i).padStart(3, '0')}`;
}

function addDays(iso, n) {
  const d = new Date(`${iso}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}

// 실행기 자신의 진행률(0~1)로 경과 시간을 구한다. 벽시계(startTime)는 실행기 시작 지연만큼 어긋나
// 유지 구간 요청 일부가 증가 구간으로 태그되는 것을 로컬 시험에서 확인했다.
function phaseNow() {
  const t = exec.scenario.progress * PLAN.total;
  const w = PLAN.windows.find((x) => t >= x.from && t < x.to);
  return w ? w.phase : 'ramp';
}

// 부하용 사용자의 예약을 모두 취소한다(목록 API는 사용자당 50건까지 주므로 빌 때까지 반복).
// setup에서는 실패하면 중단한다. teardown 실패 시 결과를 남기고 다음 실행의 setup에서 예약을 정리한다.
function cleanup(stage) {
  const tags = { kind: 'cleanup' };
  let removed = 0;
  for (let i = 0; i < LOAD_USERS; i++) {
    const user = loadUser(i);
    for (let round = 0; round < 20; round++) {
      const res = http.get(`${BASE}/api/reservations?user_id=${user}`, { tags });
      if (res.status !== 200) {
        const msg = `${stage}: 예약 목록 조회 실패 status=${res.status}`;
        if (stage === 'setup') throw new Error(`${msg} — 서버·DB 상태를 먼저 확인`);
        console.warn(`${msg} — 정리를 건너뛴다(다음 실행의 setup이 정리)`);
        return -1;
      }
      const items = res.json();
      if (items.length === 0) break;
      for (const it of items) {
        const del = http.del(`${BASE}/api/reservations/${it.id}?user_id=${user}`, null, { tags });
        if (del.status === 204) removed++;
      }
    }
  }
  console.log(`${stage}: 부하용 예약 ${removed}건 정리`);
  return removed;
}

// ---------- 실행 ----------
export function setup() {
  const info = http.get(`${BASE}/api/info`, { tags: { kind: 'cleanup' } });
  if (info.status !== 200) throw new Error(`서버 응답 없음 status=${info.status}`);
  const i = info.json();
  const openDate = addDays(i.today, OPEN_OFFSET);
  cleanup('setup');
  console.log(`profile=${PROFILE} label=${LABEL} 대상 날짜=${openDate}(서버 기준 오늘+${OPEN_OFFSET}) 앱 v${i.version} 캐시=${i.cache}`);
  startEpoch.add(Date.now() / 1000);
  return { openDate };
}

// 요청 구성(한 번의 반복 = 요청 1건). 자정 오픈 직후 사용자 행동을 가정한다.
//   85% 빈 방 조회(열린 날짜, 방 무작위) — 화면이 방마다 조회를 보내는 현재 구조 그대로
//    5% 방 목록(화면 첫 로드)
//   10% 예약 시도(열린 날짜, 방·시각 무작위, 사용자 300명 중 무작위) — 같은 칸 경쟁으로 409가 섞인다
export default function (data) {
  const phase = phaseNow();
  const r = Math.random();
  const room = 1 + Math.floor(Math.random() * ROOMS);
  let res;
  if (r < 0.85) {
    res = http.get(`${BASE}/api/rooms/${room}/availability?date=${data.openDate}`, {
      tags: { kind: 'api', name: 'availability', phase },
    });
    if (res.status === 200) cacheHit.add(res.headers['X-Cache'] === 'HIT', { phase });
    check(res, { 'availability 200': (x) => x.status === 200 });
  } else if (r < 0.9) {
    res = http.get(`${BASE}/api/rooms`, { tags: { kind: 'api', name: 'rooms', phase } });
    check(res, { 'rooms 200': (x) => x.status === 200 });
  } else {
    const slot = 9 + Math.floor(Math.random() * SLOTS);
    const user = loadUser(Math.floor(Math.random() * LOAD_USERS));
    res = http.post(
      `${BASE}/api/reservations`,
      JSON.stringify({ room_id: room, date: data.openDate, slot, user_id: user }),
      { headers: { 'Content-Type': 'application/json' }, tags: { kind: 'api', name: 'reserve', phase } },
    );
    if (res.status === 201) reserveCreated.add(1);
    if (res.status === 409) reserveConflict.add(1);
    check(res, { 'reserve 201/409': (x) => x.status === 201 || x.status === 409 });
  }
}

export function teardown(data) {
  // 정리 전에 열린 날짜의 예약된 칸 수를 센다(예약·취소는 캐시를 지우므로 최신 값이다)
  let booked = 0;
  let ok = true;
  for (let room = 1; room <= ROOMS; room++) {
    const res = http.get(`${BASE}/api/rooms/${room}/availability?date=${data.openDate}`, { tags: { kind: 'cleanup' } });
    if (res.status !== 200) { ok = false; break; }
    booked += res.json().slots.filter((s) => s.booked).length;
  }
  if (ok) bookedCells.add(booked);
  const removed = cleanup('teardown');
  if (removed >= 0) cleanupDeleted.add(removed);
}

// ---------- 결과 파일 ----------
function v(data, name, stat) {
  const m = data.metrics[name];
  return m && m.values && m.values[stat] !== undefined ? m.values[stat] : null;
}

function fmt(x, digits = 1) {
  return x === null || Number.isNaN(x) ? '-' : Number(x).toFixed(digits);
}

export function handleSummary(data) {
  const start = v(data, 'test_start_epoch', 'value');
  const iso = (sec) => (start ? new Date((start + sec) * 1000).toISOString().slice(0, 19) + 'Z' : '-');
  const rows = MEASURED.map((w) => {
    const sel = `{kind:api,phase:${w.phase}}`;
    const count = v(data, `http_reqs${sel}`, 'count');
    const p95 = v(data, `http_req_duration${sel}`, 'p(95)');
    const p99 = v(data, `http_req_duration${sel}`, 'p(99)');
    const fail = v(data, `http_req_failed${sel}`, 'rate');
    const hit = v(data, `availability_cache_hit{phase:${w.phase}}`, 'rate');
    const achieved = count === null ? null : count / (w.to - w.from);
    const measured = achieved !== null && p95 !== null && fail !== null;
    const loaded = measured && achieved >= w.rps * 0.95;
    const slo = loaded && p95 < 300 && fail < 0.005;
    let verdict = '판정 불가(측정값 누락)';
    if (measured) verdict = '판정 불가(목표 부하 미달)';
    if (loaded) verdict = slo ? '충족' : '미달';
    return { phase: w.phase, target: w.rps, achieved, p95, p99, fail, hit, slo, verdict, from: iso(w.from), to: iso(w.to) };
  });

  const dropped = v(data, 'dropped_iterations', 'count') || 0;
  const created = v(data, 'reserve_created', 'count') || 0;
  const conflict = v(data, 'reserve_conflict', 'count') || 0;
  const deleted = v(data, 'cleanup_deleted', 'count');
  const booked = v(data, 'booked_cells_after', 'value');
  const cells = ROOMS * SLOTS;
  let integrity = '확인 불가(정리 단계 실패 — 서버·DB 상태 확인)';
  if (deleted !== null && booked !== null) {
    integrity = created === deleted && created === booked && created <= cells
      ? '일치(중복 예약 없음)'
      : '불일치 — 확인 필요';
  }

  // 낮은 단계부터 연속으로 충족한 마지막 구간(중간에 한 번 미달하면 그 위는 보지 않는다)
  let best = null;
  for (const r of rows) {
    if (!r.slo) break;
    best = r;
  }

  const lines = [];
  lines.push(`# k6 결과: ${PROFILE} / ${LABEL}`);
  lines.push('');
  lines.push(`- 시작(UTC): ${iso(0)} · 총 ${PLAN.total}초 · 요청 구성: 빈 방 조회 85% / 방 목록 5% / 예약 10% (서버 기준 오늘+${OPEN_OFFSET}일)`);
  lines.push(`- 누락된 반복(dropped_iterations): ${dropped}${dropped > 0 ? ' — 부하 발생기와 서버 지표로 원인을 확인한다.' : ''}`);
  lines.push(`- 예약: 성공 ${created} · 이미 예약됨(409) ${conflict} · 종료 시 예약된 칸 ${booked === null ? '-' : booked}/${cells} · 정리 ${deleted === null ? '-' : deleted} → ${integrity}`);
  if (PROFILE === 'capacity') {
    lines.push(`- SLO(p95 < 300 ms, 실패 < 0.5%)를 지킨 최대 구간: ${best ? `${best.phase} (실측 ${fmt(best.achieved)} RPS)` : '없음'}`);
  }
  lines.push('');
  lines.push('| 구간 | 시작~끝(UTC) | 목표 RPS | 실측 RPS | p95 ms | p99 ms | 실패율 % | 캐시 히트율 % | SLO |');
  lines.push('|---|---|---|---|---|---|---|---|---|');
  for (const r of rows) {
    const failPct = r.fail === null ? null : r.fail * 100;
    const hitPct = r.hit === null ? null : r.hit * 100;
    lines.push(`| ${r.phase} | ${r.from} ~ ${r.to} | ${r.target} | ${fmt(r.achieved)} | ${fmt(r.p95)} | ${fmt(r.p99)} | ${fmt(failPct, 2)} | ${fmt(hitPct)} | ${r.verdict} |`);
  }
  lines.push('');
  lines.push(`병목 판단: 같은 시각의 \`${PROFILE}-${LABEL}-resources.csv\`(api 파드 CPU·파드 수·노드 CPU·DB VM CPU)와 함께 본다.`);
  const md = lines.join('\n') + '\n';

  const base = `${OUT}/${PROFILE}-${LABEL}`;
  return {
    stdout: '\n' + md,
    [`${base}.md`]: md,
    [`${base}.json`]: JSON.stringify(data, null, 1),
  };
}
