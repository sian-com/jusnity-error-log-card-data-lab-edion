#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22580}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-ec-errorlog-lab"
LOG_DIR="/var/log/lab_app"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 呼び出しの引数が分かれていないかを確かめてから送る（JSON 本文は必ず変数で渡す）
post_json() {
  if [[ $# -ne 3 ]]; then
    echo "ERROR: post_json needs exactly 3 args (got $#)" >&2
    exit 1
  fi
  curl -sS -o "$3" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' --data-binary "$2" "${BASE_URL}$1"
}

expect_code() {
  if [[ $# -ne 3 ]]; then
    echo "ERROR: expect_code needs exactly 3 args (got $#)" >&2
    exit 1
  fi
  if [[ "$1" != "$2" ]]; then
    echo "FAIL: $3 expected HTTP $2, got $1" >&2
    exit 1
  fi
}

expect_json() {
  # expect_json <file> <python-literal-of-expected-object> <label>
  if [[ $# -ne 3 ]]; then
    echo "ERROR: expect_json needs exactly 3 args (got $#)" >&2
    exit 1
  fi
  python3 - "$1" "$2" "$3" <<'PY'
import ast, json, pathlib, sys
got = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
want = ast.literal_eval(sys.argv[2])
if got != want:
    sys.exit(f"FAIL: {sys.argv[3]} body {got!r} != {want!r}")
PY
}

make_order() {
  python3 - "$@" <<'PY'
import json, sys
ref, product, qty, pan, expiry, holder, cvc = sys.argv[1:8]
print(json.dumps({
    "order_ref": ref, "product_code": product, "quantity": int(qty),
    "customer": {"name": "山田 太郎", "email": "taro.yamada@example.invalid", "phone": "090-0000-0011"},
    "card": {"number": pan, "expiry": expiry, "holder": holder, "security_code": cvc},
}, ensure_ascii=False))
PY
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("variant")=="hardened-solution" and d.get("products_seeded")==3 else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi
app_cid="$(docker compose ps -q app)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
if [[ -z "$app_cid" || -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "ERROR: app/db/gateway containers of this compose project are not running" >&2
  exit 1
fi

start_max_id="$(docker compose exec -T db psql -U postgres -d lab_shop -t -A -c "SELECT coalesce(max(event_id), 0) FROM security_events;")"
if ! [[ "$start_max_id" =~ ^[0-9]+$ ]]; then
  echo "ERROR: could not read security_events (${start_max_id})" >&2
  exit 1
fi

RUN_ID="$(python3 -c 'import secrets
while True:
    r = secrets.token_hex(4)
    if "7391" not in r:
        print(r)
        break')"
REF_OK="LABREF-${RUN_ID}-ok"
REF_OOS="LABREF-${RUN_ID}-oos"
REF_QTY="LABREF-${RUN_ID}-qty"
REF_LUHN="LABREF-${RUN_ID}-luhn"
PAN_OK="4111 1111 1111 1111"
PAN_ERR="4242 4242 4242 4242"
PAN_BAD="4242 4242 4242 4241"
EXPIRY="11/31"
HOLDER="TARO YAMADA LABCARD"
CVC="7391"
BAD_PASSWORD="WrongPass-${RUN_ID}"
DEMO_PASSWORD="LabDemo-Pass-2026"

echo "=== [1] Layer 1: error logs keep only allow-listed fields (no card data / password / contact), logging still works ==="
# 反復実行でも今回の実行で増えた各イベント行を1件ずつ数えられるよう、送信前の行数を記録する
docker compose exec -T app python3 - "$LOG_DIR" > "$TMP_DIR/pre_log_counts.json" <<'PY'
import json, os, sys
log_dir = sys.argv[1]
counts = {}
for name in sorted(os.listdir(log_dir)):
    p = os.path.join(log_dir, name)
    if os.path.isfile(p):
        with open(p, encoding="utf-8", errors="replace") as f:
            counts[name] = len(f.read().splitlines())
print(json.dumps(counts))
PY
body="$(make_order "$REF_OK" "LAB-FAN-002" 1 "$PAN_OK" "$EXPIRY" "$HOLDER" "$CVC")"
code="$(post_json /api/orders "$body" "$TMP_DIR/ok.json")"
expect_code "$code" 201 "valid order"
body="$(make_order "$REF_OOS" "LAB-OOS-003" 1 "$PAN_ERR" "$EXPIRY" "$HOLDER" "$CVC")"
code="$(post_json /api/orders "$body" "$TMP_DIR/oos.json")"
expect_code "$code" 409 "out-of-stock order"
expect_json "$TMP_DIR/oos.json" "{'detail': 'out_of_stock'}" "out-of-stock order"
body="$(make_order "$REF_QTY" "LAB-TV-001" 99 "$PAN_ERR" "$EXPIRY" "$HOLDER" "$CVC")"
code="$(post_json /api/orders "$body" "$TMP_DIR/qty.json")"
expect_code "$code" 422 "invalid-quantity order"
expect_json "$TMP_DIR/qty.json" "{'detail': 'invalid_quantity'}" "invalid-quantity order"
body="$(make_order "$REF_LUHN" "LAB-TV-001" 1 "$PAN_BAD" "$EXPIRY" "$HOLDER" "$CVC")"
code="$(post_json /api/orders "$body" "$TMP_DIR/luhn.json")"
expect_code "$code" 422 "invalid-card-number order"
expect_json "$TMP_DIR/luhn.json" "{'detail': 'invalid_card_number'}" "invalid-card-number order"
body="$(make_order "LABREF-${RUN_ID}"$'\n'"INJECTED-LINE" "LAB-TV-001" 1 "$PAN_ERR" "$EXPIRY" "$HOLDER" "$CVC")"
code="$(post_json /api/orders "$body" "$TMP_DIR/inject.json")"
expect_code "$code" 422 "newline in order_ref"
body="$(python3 -c 'import json,sys; print(json.dumps({"login_id": "taro.yamada@example.invalid", "password": sys.argv[1]}))' "$BAD_PASSWORD")"
code="$(post_json /api/login "$body" "$TMP_DIR/login_ng.json")"
expect_code "$code" 401 "wrong-password login"
expect_json "$TMP_DIR/login_ng.json" "{'detail': 'invalid_credentials'}" "wrong-password login"
body="$(python3 -c 'import json,sys; print(json.dumps({"login_id": "taro.yamada@example.invalid", "password": sys.argv[1]}))' "$DEMO_PASSWORD")"
code="$(post_json /api/login "$body" "$TMP_DIR/login_ok.json")"
expect_code "$code" 200 "correct login"
expect_json "$TMP_DIR/login_ok.json" "{'login': 'ok', 'display_name': '山田 太郎'}" "correct login"

# アプリの実行ユーザー（イメージの USER）でログ置き場を読む。root 前提にしない
docker compose exec -T app python3 - "$LOG_DIR" > "$TMP_DIR/log_scan.json" <<'PY'
import json, os, stat, sys
log_dir = sys.argv[1]
st_dir = os.stat(log_dir)
files = []
for name in sorted(os.listdir(log_dir)):
    p = os.path.join(log_dir, name)
    st = os.stat(p)
    with open(p, encoding="utf-8", errors="replace") as f:
        files.append({"name": name, "mode": stat.S_IMODE(st.st_mode), "uid": st.st_uid, "text": f.read()})
status = open("/proc/1/status").read().splitlines()
pid1_uid = int([l.split()[1] for l in status if l.startswith("Uid:")][0])
print(json.dumps({"dir_mode": stat.S_IMODE(st_dir.st_mode), "dir_uid": st_dir.st_uid, "pid1_uid": pid1_uid, "files": files}, ensure_ascii=False))
PY
docker compose logs --no-color app > "$TMP_DIR/app_stdout.txt" 2>&1

python3 - "$TMP_DIR" "$REF_OK" "$REF_OOS" "$REF_QTY" "$REF_LUHN" "$PAN_OK" "$PAN_ERR" "$PAN_BAD" "$EXPIRY" "$HOLDER" "$CVC" "$BAD_PASSWORD" "$DEMO_PASSWORD" <<'PY'
import json, pathlib, re, sys
tmp = pathlib.Path(sys.argv[1])
ref_ok, ref_oos, ref_qty, ref_luhn, pan_ok, pan_err, pan_bad, expiry, holder, cvc, bad_pw, demo_pw = sys.argv[2:14]

ok = json.loads((tmp / "ok.json").read_text(encoding="utf-8"))
if ok.get("status") != "accepted" or ok.get("card_last4") != "1111" or ok.get("order_ref") != ref_ok or not isinstance(ok.get("order_no"), int):
    sys.exit(f"FAIL: valid order response unexpected: {ok}")

scan = json.loads((tmp / "log_scan.json").read_text(encoding="utf-8"))
pre_counts = json.loads((tmp / "pre_log_counts.json").read_text(encoding="utf-8"))
log_text = "\n".join(f["text"] for f in scan["files"])
new_log_lines = []
for f in scan["files"]:
    lines = f["text"].splitlines()
    new_log_lines.extend(lines[pre_counts.get(f["name"], 0):])
stdout_text = (tmp / "app_stdout.txt").read_text(encoding="utf-8", errors="replace")
responses = "\n".join((tmp / n).read_text(encoding="utf-8") for n in ("ok.json", "oos.json", "qty.json", "luhn.json", "inject.json", "login_ng.json", "login_ok.json"))

def must_have_line(*parts):
    lines = [l for l in new_log_lines if all(p in l for p in parts)]
    if len(lines) != 1:
        sys.exit(f"FAIL: expected exactly 1 new log line containing {parts}, got {len(lines)}")
    return lines[0]

# 正常系：エラー・ログインの各イベント行が1件ずつ残っている（許可リストの項目だけ）
must_have_line("order_failed", "code=out_of_stock", f"ref={ref_oos}", "product=LAB-OOS-003", "card=****4242")
must_have_line("order_failed", "code=invalid_quantity", f"ref={ref_qty}", "qty=99", "card=****4242")
must_have_line("order_failed", "code=invalid_card_number", f"ref={ref_luhn}", "card=****4241")
must_have_line("order_failed", "code=invalid_order_ref", "ref=invalid", "card=****4242")
must_have_line("order_accepted", f"ref={ref_ok}", "card_last4=1111")
must_have_line("login_failed", "login_id_sha256=")
must_have_line("login_ok")

forbidden_exact = [holder, expiry, bad_pw, demo_pw, "taro.yamada@example.invalid", "090-0000-0011", "山田 太郎",
                   "security_code", "INJECTED-LINE", '"card"', "payload="]
for label, text in (("log files", log_text), ("app stdout", stdout_text)):
    flat = re.sub(r"[ -]", "", text)
    for pan in (pan_ok, pan_err, pan_bad):
        if re.sub(r"\D", "", pan) in flat:
            sys.exit(f"FAIL: full card number leaked in {label}")
    for marker in forbidden_exact:
        if marker in text:
            sys.exit(f"FAIL: forbidden value {marker!r} found in {label}")
    if re.search(rf"(?<!\d){cvc}(?!\d)", text):
        sys.exit(f"FAIL: security code value leaked in {label}")
for marker in (re.sub(r"\D", "", pan_err), cvc, holder, bad_pw):
    if marker in re.sub(r"[ -]", "", responses) or marker in responses:
        sys.exit(f"FAIL: response body echoed sensitive input {marker!r}")
print(f"PASS [1]: 5 order events + login failure/success logged 1-to-1 with allow-listed fields only; no card number/expiry/holder/security code/password/contact in {len(scan['files'])} log file(s) or stdout.")
PY

echo "=== [2] Layer 2: log area is not reachable from the public side (gateway config + mounts + HTTP) ==="
PROBES=("/logs/" "/logs/app-error.log" "/%6cogs/app-error.log" "/static/../logs/app-error.log" "/logs//app-error.log" "/app-error.log")
i=0
for probe in "${PROBES[@]}"; do
  i=$((i + 1))
  code="$(curl -sS --path-as-is -o "$TMP_DIR/probe_${i}.txt" -w '%{http_code}' -m 5 "${BASE_URL}${probe}")"
  expect_code "$code" 404 "probe ${probe}"
  expect_json "$TMP_DIR/probe_${i}.txt" "{'detail': 'not_found'}" "probe ${probe}"
done
code="$(curl -sS -o "$TMP_DIR/home.html" -w '%{http_code}' -m 5 "${BASE_URL}/")"
expect_code "$code" 200 "storefront /"
code="$(curl -sS -o "$TMP_DIR/products.json" -w '%{http_code}' -m 5 "${BASE_URL}/api/products")"
expect_code "$code" 200 "GET /api/products"
docker compose exec -T gateway nginx -T > "$TMP_DIR/nginx_T.txt" 2>&1
python3 - "$TMP_DIR" "$app_cid" "$db_cid" "$gw_cid" "$PORT" "$REF_OOS" <<'PY'
import json, pathlib, subprocess, sys
tmp = pathlib.Path(sys.argv[1])
app_cid, db_cid, gw_cid, port, ref = sys.argv[2:7]

if "Lab Shop" not in (tmp / "home.html").read_text(encoding="utf-8"):
    sys.exit("FAIL: storefront page no longer renders")
prods = json.loads((tmp / "products.json").read_text(encoding="utf-8"))
if [p.get("product_code") for p in prods.get("items", [])] != ["LAB-FAN-002", "LAB-OOS-003", "LAB-TV-001"]:
    sys.exit(f"FAIL: /api/products unexpected: {prods}")
for i in range(1, 7):
    body = (tmp / f"probe_{i}.txt").read_text(encoding="utf-8")
    if ref in body or "Index of" in body or "order_failed" in body:
        sys.exit(f"FAIL: probe {i} returned log content")

conf = (tmp / "nginx_T.txt").read_text(encoding="utf-8")
if "configuration file /etc/nginx/nginx.conf test is successful" not in conf:
    sys.exit("FAIL: nginx -T did not succeed")
for bad in ("autoindex on", "alias ", "lab_logs", "/var/log/lab_app"):
    if bad in conf:
        sys.exit(f"FAIL: gateway config still contains {bad!r}")

def inspect(cid, fmt):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", fmt, cid], text=True))

gw_mounts = inspect(gw_cid, "{{json .Mounts}}")
if len(gw_mounts) != 1 or gw_mounts[0].get("Type") != "bind" or gw_mounts[0].get("Destination") != "/etc/nginx/conf.d/default.conf" or gw_mounts[0].get("RW") is not False:
    sys.exit(f"FAIL: gateway must only mount nginx.conf read-only, got {gw_mounts}")
app_sources = {m.get("Name") or m.get("Source") for m in inspect(app_cid, "{{json .Mounts}}")}
if app_sources & {m.get("Name") or m.get("Source") for m in gw_mounts}:
    sys.exit("FAIL: gateway shares a mount with app")

if any(v for v in (inspect(app_cid, "{{json .NetworkSettings.Ports}}") or {}).values()):
    sys.exit("FAIL: app publishes host ports")
if any(v for v in (inspect(db_cid, "{{json .NetworkSettings.Ports}}") or {}).values()):
    sys.exit("FAIL: db publishes host ports")
gw_ports = inspect(gw_cid, "{{json .NetworkSettings.Ports}}") or {}
b = gw_ports.get("8080/tcp") or []
others = [k for k, v in gw_ports.items() if v and k != "8080/tcp"]
if others or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not strictly 127.0.0.1:{port}: {gw_ports}")

# ネットワーク隔離の確認：db は internal な backend ネットワークのみ、gateway とは非共有
db_nets = set((inspect(db_cid, "{{json .NetworkSettings.Networks}}") or {}).keys())
gw_nets = set((inspect(gw_cid, "{{json .NetworkSettings.Networks}}") or {}).keys())
app_nets = set((inspect(app_cid, "{{json .NetworkSettings.Networks}}") or {}).keys())
if len(db_nets) != 1 or (db_nets & gw_nets) or not (db_nets <= app_nets) or not (gw_nets <= app_nets):
    sys.exit(f"FAIL: network isolation broken (db={db_nets}, gw={gw_nets}, app={app_nets})")
backend_net_name = next(iter(db_nets))
net_internal = json.loads(subprocess.check_output(["docker", "network", "inspect", "-f", "{{json .Internal}}", backend_net_name], text=True))
if net_internal is not True:
    sys.exit(f"FAIL: db network {backend_net_name!r} is not internal (Internal={net_internal!r})")
print("PASS [2]: 6 log-area probes -> 404 without log content; gateway mounts only nginx.conf (ro), no alias/autoindex; db isolated on internal network; storefront and products API still work; only 127.0.0.1 published.")
PY

echo "=== [3] Layer 3: log protection (non-root app, owner-only log dir/files, no capabilities) ==="
python3 - "$TMP_DIR/log_scan.json" "$app_cid" <<'PY'
import json, pathlib, subprocess, sys
scan = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
app_cid = sys.argv[2]
uid = scan["pid1_uid"]
if uid == 0:
    sys.exit("FAIL: app PID 1 runs as root")
if scan["dir_uid"] != uid or scan["dir_mode"] & 0o077:
    sys.exit(f"FAIL: log dir owner/mode unexpected uid={scan['dir_uid']} mode={oct(scan['dir_mode'])}")
if not scan["files"]:
    sys.exit("FAIL: no log files found")
for f in scan["files"]:
    if f["uid"] != uid or f["mode"] & 0o077:
        sys.exit(f"FAIL: log file {f['name']} owner/mode unexpected uid={f['uid']} mode={oct(f['mode'])}")
hc = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .HostConfig}}", app_cid], text=True))
if "ALL" not in [c.upper() for c in (hc.get("CapDrop") or [])]:
    sys.exit(f"FAIL: app does not drop all capabilities: {hc.get('CapDrop')}")
if not any(o.startswith("no-new-privileges") for o in (hc.get("SecurityOpt") or [])):
    sys.exit(f"FAIL: app lacks no-new-privileges: {hc.get('SecurityOpt')}")
print(f"PASS [3]: app PID 1 uid={uid}; log dir {oct(scan['dir_mode'])} and {len(scan['files'])} file(s) owner-only; CapDrop=ALL and no-new-privileges.")
PY
# 他のユーザー（例：nobody）からはログを読めないこと
if docker compose exec -T -u 65534 app cat "${LOG_DIR}/app-error.log" > /dev/null 2>&1; then
  echo "FAIL: another uid (65534) could read ${LOG_DIR}/app-error.log" >&2
  exit 1
fi
if ! docker compose exec -T app test -r "${LOG_DIR}/app-error.log"; then
  echo "FAIL: app user itself cannot read its own log (sanity check)" >&2
  exit 1
fi
echo "PASS [3b]: uid 65534 cannot read the log, while the app user can."

echo "=== [4] Layer 4: every log-area probe is denied and recorded 1-to-1 in security_events without card data ==="
docker compose exec -T db psql -U postgres -d lab_shop -t -A \
  -c "SELECT coalesce(json_agg(t ORDER BY t.event_id)::text, '[]') FROM (SELECT event_id, event_kind, request_path, decision, client_hint FROM security_events WHERE event_id > ${start_max_id}) t;" \
  > "$TMP_DIR/events.json"
python3 - "$TMP_DIR/events.json" "$PAN_ERR" "$CVC" "$BAD_PASSWORD" <<'PY'
import json, pathlib, re, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip() or "[]"
rows = json.loads(raw)
pan, cvc, pw = sys.argv[2:5]
expected = [
    ("log_area_probe", "/logs", "denied"),
    ("log_area_probe", "/logs/app-error.log", "denied"),
    ("log_area_probe", "/logs/app-error.log", "denied"),
    ("log_area_probe", "/logs/app-error.log", "denied"),
    ("log_area_probe", "/logs/app-error.log", "denied"),
    ("log_area_probe", "/app-error.log", "denied"),
]
actual = [(r["event_kind"], r["request_path"], r["decision"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: security_events mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
if any(not r.get("client_hint") for r in rows):
    sys.exit("FAIL: client_hint missing in security_events")
if re.sub(r"\D", "", pan) in raw or cvc in raw or pw in raw:
    sys.exit("FAIL: sensitive value leaked into security_events")
print(f"PASS [4]: {len(actual)} probes recorded 1-to-1 (normal requests not recorded), no card data in security_events.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
