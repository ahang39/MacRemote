#!/usr/bin/env python3
"""Sanitize .rdp files or rdp:// URIs for Phase 0 protocol-feature inventory.

Strips hostnames, usernames, domains, tokens, signatures, and password blobs while
preserving feature keys (RAIL, Gateway, redirection, authentication, graphics, etc.).
"""

import argparse
import re
import sys
import urllib.parse
from pathlib import Path

SENSITIVE_KEYS = {
    "full address",
    "alternate full address",
    "username",
    "domain",
    "password 51",
    "gatewayhostname",
    "gatewayaccesstoken",
    "gatewaycredentials",
    "loadbalanceinfo",
    "pcb",
    "signature",
    "signscope",
    "remoteapplicationcmdline",
    "remoteapplicationfile",
    "alternate shell",
    "shell working directory",
    "workspace id",
    "kdcproxyname",
    "rdgiskdcproxy",
}

FEATURE_KEYS = {
    "remoteapplicationmode",
    "remoteapplicationprogram",
    "gatewayusagemethod",
    "gatewaycredentialssource",
    "gatewayprofileusagemethod",
    "enablecredsspsupport",
    "authentication level",
    "use redirection server name",
    "drivestoredirect",
    "redirectclipboard",
    "redirectprinters",
    "redirectsmartcards",
    "redirectcomports",
    "audiomode",
    "audiocapturemode",
    "screen mode id",
    "desktopwidth",
    "desktopheight",
    "smart sizing",
    "dynamic resolution",
    "use multimon",
    "networkautodetect",
    "bandwidthautodetect",
    "connection type",
    "prompt for credentials",
    "negotiate security layer",
}


def sanitize_value(key: str, value: str) -> str:
    lower = key.strip().lower()
    if lower in SENSITIVE_KEYS or any(tok in lower for tok in ("password", "token", "secret", "cookie", "key", "sign")):
        return f"<REDACTED len={len(value)}>"
    if re.search(r"\b\d{1,3}(?:\.\d{1,3}){3}\b", value):
        return "<REDACTED_IP>"
    if "@" in value:
        return "<REDACTED_IDENTITY>"
    return value


def parse_rdp_file(text: str):
    entries = []
    for raw in text.splitlines():
        line = raw.strip().lstrip("\ufeff")
        if not line or line.startswith("#") or line.startswith(";"):
            continue
        parts = line.split(":", 2)
        if len(parts) == 3:
            key, typ, val = parts[0].strip(), parts[1].strip(), parts[2].strip()
            entries.append((key, typ, sanitize_value(key, val)))
        else:
            entries.append(("<UNPARSED>", "raw", f"<len={len(line)}>"))
    return entries


def parse_rdp_uri(uri: str):
    parsed = urllib.parse.urlsplit(uri.strip())
    entries = [("__scheme__", "meta", parsed.scheme)]
    body = parsed.netloc + parsed.path + (f"?{parsed.query}" if parsed.query else "")
    for token in body.split("&"):
        if not token:
            continue
        if "=" in token:
            k, v = token.split("=", 1)
            k = urllib.parse.unquote(k).strip()
            v = urllib.parse.unquote(v).strip()
            if ":" in v and v.split(":", 1)[0] in ("i", "s", "b"):
                typ, val = v.split(":", 1)
            else:
                typ, val = "raw", v
            entries.append((k, typ, sanitize_value(k, val)))
    return entries


def summarize(entries):
    by_key = {k.lower(): v for k, _, v in entries}
    rail = by_key.get("remoteapplicationmode", "0") == "1"
    gw_host = by_key.get("gatewayhostname", "")
    gw_host_nonempty = bool(gw_host) and gw_host != "<REDACTED len=0>"
    gw_method = by_key.get("gatewayusagemethod", "0")
    gateway = gw_host_nonempty or gw_method in ("1", "3")
    drives = by_key.get("drivestoredirect", "") not in ("", "0")
    return {
        "rail_required": rail,
        "gateway_present": gateway,
        "drive_redirection_requested": drives,
        "key_count": len(entries),
        "feature_flags": {k: by_key[k] for k in sorted(FEATURE_KEYS) if k in by_key},
    }


def main():
    parser = argparse.ArgumentParser(description="Sanitize .rdp file or rdp:// URI for Phase 0 analysis.")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--file", type=Path, help="Path to a .rdp file (UTF-8 or UTF-16)")
    group.add_argument("--uri", type=str, help="rdp:// (or other scheme) URI string")
    args = parser.parse_args()

    if args.file:
        raw = args.file.read_bytes()
        if raw.startswith((b"\xff\xfe", b"\xfe\xff")):
            text = raw.decode("utf-16")
        else:
            text = raw.decode("utf-8", errors="replace")
        entries = parse_rdp_file(text)
    else:
        entries = parse_rdp_uri(args.uri)

    summary = summarize(entries)
    print("=== Summary ===")
    for k, v in summary.items():
        if k != "feature_flags":
            print(f"{k}: {v}")
    print("\n=== Feature Flags ===")
    for k, v in summary["feature_flags"].items():
        print(f"{k}: {v}")
    print("\n=== Sanitized Entries ===")
    for k, typ, v in entries:
        print(f"{k}:{typ}:{v}")


if __name__ == "__main__":
    main()
