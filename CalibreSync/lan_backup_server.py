"""Lightweight built-in LAN WebDAV server for receiving FolioShelf iOS backups directly onto the local PC.

Supports standard WebDAV methods used by FolioShelf (OPTIONS, PROPFIND, MKCOL, GET, HEAD, PUT)
with HTTP Basic Auth and automatic rolling history snapshots (last 10 versions) on backup updates.
"""
from __future__ import annotations

import base64
import hashlib
import os
import socket
import threading
import urllib.parse
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable, Optional
from xml.sax.saxutils import escape as xml_escape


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
    """Background HTTP/WebDAV receiver writing FolioShelf backups to a local PC directory."""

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
                # Silence noisy stderr access logs; key events are logged explicitly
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

            def _resolve_target(self) -> Optional[Path]:
                parsed = urllib.parse.urlsplit(self.path)
                rel = urllib.parse.unquote(parsed.path).lstrip("/")
                # Strip optional leading /dav/ prefix so both http://ip:port/dav and http://ip:port work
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

            def _send_bytes(self, code: int, body: bytes, content_type: str = "text/plain; charset=utf-8") -> None:
                self.send_response(code)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if body:
                    self.wfile.write(body)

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

                    # Keep rolling history snapshots for FolioShelf-Backup.json whenever content changes
                    if target.name == "FolioShelf-Backup.json" and new_hash != old_hash:
                        owner._save_history_snapshot(target.parent, data)

                owner._on_log(
                    f"[本机备份] 已接收 {target.relative_to(owner.backup_dir.resolve()).as_posix()} ({len(data) / 1024:.1f} KB)"
                )
                self._send_bytes(204 if existed else 201, b"")

        srv = ThreadingHTTPServer(("0.0.0.0", int(self.port)), Handler)
        srv.daemon_threads = True
        self._server = srv
        self._thread = threading.Thread(target=srv.serve_forever, name="LANBackupWebDAV", daemon=True)
        self._thread.start()
        lan_ip = detect_lan_ip()
        self._on_log(f"[本机备份] 局域网 WebDAV 接收服务已启动: http://{lan_ip}:{self.port}/dav -> {self.backup_dir}")

    def _save_history_snapshot(self, parent_dir: Path, data: bytes) -> None:
        hist_dir = parent_dir / "_history"
        hist_dir.mkdir(parents=True, exist_ok=True)
        ts = datetime.now().strftime("%Y%m%d-%H%M%S")
        snap = hist_dir / f"FolioShelf-Backup-{ts}.json"
        snap.write_bytes(data)
        # Keep only most recent max_history snapshots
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
