"""DB 장애 시 동작 비교 (로컬 docker compose): DEGRADED_MODE=false(개선 전) vs true(개선 후).

실행(저장소 루트): python tests/smoke/degrade_test.py [false|true|both] [출력 디렉터리]
- app/docker-compose.yml로 스택을 올리고 캐시를 데운 뒤 DB 컨테이너를 멈춘다.
- 캐시 TTL(CACHE_TTL=5초)이 지난 뒤 1초 간격으로 20회 요청해 상태 코드·X-Cache를 기록한다.
- 결과: <출력 디렉터리>/degrade-<mode>.csv 와 요약 degrade-summary.md

클러스터에서 같은 비교를 하려면 scenarios/S1-db-failure.md 절차를 따른다(이 스크립트는 로컬 전용).
"""

import csv
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app"
BASE = "http://localhost:8000"
KST = timezone(timedelta(hours=9))


def compose(*args: str, env: dict | None = None) -> None:
    subprocess.run(["docker", "compose", *args], cwd=APP, check=True, env={**os.environ, **(env or {})},
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def get(path: str, method: str = "GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method, headers={"Content-Type": "application/json"})
    t = time.perf_counter()
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            r.read()
            return r.status, r.headers.get("X-Cache", ""), time.perf_counter() - t
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("X-Cache", ""), time.perf_counter() - t
    except OSError:
        return 0, "", time.perf_counter() - t


def wait_ready(timeout: int = 120) -> None:
    end = time.time() + timeout
    while time.time() < end:
        if get("/readyz")[0] == 200:
            return
        time.sleep(1)
    raise SystemExit("앱이 준비되지 않았다")


def run(mode: str, out: Path) -> dict:
    env = {"DEGRADED_MODE": mode, "CACHE_TTL": "5"}
    compose("down", "-v")
    compose("up", "-d", "--build", env=env)
    wait_ready()
    day = (datetime.now(KST).date() + timedelta(days=1)).isoformat()
    avail = f"/api/rooms/1/availability?date={day}"
    for p in ("/api/rooms", avail):  # 캐시(정상 사본 + stale 사본) 채우기
        get(p)
    compose("stop", "db")
    time.sleep(6)  # 정상 캐시 TTL(5초) 만료 → 이후 응답은 DB 또는 stale 사본에서만 나올 수 있다

    rows = []
    for i in range(20):
        ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        for name, path, method, body in (
            ("readyz", "/readyz", "GET", None),
            ("availability", avail, "GET", None),
            ("rooms", "/api/rooms", "GET", None),
            ("reserve", "/api/reservations", "POST", {"room_id": 1, "date": day, "slot": 10, "user_id": "degrade_test"}),
        ):
            code, xc, lat = get(path, method, body)
            rows.append({"utc": ts, "mode": mode, "endpoint": name, "status": code, "x_cache": xc, "latency_s": f"{lat:.3f}"})
        time.sleep(1)
    compose("start", "db")

    out.mkdir(parents=True, exist_ok=True)
    with open(out / f"degrade-{mode}.csv", "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)

    summary = {}
    for ep in ("readyz", "availability", "rooms", "reserve"):
        rs = [r for r in rows if r["endpoint"] == ep]
        ok = sum(1 for r in rs if 200 <= r["status"] < 300)
        codes = sorted({str(r["status"]) for r in rs})
        stale = sum(1 for r in rs if r["x_cache"] == "STALE")
        summary[ep] = (ok, len(rs), ",".join(codes), stale)
    return summary


def main() -> None:
    which = sys.argv[1] if len(sys.argv) > 1 else "both"
    out = Path(sys.argv[2]) if len(sys.argv) > 2 else ROOT / "evidence" / "local"
    modes = ["false", "true"] if which == "both" else [which]
    lines = [
        "# DB 장애 시 동작 비교 (로컬 docker compose)",
        "",
        f"- 측정 시각(UTC): {datetime.now(timezone.utc):%Y-%m-%d %H:%M}",
        "- 방법: 캐시를 데운 뒤 DB 컨테이너 정지 → 정상 캐시 TTL(5초) 만료 후 1초 간격 20회 요청",
        "- 주의: 로컬 단일 앱 컨테이너 기준이다. 쿠버네티스에서는 readyz 503이면 파드가 Service에서 빠져 "
        "모든 요청이 연결 실패가 된다(개선 전의 실제 영향은 아래 표보다 크다).",
        "",
        "| 모드 | 엔드포인트 | 성공/전체 | 응답 코드 | STALE 응답 |",
        "|---|---|---|---|---|",
    ]
    for m in modes:
        s = run(m, out)
        label = "개선 전 (DEGRADED_MODE=false)" if m == "false" else "개선 후 (DEGRADED_MODE=true)"
        for ep, (ok, n, codes, stale) in s.items():
            lines.append(f"| {label} | {ep} | {ok}/{n} | {codes} | {stale} |")
    compose("down", "-v")
    (out / "degrade-summary.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
