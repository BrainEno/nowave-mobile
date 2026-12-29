#!/usr/bin/env python3
"""Unit and loopback HTTP tests for tool/staging/verify_staging_contracts.py."""

from __future__ import annotations

import http.server
import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.parse
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_staging_contracts as verifier  # noqa: E402


class _FakeNoWaveState:
    """In-memory state backing the loopback test server."""

    def __init__(self) -> None:
        self.reset()

    def reset(self) -> None:
        self.idempotency: dict[str, dict[str, Any]] = {}
        self.articles: dict[str, dict[str, Any]] = {}
        self.deleted_articles: set[str] = set()
        self.featured: list[dict[str, Any]] = [
            {"id": "11111111-1111-4111-8111-111111111111", "slug": "a", "title": "First"},
            {"id": "22222222-2222-4222-8222-222222222222", "slug": "b", "title": "Second"},
        ]
        self.categories: dict[str, dict[str, Any]] = {
            "cat-1": {
                "id": "cat-1",
                "kind": "category",
                "slug": "essay",
                "name": "Essays",
                "description": "",
            }
        }
        self.media_counter = 0
        self.article_counter = 0
        self.break_idempotency = False
        self.disable_editorial_routes = False
        self.omit_is_editor = False
        self.category_delete_refused = False


def _make_handler(state: _FakeNoWaveState) -> type[http.server.BaseHTTPRequestHandler]:
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            return

        def _send_json(self, status: int, payload: Any) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_json(self) -> dict[str, Any]:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b""
            return json.loads(raw.decode("utf-8")) if raw else {}

        def _token(self) -> str | None:
            auth = self.headers.get("Authorization", "")
            if auth.startswith("Bearer "):
                return auth[len("Bearer ") :].strip()
            return None

        def do_GET(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            token = self._token()
            if parsed.path == "/api/v1/me":
                if token == "editor-secret-token":
                    data: dict[str, Any] = {"id": "editor-1"}
                    if not state.omit_is_editor:
                        data["isEditor"] = True
                    self._send_json(200, {"data": data})
                    return
                if token == "reader-secret-token":
                    self._send_json(200, {"data": {"id": "reader-1", "isEditor": False}})
                    return
                self._send_json(401, {"error": {"code": "UNAUTHORIZED"}})
                return

            if parsed.path == "/api/v1/featured":
                self._send_json(200, {"data": list(state.featured)})
                return

            if parsed.path == "/api/v1/categories":
                self._send_json(200, {"data": list(state.categories.values())})
                return

            self._send_json(404, {"error": {"code": "NOT_FOUND"}})

        def do_POST(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            token = self._token()
            if not token:
                self._send_json(401, {"error": {"code": "UNAUTHORIZED"}})
                return

            if parsed.path == "/api/v1/me/media":
                length = int(self.headers.get("Content-Length", "0"))
                _ = self.rfile.read(length)
                state.media_counter += 1
                self._send_json(
                    201,
                    {
                        "data": {
                            "id": f"asset-{state.media_counter}",
                            "contentType": self.headers.get("Content-Type", "image/png"),
                        }
                    },
                )
                return

            if parsed.path == "/api/v1/articles":
                body = self._read_json()
                idem_key = self.headers.get("Idempotency-Key")
                if idem_key and idem_key in state.idempotency and not state.break_idempotency:
                    self._send_json(200, {"data": state.idempotency[idem_key]})
                    return
                state.article_counter += 1
                art_id = f"art-{state.article_counter}"
                article = {
                    "id": art_id,
                    "slug": f"draft-{state.article_counter}",
                    "revision": "1",
                    "title": body.get("title", ""),
                }
                state.articles[art_id] = article
                if idem_key:
                    state.idempotency[idem_key] = article
                self._send_json(201, {"data": article})
                return

            if parsed.path.startswith("/api/v1/articles/") and parsed.path.endswith("/restore"):
                art_id = parsed.path[len("/api/v1/articles/") : -len("/restore")]
                if art_id not in state.articles:
                    self._send_json(404, {"error": {"code": "NOT_FOUND"}})
                    return
                state.deleted_articles.discard(art_id)
                self._send_json(200, {"data": state.articles[art_id]})
                return

            if parsed.path == "/api/v1/taxonomies":
                if state.disable_editorial_routes:
                    self._send_json(405, {"error": {"code": "METHOD_NOT_ALLOWED"}})
                    return
                if token != "editor-secret-token":
                    self._send_json(403, {"error": {"code": "FORBIDDEN"}})
                    return
                body = self._read_json()
                cat_id = f"cat-{len(state.categories) + 1}"
                row = {
                    "id": cat_id,
                    "kind": body.get("kind", "category"),
                    "slug": body.get("slug", ""),
                    "name": body.get("name", ""),
                    "description": body.get("description", ""),
                }
                state.categories[cat_id] = row
                self._send_json(201, {"data": row})
                return

            self._send_json(404, {"error": {"code": "NOT_FOUND"}})

        def do_PUT(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            token = self._token()
            if not token:
                self._send_json(401, {"error": {"code": "UNAUTHORIZED"}})
                return

            if parsed.path.startswith("/api/v1/articles/"):
                art_id = parsed.path[len("/api/v1/articles/") :]
                body = self._read_json()
                article = state.articles.get(art_id)
                if not article:
                    self._send_json(404, {"error": {"code": "NOT_FOUND"}})
                    return
                if body.get("expectedRevision") != article["revision"]:
                    self._send_json(409, {"error": {"code": "CONFLICT"}})
                    return
                article["revision"] = str(int(article["revision"]) + 1)
                article["title"] = body.get("title", article["title"])
                self._send_json(200, {"data": article})
                return

            if parsed.path == "/api/v1/featured":
                if state.disable_editorial_routes:
                    self._send_json(405, {"error": {"code": "METHOD_NOT_ALLOWED"}})
                    return
                if token != "editor-secret-token":
                    self._send_json(403, {"error": {"code": "FORBIDDEN"}})
                    return
                body = self._read_json()
                by_id = {row["id"]: row for row in state.featured}
                new_order = [by_id[i] for i in body.get("articleIds", []) if i in by_id]
                state.featured = new_order
                self._send_json(200, {"data": list(state.featured)})
                return

            self._send_json(404, {"error": {"code": "NOT_FOUND"}})

        def do_DELETE(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            token = self._token()
            if not token:
                self._send_json(401, {"error": {"code": "UNAUTHORIZED"}})
                return

            if parsed.path.startswith("/api/v1/articles/"):
                art_id = parsed.path[len("/api/v1/articles/") :]
                if art_id not in state.articles:
                    self._send_json(404, {"error": {"code": "NOT_FOUND"}})
                    return
                state.deleted_articles.add(art_id)
                self._send_json(200, {"data": {"id": art_id, "deletedAt": "2026-12-28T00:00:00Z"}})
                return

            if parsed.path.startswith("/api/v1/taxonomies/"):
                if state.disable_editorial_routes:
                    self._send_json(405, {"error": {"code": "METHOD_NOT_ALLOWED"}})
                    return
                if token != "editor-secret-token":
                    self._send_json(403, {"error": {"code": "FORBIDDEN"}})
                    return
                cat_id = parsed.path[len("/api/v1/taxonomies/") :]
                if state.category_delete_refused:
                    self._send_json(200, {"data": {"deleted": False}})
                    return
                existed = state.categories.pop(cat_id, None) is not None
                self._send_json(200, {"data": {"deleted": existed}})
                return

            self._send_json(404, {"error": {"code": "NOT_FOUND"}})

    return Handler


class StagingVerifierTests(unittest.TestCase):
    def setUp(self) -> None:
        self.state = _FakeNoWaveState()
        self.server = http.server.ThreadingHTTPServer(
            ("127.0.0.1", 0), _make_handler(self.state)
        )
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.server.server_address
        self.base_url = f"http://{host}:{port}"

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()

    def test_full_happy_path_passes_and_restores_featured_shelf(self) -> None:
        client = verifier.NoWaveHttpClient(self.base_url)
        original_ids = [row["id"] for row in self.state.featured]

        publish = verifier.run_publish_suite(
            client, author_token="author-secret-token", run_id="t1"
        )
        editorial = verifier.run_editorial_suite(
            client,
            editor_token="editor-secret-token",
            non_editor_token="reader-secret-token",
            run_id="t1",
        )

        all_outcomes = publish + editorial
        self.assertTrue(all_outcomes)
        self.assertTrue(
            all(o.status == "PASS" for o in all_outcomes),
            msg=f"Unexpected non-PASS outcomes: {all_outcomes}",
        )
        # Featured shelf must be restored to its original order.
        self.assertEqual([row["id"] for row in self.state.featured], original_ids)
        # Temporary draft must be tombstoned after cleanup.
        self.assertEqual(len(self.state.deleted_articles), 1)
        # Temporary category must have been deleted.
        self.assertEqual(list(self.state.categories.keys()), ["cat-1"])

    def test_detects_broken_idempotency_replay(self) -> None:
        self.state.break_idempotency = True
        client = verifier.NoWaveHttpClient(self.base_url)
        outcomes = verifier.run_publish_suite(
            client, author_token="author-secret-token", run_id="t2"
        )
        by_id = {o.check_id: o for o in outcomes}
        self.assertEqual(by_id["publish.idempotency_replay"].status, "FAIL")

    def test_handles_unsupported_editorial_routes_and_absent_is_editor(self) -> None:
        self.state.disable_editorial_routes = True
        self.state.omit_is_editor = True
        client = verifier.NoWaveHttpClient(self.base_url)
        outcomes = verifier.run_editorial_suite(
            client,
            editor_token="editor-secret-token",
            non_editor_token="reader-secret-token",
            run_id="t3",
        )
        by_id = {o.check_id: o for o in outcomes}
        self.assertEqual(by_id["editorial.me_editor_flag"].status, "UNSUPPORTED")
        self.assertEqual(by_id["editorial.featured_write_readback"].status, "UNSUPPORTED")
        self.assertEqual(by_id["editorial.taxonomy_lifecycle"].status, "UNSUPPORTED")
        self.assertEqual(by_id["editorial.featured_non_editor_rejected"].status, "UNSUPPORTED")
        self.assertEqual(by_id["editorial.taxonomy_non_editor_rejected"].status, "UNSUPPORTED")

    def test_detects_category_delete_returning_false(self) -> None:
        self.state.category_delete_refused = True
        client = verifier.NoWaveHttpClient(self.base_url)
        outcomes = verifier.run_editorial_suite(
            client, editor_token="editor-secret-token", non_editor_token=None, run_id="t4"
        )
        by_id = {o.check_id: o for o in outcomes}
        self.assertEqual(by_id["editorial.taxonomy_lifecycle"].status, "FAIL")

    def test_redactor_scrubs_tokens_from_markdown_and_json_report(self) -> None:
        secret = "super-secret-bearer-token-98765"
        redactor = verifier.Redactor([secret])
        outcomes = [
            verifier.CheckOutcome(
                suite="publish",
                issue="#364",
                check_id="publish.test",
                title="Secret scrubbing",
                status="FAIL",
                detail=f"Leaked header Bearer {secret} in diagnostic",
                http_status=500,
            )
        ]
        md = verifier.render_markdown_report(
            api_root=f"https://staging.example.test/api/v1?token={secret}",
            outcomes=outcomes,
            redactor=redactor,
        )
        self.assertNotIn(secret, md)
        self.assertIn("[REDACTED]", md)

    def test_cli_main_writes_json_report_and_returns_zero_on_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            report_path = os.path.join(tmp, "report.json")
            code = verifier.main(
                [
                    "--base-url",
                    self.base_url,
                    "--suite",
                    "all",
                    "--author-token",
                    "author-secret-token",
                    "--editor-token",
                    "editor-secret-token",
                    "--non-editor-token",
                    "reader-secret-token",
                    "--report-json",
                    report_path,
                ]
            )
            self.assertEqual(code, 0)
            with open(report_path, encoding="utf-8") as handle:
                data = json.load(handle)
            self.assertGreaterEqual(len(data["outcomes"]), 8)
            raw_json = json.dumps(data)
            self.assertNotIn("author-secret-token", raw_json)
            self.assertNotIn("editor-secret-token", raw_json)
            self.assertNotIn("reader-secret-token", raw_json)

    def test_invalid_base_url_raises_value_error(self) -> None:
        with self.assertRaises(ValueError):
            verifier.NoWaveHttpClient("ftp://invalid.example")


if __name__ == "__main__":
    unittest.main()
