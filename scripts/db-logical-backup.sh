#!/usr/bin/env bash
# DB 논리 백업(내보내기·가져오기) — SSH 없이 api 파드 안에서 앱과 같은 DB 계정으로 실행한다.
# 왜: backup-pull.sh·restore.sh는 PC → DB VM SSH가 필요한데, DB VM 방화벽(ufw)은 처음 만들 때의
#     admin_cidr만 허용한다. PC의 VPN 주소가 바뀌면 SSH가 막히고 VM을 다시 만들기 전에는 고칠 수 없다
#     (S1b 재구축 시험에서 실제로 발생). 이 경로는 앱이 이미 쓰는 연결(NetworkPolicy·ufw 허용)만 쓴다.
# 비밀번호는 파드 환경 변수(Secret)로만 쓰고 화면·파일에 남기지 않는다.
# 앱 계정 권한(SELECT·INSERT·UPDATE·DELETE·CREATE·INDEX·ALTER·REFERENCES)으로 되도록 표를 지우지 않고
# 행만 넣는다(INSERT IGNORE). 스키마와 기본 방은 앱이 시작할 때 만든다.
#
# 사용: scripts/db-logical-backup.sh export [저장 디렉터리, 기본 ./backups]
#         → studyroom-<UTC>.json + .json.sha256 + .json.meta(backup_utc·rows: rpo-rto.sh 형식)
#       scripts/db-logical-backup.sh import <backups/studyroom-*.json>
#         → sha256 확인 후 넣고, 예약 행 수가 meta와 같은지 검증
# KUBECONFIG가 대상 클러스터를 가리켜야 한다(기본 ~/.kube/studyroom.config).
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/studyroom.config}"
NS=studyroom
MODE="${1:?사용: $0 export [dir] | import <file.json>}"

pod() {
  kubectl -n "$NS" get pods -l app.kubernetes.io/name=studyroom-api \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}'
}
P=$(pod)
[ -n "$P" ] || { echo "Running api 파드 없음"; exit 1; }

case "$MODE" in
export)
  DIR="${2:-./backups}"; mkdir -p "$DIR"
  TS=$(date -u +%Y%m%dT%H%M%SZ)
  F="$DIR/studyroom-$TS.json"
  kubectl -n "$NS" exec "$P" -c api -- python -c '
import os, json, datetime, pymysql
c = pymysql.connect(host=os.environ["DB_HOST"], port=int(os.environ.get("DB_PORT", "3306")),
                    user=os.environ["DB_USER"], password=os.environ["DB_PASSWORD"],
                    database=os.environ["DB_NAME"], connect_timeout=5)
cur = c.cursor()
cur.execute("START TRANSACTION WITH CONSISTENT SNAPSHOT")
out = {"exported_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
for t in ("rooms", "reservations"):
    cur.execute("SELECT * FROM " + t + " ORDER BY id")
    cols = [d[0] for d in cur.description]
    out[t] = {"columns": cols, "rows": [[v.isoformat(sep=" ") if isinstance(v, datetime.datetime)
              else v.isoformat() if isinstance(v, datetime.date) else v for v in r] for r in cur.fetchall()]}
c.rollback()
print(json.dumps(out, ensure_ascii=False))' > "$F"
  ROWS=$(python -I -c 'import json,sys; print(len(json.load(open(sys.argv[1], encoding="utf-8"))["reservations"]["rows"]))' "$F")
  ( cd "$DIR" && sha256sum "$(basename "$F")" > "$(basename "$F").sha256" )
  printf 'backup_utc=%s\nrows=%s\nmethod=logical-json(api pod)\n' "$TS" "$ROWS" > "$F.meta"
  echo "export_utc=$TS rows=$ROWS file=$F"
  ;;
import)
  F="${2:?import <file.json>}"
  echo "restore_start_utc=$(date -u +%FT%TZ)"
  ( cd "$(dirname "$F")" && sha256sum -c "$(basename "$F").sha256" )
  EXPECT=$(grep '^rows=' "$F.meta" | cut -d= -f2)
  kubectl -n "$NS" exec -i "$P" -c api -- python -c '
import os, sys, json, pymysql
d = json.load(sys.stdin)
c = pymysql.connect(host=os.environ["DB_HOST"], port=int(os.environ.get("DB_PORT", "3306")),
                    user=os.environ["DB_USER"], password=os.environ["DB_PASSWORD"],
                    database=os.environ["DB_NAME"], connect_timeout=5)
cur = c.cursor()
cur.execute("SELECT id, name FROM rooms")
have = dict(cur.fetchall())
for t in ("rooms", "reservations"):
    cols = d[t]["columns"]
    sql = "INSERT IGNORE INTO %s (%s) VALUES (%s)" % (t, ",".join(cols), ",".join(["%s"] * len(cols)))
    if t == "rooms":
        i, n = cols.index("id"), cols.index("name")
        bad = [r for r in d[t]["rows"] if r[i] in have and have[r[i]] != r[n]]
        if bad:
            sys.exit("방 id와 이름이 백업과 다름: %r" % bad[:3])
    cur.executemany(sql, d[t]["rows"])
c.commit()
cur.execute("SELECT COUNT(*) FROM reservations")
print(cur.fetchone()[0])' < "$F" > /tmp/studyroom-import-rows.$$
  ROWS=$(tail -1 /tmp/studyroom-import-rows.$$); rm -f /tmp/studyroom-import-rows.$$
  echo "rows: expected=$EXPECT restored=$ROWS"
  [ "$ROWS" = "$EXPECT" ] || { echo "행 수 불일치(새 DB에 다른 예약이 먼저 생겼는지 확인)"; exit 1; }
  echo "restore_end_utc=$(date -u +%FT%TZ)  (앱 /readyz 200·예약 성공 확인 시각을 T1로 기록)"
  ;;
*) echo "사용: $0 export [dir] | import <file.json>"; exit 2 ;;
esac
