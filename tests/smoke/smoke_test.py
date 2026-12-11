"""dk-studyroom 기능 점검 (표준 라이브러리만 사용).

실행: python tests/smoke/smoke_test.py [BASE_URL]   (기본 http://localhost:8000)
- 로컬: cd app && docker compose up -d --build 후 실행
- 클러스터: python tests/smoke/smoke_test.py http://<노드IP>:30080  (VPN)
점검 후 만든 예약은 취소하므로 여러 번 실행해도 된다. 하나라도 실패하면 종료 코드 1.
"""

import json
import random
import sys
import time
import urllib.error
import urllib.request
from datetime import date, datetime, timedelta, timezone

BASE = (sys.argv[1] if len(sys.argv) > 1 else "http://localhost:8000").rstrip("/")
KST = timezone(timedelta(hours=9))
results: list[tuple[str, bool, str]] = []


def call(method: str, path: str, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, {k.lower(): v for k, v in r.headers.items()}, _decode(r.read())
    except urllib.error.HTTPError as e:
        return e.code, {k.lower(): v for k, v in e.headers.items()}, _decode(e.read())


def _decode(raw: bytes):
    if not raw:
        return None
    try:
        return json.loads(raw)
    except ValueError:
        return raw.decode(errors="replace")


def check(name: str, cond: bool, detail: str = "") -> None:
    results.append((name, cond, detail))
    print(f"[{'PASS' if cond else 'FAIL'}] {name} {detail}")


def wait_ready(timeout: int = 90) -> bool:
    end = time.time() + timeout
    while time.time() < end:
        try:
            if call("GET", "/readyz")[0] == 200:
                return True
        except OSError:
            pass
        time.sleep(1)
    return False


def main() -> int:
    check("readyz 200 (초기화 완료)", wait_ready())
    st, _, body = call("GET", "/healthz")
    check("healthz 200", st == 200)

    st, _, info = call("GET", "/api/info")
    today_kst = datetime.now(KST).date().isoformat()
    check("서버 날짜 = KST 오늘", st == 200 and info.get("today") == today_kst, f"server={info.get('today')} kst={today_kst}")

    st, _, rooms = call("GET", "/api/rooms")
    check("방 목록 10개", st == 200 and len(rooms) == 10, f"status={st}")
    st, h, _ = call("GET", "/api/rooms")
    check("방 목록 두 번째 조회는 캐시 HIT", h.get("x-cache") == "HIT", f"X-Cache={h.get('x-cache')}")

    room = random.randint(1, 10)
    d = (date.fromisoformat(today_kst) + timedelta(days=random.randint(1, 13))).isoformat()
    user = f"smoke_{random.randint(10000, 99999)}"
    path = f"/api/rooms/{room}/availability?date={d}"
    call("GET", path)  # 캐시 채우기
    st, h, avail = call("GET", path)
    check("빈 방 조회 200 + 캐시 HIT", st == 200 and h.get("x-cache") == "HIT", f"X-Cache={h.get('x-cache')}")

    free = [s["slot"] for s in avail["slots"] if s["available"]]
    if not free:
        check("빈 칸 존재", False, "선택한 날짜에 빈 칸이 없다")
        return 1
    slot = random.choice(free)

    st, _, res = call("POST", "/api/reservations", {"room_id": room, "date": d, "slot": slot, "user_id": user})
    check("예약 201", st == 201, f"room={room} date={d} slot={slot}")
    res_id = res.get("id") if isinstance(res, dict) else None

    st, _, _ = call("POST", "/api/reservations", {"room_id": room, "date": d, "slot": slot, "user_id": user + "x"})
    check("중복 예약 409 (UNIQUE 제약)", st == 409, f"status={st}")

    st, h, avail2 = call("GET", path)
    booked = next(s for s in avail2["slots"] if s["slot"] == slot)
    check("예약 후 캐시 무효화: 해당 칸 예약됨", st == 200 and booked["booked"] and h.get("x-cache") == "MISS",
          f"X-Cache={h.get('x-cache')}")

    st, _, _ = call("POST", "/api/reservations", {"room_id": 999, "date": d, "slot": slot, "user_id": user})
    check("없는 방 404", st == 404, f"status={st}")
    st, _, _ = call("POST", "/api/reservations", {"room_id": room, "date": d, "slot": 8, "user_id": user})
    check("운영 시간 밖 slot 422", st == 422, f"status={st}")
    past = (date.fromisoformat(today_kst) - timedelta(days=1)).isoformat()
    st, _, _ = call("POST", "/api/reservations", {"room_id": room, "date": past, "slot": 10, "user_id": user})
    check("어제 날짜 422", st == 422, f"status={st}")
    far = (date.fromisoformat(today_kst) + timedelta(days=15)).isoformat()
    st, _, _ = call("POST", "/api/reservations", {"room_id": room, "date": far, "slot": 10, "user_id": user})
    check("15일 뒤 422", st == 422, f"status={st}")
    now = datetime.now(KST)
    if now.hour >= 9:
        st, _, _ = call("POST", "/api/reservations", {"room_id": room, "date": today_kst, "slot": 9, "user_id": user})
        check("오늘 지난 시각 422", st == 422, f"now={now:%H:%M} status={st}")

    st, _, mine = call("GET", f"/api/reservations?user_id={user}")
    check("내 예약 목록에 포함", st == 200 and any(r["id"] == res_id for r in mine), f"count={len(mine) if mine else 0}")

    st, _, _ = call("DELETE", f"/api/reservations/{res_id}?user_id=other_user")
    check("다른 사용자 취소 404", st == 404, f"status={st}")
    st, _, _ = call("DELETE", f"/api/reservations/{res_id}?user_id={user}")
    check("본인 취소 204", st == 204, f"status={st}")

    st, _, text = call("GET", "/metrics")
    text = text if isinstance(text, str) else ""
    check("지표 노출(http_request_duration_seconds, cache_requests_total)",
          "http_request_duration_seconds_bucket" in text and "cache_requests_total" in text)

    failed = [n for n, ok, _ in results if not ok]
    print(f"\n결과: {len(results) - len(failed)}/{len(results)} 통과")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
