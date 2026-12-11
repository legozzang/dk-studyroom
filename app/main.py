"""dk-studyroom: 학내 스터디룸 예약 API.

설계 포인트
- 상태는 DB(MariaDB, 클러스터 밖 VM)에만 둔다 → 파드는 무상태라 수평 확장·재스케줄이 자유롭다.
- 빈 방 조회는 Redis에 짧게(CACHE_TTL) 캐시한다. 예약/취소 시 해당 키를 지운다.
- Redis가 죽어도 서비스는 계속된다(DB로 우회). 오류 후 REDIS_BACKOFF초 동안 Redis를 건너뛰어
  매 요청이 타임아웃을 기다리지 않게 한다(간이 서킷 브레이커).
- DB가 죽어도 조회는 계속된다(DEGRADED_MODE, 5주차 stale 캐시·Graceful Degradation).
  캐시에 값을 쓸 때 수명이 긴 사본(stale:*)을 함께 두고, DB 오류 시 그 사본으로 응답한다(X-Cache: STALE).
  예약·취소는 DB가 필요하므로 503을 돌려준다.
- 중복 예약은 DB의 UNIQUE(room_id, res_date, slot) 제약으로 막는다 → 파드가 여러 개여도 안전.
- 날짜·시각은 한국 시간(KST, UTC+9) 기준이다. 컨테이너·DB VM의 시계는 UTC이므로 date.today()·CURDATE()를 쓰지 않는다.
"""

import json
import logging
import os
import socket
import threading
import time
from contextlib import asynccontextmanager
from datetime import date, datetime, timedelta, timezone

import redis
from fastapi import FastAPI, HTTPException, Query, Request, Response
from fastapi.responses import HTMLResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest
from pydantic import BaseModel, Field
from sqlalchemy import create_engine, text
from sqlalchemy.exc import IntegrityError, SQLAlchemyError

APP_VERSION = os.getenv("APP_VERSION", "1.1.0")
HOSTNAME = socket.gethostname()

DB_HOST = os.getenv("DB_HOST", "127.0.0.1")
DB_PORT = int(os.getenv("DB_PORT", "3306"))
DB_NAME = os.getenv("DB_NAME", "studyroom")
DB_USER = os.getenv("DB_USER", "studyroom")
DB_PASSWORD = os.getenv("DB_PASSWORD", "")
DB_POOL_SIZE = int(os.getenv("DB_POOL_SIZE", "5"))

REDIS_HOST = os.getenv("REDIS_HOST", "")  # 비우면 캐시 없이 동작(개선 전 측정용)
REDIS_PORT = int(os.getenv("REDIS_PORT", "6379"))
CACHE_TTL = int(os.getenv("CACHE_TTL", "30"))
ROOMS_TTL = int(os.getenv("ROOMS_TTL", "300"))
STALE_TTL = int(os.getenv("STALE_TTL", "3600"))  # DB 장애 시 쓸 사본의 수명
REDIS_BACKOFF = float(os.getenv("REDIS_BACKOFF", "5"))

# true: DB 장애에도 readiness를 유지하고 조회는 stale 캐시로 응답(개선 후)
# false: DB 장애 시 readiness 503 → 모든 파드가 Service에서 빠짐(개선 전 기준선 측정용)
DEGRADED_MODE = os.getenv("DEGRADED_MODE", "true").lower() == "true"

KST = timezone(timedelta(hours=9))  # 한국은 서머타임이 없어 고정 오프셋으로 충분(tzdata 불필요)
SLOTS = list(range(9, 22))  # 09시~21시 시작, 1시간 단위 13칸
MAX_DAYS_AHEAD = 14

logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"), format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("studyroom")

# ---------- metrics ----------
REQ_LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP 요청 처리 시간",
    ["method", "route", "status"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.2, 0.3, 0.5, 1, 2, 5),
)
CACHE_REQ = Counter("cache_requests_total", "캐시 조회 결과", ["result"])  # hit|miss|bypass|error|stale
RESERVATIONS = Counter("reservations_total", "예약 시도 결과", ["result"])  # created|conflict|error|rejected
DB_ERRORS = Counter("db_errors_total", "DB 오류 수", ["op"])
DB_UP = Gauge("db_up", "마지막 readiness 검사에서 DB 연결 성공 여부")
DB_INIT = Gauge("db_init_done", "스키마 초기화 완료 여부")


def now_kst() -> datetime:
    return datetime.now(KST)


def today_kst() -> date:
    return now_kst().date()


# ---------- DB ----------
engine = create_engine(
    f"mysql+pymysql://{DB_USER}:{DB_PASSWORD}@{DB_HOST}:{DB_PORT}/{DB_NAME}?charset=utf8mb4",
    pool_size=DB_POOL_SIZE,
    max_overflow=DB_POOL_SIZE,
    pool_pre_ping=True,
    pool_recycle=1800,
    pool_timeout=3,
    connect_args={"connect_timeout": 3, "read_timeout": 5, "write_timeout": 5},
)

SCHEMA = [
    """CREATE TABLE IF NOT EXISTS rooms (
        id INT PRIMARY KEY AUTO_INCREMENT,
        name VARCHAR(50) NOT NULL UNIQUE,
        building VARCHAR(50) NOT NULL,
        capacity INT NOT NULL
    ) ENGINE=InnoDB""",
    """CREATE TABLE IF NOT EXISTS reservations (
        id BIGINT PRIMARY KEY AUTO_INCREMENT,
        room_id INT NOT NULL,
        res_date DATE NOT NULL,
        slot TINYINT NOT NULL,
        user_id VARCHAR(32) NOT NULL,
        created_at TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
        UNIQUE KEY uq_room_slot (room_id, res_date, slot),
        KEY ix_user (user_id),
        CONSTRAINT fk_room FOREIGN KEY (room_id) REFERENCES rooms(id)
    ) ENGINE=InnoDB""",
]

SEED_ROOMS = [(f"{b}-{n}", b, cap) for b, cap in (("소프트웨어ICT관", 6), ("범정관", 4)) for n in range(101, 106)]

init_done = threading.Event()


def init_db() -> None:
    """스키마 생성과 기본 방 데이터. 성공할 때까지 백그라운드에서 재시도한다.

    여러 파드가 동시에 실행해도 안전하다(IF NOT EXISTS, INSERT IGNORE).
    lifespan을 막지 않으므로 DB가 없는 동안에도 /healthz는 응답하고(startup·liveness 통과),
    /readyz는 초기화가 끝날 때까지 503이라 트래픽을 받지 않는다.
    """
    delay, attempt = 1.0, 0
    while not init_done.is_set():
        attempt += 1
        try:
            with engine.begin() as conn:
                for stmt in SCHEMA:
                    conn.execute(text(stmt))
                for name, building, cap in SEED_ROOMS:
                    conn.execute(
                        text("INSERT IGNORE INTO rooms (name, building, capacity) VALUES (:n, :b, :c)"),
                        {"n": name, "b": building, "c": cap},
                    )
            init_done.set()
            DB_INIT.set(1)
            log.info("DB 초기화 완료 (시도 %d회)", attempt)
        except SQLAlchemyError as e:
            log.warning("DB 연결 대기 (시도 %d, %.0fs 후 재시도): %s", attempt, delay, e.__class__.__name__)
            time.sleep(delay)
            delay = min(delay * 2, 15)


# ---------- Cache ----------
class Cache:
    def __init__(self) -> None:
        self.client = None
        self.skip_until = 0.0
        if REDIS_HOST:
            self.client = redis.Redis(
                host=REDIS_HOST, port=REDIS_PORT, socket_timeout=0.2, socket_connect_timeout=0.2, decode_responses=True
            )

    def _available(self) -> bool:
        return self.client is not None and time.monotonic() >= self.skip_until

    def _fail(self, e: Exception) -> None:
        CACHE_REQ.labels("error").inc()
        self.skip_until = time.monotonic() + REDIS_BACKOFF
        log.warning("Redis 오류, %.0fs 동안 DB로 우회: %s", REDIS_BACKOFF, e.__class__.__name__)

    def _get(self, key: str):
        if not self._available():
            return None, "bypass"
        try:
            v = self.client.get(key)
        except redis.RedisError as e:
            self._fail(e)
            return None, "error"
        return (json.loads(v), "hit") if v is not None else (None, "miss")

    def get(self, key: str):
        value, result = self._get(key)
        if result != "error":
            CACHE_REQ.labels(result).inc()
        return value

    def get_stale(self, key: str):
        """DB 장애 시에만 쓰는 수명이 긴 사본."""
        value, result = self._get("stale:" + key)
        if value is not None:
            CACHE_REQ.labels("stale").inc()
        return value

    def set(self, key: str, value, ttl: int) -> None:
        if not self._available():
            return
        payload = json.dumps(value, default=str)
        try:
            p = self.client.pipeline(transaction=False)
            p.setex(key, ttl, payload)
            if DEGRADED_MODE:
                p.setex("stale:" + key, max(STALE_TTL, ttl), payload)
            p.execute()
        except redis.RedisError as e:
            self._fail(e)

    def delete(self, *keys: str) -> None:
        if not self._available():
            return
        try:
            self.client.delete(*keys, *("stale:" + k for k in keys))
        except redis.RedisError as e:
            self._fail(e)

    def ping(self) -> bool:
        if self.client is None:
            return False
        try:
            return bool(self.client.ping())
        except redis.RedisError:
            return False


cache = Cache()


# ---------- App ----------
@asynccontextmanager
async def lifespan(_: FastAPI):
    threading.Thread(target=init_db, name="init-db", daemon=True).start()
    yield
    init_done.set()  # 재시도 루프 종료
    engine.dispose()


app = FastAPI(title="dk-studyroom", version=APP_VERSION, lifespan=lifespan)


@app.middleware("http")
async def metrics_middleware(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        route = request.scope.get("route")
        path = route.path if route is not None else "unmatched"
        if path != "/metrics":
            REQ_LATENCY.labels(request.method, path, str(status)).observe(time.perf_counter() - start)


class ReservationIn(BaseModel):
    room_id: int = Field(ge=1)
    date: date
    slot: int = Field(description="시작 시각(9~21)")
    user_id: str = Field(min_length=3, max_length=32, pattern=r"^[A-Za-z0-9_-]+$")


def _check_date(d: date) -> None:
    today = today_kst()
    if d < today or d > today + timedelta(days=MAX_DAYS_AHEAD):
        raise HTTPException(422, f"예약 가능 날짜는 오늘부터 {MAX_DAYS_AHEAD}일 이내입니다")


def _slot_passed(d: date, slot: int) -> bool:
    """오늘 날짜에서 시작 시각이 이미 지난 칸인가(KST)."""
    now = now_kst()
    return d == now.date() and slot <= now.hour


def _avail_key(room_id: int, d: date) -> str:
    return f"avail:{room_id}:{d.isoformat()}"


def _serve_stale(key: str, response: Response, op: str):
    """DB 오류 시: 개선 모드면 stale 사본으로 응답, 아니면(또는 사본이 없으면) 503."""
    DB_ERRORS.labels(op).inc()
    if DEGRADED_MODE:
        stale = cache.get_stale(key)
        if stale is not None:
            response.headers["X-Cache"] = "STALE"
            return stale
    raise HTTPException(503, "DB 일시 장애: 잠시 후 다시 시도해 주세요")


@app.get("/healthz")
def healthz():
    # liveness: 프로세스가 살아 있는지만 본다. DB 장애로 파드를 재시작시키지 않기 위해 의존성을 검사하지 않는다.
    return {"status": "ok"}


@app.get("/readyz")
def readyz(response: Response):
    db_ok = True
    try:
        with engine.connect() as conn:
            conn.execute(text("SELECT 1"))
    except SQLAlchemyError:
        db_ok = False
    DB_UP.set(1 if db_ok else 0)
    redis_ok = cache.ping()

    if not init_done.is_set():
        ready = False  # 스키마가 없으면 어떤 요청도 처리할 수 없다
    elif DEGRADED_MODE:
        ready = True  # DB 장애는 공통 의존성: 모든 파드를 빼면 전면 중단이 되므로 조회라도 계속 받는다
    else:
        ready = db_ok
    if not ready:
        response.status_code = 503
    status = "ok" if (db_ok and (redis_ok or not REDIS_HOST)) else "degraded"
    return {"status": status, "db": db_ok, "redis": redis_ok, "init": init_done.is_set(), "pod": HOSTNAME}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/api/info")
def info():
    return {
        "service": "dk-studyroom",
        "version": APP_VERSION,
        "pod": HOSTNAME,
        "cache": bool(REDIS_HOST),
        "degraded_mode": DEGRADED_MODE,
        "today": today_kst().isoformat(),
    }


@app.get("/api/rooms")
def list_rooms(response: Response):
    cached = cache.get("rooms")
    if cached is not None:
        response.headers["X-Cache"] = "HIT"
        return cached
    try:
        with engine.connect() as conn:
            rows = conn.execute(text("SELECT id, name, building, capacity FROM rooms ORDER BY id")).mappings().all()
    except SQLAlchemyError:
        return _serve_stale("rooms", response, "rooms")
    data = [dict(r) for r in rows]
    cache.set("rooms", data, ROOMS_TTL)
    response.headers["X-Cache"] = "MISS"
    return data


@app.get("/api/rooms/{room_id}/availability")
def availability(room_id: int, response: Response, d: date = Query(alias="date")):
    _check_date(d)
    key = _avail_key(room_id, d)
    cached = cache.get(key)
    if cached is not None:
        response.headers["X-Cache"] = "HIT"
        return cached
    try:
        with engine.connect() as conn:
            exists = conn.execute(text("SELECT 1 FROM rooms WHERE id=:r"), {"r": room_id}).first()
            if not exists:
                raise HTTPException(404, "room not found")
            booked = {
                r[0]
                for r in conn.execute(
                    text("SELECT slot FROM reservations WHERE room_id=:r AND res_date=:d"), {"r": room_id, "d": d}
                )
            }
    except SQLAlchemyError:
        return _serve_stale(key, response, "availability")
    # 지난 시각(past)은 캐시 TTL(30초) 안에서만 오차가 생기고, 예약 API가 다시 검사하므로 안전하다
    data = {
        "room_id": room_id,
        "date": d.isoformat(),
        "slots": [{"slot": s, "available": s not in booked and not _slot_passed(d, s), "booked": s in booked} for s in SLOTS],
    }
    cache.set(key, data, CACHE_TTL)
    response.headers["X-Cache"] = "MISS"
    return data


@app.post("/api/reservations", status_code=201)
def create_reservation(body: ReservationIn):
    _check_date(body.date)
    if body.slot not in SLOTS:
        raise HTTPException(422, "slot은 9~21 사이 정수입니다")
    if _slot_passed(body.date, body.slot):
        RESERVATIONS.labels("rejected").inc()
        raise HTTPException(422, "이미 지난 시간입니다")
    try:
        with engine.begin() as conn:
            res = conn.execute(
                text("INSERT INTO reservations (room_id, res_date, slot, user_id) VALUES (:r, :d, :s, :u)"),
                {"r": body.room_id, "d": body.date, "s": body.slot, "u": body.user_id},
            )
            new_id = res.lastrowid
    except IntegrityError as e:
        # 1062 = 중복(이미 예약됨), 1452 = FK 위반(없는 방)
        code = e.orig.args[0] if e.orig and e.orig.args else None
        if code == 1452:
            raise HTTPException(404, "room not found")
        RESERVATIONS.labels("conflict").inc()
        raise HTTPException(409, "이미 예약된 시간입니다")
    except SQLAlchemyError:
        RESERVATIONS.labels("error").inc()
        DB_ERRORS.labels("reserve").inc()
        raise HTTPException(503, "DB 일시 장애: 예약은 잠시 후 다시 시도해 주세요")
    cache.delete(_avail_key(body.room_id, body.date))
    RESERVATIONS.labels("created").inc()
    return {"id": new_id, **body.model_dump(mode="json")}


@app.get("/api/reservations")
def list_reservations(user_id: str = Query(min_length=3, max_length=32)):
    try:
        with engine.connect() as conn:
            rows = conn.execute(
                text(
                    "SELECT r.id, r.room_id, m.name AS room_name, r.res_date, r.slot, r.created_at "
                    "FROM reservations r JOIN rooms m ON m.id=r.room_id "
                    "WHERE r.user_id=:u AND r.res_date >= :today ORDER BY r.res_date, r.slot LIMIT 50"
                ),
                {"u": user_id, "today": today_kst()},
            ).mappings().all()
    except SQLAlchemyError:
        DB_ERRORS.labels("list").inc()
        raise HTTPException(503, "DB 일시 장애: 잠시 후 다시 시도해 주세요")
    return [{**dict(r), "res_date": r["res_date"].isoformat(), "created_at": str(r["created_at"])} for r in rows]


@app.delete("/api/reservations/{res_id}", status_code=204)
def cancel_reservation(res_id: int, user_id: str = Query(min_length=3, max_length=32)):
    try:
        with engine.begin() as conn:
            row = conn.execute(
                text("SELECT room_id, res_date FROM reservations WHERE id=:i AND user_id=:u"), {"i": res_id, "u": user_id}
            ).first()
            if not row:
                raise HTTPException(404, "reservation not found")
            conn.execute(text("DELETE FROM reservations WHERE id=:i"), {"i": res_id})
    except SQLAlchemyError:
        DB_ERRORS.labels("cancel").inc()
        raise HTTPException(503, "DB 일시 장애: 잠시 후 다시 시도해 주세요")
    cache.delete(_avail_key(row[0], row[1]))
    return Response(status_code=204)


INDEX_HTML = """<!doctype html><html lang="ko"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>dk-studyroom</title>
<style>body{font-family:system-ui,sans-serif;max-width:760px;margin:2rem auto;padding:0 1rem;color:#1a2433}
h1{font-size:1.4rem}select,input,button{font-size:1rem;padding:.35rem;margin:.2rem}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(88px,1fr));gap:.4rem;margin-top:1rem}
.s{padding:.6rem;border-radius:6px;text-align:center;border:1px solid #c8d3e0;cursor:pointer;background:#fff}
.s.off{background:#eef1f5;color:#8a96a6;cursor:not-allowed}#msg{margin-top:1rem;min-height:1.2em}
#warn{display:none;background:#fff4d6;border:1px solid #e8c766;padding:.5rem;border-radius:6px;margin-top:.5rem}
small{color:#6b7787}</style></head><body>
<h1>스터디룸 예약</h1><small id="pod"></small>
<div><select id="room"></select><input type="date" id="date"><input id="user" placeholder="학번(테스트용 ID)" value="demo_user"></div>
<div id="warn">DB 점검 중입니다. 최근 조회 결과를 보여 주며, 예약은 잠시 후 가능합니다.</div>
<div class="grid" id="slots"></div><div id="msg"></div>
<script>
const $=id=>document.getElementById(id);
fetch('/api/info').then(r=>r.json()).then(i=>{$('pod').textContent=`v${i.version} · ${i.pod}`;
const t=new Date(i.today+'T00:00:00');const max=new Date(t.getTime()+14*864e5);
$('date').value=i.today;$('date').min=i.today;$('date').max=max.toISOString().slice(0,10);
return fetch('/api/rooms')}).then(r=>r.json()).then(rs=>{rs.forEach(r=>{const o=document.createElement('option');
o.value=r.id;o.textContent=`${r.name} (${r.capacity}인)`;$('room').appendChild(o)});load()});
function load(){fetch(`/api/rooms/${$('room').value}/availability?date=${$('date').value}`).then(r=>{
$('warn').style.display=r.headers.get('X-Cache')==='STALE'?'block':'none';return r.json()}).then(a=>{
$('slots').innerHTML='';(a.slots||[]).forEach(s=>{const d=document.createElement('div');d.className='s'+(s.available?'':' off');
d.textContent=`${s.slot}:00`+(s.booked?' 예약됨':(s.available?'':' 지남'));if(s.available)d.onclick=()=>book(s.slot);$('slots').appendChild(d)})})}
function book(slot){fetch('/api/reservations',{method:'POST',headers:{'Content-Type':'application/json'},
body:JSON.stringify({room_id:+$('room').value,date:$('date').value,slot,user_id:$('user').value})})
.then(r=>{$('msg').textContent=r.ok?`${slot}:00 예약 완료`:(r.status==409?'이미 예약된 시간입니다':(r.status==503?'DB 점검 중: 잠시 후 다시 시도해 주세요':'예약 실패 '+r.status));load()})}
$('room').onchange=load;$('date').onchange=load;
</script></body></html>"""


@app.get("/", response_class=HTMLResponse)
def index():
    return INDEX_HTML
