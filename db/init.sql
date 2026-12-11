-- 教材用の架空 EC サイトの DB（すべて架空データ。実在の人・会社・カードとは関係ありません）
CREATE ROLE lab_shop_app LOGIN PASSWORD 'lab_shop_app_demo_pass';

CREATE TABLE lab_products (
    product_code TEXT PRIMARY KEY,
    title        TEXT    NOT NULL,
    price_yen    INTEGER NOT NULL,
    stock        INTEGER NOT NULL CHECK (stock >= 0)
);

CREATE TABLE lab_customers (
    customer_id   SERIAL PRIMARY KEY,
    login_id      TEXT UNIQUE NOT NULL,
    display_name  TEXT NOT NULL,
    address       TEXT NOT NULL,
    phone         TEXT NOT NULL,
    password_salt TEXT,
    password_hash TEXT
);

-- 注文。カード番号そのものは保存せず、下4桁だけを持つ（カード情報をサーバーに残さない前提の教材設計）
CREATE TABLE lab_orders (
    order_id       SERIAL PRIMARY KEY,
    order_ref      TEXT UNIQUE NOT NULL,
    product_code   TEXT NOT NULL REFERENCES lab_products (product_code),
    quantity       INTEGER NOT NULL,
    customer_name  TEXT,
    customer_email TEXT,
    customer_phone TEXT,
    card_last4     CHAR(4) NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ログ置き場など、外から触れられてはいけない場所への接近を記録する監視用テーブル
CREATE TABLE security_events (
    event_id     BIGSERIAL PRIMARY KEY,
    occurred_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    event_kind   TEXT NOT NULL,
    request_path TEXT NOT NULL,
    decision     TEXT NOT NULL,
    client_hint  TEXT
);

INSERT INTO lab_products (product_code, title, price_yen, stock) VALUES
    ('LAB-TV-001',  '液晶テレビ 50型（教材用ダミー商品）',               89800, 100),
    ('LAB-FAN-002', 'サーキュレーター（教材用ダミー商品）',               6980, 100),
    ('LAB-OOS-003', 'ドラム式洗濯乾燥機（教材用ダミー商品・在庫切れ）', 198000,   0);

-- パスワードのハッシュはアプリ起動時にデモ用パスワードから作る（固定の値をファイルに置かない）
INSERT INTO lab_customers (login_id, display_name, address, phone) VALUES
    ('taro.yamada@example.invalid',  '山田 太郎', '東京都サンプル区1-2-3', '090-0000-0011'),
    ('hanako.sato@example.invalid',  '佐藤 花子', '東京都サンプル区4-5-6', '090-0000-0022');

REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_shop_app;
GRANT SELECT ON lab_products TO lab_shop_app;
GRANT UPDATE (stock) ON lab_products TO lab_shop_app;
GRANT SELECT ON lab_customers TO lab_shop_app;
GRANT UPDATE (password_salt, password_hash) ON lab_customers TO lab_shop_app;
GRANT SELECT, INSERT ON lab_orders TO lab_shop_app;
GRANT USAGE ON SEQUENCE lab_orders_order_id_seq TO lab_shop_app;
GRANT INSERT ON security_events TO lab_shop_app;
GRANT USAGE ON SEQUENCE security_events_event_id_seq TO lab_shop_app;
