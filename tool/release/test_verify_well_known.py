#!/usr/bin/env python3
"""Unit & loopback HTTP tests for tool/release/verify_well_known.py (#367)."""

from __future__ import annotations

import http.server
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_well_known as wk  # noqa: E402

SAMPLE_SHA256 = (
    "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:"
    "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"
)
SAMPLE_PKG = "com.nowave.mobile"
SAMPLE_APPLE_ID = "TEAM123456.com.nowave.mobile"


def _valid_assetlinks() -> list[dict[str, Any]]:
    return [
        {
            "relation": [wk.REQUIRED_ANDROID_RELATION],
            "target": {
                "namespace": "android_app",
                "package_name": SAMPLE_PKG,
                "sha256_cert_fingerprints": [SAMPLE_SHA256.lower()],
            },
        }
    ]


def _valid_aasa_components() -> dict[str, Any]:
    return {
        "applinks": {
            "details": [
                {
                    "appIDs": [SAMPLE_APPLE_ID],
                    "components": [
                        {"/": "/articles/*", "comment": "Article reader links"}
                    ],
                }
            ]
        }
    }


def _valid_aasa_legacy_paths() -> dict[str, Any]:
    return {
        "applinks": {
            "apps": [],
            "details": [
                {
                    "appID": SAMPLE_APPLE_ID,
                    "paths": ["NOT /articles/edit/*", "/articles/*"],
                }
            ],
        }
    }


class WellKnownValidationUnitTests(unittest.TestCase):
    def test_valid_assetlinks_passes_with_case_insensitive_fingerprint(self) -> None:
        results = wk.validate_assetlinks(
            _valid_assetlinks(),
            package_name=SAMPLE_PKG,
            sha256_fingerprint=SAMPLE_SHA256.replace(":", ""),
        )
        self.assertTrue(all(r.status == "PASS" for r in results), results)

    def test_missing_fingerprint_fails_android_check(self) -> None:
        other_fp = "11:" * 31 + "11"
        results = wk.validate_assetlinks(
            _valid_assetlinks(),
            package_name=SAMPLE_PKG,
            sha256_fingerprint=other_fp,
        )
        by_id = {r.check_id: r.status for r in results}
        self.assertEqual(by_id["android.package_name"], "PASS")
        self.assertEqual(by_id["android.sha256_fingerprint"], "FAIL")

    def test_aasa_supports_both_modern_components_and_legacy_paths(self) -> None:
        for payload in (_valid_aasa_components(), _valid_aasa_legacy_paths()):
            results = wk.validate_aasa(payload, apple_app_id=SAMPLE_APPLE_ID)
            self.assertTrue(all(r.status == "PASS" for r in results), results)

    def test_aasa_excluded_articles_component_fails(self) -> None:
        payload = {
            "applinks": {
                "details": [
                    {
                        "appIDs": [SAMPLE_APPLE_ID],
                        "components": [{"/": "/articles/*", "exclude": True}],
                    }
                ]
            }
        }
        results = wk.validate_aasa(payload, apple_app_id=SAMPLE_APPLE_ID)
        by_id = {r.check_id: r.status for r in results}
        self.assertEqual(by_id["ios.apple_app_id"], "PASS")
        self.assertEqual(by_id["ios.articles_path_rule"], "FAIL")

    def test_offline_file_cli_returns_zero_on_valid_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            al_path = Path(tmp) / "assetlinks.json"
            aasa_path = Path(tmp) / "apple-app-site-association"
            al_path.write_text(json.dumps(_valid_assetlinks()), encoding="utf-8")
            aasa_path.write_text(
                json.dumps(_valid_aasa_components()), encoding="utf-8"
            )
            code = wk.main(
                [
                    "--assetlinks-file",
                    str(al_path),
                    "--aasa-file",
                    str(aasa_path),
                    "--android-package",
                    SAMPLE_PKG,
                    "--android-sha256",
                    SAMPLE_SHA256,
                    "--apple-app-id",
                    SAMPLE_APPLE_ID,
                ]
            )
            self.assertEqual(code, 0)


class WellKnownLoopbackHttpTests(unittest.TestCase):
    def setUp(self) -> None:
        self.redirect_mode = False
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:  # noqa: N802
                if parent.redirect_mode:
                    self.send_response(301)
                    self.send_header("Location", "https://other.example/well-known")
                    self.end_headers()
                    return

                if self.path == "/.well-known/assetlinks.json":
                    body = json.dumps(_valid_assetlinks()).encode("utf-8")
                elif self.path == "/.well-known/apple-app-site-association":
                    body = json.dumps(_valid_aasa_components()).encode("utf-8")
                else:
                    self.send_response(404)
                    self.end_headers()
                    return

                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.server.server_address
        self.base_url = f"http://{host}:{port}"

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()

    def test_live_host_passes_when_both_files_return_200_directly(self) -> None:
        code = wk.main(
            [
                "--base-url",
                self.base_url,
                "--android-package",
                SAMPLE_PKG,
                "--android-sha256",
                SAMPLE_SHA256,
                "--apple-app-id",
                SAMPLE_APPLE_ID,
            ]
        )
        self.assertEqual(code, 0)

    def test_live_host_fails_on_http_301_redirect(self) -> None:
        self.redirect_mode = True
        results = wk.verify_live_host(
            base_url=self.base_url,
            package_name=SAMPLE_PKG,
            sha256_fingerprint=SAMPLE_SHA256,
            apple_app_id=SAMPLE_APPLE_ID,
        )
        by_id = {r.check_id: r for r in results}
        self.assertEqual(by_id["android.assetlinks_fetch"].status, "FAIL")
        self.assertIn("redirect", by_id["android.assetlinks_fetch"].detail.lower())
        self.assertEqual(by_id["ios.aasa_fetch"].status, "FAIL")
        self.assertIn("redirect", by_id["ios.aasa_fetch"].detail.lower())


if __name__ == "__main__":
    unittest.main()
