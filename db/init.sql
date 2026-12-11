-- 教材用の架空データストア（複数の利用企業＝テナントの環境を提供元がまとめて運用する想定）
-- 実在の企業・サービス・システムを写したものではありません。データはすべて架空です。

CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

-- 利用企業（テナント）
CREATE TABLE lab_tenants (
    tenant_id    TEXT PRIMARY KEY,
    display_name TEXT NOT NULL
);

-- 提供元が保持・運用する「初期構築テンプレート」。新しいコレクションの読み取り範囲の既定値を持つ
CREATE TABLE lab_provision_template (
    template_id      INT PRIMARY KEY,
    default_read_acl TEXT NOT NULL CHECK (default_read_acl IN ('public', 'private'))
);

-- テナントごとのデータ置き場（コレクション）と、その読み取り範囲の設定
CREATE TABLE lab_collections (
    tenant_id         TEXT NOT NULL REFERENCES lab_tenants (tenant_id),
    collection_name   TEXT NOT NULL,
    read_acl          TEXT NOT NULL CHECK (read_acl IN ('public', 'private')),
    contains_personal BOOLEAN NOT NULL,
    CHECK (NOT (contains_personal AND read_acl = 'public')),
    PRIMARY KEY (tenant_id, collection_name)
);

CREATE TABLE lab_records (
    record_id       BIGSERIAL PRIMARY KEY,
    tenant_id       TEXT NOT NULL,
    collection_name TEXT NOT NULL,
    data            JSONB NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    FOREIGN KEY (tenant_id, collection_name) REFERENCES lab_collections (tenant_id, collection_name)
);

-- API キー（publishable＝店頭ページに埋め込む公開鍵、server＝利用企業のサーバー用、admin＝提供元の運用用）
CREATE TABLE lab_api_keys (
    key_label TEXT PRIMARY KEY,
    key_value TEXT NOT NULL UNIQUE,
    tenant_id TEXT REFERENCES lab_tenants (tenant_id),
    key_kind  TEXT NOT NULL CHECK (key_kind IN ('publishable', 'server', 'admin')),
    scopes    TEXT[] NOT NULL
);

-- 読み取りの記録（許可・拒否の両方。個人データの中身や鍵の値は入れない）
CREATE TABLE lab_access_log (
    log_id          BIGSERIAL PRIMARY KEY,
    logged_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    tenant_id       TEXT NOT NULL,
    collection_name TEXT NOT NULL,
    actor_label     TEXT NOT NULL,
    decision        TEXT NOT NULL,
    returned_count  INT NOT NULL
);

INSERT INTO lab_tenants (tenant_id, display_name) VALUES
    ('shop-a', 'デモ物販ショップA'),
    ('shop-b', 'デモ物販ショップB');

-- 修正（層1）：初期構築テンプレートの既定は private。公開してよいコレクションだけを明示して public にする
INSERT INTO lab_provision_template (template_id, default_read_acl) VALUES (1, 'private');

INSERT INTO lab_collections (tenant_id, collection_name, read_acl, contains_personal) VALUES
    -- 修正（層1）：個人データを含む予約データは private
    ('shop-a', 'orders',  'private', TRUE),
    -- 商品一覧は本来公開してよいデータ（正常系として公開のまま残す）
    ('shop-a', 'catalog', 'public',  FALSE),
    ('shop-b', 'orders',  'private', TRUE),
    ('shop-b', 'catalog', 'public',  FALSE);

INSERT INTO lab_records (tenant_id, collection_name, data) VALUES
    ('shop-a', 'orders', '{"order_code": "A-0001", "name": "山田 太郎", "phone": "090-0000-0011", "email": "taro.yamada@example.invalid", "reservation": "会場受け取り：サンプル公演グッズ Tシャツ M ×1"}'),
    ('shop-a', 'orders', '{"order_code": "A-0002", "name": "鈴木 一郎", "phone": "090-0000-0012", "email": "ichiro.suzuki@example.invalid", "reservation": "会場受け取り：サンプル公演グッズ バッグ ×2"}'),
    ('shop-a', 'orders', '{"order_code": "A-0003", "name": "伊藤 美咲", "phone": "090-0000-0013", "email": "misaki.ito@example.invalid", "reservation": "会場受け取り：サンプル公演グッズ タオル ×1"}'),
    ('shop-a', 'catalog', '{"sku": "SAMPLE-T01", "title": "サンプルTシャツ", "price": 3000}'),
    ('shop-a', 'catalog', '{"sku": "SAMPLE-B02", "title": "サンプルバッグ", "price": 2500}'),
    ('shop-b', 'orders', '{"order_code": "B-0001", "name": "佐藤 花子", "phone": "090-0000-0021", "email": "hanako.sato@example.invalid", "reservation": "東京都サンプル区の会場で受け取り：サンプル大会記念品 ×1"}'),
    ('shop-b', 'orders', '{"order_code": "B-0002", "name": "渡辺 健太", "phone": "090-0000-0022", "email": "kenta.watanabe@example.invalid", "reservation": "東京都サンプル区の会場で受け取り：サンプル大会記念品 ×3"}'),
    ('shop-b', 'catalog', '{"sku": "SAMPLE-M01", "title": "サンプル記念品", "price": 1500}');

-- 修正（層2）：店頭ページに埋め込む publishable 鍵は create だけ。読み取りは各テナントの server 鍵に限る
INSERT INTO lab_api_keys (key_label, key_value, tenant_id, key_kind, scopes) VALUES
    ('shop-a-storefront', 'demo_pub_shop_a', 'shop-a', 'publishable', ARRAY['create']),
    ('shop-a-server',     'demo_srv_shop_a', 'shop-a', 'server',      ARRAY['read', 'create']),
    ('shop-b-storefront', 'demo_pub_shop_b', 'shop-b', 'publishable', ARRAY['create']),
    ('shop-b-server',     'demo_srv_shop_b', 'shop-b', 'server',      ARRAY['read', 'create']),
    ('ops-console',       'demo_ops_admin',  NULL,     'admin',       ARRAY['provision']);

GRANT CONNECT ON DATABASE lab_datastore TO lab_app;
GRANT USAGE ON SCHEMA public TO lab_app;
-- 修正（層4）：アプリの接続ロールは必要な操作だけ。UPDATE / DELETE は一切持たない。
-- lab_access_log には INSERT だけを許し、読み取り・書き換え・削除はできない（記録の改ざん防止）
GRANT SELECT ON lab_tenants, lab_provision_template, lab_collections, lab_records, lab_api_keys TO lab_app;
GRANT INSERT ON lab_collections, lab_records TO lab_app;
GRANT INSERT ON lab_access_log TO lab_app;
GRANT USAGE ON SEQUENCE lab_records_record_id_seq, lab_access_log_log_id_seq TO lab_app;
