#!/usr/bin/env python3
"""Herdr link_handler action: open clicked file:// (or zed://file) URLs in Zed."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
from urllib.parse import unquote, urlparse

FRAGMENT_LINE_RE = re.compile(r"^(?:L)?(\d+)(?:(?:C|:)(\d+))?(?:-.*)?$")


def resolve_clicked_url() -> str:
    url = os.environ.get("HERDR_PLUGIN_CLICKED_URL", "").strip()
    if url:
        return url

    ctx_raw = os.environ.get("HERDR_PLUGIN_CONTEXT_JSON", "").strip()
    if ctx_raw:
        try:
            ctx = json.loads(ctx_raw)
        except json.JSONDecodeError:
            return ""
        return str(ctx.get("clicked_url") or "").strip()

    return ""


def url_to_zed_target(url: str) -> str:
    parsed = urlparse(url)
    if parsed.scheme == "file":
        if parsed.netloc not in ("", "localhost"):
            raise ValueError(f"Unsupported non-local file URL host: {parsed.netloc}")
        path = unquote(parsed.path)
    elif parsed.scheme == "zed" and parsed.netloc == "file":
        path = unquote(parsed.path)
    else:
        raise ValueError(f"Unsupported URL scheme: {url}")

    if not path:
        raise ValueError(f"Empty path in URL: {url}")

    fragment = unquote(parsed.fragment).strip()
    if fragment:
        match = FRAGMENT_LINE_RE.match(fragment)
        if match:
            line, col = match.group(1), match.group(2)
            return f"{path}:{line}:{col}" if col else f"{path}:{line}"

    return path


def main() -> int:
    url = resolve_clicked_url()
    if not url:
        print("open-file: missing HERDR_PLUGIN_CLICKED_URL", file=sys.stderr)
        return 1

    try:
        target = url_to_zed_target(url)
    except ValueError as exc:
        print(f"open-file: {exc}", file=sys.stderr)
        return 1

    zeditor = shutil.which("zeditor") or "/run/current-system/sw/bin/zeditor"
    subprocess.run([zeditor, target], check=True, stdin=subprocess.DEVNULL)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
