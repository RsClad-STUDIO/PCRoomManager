#!/usr/bin/env python3
"""Local mock for the GitHub Releases API and release assets."""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
import time
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlparse

DATA_DIR = Path(os.environ.get("MOCK_DATA_DIR", "/data"))
VERSION = os.environ.get("MOCK_VERSION") or "0.0.1"
SCENARIO = (os.environ.get("MOCK_SCENARIO") or "normal").strip().lower()
HOST = "0.0.0.0"
PORT = int(os.environ.get("MOCK_PORT") or "8080")
API_PATH = "/api/repos/RsClad-STUDIO/PCRoomManager/releases"
LEGACY_API_PATH = API_PATH + "/latest"
ZIP_PATTERN = re.compile(r"^PCRoomManager-v(?P<version>\d+\.\d+\.\d+)-portable\.zip$")


def release_paths(version: str):
    zip_name = f"PCRoomManager-v{version}-portable.zip"
    return zip_name, DATA_DIR / zip_name, DATA_DIR / f"{zip_name}.sha256"


def configured_versions():
    configured = os.environ.get("MOCK_RELEASE_VERSIONS", "").strip()
    if not configured:
        return [VERSION]
    versions = []
    for item in configured.split(","):
        version = item.strip()
        if not re.fullmatch(r"\d+\.\d+\.\d+", version):
            raise ValueError(f"Invalid MOCK_RELEASE_VERSIONS entry: {version!r}")
        if version not in versions:
            versions.append(version)
    return versions


def release_metadata(version: str):
    zip_name, zip_path, hash_path = release_paths(version)
    if not zip_path.is_file() or not hash_path.is_file():
        return None
    try:
        with zipfile.ZipFile(zip_path, "r") as archive:
            manifest = json.loads(archive.read("release-manifest.json").decode("utf-8-sig"))
    except (OSError, KeyError, zipfile.BadZipFile, json.JSONDecodeError) as exc:
        raise ValueError(f"Invalid release package {zip_name}: {exc}") from exc

    if manifest.get("version") != version:
        raise ValueError(f"Release manifest version mismatch: {zip_name}")
    channel = manifest.get("channel")
    if channel not in ("beta", "stable"):
        raise ValueError(f"Release channel is invalid: {zip_name}")

    tag = f"v{version}"
    assets = [
        {
            "name": zip_name,
            "browser_download_url": f"http://127.0.0.1:{PORT}/assets/{zip_name}",
        },
        {
            "name": f"{zip_name}.sha256",
            "browser_download_url": f"http://127.0.0.1:{PORT}/assets/{zip_name}.sha256",
        },
    ]
    if SCENARIO == "missing-assets":
        assets = []
    if SCENARIO == "invalid-tag":
        tag = "latest"
    return {
        "url": f"http://127.0.0.1:{PORT}{API_PATH}?per_page=20",
        "html_url": "https://github.com/RsClad-STUDIO/PCRoomManager/releases",
        "tag_name": tag,
        "name": f"PCRoomManager {tag}",
        "body": "Local mock release. This is test data, not a published GitHub Release.",
        "draft": False,
        "prerelease": channel == "beta",
        "assets": assets,
    }


def release_list():
    if SCENARIO == "no-update":
        return [{
            "tag_name": "v0.0.0",
            "name": "PCRoomManager v0.0.0",
            "body": "No-update test fixture.",
            "draft": False,
            "prerelease": False,
            "assets": [],
        }]

    releases = []
    for version in configured_versions():
        release = release_metadata(version)
        if release is not None:
            releases.append(release)

    def version_key(release):
        match = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)", release["tag_name"])
        if not match:
            return (0, 0, 0)
        return tuple(int(part) for part in match.groups())

    releases.sort(key=version_key, reverse=True)
    return releases[:20]


def rewrite_zip(source, mode):
    output_stream = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(source), "r") as original, zipfile.ZipFile(
        output_stream, "w", compression=zipfile.ZIP_DEFLATED
    ) as changed:
        for name in original.namelist():
            if mode == "missing-manifest" and name == "release-manifest.json":
                continue
            if mode == "missing-app" and name == "プログラム/PCRoomManager.ps1":
                continue
            if mode == "duplicate-entry" and name == "プログラム/Update-Application.ps1":
                continue
            payload = original.read(name)
            target_name = "../PCRoomManager.ps1" if mode == "zip-traversal" and name == "プログラム/PCRoomManager.ps1" else name
            if mode == "oversized-app" and name == "プログラム/PCRoomManager.ps1":
                payload = b"X" * (8 * 1024 * 1024 + 1)
            if name == "release-manifest.sig" and mode == "signature-mismatch":
                payload = (b"A" if not payload.startswith(b"A") else b"B") + payload[1:]
            if name == "release-manifest.json" and mode in ("manifest-version-mismatch", "manifest-hash-mismatch"):
                manifest = json.loads(payload.decode("utf-8-sig"))
                if mode == "manifest-version-mismatch":
                    manifest["version"] = "9.9.9"
                else:
                    next(item for item in manifest["files"] if item["path"] == "プログラム/PCRoomManager.ps1")["sha256"] = "0" * 64
                payload = json.dumps(manifest, ensure_ascii=False, indent=2).encode("utf-8")
            changed.writestr(target_name, payload)
        if mode == "duplicate-entry":
            changed.writestr("プログラム/PCRoomManager.ps1", original.read("プログラム/PCRoomManager.ps1"))
        elif mode == "extra-entry":
            changed.writestr("unexpected.txt", b"unexpected")
    return output_stream.getvalue()


def package_bytes(zip_name: str):
    if not ZIP_PATTERN.fullmatch(zip_name):
        raise ValueError("Invalid asset filename")
    version = ZIP_PATTERN.fullmatch(zip_name).group("version")
    _, zip_path, hash_path = release_paths(version)
    if not zip_path.is_file() or not hash_path.is_file():
        raise FileNotFoundError(f"Release ZIP or checksum not found in {DATA_DIR}: {zip_name}")
    zip_data = zip_path.read_bytes()

    mutations = (
        "missing-manifest", "missing-app",
        "manifest-version-mismatch", "manifest-hash-mismatch", "signature-mismatch",
        "zip-traversal", "duplicate-entry", "extra-entry", "oversized-app"
    )
    if SCENARIO == "bad-zip":
        zip_data = b"This is intentionally not a ZIP archive."
    elif SCENARIO in mutations:
        zip_data = rewrite_zip(zip_data, SCENARIO)

    if SCENARIO == "bad-hash":
        hash_data = f"{'0' * 64}  {zip_name}\n".encode("ascii")
    elif SCENARIO == "bad-zip" or SCENARIO in mutations:
        digest = hashlib.sha256(zip_data).hexdigest()
        hash_data = f"{digest}  {zip_name}\n".encode("ascii")
    else:
        hash_data = hash_path.read_bytes()
    return zip_data, hash_data


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        print(f"[mock-release] {self.address_string()} {fmt % args}", flush=True)

    def send_bytes(self, status, payload, content_type="application/octet-stream", truncate=False):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.send_header("Content-Length", str(len(payload) + 128 if truncate else len(payload)))
        self.end_headers()
        try:
            if truncate:
                self.wfile.write(payload[:max(1, len(payload) // 2)])
                self.wfile.flush()
                self.close_connection = True
            else:
                self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def send_json(self, status, value):
        self.send_bytes(status, json.dumps(value, ensure_ascii=False).encode("utf-8"),
                        "application/vnd.github+json; charset=utf-8")

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path
        if path == "/healthz":
            self.send_json(200, {
                "status": "ok",
                "scenario": SCENARIO,
                "version": VERSION,
                "release_versions": configured_versions(),
            })
        elif path == API_PATH and parsed.query == "per_page=20":
            self.handle_release_api()
        elif path == LEGACY_API_PATH:
            self.handle_legacy_release_api()
        elif path.startswith("/assets/"):
            self.handle_asset(unquote(path[len("/assets/"):]))
        else:
            self.send_json(404, {"message": "Not found", "path": path})

    def handle_release_api(self):
        if SCENARIO == "api-delay":
            time.sleep(float(os.environ.get("MOCK_API_DELAY_SECONDS") or "10"))
        if SCENARIO == "api-redirect":
            self.send_response(302)
            self.send_header("Location", "https://evil.invalid/release")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if SCENARIO == "api-404":
            self.send_json(404, {"message": "Not Found"})
            return
        if SCENARIO == "api-500":
            self.send_json(500, {"message": "Mock server error"})
            return
        if SCENARIO == "invalid-json":
            self.send_bytes(200, b'{"tag_name":', "application/json")
            return
        try:
            self.send_json(200, release_list())
        except (OSError, ValueError, zipfile.BadZipFile, json.JSONDecodeError) as exc:
            self.send_json(500, {"message": str(exc)})

    def handle_legacy_release_api(self):
        if SCENARIO == "no-update":
            self.send_json(200, release_list()[0])
            return
        if SCENARIO in ("api-delay", "api-redirect", "api-404", "api-500", "invalid-json"):
            self.handle_release_api()
            return
        try:
            releases = release_list()
            if not releases:
                self.send_json(200, {})
                return
            self.send_json(200, releases[0])
        except (OSError, ValueError, zipfile.BadZipFile, json.JSONDecodeError) as exc:
            self.send_json(500, {"message": str(exc)})

    def handle_asset(self, filename):
        if not filename or Path(filename).name != filename:
            self.send_json(400, {"message": "Invalid asset path"})
            return
        if SCENARIO == "asset-delay":
            time.sleep(float(os.environ.get("MOCK_ASSET_DELAY_SECONDS") or "35"))
        if SCENARIO == "asset-redirect":
            self.send_response(302)
            self.send_header("Location", "https://evil.invalid/payload")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if SCENARIO == "asset-oversize":
            self.send_response(200)
            self.send_header("Content-Length", str(64 * 1024 * 1024 + 1))
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            return
        if SCENARIO == "asset-404":
            self.send_json(404, {"message": "Asset not found"})
            return
        if SCENARIO == "asset-500":
            self.send_json(500, {"message": "Mock asset server error"})
            return
        is_checksum = filename.endswith(".zip.sha256")
        zip_name = filename[:-7] if is_checksum else filename
        try:
            zip_data, hash_data = package_bytes(zip_name)
        except (OSError, ValueError, zipfile.BadZipFile, json.JSONDecodeError) as exc:
            self.send_json(500, {"message": str(exc)})
            return
        if is_checksum:
            payload, content_type = hash_data, "text/plain; charset=utf-8"
        elif filename == zip_name:
            payload, content_type = zip_data, "application/zip"
        else:
            self.send_json(404, {"message": "Unknown asset"})
            return
        self.send_bytes(
            200,
            payload,
            content_type,
            truncate=(SCENARIO == "asset-truncate" or (SCENARIO == "zip-truncate" and not is_checksum)),
        )


if __name__ == "__main__":
    print(
        f"Mock release server on {HOST}:{PORT}; version={VERSION}; "
        f"scenario={SCENARIO}; releases={configured_versions()}; data={DATA_DIR}",
        flush=True,
    )
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
