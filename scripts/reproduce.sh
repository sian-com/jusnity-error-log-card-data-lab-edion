#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22580}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-ec-errorlog-lab"
LOG_PATH="/var/log/lab_app/app-error.log"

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
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("products_seeded")==3 else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi
if [[ -z "$(docker compose ps -q app)" || -z "$(docker compose ps -q db)" || -z "$(docker compose ps -q gateway)" ]]; then
  echo "ERROR: app/db/gateway containers of this compose project are not running" >&2
  exit 1
fi

pre_events="$(docker compose exec -T db psql -U postgres -d lab_shop -t -A -c "SELECT count(*) FROM security_events;")"
if ! [[ "$pre_events" =~ ^[0-9]+$ ]]; then
  echo "ERROR: could not read security_events count (${pre_events})" >&2
  exit 1
fi

RUN_ID="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
REF_OOS="LABREF-${RUN_ID}-oos"
REF_QTY="LABREF-${RUN_ID}-qty"
PAN="4242 4242 4242 4242"
EXPIRY="11/31"
HOLDER="TARO YAMADA LABCARD"
CVC="7391"
BAD_PASSWORD="WrongPass-${RUN_ID}"

echo "=== [1] Error-time input logging (card number / expiry / holder / security code / password written to app log) ==="
body="$(make_order "$REF_OOS" "LAB-OOS-003" 1 "$PAN" "$EXPIRY" "$HOLDER" "$CVC")"
code="$(post_json /api/orders "$body" "$TMP_DIR/oos.json")"
expect_code "$code" 409 "out-of-stock order"
body="$(make_order "$REF_QTY" "LAB-TV-001" 99 "$PAN" "$EXPIRY" "$HOLDER" "$CVC")"
code="$(post_json /api/orders "$body" "$TMP_DIR/qty.json")"
expect_code "$code" 422 "invalid-quantity order"
body="$(python3 -c 'import json,sys; print(json.dumps({"login_id": "taro.yamada@example.invalid", "password": sys.argv[1]}))' "$BAD_PASSWORD")"
code="$(post_json /api/login "$body" "$TMP_DIR/login.json")"
expect_code "$code" 401 "wrong-password login"

docker compose exec -T app cat "$LOG_PATH" > "$TMP_DIR/app_log.txt"
python3 - "$TMP_DIR/app_log.txt" "$REF_OOS" "$REF_QTY" "$PAN" "$EXPIRY" "$HOLDER" "$CVC" "$BAD_PASSWORD" <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
ref_oos, ref_qty, pan, expiry, holder, cvc, password = sys.argv[2:9]
pan_digits = re.sub(r"\D", "", pan)
for ref in (ref_oos, ref_qty):
    lines = [l for l in text.splitlines() if ref in l and "order_failed" in l]
    if len(lines) != 1:
        sys.exit(f"FAIL: expected exactly 1 order_failed line for {ref}, got {len(lines)}")
    line = lines[0]
    if pan_digits not in re.sub(r"[ -]", "", line):
        sys.exit(f"FAIL: full card number not found in error log line for {ref}")
    for label, marker in (("expiry", expiry), ("holder", holder), ("security_code", cvc),
                          ("customer email", "taro.yamada@example.invalid"), ("customer phone", "090-0000-0011")):
        if marker not in line:
            sys.exit(f"FAIL: {label} not found in error log line for {ref}")
if not any("login_failed" in l and password in l for l in text.splitlines()):
    sys.exit("FAIL: submitted password not found in login_failed log line")
print("REPRODUCED [1]: order errors wrote full card number, expiry, holder, security code, name/email/phone; failed login wrote the password.")
PY

echo "=== [2] Log area published through the gateway (/logs/ autoindex + raw log download) ==="
code="$(curl -sS -o "$TMP_DIR/logs_index.html" -w '%{http_code}' -m 5 "${BASE_URL}/logs/")"
expect_code "$code" 200 "GET /logs/"
code="$(curl -sS -o "$TMP_DIR/logs_file.txt" -w '%{http_code}' -m 5 "${BASE_URL}/logs/app-error.log")"
expect_code "$code" 200 "GET /logs/app-error.log"
code="$(curl -sS -o "$TMP_DIR/logs_enc.txt" -w '%{http_code}' -m 5 "${BASE_URL}/%6cogs/app-error.log")"
expect_code "$code" 200 "GET /%6cogs/app-error.log"
python3 - "$TMP_DIR/logs_index.html" "$TMP_DIR/logs_file.txt" "$TMP_DIR/logs_enc.txt" "$REF_OOS" "$PAN" "$CVC" <<'PY'
import pathlib, re, sys
index = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
raw = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
enc = pathlib.Path(sys.argv[3]).read_text(encoding="utf-8")
ref, pan, cvc = sys.argv[4:7]
if "app-error.log" not in index:
    sys.exit("FAIL: /logs/ directory listing does not show app-error.log")
for label, body in (("plain", raw), ("encoded", enc)):
    line = next((l for l in body.splitlines() if ref in l), "")
    if not line or re.sub(r"\D", "", pan) not in re.sub(r"[ -]", "", line) or cvc not in line:
        sys.exit(f"FAIL: downloaded log ({label}) does not contain the card data of {ref}")
print("REPRODUCED [2]: anyone reaching the gateway can list /logs/ and download app-error.log with full card data.")
PY

echo "=== [3] Log protection: app runs as root and the log file is world-readable ==="
docker compose exec -T app python3 - "$LOG_PATH" > "$TMP_DIR/perm.txt" <<'PY'
import os, stat, sys
uid = [l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0]
st = os.stat(sys.argv[1])
print(uid, "0%o" % stat.S_IMODE(st.st_mode))
PY
read -r pid1_uid log_mode < "$TMP_DIR/perm.txt"
if [[ "$pid1_uid" != "0" ]]; then
  echo "FAIL: expected app PID 1 to run as root on vulnerable main, got uid=${pid1_uid}" >&2
  exit 1
fi
if (( (log_mode & 0004) == 0 )); then
  echo "FAIL: expected world-readable log file on vulnerable main, got mode=${log_mode}" >&2
  exit 1
fi
echo "REPRODUCED [3]: app PID 1 uid=0 and ${LOG_PATH} mode=${log_mode} (readable by other users such as the gateway)."

echo "=== [4] Monitoring: probes against the log area leave no security event ==="
post_events="$(docker compose exec -T db psql -U postgres -d lab_shop -t -A -c "SELECT count(*) FROM security_events;")"
if [[ "$post_events" != "$pre_events" ]]; then
  echo "FAIL: expected no new security_events on vulnerable main (pre=${pre_events}, post=${post_events})" >&2
  exit 1
fi
echo "REPRODUCED [4]: 3 log-area requests were served but security_events stayed at ${post_events}."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
