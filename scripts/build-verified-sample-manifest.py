#!/usr/bin/env python3
"""Build a source-only manifest from a reviewed inventory and local sample bytes."""

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
from urllib.parse import quote, urlsplit


MAX_SAMPLE_BYTES = 32 * 1024 * 1024
CODECS = {".wav": "wav", ".mp3": "mp3"}


def origin_base(value):
    url = urlsplit(value)
    if (
        url.scheme != "https"
        or not url.hostname
        or url.username is not None
        or url.password is not None
        or url.query
        or url.fragment
        or any(character.isspace() for character in value)
    ):
        raise ValueError("sample origin must be a public HTTPS base URL")
    return value.rstrip("/"), url.hostname


def required_text(record, key):
    value = record[key]
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"{key} must be nonempty text")
    return value


def build_manifest(inventory, sample_root, primary, mirror):
    first_base, first_host = origin_base(primary)
    second_base, second_host = origin_base(mirror)
    if first_host == second_host:
        raise ValueError("primary and mirror must use separate hosts")
    if not isinstance(inventory, list) or not inventory:
        raise ValueError("inventory must be a nonempty list of reviewed records")
    root = sample_root.resolve(strict=True)
    samples = {}
    for record in inventory:
        sample_id = required_text(record, "id")
        if sample_id in samples:
            raise ValueError(f"duplicate sample ID: {sample_id}")
        provenance = required_text(record, "provenance")
        redistribution_basis = required_text(record, "redistribution_basis")
        relative = required_text(record, "path")
        path = PurePosixPath(relative)
        if path.is_absolute() or ".." in path.parts or path.as_posix() != relative or "\\" in relative:
            raise ValueError(f"sample path must be canonical and relative: {sample_id}")
        asset = (root / relative).resolve(strict=True)
        if not asset.is_relative_to(root) or not asset.is_file():
            raise ValueError(f"sample must be a file inside the sample directory: {sample_id}")
        codec = CODECS.get(path.suffix.lower())
        if codec is None:
            raise ValueError(f"sample must be WAV or MP3: {sample_id}")
        with asset.open("rb") as source:
            data = source.read(MAX_SAMPLE_BYTES + 1)
        if not 1 <= len(data) <= MAX_SAMPLE_BYTES:
            raise ValueError(f"sample must be between 1 byte and 32 MiB: {sample_id}")
        encoded_path = quote(relative, safe="/")
        samples[sample_id] = {
            "path": relative,
            "provenance": provenance,
            "redistribution_basis": redistribution_basis,
            "audio": {
                "type": "verified-sample",
                "codec": codec,
                "bytes": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
                "origins": [f"{first_base}/{encoded_path}", f"{second_base}/{encoded_path}"],
            },
        }
    return {"schema": "relay.verified-sample-manifest.v1", "samples": samples}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inventory", type=Path, help="reviewed JSON inventory")
    parser.add_argument("sample_root", type=Path, help="directory of approved local assets")
    parser.add_argument("primary", help="public HTTPS Bunny base URL")
    parser.add_argument("mirror", help="public HTTPS GitLab Pages base URL")
    args = parser.parse_args()
    try:
        result = build_manifest(
            json.loads(args.inventory.read_text(encoding="utf-8")),
            args.sample_root,
            args.primary,
            args.mirror,
        )
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.exit(1, f"sample manifest: {error}\n")
    print(json.dumps(result, indent=2, sort_keys=True, ensure_ascii=False))


if __name__ == "__main__":
    main()
