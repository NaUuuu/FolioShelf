"""Lightweight built-in LAN Backup Receiver (Unified /_folioshelf_backup/* API + WebDAV) for FolioShelf iOS.

Saves backups directly to the configured local PC directory (with rolling 10-snapshot _history/)
using the same username/password as Calibre so FolioShelf needs ZERO extra config on the iPhone.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import socket
import threading
import urllib.parse
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable, Optional
from xml.sax.saxutils import escape as xml_escape

BACKUP_FILE = "FolioShelf-Backup.json"


def detect_lan_ip() -> str:
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.168.1.1", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except Exception:
        try:
            return socket.gethostbyname(socket.gethostname())
        except Exception:
            return "127.0.0.1"


class LANBackupWebDAVServer:
    """Background HTTP receiver supporting both FolioShelf's zero-config /_folioshelf_backup/* API and WebDAV."""

    def __init__(
        self,
        backup_dir: Path,
        port: int,
        username: str,
        password: str,
        on_log: Callable[[str], None],
        max_history: int = 10,
    ):
        self.backup_dir = backup_dir
        self.port = port
        self.username = username
        self.password = password
        self._on_log = on_log
        self.max_history = max_history
        self._server: Optional[ThreadingHTTPServer] = None
        self._thread: Optional[threading.Thread] = None
        self._write_lock = threading.Lock()

    def start(self) -> None:
        self.stop()
        self.backup_dir.mkdir(parents=True, exist_ok=True)
        owner = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args) -> None:
                return

            def _check_auth(self) -> bool:
                if not owner.username and not owner.password:
                    return True
                hdr = self.headers.get("Authorization", "")
                if not hdr.startswith("Basic "):
                    self.send_response(401)
                    self.send_header("WWW-Authenticate", 'Basic realm="FolioShelfBackup"')
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return False
                try:
                    decoded = base64.b64decode(hdr[6:].strip()).decode("utf-8")
                    u, _, p = decoded.partition(":")
                    if u == owner.username and p == owner.password:
                        return True
                except Exception:
                    pass
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="FolioShelfBackup"')
                self.send_header("Content-Length", "0")
                self.end_headers()
                return False

            def _send_bytes(self, code: int, body: bytes, content_type: str = "text/plain; charset=utf-8", head_only: bool = False) -> None:
                self.send_response(code)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if not head_only and body:
                    self.wfile.write(body)

            def _send_json(self, code: int, obj: object) -> None:
                raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                self._send_bytes(code, raw, "application/json; charset=utf-8")

            # --- Unified Zero-Config /_folioshelf_backup/* API ---
            def _handle_unified_backup(self, method: str) -> None:
                if not self._check_auth():
                    return
                parsed = urllib.parse.urlsplit(self.path)
                sub = urllib.parse.unquote(parsed.path)[len("/_folioshelf_backup"):].strip("/")
                base = owner.backup_dir.resolve()
                base.mkdir(parents=True, exist_ok=True)

                if sub == "latest":
                    target = base / BACKUP_FILE
                    if method in ("GET", "HEAD"):
                        if not target.is_file():
                            self._send_json(404, {"error": "backup_not_found"})
                            return
                        data = target.read_bytes()
                        self._send_bytes(200, data, "application/json; charset=utf-8", head_only=(method == "HEAD"))
                        return
                    if method == "PUT":
                        length = int(self.headers.get("Content-Length") or "0")
                        if length <= 0 or length > 50 * 1024 * 1024:
                            self._send_json(400, {"error": "invalid_size"})
                            return
                        data = self.rfile.read(length)
                        with owner._write_lock:
                            old_hash = hashlib.md5(target.read_bytes()).hexdigest() if target.is_file() else ""
                            new_hash = hashlib.md5(data).hexdigest()
                            tmp = target.with_suffix(".json.tmp")
                            tmp.write_bytes(data)
                            os.replace(tmp, target)
                            if new_hash != old_hash:
                                owner._save_history_snapshot(base, data)
                        owner._on_log(f"[本机备份] 已同步最新手机备份 ({len(data) / 1024:.1f} KB) -> {target}")
                        self._send_json(200, {"ok": True, "size": len(data), "target": "local_pc"})
                        return

                if sub == "fonts" and method == "GET":
                    fdir = base / "CustomFonts"
                    fdir.mkdir(parents=True, exist_ok=True)
                    names = sorted(p.name for p in fdir.iterdir() if p.is_file())
                    self._send_json(200, {"fonts": names})
                    return

                if sub.startswith("fonts/"):
                    fname = Path(sub[len("fonts/"):]).name
                    if not fname or "/" in fname or "\\" in fname or fname in (".", ".."):
                        self._send_json(400, {"error": "invalid_font_name"})
                        return
                    fdir = base / "CustomFonts"
                    fdir.mkdir(parents=True, exist_ok=True)
                    target = fdir / fname
                    if method == "GET":
                        if not target.is_file():
                            self._send_json(404, {"error": "font_not_found"})
                            return
                        self._send_bytes(200, target.read_bytes(), "application/octet-stream")
                        return
                    if method == "PUT":
                        length = int(self.headers.get("Content-Length") or "0")
                        if length <= 0 or length > 80 * 1024 * 1024:
                            self._send_json(400, {"error": "invalid_font_size"})
                            return
                        data = self.rfile.read(length)
                        tmp = target.with_name(fname + ".tmp")
                        tmp.write_bytes(data)
                        os.replace(tmp, target)
                        owner._on_log(f"[本机备份] 已同步自定义字体: {fname} ({len(data) / 1024 / 1024:.2f} MB)")
                        self._send_json(200, {"ok": True, "font": fname, "size": len(data)})
                        return

                self._send_json(404, {"error": "not_found"})

            # --- Legacy WebDAV compatibility ---
            def _resolve_target(self) -> Optional[Path]:
                parsed = urllib.parse.urlsplit(self.path)
                rel = urllib.parse.unquote(parsed.path).lstrip("/")
                if rel == "dav":
                    rel = ""
                elif rel.startswith("dav/"):
                    rel = rel[4:]
                rel = rel.strip("/")

                base = owner.backup_dir.resolve()
                target = (base / rel).resolve() if rel else base
                if target != base and base not in target.parents:
                    return None
                return target

            def do_OPTIONS(self) -> None:
                if not self._check_auth():
                    return
                self.send_response(200)
                self.send_header("Allow", "OPTIONS, GET, HEAD, PUT, MKCOL, PROPFIND")
                self.send_header("DAV", "1")
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_MKCOL(self) -> None:
                if not self._check_auth():
                    return
                target = self._resolve_target()
                if target is None:
                    self._send_bytes(403, b"Forbidden")
                    return
                if target.exists():
                    self._send_bytes(405, b"Already exists")
                    return
                target.mkdir(parents=True, exist_ok=True)
                self._send_bytes(201, b"Created")

            def do_PROPFIND(self) -> None:
                if not self._check_auth():
                    return
                target = self._resolve_target()
                if target is None:
                    self._send_bytes(403, b"Forbidden")
                    return
                if not target.exists():
                    self._send_bytes(404, b"Not Found")
                    return

                depth = self.headers.get("Depth", "0").strip()
                req_path = urllib.parse.urlsplit(self.path).path.rstrip("/") or "/dav"
                items = [(req_path, target)]
                if depth != "0" and target.is_dir():
                    for child in sorted(target.iterdir(), key=lambda p: p.name):
                        if child.name.startswith(".") or child.name == "_history":
                            continue
                        href = f"{req_path}/{urllib.parse.quote(child.name)}"
                        items.append((href, child))

                parts = ['<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">']
                for href, p in items:
                    st = p.stat()
                    is_dir = p.is_dir()
                    href_str = href + ("/" if is_dir and not href.endswith("/") else "")
                    res_type = "<D:collection/>" if is_dir else ""
                    size_tag = "" if is_dir else f"<D:getcontentlength>{st.st_size}</D:getcontentlength>"
                    parts.append(
                        f"<D:response><D:href>{xml_escape(href_str)}</D:href>"
                        f"<D:propstat><D:prop><D:resourcetype>{res_type}</D:resourcetype>{size_tag}</D:prop>"
                        f"<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                    )
                parts.append("</D:multistatus>")
                xml_body = "".join(parts).encode("utf-8")
                self._send_bytes(207, xml_body, "application/xml; charset=utf-8")

            def do_HEAD(self) -> None:
                if self.path.startswith("/_folioshelf_backup"):
                    self._handle_unified_backup("HEAD")
                    return
                if not self._check_auth():
                    return
                target = self._resolve_target()
                if target is None or not target.is_file():
                    self._send_bytes(404, b"")
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(target.stat().st_size))
                self.end_headers()

            def do_GET(self) -> None:
                if self.path.startswith("/_folioshelf_backup"):
                    self._handle_unified_backup("GET")
                    return
                if not self._check_auth():
                    return
                target = self._resolve_target()
                if target is None or not target.is_file():
                    self._send_bytes(404, b"Not Found")
                    return
                data = target.read_bytes()
                ctype = "application/json" if target.suffix.lower() == ".json" else "application/octet-stream"
                self._send_bytes(200, data, ctype)

            def do_PUT(self) -> None:
                if self.path.startswith("/_folioshelf_backup"):
                    self._handle_unified_backup("PUT")
                    return
                if not self._check_auth():
                    return
                target = self._resolve_target()
                if target is None:
                    self._send_bytes(403, b"Forbidden")
                    return
                length = int(self.headers.get("Content-Length") or "0")
                if length < 0 or length > 200 * 1024 * 1024:
                    self._send_bytes(413, b"Payload Too Large")
                    return
                data = self.rfile.read(length) if length > 0 else b""
                existed = target.exists()

                with owner._write_lock:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    old_hash = hashlib.md5(target.read_bytes()).hexdigest() if existed and target.is_file() else ""
                    new_hash = hashlib.md5(data).hexdigest()
                    tmp = target.with_name(target.name + ".tmp")
                    tmp.write_bytes(data)
                    os.replace(tmp, target)
                    if target.name == BACKUP_FILE and new_hash != old_hash:
                        owner._save_history_snapshot(target.parent, data)

                owner._on_log(
                    f"[本机备份] 已接收 {target.relative_to(owner.backup_dir.resolve()).as_posix()} ({len(data) / 1024:.1f} KB)"
                )
                self._send_bytes(204 if existed else 201, b"")

        srv = ThreadingHTTPServer(("0.0.0.0", int(self.port)), Handler)
        srv.daemon_threads = True
        self._server = srv
        self._thread = threading.Thread(target=srv.serve_forever, name="LANBackupReceiver", daemon=True)
        self._thread.start()
        lan_ip = detect_lan_ip()
        self._on_log(f"[本机备份] 自动备份接收服务已启动: http://{lan_ip}:{self.port} -> {self.backup_dir}")

    def _save_history_snapshot(self, parent_dir: Path, data: bytes) -> None:
        hist_dir = parent_dir / "_history"
        hist_dir.mkdir(parents=True, exist_ok=True)
        ts = datetime.now().strftime("%Y%m%d-%H%M%S")
        snap = hist_dir / f"FolioShelf-Backup-{ts}.json"
        snap.write_bytes(data)
        snaps = sorted(hist_dir.glob("FolioShelf-Backup-*.json"), key=lambda p: p.stat().st_mtime, reverse=True)
        for old in snaps[self.max_history :]:
            try:
                old.unlink()
            except OSError:
                pass

    def stop(self) -> None:
        if self._server:
            try:
                self._server.shutdown()
                self._server.server_close()
            except Exception:
                pass
            self._server = None
        if self._thread:
            self._thread.join(timeout=2)
            self._thread = None
