"""教材用の架空 EC サイト（注文エラー時のログにカード情報が残るラボ）。

solution ブランチ（多層修正済み）。実在のサイト・製品の実装を写したものではありません。
"""
import hashlib
import logging
import os
import posixpath
import re
import secrets
from contextlib import asynccontextmanager, contextmanager
from datetime import date
from html import escape

import psycopg
from fastapi import FastAPI, Request
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import HTMLResponse, JSONResponse

SERVICE = "jusnity-ec-errorlog-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]
LOG_DIR = os.environ.get("LAB_LOG_DIR", "/var/log/lab_app")
LOG_FILE = os.path.join(LOG_DIR, "app-error.log")
# 教材用の架空会員（山田 太郎・佐藤 花子）のデモ用パスワード
DEMO_PASSWORD = "LabDemo-Pass-2026"

REF_RE = re.compile(r"[A-Za-z0-9_-]{4,64}")
PRODUCT_RE = re.compile(r"[A-Z0-9-]{3,32}")
EXPIRY_RE = re.compile(r"(0[1-9]|1[0-2])/(\d{2})")

# ---- アプリのログ（障害調査用） ------------------------------------------
# ログ保護層：新しく作るファイル・ディレクトリは実行ユーザーだけが読み書きできる権限にする
os.umask(0o077)
os.makedirs(LOG_DIR, mode=0o700, exist_ok=True)
os.chmod(LOG_DIR, 0o700)
logger = logging.getLogger("lab_shop")
logger.setLevel(logging.INFO)
_handler = logging.FileHandler(LOG_FILE, encoding="utf-8")
_handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s %(message)s"))
logger.addHandler(_handler)
logger.propagate = False
os.chmod(LOG_FILE, 0o600)

# ログ記録層：ログに出してよい値だけを許可リストで決める（入力内容をそのまま書かない）
_SAFE_TOKEN_RE = re.compile(r"[A-Za-z0-9_-]{1,64}")


def safe_token(value) -> str:
    """英数字・_・- だけの短い値ならそのまま、それ以外は 'invalid'（改行などによるログ偽装も防ぐ）。"""
    return value if isinstance(value, str) and _SAFE_TOKEN_RE.fullmatch(value) else "invalid"


def safe_quantity(value) -> str:
    return str(value) if isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= 9999 else "invalid"


def card_last4_for_log(payload) -> str:
    """カード番号は下4桁だけ（****1234）。それ以外のカード情報（有効期限・名義人・セキュリティコード）は一切出さない。"""
    card = payload.get("card") if isinstance(payload, dict) else None
    number = re.sub(r"[ -]", "", str(card.get("number", ""))) if isinstance(card, dict) else ""
    return f"****{number[-4:]}" if number.isdigit() and len(number) >= 13 else "none"


def login_id_digest(login_id: str) -> str:
    """ログイン ID は照合用の短いハッシュだけを残す（パスワードは記録しない）。"""
    return hashlib.sha256(login_id.encode("utf-8")).hexdigest()[:12]


# 監視層：ログ置き場への接近とみなすパス
def is_log_area_path(path: str) -> bool:
    p = posixpath.normpath("/" + path).lower()
    if p.startswith("//"):
        p = "/" + p.lstrip("/")
    return (
        p == "/logs" or p.startswith("/logs/")
        or p.endswith(".log") or ".log." in p
        or "/var/log" in p or "lab_logs" in p or "lab_app" in p
    )


def record_security_event(event_kind: str, request_path: str, decision: str, client_hint: str | None) -> None:
    safe_path = "".join(ch for ch in request_path if ch.isprintable())[:200]
    safe_client = "".join(ch for ch in (client_hint or "") if ch in "0123456789abcdefABCDEF.:")[:64] or None
    try:
        with db() as conn:
            conn.execute(
                "INSERT INTO security_events (event_kind, request_path, decision, client_hint) VALUES (%s, %s, %s, %s)",
                (event_kind, safe_path, decision, safe_client),
            )
    except Exception as exc:  # 記録に失敗しても拒否はそのまま行う
        logger.error("security_event_record_failed kind=%s exc=%s", event_kind, type(exc).__name__)


@contextmanager
def db():
    with psycopg.connect(DATABASE_URL) as conn:
        yield conn


def hash_password(password: str, salt_hex: str) -> str:
    return hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), bytes.fromhex(salt_hex), 100_000).hex()


def seed_demo_passwords() -> None:
    with db() as conn:
        rows = conn.execute("SELECT customer_id FROM lab_customers WHERE password_hash IS NULL").fetchall()
        for (customer_id,) in rows:
            salt = secrets.token_hex(16)
            conn.execute(
                "UPDATE lab_customers SET password_salt = %s, password_hash = %s WHERE customer_id = %s",
                (salt, hash_password(DEMO_PASSWORD, salt), customer_id),
            )


@asynccontextmanager
async def lifespan(_app: FastAPI):
    seed_demo_passwords()
    yield


app = FastAPI(title="Lab Shop", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


@app.middleware("http")
async def log_area_guard(request: Request, call_next):
    # 監視層：/logs/ や *.log など、ログ置き場への接近は 404 で拒否し security_events に記録する
    path = request.scope.get("path", "")
    if is_log_area_path(path):
        normalized = posixpath.normpath("/" + path)
        if normalized.startswith("//"):
            normalized = "/" + normalized.lstrip("/")
        await run_in_threadpool(
            record_security_event, "log_area_probe", normalized, "denied", request.headers.get("x-real-ip")
        )
        return JSONResponse({"detail": "not_found"}, status_code=404, headers={"Cache-Control": "no-store"})
    return await call_next(request)


# ---- 共通 -----------------------------------------------------------------
class OrderError(Exception):
    def __init__(self, status: int, code: str):
        super().__init__(code)
        self.status = status
        self.code = code


def luhn_ok(number: str) -> bool:
    total = 0
    for i, ch in enumerate(reversed(number)):
        d = int(ch)
        if i % 2 == 1:
            d *= 2
            if d > 9:
                d -= 9
        total += d
    return total % 10 == 0


def parse_order(payload) -> dict:
    if not isinstance(payload, dict):
        raise OrderError(400, "invalid_body")
    ref = payload.get("order_ref")
    if not isinstance(ref, str) or not REF_RE.fullmatch(ref):
        raise OrderError(422, "invalid_order_ref")
    product_code = payload.get("product_code")
    if not isinstance(product_code, str) or not PRODUCT_RE.fullmatch(product_code):
        raise OrderError(422, "invalid_product_code")
    quantity = payload.get("quantity")
    if not isinstance(quantity, int) or isinstance(quantity, bool) or not 1 <= quantity <= 10:
        raise OrderError(422, "invalid_quantity")

    customer = payload.get("customer") or {}
    if not isinstance(customer, dict):
        raise OrderError(422, "invalid_customer")
    name = str(customer.get("name", ""))[:128]
    email = str(customer.get("email", ""))[:128]
    phone = str(customer.get("phone", ""))[:32]

    card = payload.get("card")
    if not isinstance(card, dict):
        raise OrderError(422, "invalid_card")
    number = re.sub(r"[ -]", "", str(card.get("number", "")))
    if not (number.isdigit() and 13 <= len(number) <= 19 and luhn_ok(number)):
        raise OrderError(422, "invalid_card_number")
    m = EXPIRY_RE.fullmatch(str(card.get("expiry", "")))
    if not m:
        raise OrderError(422, "invalid_expiry")
    today = date.today()
    if (2000 + int(m.group(2)), int(m.group(1))) < (today.year, today.month):
        raise OrderError(422, "expired_card")
    holder = str(card.get("holder", "")).strip()
    if not 1 <= len(holder) <= 64:
        raise OrderError(422, "invalid_holder")
    if not re.fullmatch(r"\d{3,4}", str(card.get("security_code", ""))):
        raise OrderError(422, "invalid_security_code")

    # 決済そのものは教材では行わない。注文にはカード番号の下4桁だけを残す
    return {
        "order_ref": ref,
        "product_code": product_code,
        "quantity": quantity,
        "customer_name": name,
        "customer_email": email,
        "customer_phone": phone,
        "card_last4": number[-4:],
    }


# ---- 画面・API ------------------------------------------------------------
@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) FROM lab_products").fetchone()[0]
    return {"service": SERVICE, "variant": VARIANT, "products_seeded": n}


@app.get("/", response_class=HTMLResponse)
def storefront():
    with db() as conn:
        rows = conn.execute("SELECT product_code, title, price_yen, stock FROM lab_products ORDER BY product_code").fetchall()
    items = "".join(
        f"<li><code>{escape(c)}</code> {escape(t)} &yen;{p:,}{'（在庫切れ）' if s == 0 else ''}</li>" for c, t, p, s in rows
    )
    return (
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>Lab Shop（教材用の架空ECサイト）</title></head>"
        f"<body><h1>Lab Shop（教材用の架空ECサイト）</h1><ul>{items}</ul></body></html>"
    )


@app.get("/api/products")
def list_products():
    with db() as conn:
        rows = conn.execute("SELECT product_code, title, price_yen, stock FROM lab_products ORDER BY product_code").fetchall()
    return {"items": [{"product_code": c, "title": t, "price_yen": p, "in_stock": s > 0} for c, t, p, s in rows]}


@app.post("/api/login")
async def login(request: Request):
    try:
        body = await request.json()
    except Exception:
        return JSONResponse({"detail": "invalid_json"}, status_code=400)
    if not isinstance(body, dict):
        return JSONResponse({"detail": "invalid_body"}, status_code=400)
    login_id = str(body.get("login_id", ""))
    password = str(body.get("password", ""))
    try:
        with db() as conn:
            row = conn.execute(
                "SELECT display_name, password_salt, password_hash FROM lab_customers WHERE login_id = %s", (login_id,)
            ).fetchone()
        if row and row[1] and secrets.compare_digest(hash_password(password, row[1]), row[2]):
            logger.info("login_ok")
            return {"login": "ok", "display_name": row[0]}
    except Exception as exc:
        logger.error("login_crashed exc=%s", type(exc).__name__)
        return JSONResponse({"detail": "internal_error"}, status_code=500)
    # ログ記録層：パスワードは記録しない。ログイン ID も短いハッシュだけを残す
    logger.warning("login_failed login_id_sha256=%s", login_id_digest(login_id))
    return JSONResponse({"detail": "invalid_credentials"}, status_code=401)


@app.post("/api/orders")
async def create_order(request: Request):
    try:
        payload = await request.json()
    except Exception:
        return JSONResponse({"detail": "invalid_json"}, status_code=400)
    ref_hint = payload.get("order_ref") if isinstance(payload, dict) else None
    product_hint = payload.get("product_code") if isinstance(payload, dict) else None
    qty_hint = payload.get("quantity") if isinstance(payload, dict) else None
    try:
        order = parse_order(payload)
        with db() as conn:
            row = conn.execute(
                "SELECT stock FROM lab_products WHERE product_code = %s FOR UPDATE", (order["product_code"],)
            ).fetchone()
            if row is None:
                raise OrderError(404, "unknown_product")
            if row[0] < order["quantity"]:
                raise OrderError(409, "out_of_stock")
            conn.execute(
                "UPDATE lab_products SET stock = stock - %s WHERE product_code = %s",
                (order["quantity"], order["product_code"]),
            )
            try:
                order_id = conn.execute(
                    "INSERT INTO lab_orders (order_ref, product_code, quantity, customer_name, customer_email, customer_phone, card_last4)"
                    " VALUES (%(order_ref)s, %(product_code)s, %(quantity)s, %(customer_name)s, %(customer_email)s,"
                    " %(customer_phone)s, %(card_last4)s) RETURNING order_id",
                    order,
                ).fetchone()[0]
            except psycopg.errors.UniqueViolation:
                raise OrderError(409, "duplicate_order_ref")
    except OrderError as e:
        # ログ記録層：入力内容をそのまま書かず、調査に必要な項目だけを許可リストで残す
        logger.error(
            "order_failed code=%s ref=%s product=%s qty=%s card=%s",
            e.code, safe_token(ref_hint), safe_token(product_hint), safe_quantity(qty_hint), card_last4_for_log(payload),
        )
        return JSONResponse({"detail": e.code}, status_code=e.status)
    except Exception as exc:
        # 例外の文面やトレースバックには入力値が混ざりうるため、種類だけを残す
        logger.error("order_crashed ref=%s exc=%s", safe_token(ref_hint), type(exc).__name__)
        return JSONResponse({"detail": "internal_error"}, status_code=500)

    logger.info(
        "order_accepted ref=%s product=%s qty=%s card_last4=%s",
        order["order_ref"], order["product_code"], order["quantity"], order["card_last4"],
    )
    return JSONResponse(
        {"order_no": order_id, "order_ref": order["order_ref"], "card_last4": order["card_last4"], "status": "accepted"},
        status_code=201,
    )
