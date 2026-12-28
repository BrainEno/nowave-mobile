#!/usr/bin/env python3
"""Staging contract verifier for no-wave publish/media (#364) and editorial (#454).

This CLI runs real HTTP contract checks against an owner-provided no-wave
staging or test deployment. It NEVER stores or logs secrets: tokens are passed
exclusively via environment variables or CLI flags and are redacted from all
console output, JSON reports, and Markdown summaries.

IMPORTANT BOUNDARY:
- Running this script against a local mock or loopback server verifies the
  verifier itself and client-side contract logic ONLY.
- Closing #364 or #454 requires running this script against a real no-wave
  staging deployment and attaching the redacted report.

Suites:
  publish   (#364)
    1. Unauthenticated write rejection (POST /articles without token -> 401).
    2. POST /articles with Idempotency-Key replay (identical key returns the
       same article id without creating a second article).
    3. PUT /articles/:id conditional revision enforcement (stale revision ->
       409; current revision -> 200 and increments revision).
    4. POST /me/media upload + article cover attachment + tombstone delete &
       restore lifecycle (DELETE /articles/:id -> POST /articles/:id/restore).
  editorial (#454)
    1. GET /me tri-state `isEditor` probe (editor token -> true; non-editor
       token -> false; explicit warning if key is absent).
    2. GET /featured read + PUT /featured reorder/save/readback + restore of
       original shelf order; non-editor PUT /featured rejection (403); clean
       handling of 404/405 when route is disabled.
    3. GET /categories + POST /taxonomies create temporary category +
       DELETE /taxonomies/:id verify `deleted: true` / `deleted: false` / 403 /
       404/405 semantics.
"""

from __future__ import annotations

import argparse
import dataclasses
import datetime as dt
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid
from typing import Any

# Minimal valid 1x1 transparent PNG bytes for media upload verification.
TINY_PNG_BYTES = (
    b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01"
    b"\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\nIDATx\x9cc\x00\x01"
    b"\x00\x00\x05\x00\x01\r\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82"
)


@dataclasses.dataclass(frozen=True)
class HttpResult:
    """Normalized HTTP response returned by [NoWaveHttpClient]."""

    status: int
    headers: dict[str, str]
    body_text: str
    json_data: Any


@dataclasses.dataclass(frozen=True)
class CheckOutcome:
    """Single contract check verdict with redacted diagnostic details."""

    suite: str
    issue: str
    check_id: str
    title: str
    status: str  # "PASS" | "FAIL" | "SKIP" | "UNSUPPORTED"
    detail: str
    http_status: int | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "suite": self.suite,
            "issue": self.issue,
            "checkId": self.check_id,
            "title": self.title,
            "status": self.status,
            "detail": self.detail,
            "httpStatus": self.http_status,
        }


class Redactor:
    """Scrubs all configured secrets from strings before emission."""

    def __init__(self, secrets: list[str | None]) -> None:
        self._secrets = sorted(
            {s for s in secrets if s and len(s.strip()) >= 4},
            key=len,
            reverse=True,
        )

    def scrub(self, text: str) -> str:
        result = text
        for secret in self._secrets:
            result = result.replace(secret, "[REDACTED]")
        return result


class NoWaveHttpClient:
    """Minimal stdlib HTTP client matching no-wave `/api/v1` conventions."""

    def __init__(
        self,
        base_url: str,
        *,
        timeout_seconds: float = 15.0,
        user_agent: str = "nowave-mobile-staging-verifier/1.0",
    ) -> None:
        parsed = urllib.parse.urlsplit(base_url.strip())
        if parsed.scheme not in ("http", "https") or not parsed.netloc:
            raise ValueError(f"Invalid base URL: {base_url!r}")
        normalized_path = parsed.path.rstrip("/")
        if not normalized_path.endswith("/api/v1"):
            normalized_path = f"{normalized_path}/api/v1"
        self.api_root = urllib.parse.urlunsplit(
            (parsed.scheme, parsed.netloc, normalized_path, "", "")
        )
        self.timeout_seconds = timeout_seconds
        self.user_agent = user_agent

    def request(
        self,
        method: str,
        path: str,
        *,
        token: str | None = None,
        query: dict[str, str] | None = None,
        json_body: dict[str, Any] | None = None,
        raw_body: bytes | None = None,
        content_type: str | None = None,
        extra_headers: dict[str, str] | None = None,
    ) -> HttpResult:
        clean_path = path if path.startswith("/") else f"/{path}"
        url = f"{self.api_root}{clean_path}"
        if query:
            url = f"{url}?{urllib.parse.urlencode(query)}"

        headers: dict[str, str] = {
            "Accept": "application/json",
            "User-Agent": self.user_agent,
        }
        if token:
            headers["Authorization"] = f"Bearer {token}"
        if extra_headers:
            headers.update(extra_headers)

        data: bytes | None = None
        if json_body is not None:
            data = json.dumps(json_body).encode("utf-8")
            headers["Content-Type"] = content_type or "application/json"
        elif raw_body is not None:
            data = raw_body
            if content_type:
                headers["Content-Type"] = content_type

        req = urllib.request.Request(url=url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_seconds) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                return HttpResult(
                    status=resp.status,
                    headers={k.lower(): v for k, v in resp.headers.items()},
                    body_text=raw,
                    json_data=_safe_json_loads(raw),
                )
        except urllib.error.HTTPError as err:
            try:
                raw = err.read().decode("utf-8", errors="replace") if err.fp else ""
                hdrs = {
                    k.lower(): v
                    for k, v in (err.headers.items() if err.headers else [])
                }
            finally:
                err.close()
            return HttpResult(
                status=err.code,
                headers=hdrs,
                body_text=raw,
                json_data=_safe_json_loads(raw),
            )


def _safe_json_loads(text: str) -> Any:
    if not text.strip():
        return None
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        return None


def _unwrap_data(payload: Any) -> Any:
    if isinstance(payload, dict) and "data" in payload:
        return payload["data"]
    return payload


def _extract_article_id_and_revision(payload: Any) -> tuple[str | None, str | None, str | None]:
    data = _unwrap_data(payload)
    if not isinstance(data, dict):
        return None, None, None
    article_id = data.get("id")
    slug = data.get("slug")
    revision = data.get("revision")
    return (
        str(article_id) if article_id is not None else None,
        str(slug) if slug is not None else None,
        str(revision) if revision is not None else None,
    )


def run_publish_suite(
    client: NoWaveHttpClient,
    *,
    author_token: str | None,
    locale: str = "zh-CN",
    run_id: str | None = None,
) -> list[CheckOutcome]:
    """Executes #364 publish & media lifecycle contract checks."""
    outcomes: list[CheckOutcome] = []
    tag = run_id or uuid.uuid4().hex[:8]

    # 1. Unauthenticated POST /articles must be rejected with 401.
    unauth_body = {
        "title": f"Unauth probe {tag}",
        "contentBlocksVersion": 0,
        "contentBlocks": [{"id": "b1", "type": "paragraph", "text": "probe"}],
        "publish": False,
        "locale": locale,
        "tagIds": [],
    }
    unauth_res = client.request("POST", "/articles", json_body=unauth_body)
    if unauth_res.status == 401:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.unauth_rejected",
                title="Unauthenticated POST /articles returns 401",
                status="PASS",
                detail="Server rejected unauthenticated publish attempt with 401.",
                http_status=unauth_res.status,
            )
        )
    else:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.unauth_rejected",
                title="Unauthenticated POST /articles returns 401",
                status="FAIL",
                detail=f"Expected 401 for unauthenticated POST /articles, got {unauth_res.status}.",
                http_status=unauth_res.status,
            )
        )

    if not author_token:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.authenticated_checks",
                title="Authenticated publish, idempotency, revision & media checks",
                status="SKIP",
                detail="Skipped: no author token provided (--author-token / NOWAVE_AUTHOR_TOKEN).",
            )
        )
        return outcomes

    # 2. Optional cover media upload before creating draft article.
    cover_url: str | None = None
    media_res = client.request(
        "POST",
        "/me/media",
        token=author_token,
        raw_body=TINY_PNG_BYTES,
        content_type="image/png",
    )
    media_data = _unwrap_data(media_res.json_data)
    media_id = media_data.get("id") if isinstance(media_data, dict) else None
    if media_res.status in (200, 201) and isinstance(media_id, str) and media_id.strip():
        cover_url = f"{client.api_root}/media/{urllib.parse.quote(media_id, safe='')}"
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.media_upload",
                title="POST /me/media uploads cover image and returns asset id",
                status="PASS",
                detail=f"Uploaded tiny PNG asset id={media_id}.",
                http_status=media_res.status,
            )
        )
    elif media_res.status in (404, 405, 501):
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.media_upload",
                title="POST /me/media uploads cover image and returns asset id",
                status="UNSUPPORTED",
                detail=f"Media upload endpoint returned {media_res.status} on this deployment.",
                http_status=media_res.status,
            )
        )
    else:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.media_upload",
                title="POST /me/media uploads cover image and returns asset id",
                status="FAIL",
                detail=f"Expected 200/201 with data.id from POST /me/media, got {media_res.status}.",
                http_status=media_res.status,
            )
        )

    # 3. POST /articles idempotency replay check.
    idem_key = f"staging-verify-{tag}-{uuid.uuid4().hex[:8]}"
    blocks: list[dict[str, Any]] = []
    if cover_url:
        blocks.append({"id": "cover-1", "type": "image", "url": cover_url})
    blocks.append(
        {
            "id": "p-1",
            "type": "paragraph",
            "text": f"Staging verification draft ({tag}). Safe to delete.",
        }
    )
    create_body = {
        "title": f"[Staging Verify] Draft {tag}",
        "summary": f"Verification summary {tag}",
        "contentBlocksVersion": 0,
        "contentBlocks": blocks,
        "publish": False,
        "locale": locale,
        "tagIds": [],
    }
    first_create = client.request(
        "POST",
        "/articles",
        token=author_token,
        json_body=create_body,
        extra_headers={"Idempotency-Key": idem_key},
    )
    first_id, first_slug, first_rev = _extract_article_id_and_revision(first_create.json_data)
    if first_create.status not in (200, 201) or not first_id:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.idempotency_replay",
                title="POST /articles replays identical Idempotency-Key without duplication",
                status="FAIL",
                detail=(
                    f"Initial POST /articles failed: status={first_create.status}, "
                    f"articleId={first_id}."
                ),
                http_status=first_create.status,
            )
        )
        return outcomes

    replay_create = client.request(
        "POST",
        "/articles",
        token=author_token,
        json_body=create_body,
        extra_headers={"Idempotency-Key": idem_key},
    )
    replay_id, _, replay_rev = _extract_article_id_and_revision(replay_create.json_data)
    if replay_create.status in (200, 201) and replay_id == first_id:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.idempotency_replay",
                title="POST /articles replays identical Idempotency-Key without duplication",
                status="PASS",
                detail=f"Replayed Idempotency-Key returned identical articleId={first_id}.",
                http_status=replay_create.status,
            )
        )
    else:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.idempotency_replay",
                title="POST /articles replays identical Idempotency-Key without duplication",
                status="FAIL",
                detail=(
                    f"Idempotency replay mismatch: initial={first_id}, "
                    f"replay={replay_id} (status={replay_create.status})."
                ),
                http_status=replay_create.status,
            )
        )

    # 4. Conditional PUT /articles/:id revision conflict + clean update.
    current_rev = replay_rev or first_rev
    if current_rev is None:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.conditional_revision",
                title="PUT /articles/:id enforces expectedRevision optimistic concurrency",
                status="FAIL",
                detail="Server did not return a revision token on POST /articles.",
                http_status=first_create.status,
            )
        )
    else:
        stale_rev = "999999999" if current_rev != "999999999" else "999999998"
        stale_body = {
            "slug": first_slug or f"staging-{tag}",
            "title": f"[Staging Verify] Stale Edit {tag}",
            "summary": f"Verification summary {tag}",
            "contentBlocksVersion": 0,
            "contentBlocks": blocks,
            "publish": False,
            "locale": locale,
            "tagIds": [],
            "expectedRevision": stale_rev,
        }
        stale_res = client.request(
            "PUT", f"/articles/{urllib.parse.quote(first_id, safe='')}", token=author_token, json_body=stale_body
        )
        fresh_body = dict(stale_body)
        fresh_body["title"] = f"[Staging Verify] Updated {tag}"
        fresh_body["expectedRevision"] = current_rev
        fresh_res = client.request(
            "PUT", f"/articles/{urllib.parse.quote(first_id, safe='')}", token=author_token, json_body=fresh_body
        )
        _, _, next_rev = _extract_article_id_and_revision(fresh_res.json_data)
        if stale_res.status == 409 and fresh_res.status == 200 and next_rev != current_rev:
            outcomes.append(
                CheckOutcome(
                    suite="publish",
                    issue="#364",
                    check_id="publish.conditional_revision",
                    title="PUT /articles/:id enforces expectedRevision optimistic concurrency",
                    status="PASS",
                    detail=(
                        f"Stale expectedRevision={stale_rev} rejected with 409; "
                        f"current={current_rev} updated to revision={next_rev}."
                    ),
                    http_status=fresh_res.status,
                )
            )
        else:
            outcomes.append(
                CheckOutcome(
                    suite="publish",
                    issue="#364",
                    check_id="publish.conditional_revision",
                    title="PUT /articles/:id enforces expectedRevision optimistic concurrency",
                    status="FAIL",
                    detail=(
                        f"Unexpected revision behavior: staleStatus={stale_res.status}, "
                        f"freshStatus={fresh_res.status}, prevRev={current_rev}, nextRev={next_rev}."
                    ),
                    http_status=fresh_res.status,
                )
            )

    # 5. Soft-delete (tombstone) & restore lifecycle, then final cleanup delete.
    encoded_id = urllib.parse.quote(first_id, safe="")
    del_res = client.request("DELETE", f"/articles/{encoded_id}", token=author_token)
    restore_res = client.request(
        "POST",
        f"/articles/{encoded_id}/restore",
        token=author_token,
        query={"locale": locale},
    )
    # Clean up the temporary staging draft afterwards.
    cleanup_res = client.request("DELETE", f"/articles/{encoded_id}", token=author_token)
    if del_res.status == 200 and restore_res.status == 200 and cleanup_res.status == 200:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.tombstone_restore",
                title="DELETE /articles/:id tombstone and POST /restore succeed with cleanup",
                status="PASS",
                detail=f"Deleted, restored, and cleaned up temporary draft articleId={first_id}.",
                http_status=restore_res.status,
            )
        )
    else:
        outcomes.append(
            CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.tombstone_restore",
                title="DELETE /articles/:id tombstone and POST /restore succeed with cleanup",
                status="FAIL",
                detail=(
                    f"Lifecycle status mismatch: delete={del_res.status}, "
                    f"restore={restore_res.status}, cleanup={cleanup_res.status}."
                ),
                http_status=restore_res.status,
            )
        )

    return outcomes


def run_editorial_suite(
    client: NoWaveHttpClient,
    *,
    editor_token: str | None,
    non_editor_token: str | None,
    locale: str = "zh-CN",
    run_id: str | None = None,
) -> list[CheckOutcome]:
    """Executes #454 featured shelf and taxonomy category admin checks."""
    outcomes: list[CheckOutcome] = []
    tag = run_id or uuid.uuid4().hex[:8]

    # 1. GET /me tri-state `isEditor` probe for editor & non-editor accounts.
    if editor_token:
        me_editor = client.request("GET", "/me", token=editor_token)
        me_data = _unwrap_data(me_editor.json_data)
        is_editor = me_data.get("isEditor") if isinstance(me_data, dict) else None
        if me_editor.status == 200 and is_editor is True:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.me_editor_flag",
                    title="GET /me returns isEditor=true for editor account",
                    status="PASS",
                    detail="GET /me explicitly reported isEditor=true.",
                    http_status=me_editor.status,
                )
            )
        elif me_editor.status == 200 and "isEditor" not in (me_data if isinstance(me_data, dict) else {}):
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.me_editor_flag",
                    title="GET /me returns isEditor=true for editor account",
                    status="UNSUPPORTED",
                    detail="GET /me omitted `isEditor` (client treats this as tri-state unknown).",
                    http_status=me_editor.status,
                )
            )
        else:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.me_editor_flag",
                    title="GET /me returns isEditor=true for editor account",
                    status="FAIL",
                    detail=f"Expected 200 with isEditor=true, got status={me_editor.status}, isEditor={is_editor!r}.",
                    http_status=me_editor.status,
                )
            )
    else:
        outcomes.append(
            CheckOutcome(
                suite="editorial",
                issue="#454",
                check_id="editorial.me_editor_flag",
                title="GET /me returns isEditor=true for editor account",
                status="SKIP",
                detail="Skipped: no editor token provided (--editor-token / NOWAVE_EDITOR_TOKEN).",
            )
        )

    if non_editor_token:
        me_regular = client.request("GET", "/me", token=non_editor_token)
        reg_data = _unwrap_data(me_regular.json_data)
        reg_flag = reg_data.get("isEditor") if isinstance(reg_data, dict) else None
        if me_regular.status == 200 and reg_flag is False:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.me_non_editor_flag",
                    title="GET /me returns isEditor=false for non-editor account",
                    status="PASS",
                    detail="GET /me explicitly reported isEditor=false for non-editor.",
                    http_status=me_regular.status,
                )
            )
        else:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.me_non_editor_flag",
                    title="GET /me returns isEditor=false for non-editor account",
                    status="FAIL",
                    detail=f"Expected 200 with isEditor=false, got status={me_regular.status}, isEditor={reg_flag!r}.",
                    http_status=me_regular.status,
                )
            )

    # 2. Featured shelf read, reorder/save/readback/restore, and non-editor 403.
    shelf_res = client.request(
        "GET",
        "/featured",
        query={"limit": "20", "offset": "0", "locale": locale},
    )
    shelf_rows = _unwrap_data(shelf_res.json_data)
    if shelf_res.status != 200 or not isinstance(shelf_rows, list):
        outcomes.append(
            CheckOutcome(
                suite="editorial",
                issue="#454",
                check_id="editorial.featured_read",
                title="GET /featured returns ordered article list",
                status="FAIL",
                detail=f"Expected 200 JSON list from GET /featured, got status={shelf_res.status}.",
                http_status=shelf_res.status,
            )
        )
        original_ids: list[str] = []
    else:
        original_ids = [
            str(row["id"]) for row in shelf_rows if isinstance(row, dict) and row.get("id")
        ]
        outcomes.append(
            CheckOutcome(
                suite="editorial",
                issue="#454",
                check_id="editorial.featured_read",
                title="GET /featured returns ordered article list",
                status="PASS",
                detail=f"Loaded {len(original_ids)} featured article id(s) for locale={locale}.",
                http_status=shelf_res.status,
            )
        )

    if editor_token and shelf_res.status == 200:
        reordered = list(reversed(original_ids)) if len(original_ids) >= 2 else list(original_ids)
        put_res = client.request(
            "PUT",
            "/featured",
            token=editor_token,
            query={"locale": locale},
            json_body={"articleIds": reordered},
        )
        if put_res.status in (404, 405):
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.featured_write_readback",
                    title="PUT /featured saves reordered shelf and restores original order",
                    status="UNSUPPORTED",
                    detail=f"PUT /featured returned {put_res.status} (editorial shelf route not enabled).",
                    http_status=put_res.status,
                )
            )
        elif put_res.status == 200:
            saved_rows = _unwrap_data(put_res.json_data)
            saved_ids = (
                [str(r["id"]) for r in saved_rows if isinstance(r, dict) and r.get("id")]
                if isinstance(saved_rows, list)
                else None
            )
            # Always restore original shelf order to leave staging untouched.
            restore_res = client.request(
                "PUT",
                "/featured",
                token=editor_token,
                query={"locale": locale},
                json_body={"articleIds": original_ids},
            )
            if saved_ids == reordered and restore_res.status == 200:
                outcomes.append(
                    CheckOutcome(
                        suite="editorial",
                        issue="#454",
                        check_id="editorial.featured_write_readback",
                        title="PUT /featured saves reordered shelf and restores original order",
                        status="PASS",
                        detail=(
                            f"Saved {len(reordered)} id(s) in reordered sequence and "
                            f"restored original {len(original_ids)}-item shelf."
                        ),
                        http_status=put_res.status,
                    )
                )
            else:
                outcomes.append(
                    CheckOutcome(
                        suite="editorial",
                        issue="#454",
                        check_id="editorial.featured_write_readback",
                        title="PUT /featured saves reordered shelf and restores original order",
                        status="FAIL",
                        detail=(
                            f"Readback/restore mismatch: expected={reordered}, "
                            f"saved={saved_ids}, restoreStatus={restore_res.status}."
                        ),
                        http_status=put_res.status,
                    )
                )
        else:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.featured_write_readback",
                    title="PUT /featured saves reordered shelf and restores original order",
                    status="FAIL",
                    detail=f"Unexpected status {put_res.status} from editor PUT /featured.",
                    http_status=put_res.status,
                )
            )

    if non_editor_token:
        forbid_res = client.request(
            "PUT",
            "/featured",
            token=non_editor_token,
            query={"locale": locale},
            json_body={"articleIds": original_ids},
        )
        if forbid_res.status == 403:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.featured_non_editor_rejected",
                    title="Non-editor PUT /featured is rejected with 403",
                    status="PASS",
                    detail="Server rejected non-editor PUT /featured with 403.",
                    http_status=forbid_res.status,
                )
            )
        elif forbid_res.status in (404, 405):
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.featured_non_editor_rejected",
                    title="Non-editor PUT /featured is rejected with 403",
                    status="UNSUPPORTED",
                    detail=f"PUT /featured returned {forbid_res.status} on this deployment.",
                    http_status=forbid_res.status,
                )
            )
        else:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.featured_non_editor_rejected",
                    title="Non-editor PUT /featured is rejected with 403",
                    status="FAIL",
                    detail=f"Expected 403 for non-editor PUT /featured, got {forbid_res.status}.",
                    http_status=forbid_res.status,
                )
            )

    # 3. Categories catalogue + temporary category create & delete lifecycle.
    cats_res = client.request("GET", "/categories")
    cats_data = _unwrap_data(cats_res.json_data)
    if cats_res.status == 200 and isinstance(cats_data, list):
        outcomes.append(
            CheckOutcome(
                suite="editorial",
                issue="#454",
                check_id="editorial.categories_read",
                title="GET /categories returns category catalogue list",
                status="PASS",
                detail=f"Loaded {len(cats_data)} categories from GET /categories.",
                http_status=cats_res.status,
            )
        )
    else:
        outcomes.append(
            CheckOutcome(
                suite="editorial",
                issue="#454",
                check_id="editorial.categories_read",
                title="GET /categories returns category catalogue list",
                status="FAIL",
                detail=f"Expected 200 JSON list from GET /categories, got status={cats_res.status}.",
                http_status=cats_res.status,
            )
        )

    if editor_token:
        temp_slug = f"verify-{tag}"
        create_cat = client.request(
            "POST",
            "/taxonomies",
            token=editor_token,
            json_body={
                "kind": "category",
                "slug": temp_slug,
                "name": f"Verify {tag}",
                "description": "Temporary staging verification category.",
            },
        )
        if create_cat.status in (404, 405):
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.taxonomy_lifecycle",
                    title="POST /taxonomies and DELETE /taxonomies/:id complete cleanly",
                    status="UNSUPPORTED",
                    detail=f"POST /taxonomies returned {create_cat.status} on this deployment.",
                    http_status=create_cat.status,
                )
            )
        elif create_cat.status in (200, 201):
            cat_data = _unwrap_data(create_cat.json_data)
            cat_id = cat_data.get("id") if isinstance(cat_data, dict) else None
            if not isinstance(cat_id, str) or not cat_id.strip():
                outcomes.append(
                    CheckOutcome(
                        suite="editorial",
                        issue="#454",
                        check_id="editorial.taxonomy_lifecycle",
                        title="POST /taxonomies and DELETE /taxonomies/:id complete cleanly",
                        status="FAIL",
                        detail="POST /taxonomies succeeded without returning a string `id`.",
                        http_status=create_cat.status,
                    )
                )
            else:
                del_cat = client.request(
                    "DELETE",
                    f"/taxonomies/{urllib.parse.quote(cat_id, safe='')}",
                    token=editor_token,
                )
                del_data = _unwrap_data(del_cat.json_data)
                deleted_flag = del_data.get("deleted") if isinstance(del_data, dict) else None
                if del_cat.status == 200 and deleted_flag is True:
                    outcomes.append(
                        CheckOutcome(
                            suite="editorial",
                            issue="#454",
                            check_id="editorial.taxonomy_lifecycle",
                            title="POST /taxonomies and DELETE /taxonomies/:id complete cleanly",
                            status="PASS",
                            detail=f"Created temporary category slug={temp_slug} (id={cat_id}) and deleted with deleted=true.",
                            http_status=del_cat.status,
                        )
                    )
                else:
                    outcomes.append(
                        CheckOutcome(
                            suite="editorial",
                            issue="#454",
                            check_id="editorial.taxonomy_lifecycle",
                            title="POST /taxonomies and DELETE /taxonomies/:id complete cleanly",
                            status="FAIL",
                            detail=(
                                f"DELETE /taxonomies/{cat_id} returned status={del_cat.status}, "
                                f"deleted={deleted_flag!r}."
                            ),
                            http_status=del_cat.status,
                        )
                    )
        else:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.taxonomy_lifecycle",
                    title="POST /taxonomies and DELETE /taxonomies/:id complete cleanly",
                    status="FAIL",
                    detail=f"Unexpected status {create_cat.status} from POST /taxonomies.",
                    http_status=create_cat.status,
                )
            )

    if non_editor_token:
        forbid_cat = client.request(
            "POST",
            "/taxonomies",
            token=non_editor_token,
            json_body={
                "kind": "category",
                "slug": f"forbid-{tag}",
                "name": "Forbidden Check",
                "description": "",
            },
        )
        if forbid_cat.status == 403:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.taxonomy_non_editor_rejected",
                    title="Non-editor POST /taxonomies is rejected with 403",
                    status="PASS",
                    detail="Server rejected non-editor POST /taxonomies with 403.",
                    http_status=forbid_cat.status,
                )
            )
        elif forbid_cat.status in (404, 405):
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.taxonomy_non_editor_rejected",
                    title="Non-editor POST /taxonomies is rejected with 403",
                    status="UNSUPPORTED",
                    detail=f"POST /taxonomies returned {forbid_cat.status} on this deployment.",
                    http_status=forbid_cat.status,
                )
            )
        else:
            outcomes.append(
                CheckOutcome(
                    suite="editorial",
                    issue="#454",
                    check_id="editorial.taxonomy_non_editor_rejected",
                    title="Non-editor POST /taxonomies is rejected with 403",
                    status="FAIL",
                    detail=f"Expected 403 for non-editor POST /taxonomies, got {forbid_cat.status}.",
                    http_status=forbid_cat.status,
                )
            )

    return outcomes


def render_markdown_report(
    *,
    api_root: str,
    outcomes: list[CheckOutcome],
    redactor: Redactor,
) -> str:
    """Formats a redacted Markdown verification report suitable for GitHub issues."""
    timestamp = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    counts = {
        "PASS": sum(1 for o in outcomes if o.status == "PASS"),
        "FAIL": sum(1 for o in outcomes if o.status == "FAIL"),
        "UNSUPPORTED": sum(1 for o in outcomes if o.status == "UNSUPPORTED"),
        "SKIP": sum(1 for o in outcomes if o.status == "SKIP"),
    }
    lines = [
        "# no-wave Staging Contract Verification Report",
        "",
        f"- **Timestamp (UTC)**: `{timestamp}`",
        f"- **Target API Root**: `{redactor.scrub(api_root)}`",
        (
            f"- **Summary**: {counts['PASS']} PASS, {counts['FAIL']} FAIL, "
            f"{counts['UNSUPPORTED']} UNSUPPORTED, {counts['SKIP']} SKIP"
        ),
        "",
        "| Issue | Check ID | Status | HTTP | Detail |",
        "| --- | --- | --- | --- | --- |",
    ]
    for item in outcomes:
        http_col = str(item.http_status) if item.http_status is not None else "-"
        detail = redactor.scrub(item.detail).replace("|", "\\|")
        lines.append(
            f"| {item.issue} | `{item.check_id}` | **{item.status}** | {http_col} | {detail} |"
        )
    lines.append("")
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Verify no-wave staging contracts for #364 (publish/media) and #454 (editorial)."
    )
    parser.add_argument(
        "--base-url",
        default=os.environ.get("NOWAVE_STAGING_BASE_URL", ""),
        help="Target no-wave origin or /api/v1 root (or NOWAVE_STAGING_BASE_URL).",
    )
    parser.add_argument(
        "--suite",
        choices=("all", "publish", "editorial"),
        default="all",
        help="Verification suite to run (default: all).",
    )
    parser.add_argument(
        "--locale",
        default="zh-CN",
        help="Content locale for article and featured shelf checks (default: zh-CN).",
    )
    parser.add_argument(
        "--author-token",
        default=os.environ.get("NOWAVE_AUTHOR_TOKEN", ""),
        help="Bearer token for #364 publish checks (or NOWAVE_AUTHOR_TOKEN).",
    )
    parser.add_argument(
        "--editor-token",
        default=os.environ.get("NOWAVE_EDITOR_TOKEN", ""),
        help="Bearer token for #454 editor checks (or NOWAVE_EDITOR_TOKEN).",
    )
    parser.add_argument(
        "--non-editor-token",
        default=os.environ.get("NOWAVE_NON_EDITOR_TOKEN", ""),
        help="Bearer token for #454 non-editor 403 checks (or NOWAVE_NON_EDITOR_TOKEN).",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=15.0,
        help="HTTP request timeout in seconds (default: 15).",
    )
    parser.add_argument(
        "--report-json",
        default="",
        help="Optional path to write the redacted JSON report.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if not args.base_url.strip():
        parser.error("--base-url (or NOWAVE_STAGING_BASE_URL) is required.")

    author_token = args.author_token.strip() or None
    editor_token = args.editor_token.strip() or None
    non_editor_token = args.non_editor_token.strip() or None
    redactor = Redactor([author_token, editor_token, non_editor_token])

    client = NoWaveHttpClient(args.base_url, timeout_seconds=args.timeout)
    outcomes: list[CheckOutcome] = []
    if args.suite in ("all", "publish"):
        outcomes.extend(
            run_publish_suite(client, author_token=author_token, locale=args.locale)
        )
    if args.suite in ("all", "editorial"):
        outcomes.extend(
            run_editorial_suite(
                client,
                editor_token=editor_token,
                non_editor_token=non_editor_token,
                locale=args.locale,
            )
        )

    markdown = render_markdown_report(
        api_root=client.api_root,
        outcomes=outcomes,
        redactor=redactor,
    )
    print(markdown)

    if args.report_json:
        payload = {
            "apiRoot": redactor.scrub(client.api_root),
            "outcomes": [
                {**o.to_dict(), "detail": redactor.scrub(o.detail)} for o in outcomes
            ],
        }
        with open(args.report_json, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2, ensure_ascii=False)

    has_failures = any(o.status == "FAIL" for o in outcomes)
    return 1 if has_failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
