#!/usr/bin/env python3
"""Local web UI server for configuring and building ImmortalWrt images via build.sh."""

from __future__ import annotations

import argparse
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
from pathlib import Path
import re
import signal
import subprocess
import threading
import time
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

WEB_DIR = Path(__file__).resolve().parent
ROOT_DIR = WEB_DIR.parent
TARGETS_DIR = ROOT_DIR / "targets"
MODULES_DIR = ROOT_DIR / "modules"
OUTPUT_DIR = ROOT_DIR / "output"
VERSION_ENV = ROOT_DIR / "version.env"
BUILD_SCRIPT = ROOT_DIR / "build.sh"

MAX_LOG_LINES = 20000
SAFE_HOSTNAME_RE = re.compile(r"^[A-Za-z0-9._-]{0,63}$")
SAFE_IP_RE = re.compile(r"^[0-9.]{0,15}$")
SAFE_DIGITS_RE = re.compile(r"^[0-9]{0,5}$")
SAFE_MIRROR_RE = re.compile(r"^(https?://[^\s'\"`$;|&<>]+)?$")


def parse_env_file(path: Path) -> dict[str, str]:
    """Parse simple KEY="VALUE" assignments from a shell .env file."""
    data: dict[str, str] = {}
    if not path.is_file():
        return data
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", key):
            continue
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        data[key] = val
    return data


def read_packages(path: Path) -> list[str]:
    if not path.is_file():
        return []
    pkgs: list[str] = []
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if line:
            pkgs.append(line)
    return pkgs


def extract_first_comment(paths: list[Path]) -> str:
    for p in paths:
        if not p.is_file():
            continue
        for raw_line in p.read_text(encoding="utf-8").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#!"):
                continue
            if line.startswith("#"):
                return line.lstrip("#").strip()
            break
    return ""


def list_modules_info() -> list[dict[str, Any]]:
    modules: list[dict[str, Any]] = []
    if not MODULES_DIR.is_dir():
        return modules
    for mod_dir in sorted(MODULES_DIR.iterdir()):
        if not mod_dir.is_dir():
            continue
        pkg_file = mod_dir / "packages.txt"
        uci_file = mod_dir / "uci-defaults.sh"
        files_dir = mod_dir / "files"
        has_files = files_dir.is_dir() and any(
            p.is_file() and p.name != ".gitkeep" for p in files_dir.rglob("*")
        )
        modules.append(
            {
                "name": mod_dir.name,
                "description": extract_first_comment([pkg_file, uci_file]),
                "packages": read_packages(pkg_file),
                "has_uci_defaults": uci_file.is_file(),
                "has_files": has_files,
            }
        )
    return modules


def resolve_target_modules(version_cfg: dict[str, str], target_cfg: dict[str, str]) -> list[str]:
    if target_cfg.get("MODULES"):
        raw = target_cfg["MODULES"].split()
    else:
        raw = (
            version_cfg.get("DEFAULT_MODULES", "").split()
            + target_cfg.get("EXTRA_MODULES", "").split()
        )
    seen: set[str] = set()
    result: list[str] = []
    for mod in raw:
        if mod not in seen:
            seen.add(mod)
            result.append(mod)
    return result


def list_targets_info(version_cfg: dict[str, str]) -> list[dict[str, Any]]:
    targets: list[dict[str, Any]] = []
    if not TARGETS_DIR.is_dir():
        return targets
    for env_file in sorted(TARGETS_DIR.glob("*.env")):
        cfg = parse_env_file(env_file)
        targets.append(
            {
                "name": env_file.stem,
                "description": extract_first_comment([env_file]),
                "target_tag": cfg.get("TARGET_TAG", ""),
                "profile": cfg.get("PROFILE", ""),
                "hostname": cfg.get("HOSTNAME", ""),
                "lan_ip": cfg.get("LAN_IP", ""),
                "rootfs_partsize": cfg.get("ROOTFS_PARTSIZE", ""),
                "resolved_modules": resolve_target_modules(version_cfg, cfg),
                "extra_packages": cfg.get("EXTRA_PACKAGES", ""),
            }
        )
    return targets


def list_target_outputs(target: str) -> list[dict[str, Any]]:
    out_dir = OUTPUT_DIR / target
    if not out_dir.is_dir():
        return []
    items: list[dict[str, Any]] = []
    for p in sorted(out_dir.iterdir()):
        if not p.is_file():
            continue
        st = p.stat()
        items.append(
            {
                "name": p.name,
                "size": st.st_size,
                "mtime": int(st.st_mtime),
            }
        )
    return items


def validate_build_params(payload: dict[str, Any]) -> tuple[list[str], str, list[str]]:
    """Validate payload and build argv for build.sh. Raises ValueError on invalid input."""
    target = str(payload.get("target", "")).strip()
    valid_targets = {p.stem for p in TARGETS_DIR.glob("*.env")}
    if target not in valid_targets:
        raise ValueError(f"Unknown target: {target!r}")

    raw_modules = payload.get("modules", [])
    if not isinstance(raw_modules, list):
        raise ValueError("modules must be a list")
    valid_modules = {p.name for p in MODULES_DIR.iterdir() if p.is_dir()}
    modules: list[str] = []
    for m in raw_modules:
        name = str(m).strip()
        if name not in valid_modules:
            raise ValueError(f"Unknown module: {name!r}")
        if name not in modules:
            modules.append(name)

    hostname = str(payload.get("hostname", "")).strip()
    if not SAFE_HOSTNAME_RE.match(hostname):
        raise ValueError("Invalid hostname (allowed: letters, digits, ., _, -)")

    lan_ip = str(payload.get("lan_ip", "")).strip()
    if not SAFE_IP_RE.match(lan_ip):
        raise ValueError("Invalid LAN IP format")

    rootfs_partsize = str(payload.get("rootfs_partsize", "")).strip()
    if not SAFE_DIGITS_RE.match(rootfs_partsize):
        raise ValueError("ROOTFS_PARTSIZE must be a positive integer (MB)")

    mirror = str(payload.get("mirror", "")).strip()
    if not SAFE_MIRROR_RE.match(mirror):
        raise ValueError("Invalid mirror URL (must start with http:// or https://)")

    cmd = [str(BUILD_SCRIPT), "--override-modules", " ".join(modules)]
    if payload.get("pull"):
        cmd.append("--pull")
    if hostname:
        cmd.extend(["--hostname", hostname])
    if lan_ip:
        cmd.extend(["--lan-ip", lan_ip])
    if rootfs_partsize:
        cmd.extend(["--rootfs-partsize", rootfs_partsize])
    if mirror:
        cmd.extend(["--mirror", mirror])
    cmd.append(target)
    return cmd, target, modules


def save_target_config(target: str, payload: dict[str, Any]) -> None:
    """Persist MODULES / HOSTNAME / LAN_IP back into targets/<target>.env."""
    _, valid_target, modules = validate_build_params({**payload, "target": target})
    env_path = TARGETS_DIR / f"{valid_target}.env"
    lines = env_path.read_text(encoding="utf-8").splitlines()

    updates = {
        "HOSTNAME": str(payload.get("hostname", "")).strip(),
        "LAN_IP": str(payload.get("lan_ip", "")).strip(),
        "MODULES": " ".join(modules),
    }

    updated_keys: set[str] = set()
    new_lines: list[str] = []
    for line in lines:
        m = re.match(r"^\s*#?\s*([A-Za-z_][A-Za-z0-9_]*)\s*=", line)
        if m and m.group(1) in updates:
            key = m.group(1)
            if key in updated_keys:
                continue
            val = updates[key]
            if key == "LAN_IP" and not val:
                new_lines.append('# LAN_IP=""')
            else:
                new_lines.append(f'{key}="{val}"')
            updated_keys.add(key)
        else:
            new_lines.append(line)

    for key, val in updates.items():
        if key not in updated_keys:
            if key == "LAN_IP" and not val:
                continue
            new_lines.append(f'{key}="{val}"')

    env_path.write_text("\n".join(new_lines) + "\n", encoding="utf-8")


class BuildManager:
    """Manages a single active background build process with streaming log buffer."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._proc: subprocess.Popen[str] | None = None
        self._job_id = 0
        self._status = "idle"
        self._target = ""
        self._modules: list[str] = []
        self._exit_code: int | None = None
        self._started_at: float | None = None
        self._finished_at: float | None = None
        self._logs: list[str] = []
        self._cancelled = False

    def start(self, cmd: list[str], target: str, modules: list[str]) -> int:
        with self._lock:
            if self._status == "running":
                raise RuntimeError("A build is already running")
            self._job_id += 1
            job_id = self._job_id
            self._status = "running"
            self._target = target
            self._modules = modules
            self._exit_code = None
            self._started_at = time.time()
            self._finished_at = None
            self._logs = [f"$ {' '.join(cmd)}\n"]
            self._cancelled = False
            self._proc = subprocess.Popen(
                cmd,
                cwd=str(ROOT_DIR),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
                start_new_session=True,
            )

        t = threading.Thread(target=self._reader_loop, args=(job_id, self._proc), daemon=True)
        t.start()
        return job_id

    def _reader_loop(self, job_id: int, proc: subprocess.Popen[str]) -> None:
        assert proc.stdout is not None
        try:
            for line in proc.stdout:
                with self._lock:
                    if job_id != self._job_id:
                        return
                    if len(self._logs) < MAX_LOG_LINES:
                        self._logs.append(line)
        finally:
            code = proc.wait()
            with self._lock:
                if job_id == self._job_id:
                    self._exit_code = code
                    self._finished_at = time.time()
                    if self._cancelled:
                        self._status = "cancelled"
                    elif code == 0:
                        self._status = "succeeded"
                    else:
                        self._status = "failed"
                    self._proc = None

    def cancel(self) -> bool:
        with self._lock:
            proc = self._proc
            if proc is None or self._status != "running":
                return False
            self._cancelled = True
            self._logs.append("\n[web] Cancelling build...\n")

        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
        except ProcessLookupError:
            return True

        def _force_kill() -> None:
            time.sleep(3)
            if proc.poll() is None:
                try:
                    os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
                except ProcessLookupError:
                    pass

        threading.Thread(target=_force_kill, daemon=True).start()
        return True

    def get_status(self, offset: int = 0) -> dict[str, Any]:
        with self._lock:
            safe_offset = max(0, min(offset, len(self._logs)))
            chunk = "".join(self._logs[safe_offset:])
            target = self._target
            status = self._status
            return {
                "job_id": self._job_id,
                "status": status,
                "target": target,
                "modules": list(self._modules),
                "exit_code": self._exit_code,
                "started_at": self._started_at,
                "finished_at": self._finished_at,
                "next_offset": len(self._logs),
                "logs": chunk,
                "outputs": list_target_outputs(target) if target else [],
            }


BUILD_MANAGER = BuildManager()


class RequestHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: Any) -> None:
        # Keep server stdout concise
        print(f"[web] {self.address_string()} - {fmt % args}")

    def _send_json(self, data: Any, status: int = HTTPStatus.OK) -> None:
        body = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _read_json_body(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length", "0"))
        if length > 1024 * 1024:
            raise ValueError("Request body too large")
        raw = self.rfile.read(length) if length > 0 else b"{}"
        parsed = json.loads(raw.decode("utf-8"))
        if not isinstance(parsed, dict):
            raise ValueError("JSON body must be an object")
        return parsed

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path

        if path in ("/", "/index.html"):
            html = (WEB_DIR / "index.html").read_bytes()
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(html)))
            self.end_headers()
            self.wfile.write(html)
            return

        if path == "/api/config":
            version_cfg = parse_env_file(VERSION_ENV)
            self._send_json(
                {
                    "version": {
                        "immortalwrt_version": version_cfg.get("IMMORTALWRT_VERSION", ""),
                        "extra_image_name": version_cfg.get("EXTRA_IMAGE_NAME", ""),
                        "default_modules": version_cfg.get("DEFAULT_MODULES", "").split(),
                        "mirror": version_cfg.get("IMMORTALWRT_MIRROR", ""),
                        "rootfs_partsize": version_cfg.get("ROOTFS_PARTSIZE", ""),
                        "timezone": version_cfg.get("TIMEZONE", ""),
                        "zonename": version_cfg.get("ZONENAME", ""),
                    },
                    "targets": list_targets_info(version_cfg),
                    "modules": list_modules_info(),
                }
            )
            return

        if path == "/api/build/status":
            qs = parse_qs(parsed.query)
            try:
                offset = int(qs.get("offset", ["0"])[0])
            except ValueError:
                offset = 0
            self._send_json(BUILD_MANAGER.get_status(offset))
            return

        if path.startswith("/api/outputs/"):
            target = unquote(path.removeprefix("/api/outputs/")).strip("/")
            valid_targets = {p.stem for p in TARGETS_DIR.glob("*.env")}
            if target not in valid_targets:
                self._send_json({"error": "Unknown target"}, HTTPStatus.NOT_FOUND)
                return
            self._send_json({"target": target, "outputs": list_target_outputs(target)})
            return

        if path.startswith("/api/download/"):
            rel = unquote(path.removeprefix("/api/download/"))
            parts = rel.split("/", 1)
            if len(parts) != 2:
                self._send_json({"error": "Invalid download path"}, HTTPStatus.BAD_REQUEST)
                return
            target, filename = parts
            valid_targets = {p.stem for p in TARGETS_DIR.glob("*.env")}
            if target not in valid_targets or "/" in filename or "\\" in filename or filename in ("", ".", ".."):
                self._send_json({"error": "Invalid target or filename"}, HTTPStatus.BAD_REQUEST)
                return
            target_dir = (OUTPUT_DIR / target).resolve()
            file_path = (target_dir / filename).resolve()
            if target_dir not in file_path.parents or not file_path.is_file():
                self._send_json({"error": "File not found"}, HTTPStatus.NOT_FOUND)
                return
            mime, _ = mimetypes.guess_type(str(file_path))
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", mime or "application/octet-stream")
            self.send_header("Content-Disposition", f'attachment; filename="{file_path.name}"')
            self.send_header("Content-Length", str(file_path.stat().st_size))
            self.end_headers()
            with file_path.open("rb") as fh:
                while True:
                    chunk = fh.read(64 * 1024)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
            return

        self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)

    def do_POST(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/api/inspect":
            try:
                payload = self._read_json_body()
                cmd, _, _ = validate_build_params(payload)
                cmd.insert(1, "--inspect")
                res = subprocess.run(
                    cmd,
                    cwd=str(ROOT_DIR),
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self._send_json(
                    {
                        "ok": res.returncode == 0,
                        "exit_code": res.returncode,
                        "output": res.stdout + res.stderr,
                    },
                    HTTPStatus.OK if res.returncode == 0 else HTTPStatus.BAD_REQUEST,
                )
            except (ValueError, json.JSONDecodeError) as exc:
                self._send_json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/build":
            try:
                payload = self._read_json_body()
                cmd, target, modules = validate_build_params(payload)
                job_id = BUILD_MANAGER.start(cmd, target, modules)
                self._send_json({"job_id": job_id, "status": "running"}, HTTPStatus.ACCEPTED)
            except (ValueError, json.JSONDecodeError) as exc:
                self._send_json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)
            except RuntimeError as exc:
                self._send_json({"error": str(exc)}, HTTPStatus.CONFLICT)
            return

        if path == "/api/build/cancel":
            cancelled = BUILD_MANAGER.cancel()
            self._send_json({"cancelled": cancelled})
            return

        if path.startswith("/api/targets/") and path.endswith("/save"):
            target = unquote(path.removeprefix("/api/targets/").removesuffix("/save")).strip("/")
            try:
                payload = self._read_json_body()
                save_target_config(target, payload)
                self._send_json({"saved": True, "target": target})
            except (ValueError, json.JSONDecodeError) as exc:
                self._send_json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)


def main() -> None:
    parser = argparse.ArgumentParser(description="aimerwrt local web UI server")
    parser.add_argument("--host", default="127.0.0.1", help="Bind address (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=8787, help="Port number (default: 8787)")
    args = parser.parse_args()

    server = ThreadingHTTPServer((args.host, args.port), RequestHandler)
    print(f"aimerwrt Web UI listening on http://{args.host}:{args.port}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down server...")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
