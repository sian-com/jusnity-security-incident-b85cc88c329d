"""教材用の架空データストア API（hardened-solution）。

複数の利用企業（テナント）のデータを提供元がまとめて保管・運用する小さな API。
実在の製品・サービスの実装を写したものではなく、公表された構造（提供元が保持・運用する
アクセス権限の設定不備で、保管データが第三者に閲覧可能な状態になった）を教材として創作した。
"""
import html
import json
import os
import re
from typing import Optional

import psycopg
from fastapi import Body, FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-tenant-datastore-lab"
VARIANT = "hardened-solution"
NAME_RE = re.compile(r"^[a-z][a-z0-9_]{2,40}$")

app = FastAPI(title="Demo Tenant Data Store", docs_url=None, redoc_url=None, openapi_url=None)


@app.middleware("http")
async def no_store_for_data(request, call_next):
    response = await call_next(request)
    if request.url.path.startswith(("/v1/", "/admin/")):
        response.headers["Cache-Control"] = "no-store"
    return response


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def lookup_key(authorization: Optional[str]):
    """Authorization: Bearer <key> を引く。戻り値は (鍵の行 or None, 'ok' | 'missing' | 'invalid')。"""
    if authorization is None or not authorization.strip():
        return None, "missing"
    scheme, _, value = authorization.strip().partition(" ")
    value = value.strip()
    if scheme != "Bearer" or not value:
        return None, "invalid"
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT key_label, tenant_id, key_kind, scopes FROM lab_api_keys WHERE key_value = %s",
            (value,),
        )
        row = cur.fetchone()
    return (row, "ok") if row else (None, "invalid")


def get_collection(tenant_id: str, name: str):
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT tenant_id, collection_name, read_acl, contains_personal FROM lab_collections "
            "WHERE tenant_id = %s AND collection_name = %s",
            (tenant_id, name),
        )
        return cur.fetchone()


def actor_of(key, state: str) -> str:
    """記録に残す呼び出し元の名前。鍵の値そのものは残さず、鍵のラベルだけを使う。"""
    if state == "ok":
        return key["key_label"]
    return "anonymous" if state == "missing" else "invalid_key"


def write_access_log(tenant_id: str, name: str, actor: str, decision: str, returned_count: int) -> None:
    """修正（層4）：読み取りの可否を記録する。個人データの中身・鍵の値は入れない。"""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "INSERT INTO lab_access_log (tenant_id, collection_name, actor_label, decision, returned_count) "
            "VALUES (%s, %s, %s, %s, %s)",
            (tenant_id[:64], name[:64], actor, decision, returned_count),
        )


def fetch_records(tenant_id: str, name: str) -> list:
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT record_id, data FROM lab_records WHERE tenant_id = %s AND collection_name = %s ORDER BY record_id",
            (tenant_id, name),
        )
        return [{"record_id": r["record_id"], "data": r["data"]} for r in cur.fetchall()]


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS cnt FROM lab_records")
        cnt = cur.fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "records_seeded": cnt}


@app.get("/shop/{tenant_id}/", response_class=HTMLResponse)
def storefront(tenant_id: str):
    """利用企業の店頭ページ（デモ）。予約の送信に使う publishable 鍵はブラウザに渡る（それ自体は想定どおり）。"""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT display_name FROM lab_tenants WHERE tenant_id = %s", (tenant_id,))
        tenant = cur.fetchone()
        if not tenant:
            raise HTTPException(status_code=404, detail="not_found")
        cur.execute(
            "SELECT key_value FROM lab_api_keys WHERE tenant_id = %s AND key_kind = 'publishable' ORDER BY key_label LIMIT 1",
            (tenant_id,),
        )
        key = cur.fetchone()
    items = fetch_records(tenant_id, "catalog")
    lis = "".join(
        f"<li>{html.escape(str(i['data'].get('sku', '')))}: {html.escape(str(i['data'].get('title', '')))}</li>"
        for i in items
    )
    pub = html.escape(key["key_value"] if key else "")
    body = (
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
        f"<title>{html.escape(tenant['display_name'])}（デモ）</title></head><body>"
        f"<h1>{html.escape(tenant['display_name'])}</h1>"
        f"<main id='storefront' data-tenant='{html.escape(tenant_id)}' data-publishable-key='{pub}'>"
        f"<ul>{lis}</ul><p>予約フォーム（デモ）はこの鍵で予約を送信します。</p></main></body></html>"
    )
    return HTMLResponse(body)


@app.get("/v1/t/{tenant_id}/collections/{name}/records")
def read_records(tenant_id: str, name: str, authorization: Optional[str] = Header(default=None)):
    key, state = lookup_key(authorization)
    actor = actor_of(key, state)
    if state == "invalid":
        write_access_log(tenant_id, name, actor, "denied_unauthenticated", 0)
        raise HTTPException(status_code=401, detail="authentication_required")

    coll = get_collection(tenant_id, name)
    # 層1：public は「公開してよい（contains_personal = FALSE かつ read_acl = public）」と明示したコレクションだけ
    is_public = bool(coll and coll["read_acl"] == "public" and not coll["contains_personal"])
    if not is_public:
        if state != "ok":
            write_access_log(tenant_id, name, actor, "denied_unauthenticated", 0)
            raise HTTPException(status_code=401, detail="authentication_required")
        # 修正（層2）：読めるのは同じテナントの server 鍵で、read の scope を持つものだけ（未存在コレクションの列挙も防ぐ）
        if key["key_kind"] != "server" or key["tenant_id"] != tenant_id or "read" not in key["scopes"]:
            write_access_log(tenant_id, name, actor, "denied_forbidden", 0)
            raise HTTPException(status_code=403, detail="forbidden")
        if not coll:
            write_access_log(tenant_id, name, actor, "denied_not_found", 0)
            raise HTTPException(status_code=404, detail="not_found")

    items = fetch_records(tenant_id, name)
    write_access_log(tenant_id, name, actor, "allowed", len(items))
    return {"tenant_id": tenant_id, "collection": name, "count": len(items), "items": items}


@app.post("/v1/t/{tenant_id}/collections/{name}/records", status_code=201)
def create_record(
    tenant_id: str,
    name: str,
    payload: dict = Body(...),
    authorization: Optional[str] = Header(default=None),
):
    key, state = lookup_key(authorization)
    if state != "ok":
        raise HTTPException(status_code=401, detail="authentication_required")
    # 修正（層2）：書き込みも、鍵のテナントと宛先テナントが一致し create の scope を持つ場合だけ。
    # 店頭公開の publishable 鍵は予約受信用（orders）だけに限定し、catalog 等の改ざんを防ぐ。
    if key["key_kind"] not in ("publishable", "server") or key["tenant_id"] != tenant_id or "create" not in key["scopes"]:
        raise HTTPException(status_code=403, detail="forbidden")
    if key["key_kind"] == "publishable" and name != "orders":
        raise HTTPException(status_code=403, detail="forbidden")
    if not get_collection(tenant_id, name):
        raise HTTPException(status_code=404, detail="not_found")
    if len(payload) > 20 or len(json.dumps(payload, ensure_ascii=False)) > 4000:
        raise HTTPException(status_code=422, detail="payload_too_large")
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "INSERT INTO lab_records (tenant_id, collection_name, data) VALUES (%s, %s, %s) RETURNING record_id",
            (tenant_id, name, Jsonb(payload)),
        )
        rid = cur.fetchone()["record_id"]
    return {"record_id": rid}


# 修正（層3）：初期構築・移行用の一括出力経路（/v1/t/{tenant_id}/export）は削除した。


@app.post("/admin/tenants/{tenant_id}/collections", status_code=201)
def provision_collection(
    tenant_id: str,
    payload: dict = Body(...),
    authorization: Optional[str] = Header(default=None),
):
    """提供元の運用者がテナントにコレクションを作る（初期構築）。読み取り範囲はテンプレートの既定値を使う。"""
    key, state = lookup_key(authorization)
    if state != "ok":
        raise HTTPException(status_code=401, detail="authentication_required")
    if key["key_kind"] != "admin" or "provision" not in key["scopes"]:
        raise HTTPException(status_code=403, detail="forbidden")
    name = payload.get("name")
    contains_personal = payload.get("contains_personal")
    if not isinstance(name, str) or not NAME_RE.match(name) or not isinstance(contains_personal, bool):
        raise HTTPException(status_code=422, detail="invalid_request")
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT 1 FROM lab_tenants WHERE tenant_id = %s", (tenant_id,))
        if not cur.fetchone():
            raise HTTPException(status_code=404, detail="not_found")
        cur.execute("SELECT default_read_acl FROM lab_provision_template WHERE template_id = 1")
        acl = cur.fetchone()["default_read_acl"]
        if contains_personal:
            acl = "private"
        try:
            cur.execute(
                "INSERT INTO lab_collections (tenant_id, collection_name, read_acl, contains_personal) VALUES (%s, %s, %s, %s)",
                (tenant_id, name, acl, contains_personal),
            )
        except psycopg.errors.UniqueViolation:
            raise HTTPException(status_code=409, detail="already_exists")
    return {"tenant_id": tenant_id, "name": name, "read_acl": acl, "contains_personal": contains_personal}
