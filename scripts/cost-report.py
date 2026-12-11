"""비용 계산: VM-시간 기준 월 비용과 사용자당 비용 (S6, 리포트 7장).

Solid Cloud는 학생에게 과금하지 않으므로 "VM-시간"을 1차 지표로 쓰고, 금액은 비교용 단가(--price, 원/VM-시간)를 넣어 환산한다.
단가는 출처(공식 요금표 URL과 조회일)를 리포트에 함께 적는다. 단가를 바꿔도 구성 사이의 비율은 같다.

1) 설계 비교(측정 없이 계산):
   python scripts/cost-report.py plan --price 0 --users 3000 --night-hours 6
2) 실측(node-watch.sh 기록으로 실제 워커-시간 계산):
   python scripts/cost-report.py measured evidence/s6/nodes.csv --price 0 --users 3000
"""
import argparse
import csv
from datetime import datetime

HOURS_MONTH = 720  # 30일
FIXED_VMS = 2      # 컨트롤 노드 1 + DB VM 1 (항상 켜짐)


def won(x: float) -> str:
    return f"{x:,.0f}원"


def plan(a) -> None:
    day_h = 24 - a.night_hours
    configs = [
        ("A. 기준: 워커 1 고정 (SPOF)", 1 * 24),
        ("B. 가용성: 워커 2 고정", 2 * 24),
        (f"C. 가용성+비용: 오토스케일링(주간 2, 야간 {a.night_hours}h 1)", 2 * day_h + 1 * a.night_hours),
    ]
    print(f"가정: 월 {HOURS_MONTH}시간, 상시 VM {FIXED_VMS}대(컨트롤+DB), 단가 {won(a.price)}/VM-시간, 사용자 {a.users:,}명\n")
    print("| 구성 | 워커-시간/일 | VM-시간/월 | B 대비 | 월 비용 | 사용자당 월 비용 |")
    print("|---|---|---|---|---|---|")
    base_b = (FIXED_VMS * 24 + 2 * 24) * 30
    for name, worker_h in configs:
        vmh = (FIXED_VMS * 24 + worker_h) * 30
        cost = vmh * a.price
        print(f"| {name} | {worker_h} | {vmh:,} | {(vmh - base_b) / base_b * 100:+.1f}% | {won(cost)} | {won(cost / a.users) if a.users else '-'} |")


def measured(a) -> None:
    rows = list(csv.DictReader(open(a.csv, encoding="utf-8")))
    if len(rows) < 2:
        raise SystemExit("기록이 2줄 이상 필요하다")
    t = [datetime.strptime(r["utc"], "%Y-%m-%dT%H:%M:%SZ") for r in rows]
    worker_h = 0.0
    for i in range(len(rows) - 1):
        dt = (t[i + 1] - t[i]).total_seconds() / 3600
        worker_h += int(rows[i]["ready_workers"] or 0) * dt
    span = (t[-1] - t[0]).total_seconds() / 3600
    avg_workers = worker_h / span
    vmh_month = (FIXED_VMS + avg_workers) * HOURS_MONTH
    print(f"관측 구간: {t[0]:%Y-%m-%d %H:%M} ~ {t[-1]:%Y-%m-%d %H:%M} UTC ({span:.1f}시간)")
    print(f"워커-시간: {worker_h:.1f} (평균 워커 {avg_workers:.2f}대)")
    print(f"월 환산 VM-시간: {vmh_month:,.0f} (상시 {FIXED_VMS}대 + 평균 워커)")
    print(f"월 비용: {won(vmh_month * a.price)}, 사용자당: {won(vmh_month * a.price / a.users) if a.users else '-'}")
    if span < 24:
        print("주의: 관측이 24시간 미만이라 야간 축소가 월 환산에 고르게 반영되지 않았을 수 있다. 하루 이상 기록을 권장한다.")


def main() -> None:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="mode", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--night-hours", type=int, default=6)
    m = sub.add_parser("measured")
    m.add_argument("csv")
    for s in (p, m):
        s.add_argument("--price", type=float, default=0.0, help="원/VM-시간(비교용 단가, 출처 명시)")
        s.add_argument("--users", type=int, default=3000)
    a = ap.parse_args()
    plan(a) if a.mode == "plan" else measured(a)


if __name__ == "__main__":
    main()
