#!/usr/bin/env python3
"""Verifier for Android App Links and iOS Universal Links well-known files (#367).

Validates the two host-side association files required before HTTPS links under
`https://<host>/articles/<slug>` open directly in the native app:

1. `/.well-known/assetlinks.json` (Android App Links)
   - Must return HTTP 200 directly (NO 3xx redirects; Android autoVerify fails
     on redirects).
   - Must be valid JSON list containing an entry with:
     - `relation` including `"delegate_permission/common.handle_all_urls"`
     - `target.namespace == "android_app"`
     - `target.package_name == <expected package>`
     - `target.sha256_cert_fingerprints` containing `<expected SHA-256>`
2. `/.well-known/apple-app-site-association` (iOS Universal Links)
   - Must return HTTP 200 directly (NO 3xx redirects).
   - Must be valid JSON object with `applinks.details` matching `<expected appID>`
     (e.g. `TEAMID1234.com.example.belog`) and covering `/articles/*` via either
     modern `components` or legacy `paths`.

Supports both live `--host` probing and offline `--assetlinks-file` /
`--aasa-file` verification. Uses Python 3 stdlib only.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

REQUIRED_ANDROID_RELATION = "delegate_permission/common.handle_all_urls"
SHA256_FINGERPRINT_RE = re.compile(r"^([0-9A-F]{2}:){31}[0-9A-F]{2}$")


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Refuses HTTP 3xx redirects so callers see the exact redirect status."""

    def redirect_request(  # type: ignore[override]
        self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str
    ) -> None:
        return None


@dataclasses.dataclass(frozen=True)
class CheckResult:
    check_id: str
    status: str  # "PASS" | "FAIL" | "SKIP"
    detail: str


def normalize_fingerprint(fingerprint: str) -> str:
    """Normalizes a SHA-256 fingerprint to uppercase colon-separated hex."""
    cleaned = re.sub(r"[^0-9a-fA-F]", "", fingerprint.strip()).upper()
    if len(cleaned) != 64:
        return fingerprint.strip().upper()
    return ":".join(cleaned[i : i + 2] for i in range(0, 64, 2))


def validate_assetlinks(
    payload: Any,
    *,
    package_name: str,
    sha256_fingerprint: str,
) -> list[CheckResult]:
    """Validates parsed `assetlinks.json` data against expected Android identity."""
    results: list[CheckResult] = []
    expected_fp = normalize_fingerprint(sha256_fingerprint)
    if not SHA256_FINGERPRINT_RE.match(expected_fp):
        return [
            CheckResult(
                "android.fingerprint_format",
                "FAIL",
                f"Expected SHA-256 fingerprint is not 32 hex bytes: {sha256_fingerprint!r}",
            )
        ]

    if not isinstance(payload, list):
        return [
            CheckResult(
                "android.assetlinks_schema",
                "FAIL",
                "assetlinks.json root must be a JSON array.",
            )
        ]

    matched_package = False
    matched_relation = False
    matched_fingerprint = False

    for entry in payload:
        if not isinstance(entry, dict):
            continue
        target = entry.get("target")
        if not isinstance(target, dict):
            continue
        if target.get("namespace") != "android_app":
            continue
        if target.get("package_name") != package_name:
            continue
        matched_package = True

        relations = entry.get("relation")
        if isinstance(relations, list) and REQUIRED_ANDROID_RELATION in relations:
            matched_relation = True

        fps = target.get("sha256_cert_fingerprints")
        if isinstance(fps, list):
            normalized = {
                normalize_fingerprint(fp) for fp in fps if isinstance(fp, str)
            }
            if expected_fp in normalized:
                matched_fingerprint = True

    results.append(
        CheckResult(
            "android.package_name",
            "PASS" if matched_package else "FAIL",
            f"Found android_app statement for {package_name}."
            if matched_package
            else f"No android_app statement found for package_name={package_name!r}.",
        )
    )
    results.append(
        CheckResult(
            "android.relation",
            "PASS" if matched_relation else "FAIL",
            f"Relation includes {REQUIRED_ANDROID_RELATION}."
            if matched_relation
            else f"Missing required relation {REQUIRED_ANDROID_RELATION}.",
        )
    )
    results.append(
        CheckResult(
            "android.sha256_fingerprint",
            "PASS" if matched_fingerprint else "FAIL",
            f"SHA-256 fingerprint {expected_fp[:11]}... matched."
            if matched_fingerprint
            else "Expected SHA-256 certificate fingerprint not present in target.",
        )
    )
    return results


def _entry_covers_articles(detail: dict[str, Any]) -> bool:
    """Checks whether an AASA `applinks.details` entry routes `/articles/*`."""
    components = detail.get("components")
    if isinstance(components, list):
        for comp in components:
            if not isinstance(comp, dict):
                continue
            if comp.get("exclude") is True:
                continue
            path_pattern = comp.get("/")
            if isinstance(path_pattern, str) and path_pattern in (
                "/articles/*",
                "/articles/?*",
                "*",
            ):
                return True

    paths = detail.get("paths")
    if isinstance(paths, list):
        for path_pattern in paths:
            if isinstance(path_pattern, str) and not path_pattern.startswith("NOT "):
                if path_pattern in ("/articles/*", "/articles/?*", "*"):
                    return True
    return False


def validate_aasa(payload: Any, *, apple_app_id: str) -> list[CheckResult]:
    """Validates parsed `apple-app-site-association` JSON against expected appID."""
    if not isinstance(payload, dict):
        return [
            CheckResult(
                "ios.aasa_schema",
                "FAIL",
                "apple-app-site-association root must be a JSON object.",
            )
        ]

    applinks = payload.get("applinks")
    if not isinstance(applinks, dict):
        return [
            CheckResult(
                "ios.applinks_section",
                "FAIL",
                "Missing `applinks` object in apple-app-site-association.",
            )
        ]

    details = applinks.get("details")
    if not isinstance(details, list):
        return [
            CheckResult(
                "ios.applinks_details",
                "FAIL",
                "Missing `applinks.details` array in apple-app-site-association.",
            )
        ]

    matched_app_id = False
    matched_articles_path = False

    for item in details:
        if not isinstance(item, dict):
            continue
        app_ids: set[str] = set()
        if isinstance(item.get("appID"), str):
            app_ids.add(item["appID"])
        if isinstance(item.get("appIDs"), list):
            for candidate in item["appIDs"]:
                if isinstance(candidate, str):
                    app_ids.add(candidate)
        if apple_app_id not in app_ids:
            continue
        matched_app_id = True
        if _entry_covers_articles(item):
            matched_articles_path = True

    return [
        CheckResult(
            "ios.apple_app_id",
            "PASS" if matched_app_id else "FAIL",
            f"Found applinks detail for {apple_app_id}."
            if matched_app_id
            else f"No applinks.details entry matched appID={apple_app_id!r}.",
        ),
        CheckResult(
            "ios.articles_path_rule",
            "PASS" if matched_articles_path else "FAIL",
            "AASA routes `/articles/*` to the app."
            if matched_articles_path
            else "Matching appID entry does not include `/articles/*` in components or paths.",
        ),
    ]


def fetch_json_no_redirect(
    url: str, *, timeout: float = 15.0
) -> tuple[int, Any, str | None]:
    """Fetches a URL without following redirects; returns `(status, json, error)`."""
    opener = urllib.request.build_opener(_NoRedirectHandler())
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "User-Agent": "nowave-mobile-well-known-verifier/1.0",
        },
        method="GET",
    )
    try:
        with opener.open(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            try:
                return resp.status, json.loads(raw), None
            except json.JSONDecodeError as exc:
                return resp.status, None, f"Invalid JSON: {exc}"
    except urllib.error.HTTPError as err:
        try:
            code = err.code
            loc = err.headers.get("Location") if err.headers else None
        finally:
            err.close()
        if 300 <= code < 400:
            return (
                code,
                None,
                f"HTTP {code} redirect to {loc!r} (App Links / Universal Links forbid redirects).",
            )
        return code, None, f"HTTP {code} error fetching {url}"
    except urllib.error.URLError as err:
        return 0, None, f"Network error: {err.reason}"


def verify_live_host(
    *,
    base_url: str,
    package_name: str | None,
    sha256_fingerprint: str | None,
    apple_app_id: str | None,
    timeout: float = 15.0,
) -> list[CheckResult]:
    """Verifies live `/.well-known/assetlinks.json` and AASA on `base_url`."""
    origin = base_url.rstrip("/")
    results: list[CheckResult] = []

    if package_name and sha256_fingerprint:
        url = f"{origin}/.well-known/assetlinks.json"
        status, payload, err = fetch_json_no_redirect(url, timeout=timeout)
        if err or status != 200:
            results.append(
                CheckResult(
                    "android.assetlinks_fetch",
                    "FAIL",
                    err or f"Expected HTTP 200 for {url}, got {status}.",
                )
            )
        else:
            results.append(
                CheckResult(
                    "android.assetlinks_fetch",
                    "PASS",
                    f"Fetched {url} with HTTP 200 and no redirects.",
                )
            )
            results.extend(
                validate_assetlinks(
                    payload,
                    package_name=package_name,
                    sha256_fingerprint=sha256_fingerprint,
                )
            )
    else:
        results.append(
            CheckResult(
                "android.assetlinks",
                "SKIP",
                "Skipped: provide --android-package and --android-sha256.",
            )
        )

    if apple_app_id:
        url = f"{origin}/.well-known/apple-app-site-association"
        status, payload, err = fetch_json_no_redirect(url, timeout=timeout)
        if err or status != 200:
            results.append(
                CheckResult(
                    "ios.aasa_fetch",
                    "FAIL",
                    err or f"Expected HTTP 200 for {url}, got {status}.",
                )
            )
        else:
            results.append(
                CheckResult(
                    "ios.aasa_fetch",
                    "PASS",
                    f"Fetched {url} with HTTP 200 and no redirects.",
                )
            )
            results.extend(validate_aasa(payload, apple_app_id=apple_app_id))
    else:
        results.append(
            CheckResult(
                "ios.aasa",
                "SKIP",
                "Skipped: provide --apple-app-id (<TEAM_ID>.<BUNDLE_ID>).",
            )
        )

    return results


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Verify /.well-known/assetlinks.json and apple-app-site-association (#367)."
    )
    parser.add_argument(
        "--base-url",
        default="",
        help="Canonical origin to probe (e.g. https://nowave.example).",
    )
    parser.add_argument(
        "--assetlinks-file",
        default="",
        help="Offline path to assetlinks.json to validate locally.",
    )
    parser.add_argument(
        "--aasa-file",
        default="",
        help="Offline path to apple-app-site-association JSON to validate locally.",
    )
    parser.add_argument(
        "--android-package",
        default="",
        help="Expected Android applicationId / package_name.",
    )
    parser.add_argument(
        "--android-sha256",
        default="",
        help="Expected release signing cert SHA-256 fingerprint.",
    )
    parser.add_argument(
        "--apple-app-id",
        default="",
        help="Expected iOS appID (<TEAM_ID>.<BUNDLE_ID>).",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=15.0,
        help="HTTP timeout in seconds (default: 15).",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    results: list[CheckResult] = []

    if args.base_url.strip():
        results.extend(
            verify_live_host(
                base_url=args.base_url.strip(),
                package_name=args.android_package.strip() or None,
                sha256_fingerprint=args.android_sha256.strip() or None,
                apple_app_id=args.apple_app_id.strip() or None,
                timeout=args.timeout,
            )
        )
    else:
        if args.assetlinks_file.strip():
            raw = json.loads(Path(args.assetlinks_file).read_text(encoding="utf-8"))
            results.extend(
                validate_assetlinks(
                    raw,
                    package_name=args.android_package.strip(),
                    sha256_fingerprint=args.android_sha256.strip(),
                )
            )
        if args.aasa_file.strip():
            raw = json.loads(Path(args.aasa_file).read_text(encoding="utf-8"))
            results.extend(
                validate_aasa(raw, apple_app_id=args.apple_app_id.strip())
            )
        if not results:
            parser.error(
                "Provide --base-url or at least one of --assetlinks-file / --aasa-file."
            )

    for item in results:
        print(f"[{item.status}] {item.check_id}: {item.detail}")

    return 1 if any(item.status == "FAIL" for item in results) else 0


if __name__ == "__main__":
    raise SystemExit(main())
