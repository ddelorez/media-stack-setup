#!/usr/bin/env python3
"""Build Servarr / Prowlarr POST bodies from live /schema JSON.

Used by scripts/wire.sh. Tests invoke the same functions so payload shape
stays aligned with Sonarr v4 (tvCategory), Radarr v7 (movieCategory), and
Prowlarr v3 application schemas.
"""

from __future__ import annotations

import argparse
import json
import sys
from typing import Any


def _copy(obj: Any) -> Any:
    return json.loads(json.dumps(obj))


def find_implementation(schema: Any, implementation: str) -> dict[str, Any]:
    items = schema if isinstance(schema, list) else []
    for item in items:
        if isinstance(item, dict) and item.get("implementation") == implementation:
            return _copy(item)
    raise SystemExit(f"schema has no implementation {implementation!r}")


def set_fields(fields: Any, updates: dict[str, Any]) -> None:
    """Update value on existing field entries only; never invent field names."""
    if not isinstance(fields, list):
        return
    for field in fields:
        if not isinstance(field, dict):
            continue
        name = field.get("name")
        if name in updates:
            field["value"] = updates[name]


def build_download_client(schema: Any, api_key: str) -> dict[str, Any]:
    payload = find_implementation(schema, "Sabnzbd")
    payload["enable"] = True
    payload["protocol"] = "usenet"
    payload["priority"] = 1
    payload["name"] = "SABnzbd"
    set_fields(
        payload.get("fields") or [],
        {
            "host": "sabnzbd",
            "port": 8080,
            "useSsl": False,
            "apiKey": api_key,
        },
    )
    payload.pop("presets", None)
    return payload


def build_prowlarr_app(
    schema: Any,
    *,
    name: str,
    implementation: str,
    base_url: str,
    api_key: str,
    sync_categories: str,
    prowlarr_url: str = "http://prowlarr:9696",
) -> dict[str, Any]:
    payload = find_implementation(schema, implementation)
    payload["name"] = name
    payload["syncLevel"] = "fullSync"
    cats = [int(x) for x in sync_categories.split(",") if x.strip()]
    set_fields(
        payload.get("fields") or [],
        {
            "prowlarrUrl": prowlarr_url,
            "baseUrl": base_url,
            "apiKey": api_key,
            "syncCategories": cats,
        },
    )
    payload.pop("presets", None)
    return payload


def _load_schema(raw: str) -> Any:
    raw = raw.strip()
    if not raw:
        raise SystemExit("empty schema JSON on stdin")
    return json.loads(raw)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "kind",
        choices=("download-client", "prowlarr-app"),
    )
    parser.add_argument("--api-key", required=True)
    parser.add_argument("--name", default="")
    parser.add_argument("--implementation", default="")
    parser.add_argument("--base-url", default="")
    parser.add_argument("--sync-categories", default="")
    parser.add_argument("--prowlarr-url", default="http://prowlarr:9696")
    args = parser.parse_args(argv)
    schema = _load_schema(sys.stdin.read())
    if args.kind == "download-client":
        payload = build_download_client(schema, args.api_key)
    else:
        if not args.name or not args.implementation or not args.base_url:
            raise SystemExit("prowlarr-app requires --name --implementation --base-url")
        payload = build_prowlarr_app(
            schema,
            name=args.name,
            implementation=args.implementation,
            base_url=args.base_url,
            api_key=args.api_key,
            sync_categories=args.sync_categories,
            prowlarr_url=args.prowlarr_url,
        )
    json.dump(payload, sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
