#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層の修正がそれぞれ効いていることと、正常系が壊れていないことを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。ローカル（127.0.0.1）の自分のラボだけを対象にする。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23520}"
DIRECT_PORT="${LAB_DIRECT_PORT:-23521}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-tenant-datastore-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# req <METHOD> <PATH> <KEY or -> <BODY or -> <OUTFILE>  → HTTP 状態コードを標準出力へ（応答ヘッダは OUTFILE.hdr）
req() {
  local method="$1" path="$2" key="$3" body="$4" out="$5"
  if [[ "$key" == "-" && "$body" == "-" ]]; then
    curl -sS -m 5 --path-as-is -D "${out}.hdr" -o "$out" -w '%{http_code}' -X "$method" "${BASE_URL}${path}"
  elif [[ "$key" == "-" ]]; then
    curl -sS -m 5 --path-as-is -D "${out}.hdr" -o "$out" -w '%{http_code}' -X "$method" -H 'Content-Type: application/json' --data "$body" "${BASE_URL}${path}"
  elif [[ "$body" == "-" ]]; then
    curl -sS -m 5 --path-as-is -D "${out}.hdr" -o "$out" -w '%{http_code}' -X "$method" -H "Authorization: Bearer ${key}" "${BASE_URL}${path}"
  else
    curl -sS -m 5 --path-as-is -D "${out}.hdr" -o "$out" -w '%{http_code}' -X "$method" -H "Authorization: Bearer ${key}" -H 'Content-Type: application/json' --data "$body" "${BASE_URL}${path}"
  fi
}

# 応答に架空の個人データ・鍵の値が1つも含まれないこと
no_pii() {
  python3 - "$@" <<'PY'
import pathlib, sys
markers = ["山田 太郎", "鈴木 一郎", "伊藤 美咲", "佐藤 花子", "渡辺 健太", "090-0000-00", "@example.invalid",
           "会場受け取り", "demo_pub_", "demo_srv_", "demo_ops_"] + sys.argv[2:]
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
hit = [m for m in markers if m in raw]
if hit:
    sys.exit(f"FAIL: response {sys.argv[1]} contains {hit}")
PY
}

# expect_json <FILE> <期待する JSON 文字列>：本文が期待どおりの JSON と完全一致すること
expect_json() {
  python3 - "$1" "$2" <<'PY'
import json, pathlib, sys
try:
    got = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception as e:
    sys.exit(f"FAIL: body of {sys.argv[1]} is not JSON ({e})")
if got != json.loads(sys.argv[2]):
    sys.exit(f"FAIL: unexpected body {got!r}, expected {sys.argv[2]}")
PY
}

# deny <METHOD> <PATH> <KEY or -> <BODY or -> <期待コード> <期待 JSON>
deny() {
  local out="$TMP_DIR/deny_$RANDOM.json" code
  code="$(req "$1" "$2" "$3" "$4" "$out")"
  [[ "$code" == "$5" ]] || fail "expected $5 for $1 $2 key=$3, got ${code}"
  expect_json "$out" "$6"
  no_pii "$out"
}

psql_db() {
  docker compose exec -T db psql -U postgres -d lab_datastore -v ON_ERROR_STOP=1 -t -A -c "$1"
}

UNAUTH='{"detail":"authentication_required"}'
FORBID='{"detail":"forbidden"}'
NOTFOUND='{"detail":"not_found"}'

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-tenant-datastore-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

echo "=== [1] Layer 1: personal-data collections are not readable without a key; template default and all tenants are private ==="
# 鍵なし・鍵の形が違う・クエリに鍵を付ける、の各形で 401 になること
for t in shop-a shop-b; do
  deny GET "/v1/t/${t}/collections/orders/records" - - 401 "$UNAUTH"
  deny GET "/v1/t/${t}/collections/orders/records?key=demo_srv_${t/-/_}" - - 401 "$UNAUTH"
done
code="$(curl -sS -m 5 -o "$TMP_DIR/basic.json" -w '%{http_code}' -H 'Authorization: Basic demo' "${BASE_URL}/v1/t/shop-a/collections/orders/records")"
[[ "$code" == "401" ]] || fail "expected 401 for non-Bearer Authorization, got ${code}"
expect_json "$TMP_DIR/basic.json" "$UNAUTH"
no_pii "$TMP_DIR/basic.json"
code="$(curl -sS -m 5 -o "$TMP_DIR/basic_cat.json" -w '%{http_code}' -H 'Authorization: Basic demo' "${BASE_URL}/v1/t/shop-a/collections/catalog/records")"
[[ "$code" == "401" ]] || fail "expected 401 for non-Bearer Authorization on catalog, got ${code}"
expect_json "$TMP_DIR/basic_cat.json" "$UNAUTH"
code="$(curl -sS -m 5 -o "$TMP_DIR/empty.json" -w '%{http_code}' -H 'Authorization: Bearer ' "${BASE_URL}/v1/t/shop-a/collections/orders/records")"
[[ "$code" == "401" ]] || fail "expected 401 for empty Bearer value, got ${code}"
no_pii "$TMP_DIR/empty.json"

# 正常系：catalog は鍵なしで読める／自テナントの server 鍵は予約データを読める（no-store 付き）
code="$(req GET /v1/t/shop-a/collections/catalog/records - - "$TMP_DIR/cat.json")"
[[ "$code" == "200" ]] || fail "expected anonymous catalog read to return 200, got ${code}"
code="$(req GET /v1/t/shop-a/collections/orders/records demo_srv_shop_a - "$TMP_DIR/a_srv.json")"
[[ "$code" == "200" ]] || fail "expected shop-a server key to read shop-a/orders, got ${code}"
python3 - "$TMP_DIR/cat.json" "$TMP_DIR/a_srv.json" <<'PY'
import json, pathlib, sys
cat = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
srv = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
skus = [i["data"].get("sku") for i in cat.get("items", [])]
if skus != ["SAMPLE-T01", "SAMPLE-B02"]:
    sys.exit(f"FAIL: catalog items unexpected: {skus}")
codes = {i["data"].get("order_code") for i in srv.get("items", [])}
names = {i["data"].get("name") for i in srv.get("items", [])}
if not {"A-0001", "A-0002", "A-0003"} <= codes or "山田 太郎" not in names or srv.get("count") != len(srv.get("items", [])):
    sys.exit(f"FAIL: server-key read of shop-a/orders missing seeded orders: {sorted(c for c in codes if c)}")
if any(i["data"].get("order_code", "").startswith("B-") for i in srv["items"]):
    sys.exit("FAIL: shop-b order appeared in shop-a/orders")
PY
grep -qi '^cache-control: no-store' "$TMP_DIR/a_srv.json.hdr" || fail "missing Cache-Control: no-store on personal data response"

# 全テナントの設定点検：テンプレートの既定と「個人データを含むのに public」の件数
tmpl="$(psql_db "SELECT default_read_acl FROM lab_provision_template WHERE template_id = 1;")"
[[ "$tmpl" == "private" ]] || fail "provisioning template default_read_acl is '${tmpl}', expected 'private'"
open_cnt="$(psql_db "SELECT count(*) FROM lab_collections WHERE contains_personal AND read_acl <> 'private';")"
[[ "$open_cnt" == "0" ]] || fail "${open_cnt} personal-data collection(s) are not private across tenants"
check_rc=0
psql_db "BEGIN; INSERT INTO lab_collections (tenant_id, collection_name, read_acl, contains_personal) VALUES ('shop-a', 'bad_public_pii', 'public', TRUE); ROLLBACK;" >/dev/null 2>&1 || check_rc=$?
[[ "$check_rc" -ne 0 ]] || fail "DB CHECK constraint allowed contains_personal=TRUE with read_acl='public'"

# 新しく作るコレクション（初期構築）も private になり、鍵なしでは読めないこと
probe="probe_$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
marker="MARK-${probe}"
code="$(req POST /admin/tenants/shop-b/collections demo_ops_admin "{\"name\":\"${probe}\",\"contains_personal\":true}" "$TMP_DIR/prov.json")"
[[ "$code" == "201" ]] || fail "expected provisioning to return 201, got ${code}"
python3 - "$TMP_DIR/prov.json" "$probe" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d != {"tenant_id": "shop-b", "name": sys.argv[2], "read_acl": "private", "contains_personal": True}:
    sys.exit(f"FAIL: unexpected provisioning result {d}")
PY
deny POST /admin/tenants/shop-b/collections demo_srv_shop_b "{\"name\":\"${probe}x\",\"contains_personal\":true}" 403 "$FORBID"
code="$(req POST "/v1/t/shop-b/collections/${probe}/records" demo_srv_shop_b "{\"name\":\"${marker}\"}" "$TMP_DIR/probe_c.json")"
[[ "$code" == "201" ]] || fail "expected server-key create on ${probe} to return 201, got ${code}"
deny GET "/v1/t/shop-b/collections/${probe}/records" - - 401 "$UNAUTH"
code="$(req GET "/v1/t/shop-b/collections/${probe}/records" demo_srv_shop_b - "$TMP_DIR/probe_r.json")"
[[ "$code" == "200" ]] || fail "expected server-key read of ${probe} to return 200, got ${code}"
grep -q "$marker" "$TMP_DIR/probe_r.json" || fail "server-key read of ${probe} did not return the probe record"
echo "PASS [1]: anonymous reads denied (6 forms), catalog stays public, template default and all tenants private, new collection private."

echo "=== [2] Layer 2: publishable keys cannot read, keys cannot cross tenants, own server keys still work ==="
code="$(req GET /shop/shop-a/ - - "$TMP_DIR/shop_a.html")"
[[ "$code" == "200" ]] || fail "storefront page of shop-a returned ${code}"
grep -q "data-publishable-key='demo_pub_shop_a'" "$TMP_DIR/shop_a.html" || fail "storefront page no longer carries its publishable key"
code="$(req GET /shop/shop-a - - "$TMP_DIR/shop_a_redir.txt")"
[[ "$code" == "307" ]] || fail "expected 307 redirect for /shop/shop-a without trailing slash, got ${code}"
grep -qi "^location: http://127\.0\.0\.1:${PORT}/shop/shop-a/" "$TMP_DIR/shop_a_redir.txt.hdr" || fail "redirect Location lost port ${PORT}"

deny GET /v1/t/shop-a/collections/orders/records demo_pub_shop_a - 403 "$FORBID"
deny GET /v1/t/shop-b/collections/orders/records demo_pub_shop_b - 403 "$FORBID"
deny GET /v1/t/shop-b/collections/orders/records demo_pub_shop_a - 403 "$FORBID"
deny GET /v1/t/shop-b/collections/orders/records demo_srv_shop_a - 403 "$FORBID"
deny GET /v1/t/shop-a/collections/orders/records demo_srv_shop_b - 403 "$FORBID"
deny GET /v1/t/shop-a/collections/orders/records demo_ops_admin - 403 "$FORBID"
deny GET "/v1/t/shop-b/collections/${probe}/records" demo_pub_shop_b - 403 "$FORBID"
deny GET /v1/t/shop-a/collections/orders/records demo_invalid_key_zz - 401 "$UNAUTH"
# 未存在コレクションの列挙防止（未認証=401、権限なし鍵=403 で 404 を返さない）
deny GET /v1/t/shop-b/collections/no_such_coll/records - - 401 "$UNAUTH"
deny GET /v1/t/shop-b/collections/no_such_coll/records demo_srv_shop_a - 403 "$FORBID"

cross="X-$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
deny POST /v1/t/shop-b/collections/orders/records demo_pub_shop_a "{\"order_code\":\"${cross}\"}" 403 "$FORBID"
deny POST /v1/t/shop-b/collections/orders/records demo_srv_shop_a "{\"order_code\":\"${cross}\"}" 403 "$FORBID"
deny POST /v1/t/shop-b/collections/orders/records demo_ops_admin "{\"order_code\":\"${cross}\"}" 403 "$FORBID"
deny POST /v1/t/shop-b/collections/orders/records - "{\"order_code\":\"${cross}\"}" 401 "$UNAUTH"
# publishable 鍵は自テナントであっても catalog 等の予約以外のコレクションへ書き込めないこと
deny POST /v1/t/shop-a/collections/catalog/records demo_pub_shop_a "{\"sku\":\"${cross}\",\"title\":\"spam\"}" 403 "$FORBID"
deny POST "/v1/t/shop-b/collections/${probe}/records" demo_pub_shop_b "{\"name\":\"${cross}\"}" 403 "$FORBID"
cross_rows="$(psql_db "SELECT count(*) FROM lab_records WHERE data::text LIKE '%${cross}%';")"
[[ "$cross_rows" == "0" ]] || fail "disallowed create left ${cross_rows} row(s) in lab_records"

# 正常系：店頭の publishable 鍵で自テナントに予約を作れる／自テナントの server 鍵で読める
own="A-$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
code="$(req POST /v1/t/shop-a/collections/orders/records demo_pub_shop_a "{\"order_code\":\"${own}\",\"name\":\"山田 太郎\"}" "$TMP_DIR/own_c.json")"
[[ "$code" == "201" ]] || fail "expected storefront publishable key to create an order in its own tenant, got ${code}"
code="$(req GET /v1/t/shop-b/collections/orders/records demo_srv_shop_b - "$TMP_DIR/b_srv.json")"
[[ "$code" == "200" ]] || fail "expected shop-b server key to read shop-b/orders, got ${code}"
grep -q "佐藤 花子" "$TMP_DIR/b_srv.json" || fail "shop-b server-key read did not return shop-b orders"
code="$(req GET /v1/t/shop-a/collections/orders/records demo_srv_shop_a - "$TMP_DIR/a_srv2.json")"
[[ "$code" == "200" ]] && grep -q "$own" "$TMP_DIR/a_srv2.json" || fail "order created by the storefront key is not readable by the shop-a server key"

pub_read="$(psql_db "SELECT count(*) FROM lab_api_keys WHERE key_kind = 'publishable' AND 'read' = ANY(scopes);")"
[[ "$pub_read" == "0" ]] || fail "${pub_read} publishable key(s) still carry the read scope"
echo "PASS [2]: 8 read denials and 4 write denials as expected, storefront create and own server-key reads work, no publishable key has read."

echo "=== [3] Layer 3: legacy export path closed through the gateway, direct API port not published, network separation ==="
for spec in \
  "-:/v1/t/shop-a/export" \
  "-:/v1/t/shop-b/export/" \
  "-:/v1/t/shop-a/export?format=json" \
  "-:/v1/t/shop-a/./export" \
  "-:/v1/t/SHOP-A/EXPORT" \
  "demo_pub_shop_b:/v1/t/shop-b/export" \
  "demo_srv_shop_a:/v1/t/shop-b/export" \
  "demo_srv_shop_b:/v1/t/shop-b/export"; do
  key="${spec%%:*}"
  path="${spec#*:}"
  out="$TMP_DIR/export_$RANDOM.txt"
  code="$(req GET "$path" "$key" - "$out")"
  [[ "$code" == "404" ]] || fail "expected 404 for export path ${path} (key=${key}), got ${code}"
  no_pii "$out"
done

api_cid="$(docker compose ps -q api)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
[[ -n "$api_cid" && -n "$db_cid" && -n "$gw_cid" ]] || fail "could not find api/db/gateway containers of this project"
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
api, db, gw, port = sys.argv[1:5]
def inspect(cid, fmt):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", fmt, cid], text=True))
for label, cid in (("api", api), ("db", db)):
    ports = inspect(cid, "{{json .NetworkSettings.Ports}}") or {}
    if any(v for v in ports.values()):
        sys.exit(f"FAIL: {label} publishes host ports: {ports}")
gp = inspect(gw, "{{json .NetworkSettings.Ports}}") or {}
published = {k: v for k, v in gp.items() if v}
b = published.get("8080/tcp") or []
if list(published) != ["8080/tcp"] or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not exactly 127.0.0.1:{port}: {gp}")
db_nets = inspect(db, "{{json .NetworkSettings.Networks}}")
gw_nets = inspect(gw, "{{json .NetworkSettings.Networks}}")
if set(db_nets) & set(gw_nets):
    sys.exit(f"FAIL: db and gateway share a network: {set(db_nets) & set(gw_nets)}")
for net in db_nets:
    internal = json.loads(subprocess.check_output(["docker", "network", "inspect", "-f", "{{json .Internal}}", net], text=True))
    if internal is not True:
        sys.exit(f"FAIL: db network {net} is not internal")
PY

direct_rc=0
curl -sS -m 3 -o /dev/null "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null || direct_rc=$?
[[ "$direct_rc" == "7" ]] || fail "expected connection refused (curl rc=7) on direct port ${DIRECT_PORT}, got rc=${direct_rc}"

pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
[[ -n "$pid1_uid" && "$pid1_uid" != "0" ]] || fail "api PID 1 runs as root (uid=${pid1_uid})"
code="$(req GET /ready - - "$TMP_DIR/ready.json")"
[[ "$code" == "200" ]] || fail "gateway /ready returned ${code}"
echo "PASS [3]: 8 export-path forms return 404 without data, only 127.0.0.1:${PORT} is published, db is on an internal network only, direct port refused, PID 1 uid=${pid1_uid}."

echo "=== [4] Layer 4: every read decision is recorded 1-to-1 without personal data or key values; the app cannot alter the log ==="
start_max="$(psql_db "SELECT coalesce(max(log_id), 0) FROM lab_access_log;")"
[[ "$start_max" =~ ^[0-9]+$ ]] || fail "could not read lab_access_log max id (got '${start_max}')"

code="$(req GET /v1/t/shop-a/collections/orders/records - - "$TMP_DIR/l1.json")";                     [[ "$code" == "401" ]] || fail "log seq 1 got ${code}"
code="$(req GET /v1/t/shop-a/collections/orders/records demo_srv_shop_a - "$TMP_DIR/l2.json")";       [[ "$code" == "200" ]] || fail "log seq 2 got ${code}"
code="$(req GET /v1/t/shop-b/collections/orders/records demo_pub_shop_b - "$TMP_DIR/l3.json")";       [[ "$code" == "403" ]] || fail "log seq 3 got ${code}"
code="$(req GET /v1/t/shop-b/collections/orders/records demo_srv_shop_a - "$TMP_DIR/l4.json")";       [[ "$code" == "403" ]] || fail "log seq 4 got ${code}"
code="$(req GET /v1/t/shop-b/collections/orders/records demo_invalid_key_zz - "$TMP_DIR/l5.json")";   [[ "$code" == "401" ]] || fail "log seq 5 got ${code}"
code="$(req GET /v1/t/shop-b/collections/catalog/records - - "$TMP_DIR/l6.json")";                    [[ "$code" == "200" ]] || fail "log seq 6 got ${code}"
code="$(req GET /v1/t/shop-b/collections/no_such_coll/records demo_srv_shop_b - "$TMP_DIR/l7.json")"; [[ "$code" == "404" ]] || fail "log seq 7 got ${code}"
expect_json "$TMP_DIR/l7.json" "$NOTFOUND"

psql_db "SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, tenant_id, collection_name, actor_label, decision, returned_count FROM lab_access_log WHERE log_id > ${start_max}) t;" > "$TMP_DIR/new_logs.json"
psql_db "SELECT coalesce(json_agg(t)::text, '[]') FROM lab_access_log t;" > "$TMP_DIR/all_logs.json"

python3 - "$TMP_DIR/new_logs.json" "$TMP_DIR/l2.json" <<'PY'
import json, pathlib, sys
rows = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip() or "[]")
n_a = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))["count"]
expected = [
    ("shop-a", "orders", "anonymous", "denied_unauthenticated", 0),
    ("shop-a", "orders", "shop-a-server", "allowed", n_a),
    ("shop-b", "orders", "shop-b-storefront", "denied_forbidden", 0),
    ("shop-b", "orders", "shop-a-server", "denied_forbidden", 0),
    ("shop-b", "orders", "invalid_key", "denied_unauthenticated", 0),
    ("shop-b", "catalog", "anonymous", "allowed", 1),
    ("shop-b", "no_such_coll", "shop-b-server", "denied_not_found", 0),
]
actual = [(r["tenant_id"], r["collection_name"], r["actor_label"], r["decision"], r["returned_count"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: access log rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
PY
no_pii "$TMP_DIR/all_logs.json" "demo_invalid_key_zz" "MARK-"

docker compose exec -T api python3 - <<'PY'
import os, sys, psycopg
checks = [
    ("select_log", "SELECT * FROM lab_access_log LIMIT 1"),
    ("update_log", "UPDATE lab_access_log SET decision = 'allowed'"),
    ("delete_log", "DELETE FROM lab_access_log"),
    ("truncate_log", "TRUNCATE lab_access_log"),
    ("open_acl", "UPDATE lab_collections SET read_acl = 'public'"),
    ("grant_scope", "UPDATE lab_api_keys SET scopes = ARRAY['create','read']"),
    ("delete_records", "DELETE FROM lab_records"),
]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    if conn.execute("SELECT rolsuper FROM pg_roles WHERE rolname = current_user").fetchone()[0] is not False:
        sys.exit("FAIL: app DB role is superuser")
    for label, sql in checks:
        try:
            with conn.transaction():
                conn.execute(sql)
                raise RuntimeError("rollback")
        except psycopg.Error as e:
            if e.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with sqlstate={e.sqlstate}, expected 42501")
            continue
        except RuntimeError:
            sys.exit(f"FAIL: {label} unexpectedly succeeded")
print("app role denied 7 log/config/record alterations with 42501")
PY
echo "PASS [4]: 7 requests matched 7 access-log rows exactly, no personal data or key values in the log, app role cannot read/alter it."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
