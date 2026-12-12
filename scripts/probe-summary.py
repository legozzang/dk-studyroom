"""probe.sh 결과 요약: 대상(target)별 가용성, 실패 구간(다운타임), 최대 연속 실패 시간.

사용: python scripts/probe-summary.py evidence/s1/probe.csv [--from UTC] [--to UTC]
- 성공 = HTTP 200. 실패 구간은 연속 실패의 첫 시각부터 다음 성공 시각까지다.
- 종료까지 이어진 실패 구간의 길이는 관측된 하한이다.
- 페일오버 시간 = 장애 주입 후 첫 실패부터 다시 성공할 때까지(살아 있는 노드로 들어간 target 기준).
"""
import argparse
import csv
from collections import defaultdict
from datetime import datetime


def ts(s: str) -> datetime:
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("csv")
    ap.add_argument("--from", dest="since")
    ap.add_argument("--to", dest="until")
    a = ap.parse_args()
    rows = defaultdict(list)
    with open(a.csv, encoding="utf-8") as f:
        for r in csv.DictReader(f):
            if a.since and r["utc"] < a.since or a.until and r["utc"] > a.until:
                continue
            rows[r["target"]].append(r)
    print("| target | 기록 | 성공 | 가용성 | 실패 구간(UTC) | 최장 연속 실패 |")
    print("|---|---|---|---|---|---|")
    for t, rs in sorted(rows.items()):
        ok = sum(1 for r in rs if r["http_code"] == "200")
        windows, start = [], None
        for r in rs:
            if r["http_code"] != "200" and start is None:
                start = r["utc"]
            elif r["http_code"] == "200" and start is not None:
                windows.append((start, r["utc"]))
                start = None
        if start is not None:
            windows.append((start, rs[-1]["utc"] + "(끝까지)"))
        durations = [(ts(e[:20]) - ts(s)).total_seconds() for s, e in windows]
        longest = max(durations, default=0)
        bound = "≥ " if start is not None else ""
        desc = "; ".join(f"{s[11:19]}~{e[11:19]}" for s, e in windows[:5]) + (" …" if len(windows) > 5 else "") or "없음"
        print(f"| {t} | {len(rs)} | {ok} | {ok / len(rs) * 100:.2f}% | {desc} | {bound}{longest:.0f}초 |")
    pods = defaultdict(set)
    for t, rs in rows.items():
        for r in rs:
            if r["pod"] != "none":
                pods[t].add(r["pod"])
    print("\n응답한 파드:", {t: sorted(p) for t, p in pods.items()})


if __name__ == "__main__":
    main()
