"""OpenList / AList REST API client with streaming large-file upload and MD5 metadata reading."""
from __future__ import annotations

import hashlib
import json
import os
import threading
import time
import urllib.parse
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Dict, List, Optional

import requests


@dataclass
class RemoteEntry:
    name: str
    is_dir: bool
    size: int
    modified: str
    md5: str


class OpenListError(RuntimeError):
    pass


class OpenListAuthError(OpenListError):
    """Raised on 401/429 auth failure so the engine stops retrying instead of triggering rate-limit lockouts."""
    pass


class _StreamingFileReader:
    """File-like streaming reader that never buffers multi-GB files in RAM and reports live progress."""

    def __init__(
        self,
        file_path: Path,
        chunk_size: int = 1024 * 1024,
        on_progress: Optional[Callable[[int, int], None]] = None,
        cancel_check: Optional[Callable[[], bool]] = None,
    ):
        self._path = file_path
        self._total = file_path.stat().st_size
        self._chunk_size = chunk_size
        self._on_progress = on_progress
        self._cancel_check = cancel_check
        self._fp = file_path.open("rb")
        self._sent = 0

    def __len__(self) -> int:
        return self._total

    def read(self, size: int = -1) -> bytes:
        if self._cancel_check and self._cancel_check():
            raise OpenListError("Upload cancelled/paused by user")
        to_read = self._chunk_size if size is None or size < 0 else min(size, self._chunk_size)
        data = self._fp.read(to_read)
        if data:
            self._sent += len(data)
            if self._on_progress:
                self._on_progress(self._sent, self._total)
        return data

    def close(self) -> None:
        try:
            self._fp.close()
        except Exception:
            pass


class OpenListClient:
    """Thread-safe OpenList REST API client supporting streaming uploads & remote MD5 inspection."""

    HASH_SALTS = [
        "-https://github.com/alist-org/alist",
        "-https://github.com/OpenListTeam/OpenList",
    ]

    def __init__(self, base_url: str, username: str, password: str, http_proxy: str = ""):
        self.base_url = base_url.rstrip("/")
        self.username = username
        self.password = password
        self.http_proxy = http_proxy.strip()
        self._token: str = ""
        self._auth_lock = threading.Lock()
        self._dir_lock = threading.Lock()
        self._known_dirs: set[str] = set()
        self._session = requests.Session()
        self._session.trust_env = False
        if self.http_proxy:
            self._session.proxies = {"http": self.http_proxy, "https": self.http_proxy}
        else:
            self._session.proxies = {}

    def _headers(self) -> Dict[str, str]:
        return {"Authorization": self._token, "Content-Type": "application/json"}

    def login(self, force: bool = False) -> str:
        with self._auth_lock:
            if self._token and not force:
                return self._token
            # 1. Plain /api/auth/login
            last_err = "Login failed"
            last_code = 0
            try:
                r = self._session.post(
                    f"{self.base_url}/api/auth/login",
                    json={"username": self.username, "password": self.password},
                    timeout=15,
                )
                body = r.json()
                last_code = int(body.get("code") or r.status_code)
                if last_code == 200 and (body.get("data") or {}).get("token"):
                    self._token = body["data"]["token"]
                    return self._token
                last_err = str(body.get("message") or f"HTTP {r.status_code}")
                # Do NOT spam login/hash retries when OpenList already rate-limited (429)
                if last_code == 429:
                    raise OpenListAuthError(f"OpenList 登录已被临时限流 (429): {last_err}")
            except OpenListAuthError:
                raise
            except Exception as exc:
                last_err = str(exc)

            # 2. Hashed /api/auth/login/hash fallback (only if plain login was not accepted)
            for salt in self.HASH_SALTS:
                try:
                    hashed = hashlib.sha256((self.password + salt).encode("utf-8")).hexdigest()
                    r = self._session.post(
                        f"{self.base_url}/api/auth/login/hash",
                        json={"username": self.username, "password": hashed},
                        timeout=15,
                    )
                    body = r.json()
                    code = int(body.get("code") or r.status_code)
                    if code == 200 and (body.get("data") or {}).get("token"):
                        self._token = body["data"]["token"]
                        return self._token
                    if code == 429:
                        raise OpenListAuthError(f"OpenList 登录已被临时限流 (429): {body.get('message')}")
                except OpenListAuthError:
                    raise
                except Exception:
                    continue

            if last_code in (400, 401, 403):
                raise OpenListAuthError(f"OpenList 用户名或密码错误 ({last_code}): {last_err}")
            raise OpenListError(f"OpenList 登录失败: {last_err}")

    def _post_json(self, path: str, payload: dict, timeout: int = 30) -> dict:
        self.login()
        for attempt in range(3):
            r = self._session.post(
                f"{self.base_url}{path}",
                json=payload,
                headers=self._headers(),
                timeout=timeout,
            )
            body = r.json()
            code = body.get("code")
            if code == 401 and attempt == 0:
                self.login(force=True)
                continue
            return body
        raise OpenListError(f"请求 {path} 失败")

    def test_connection(self, remote_root: str) -> str:
        self.login(force=True)
        # Ensure remote_root or its parent is reachable
        parent = remote_root.rstrip("/").rsplit("/", 1)[0] or "/"
        body = self._post_json("/api/fs/list", {"path": parent, "page": 1, "per_page": 5, "refresh": False})
        if body.get("code") != 200:
            raise OpenListError(f"无法访问远端目录 {parent}: {body.get('message')}")
        return f"连接成功，已验证远端路径 {parent}"

    def mkdir(self, remote_dir: str) -> None:
        norm = "/" + remote_dir.strip("/")
        if norm == "/" or norm in self._known_dirs:
            return
        with self._dir_lock:
            if norm in self._known_dirs:
                return
            # Create ancestors progressively if needed
            body = self._post_json("/api/fs/mkdir", {"path": norm}, timeout=20)
            code = body.get("code")
            msg = str(body.get("message") or "").lower()
            if code == 200 or "exist" in msg or "already" in msg:
                self._known_dirs.add(norm)
                return
            # Try parent first then retry
            parent = norm.rsplit("/", 1)[0]
            if parent and parent != norm and parent != "/":
                self._dir_lock.release()
                try:
                    self.mkdir(parent)
                finally:
                    self._dir_lock.acquire()
                body = self._post_json("/api/fs/mkdir", {"path": norm}, timeout=20)
                code = body.get("code")
                msg = str(body.get("message") or "").lower()
                if code == 200 or "exist" in msg or "already" in msg:
                    self._known_dirs.add(norm)
                    return
            raise OpenListError(f"创建远端目录失败 {norm}: {body.get('message')}")

    def list_dir(self, remote_dir: str, refresh: bool = True) -> Optional[List[RemoteEntry]]:
        """List all entries in remote_dir. Returns None if directory does not exist."""
        norm = "/" + remote_dir.strip("/")
        entries: List[RemoteEntry] = []
        page = 1
        per_page = 500
        while True:
            body = self._post_json(
                "/api/fs/list",
                {"path": norm, "page": page, "per_page": per_page, "refresh": refresh and page == 1},
                timeout=30,
            )
            code = body.get("code")
            msg = str(body.get("message") or "").lower()
            if code != 200:
                if "not found" in msg or "no such" in msg or "exist" in msg:
                    return None
                raise OpenListError(f"列举目录失败 {norm}: {body.get('message')}")
            data = body.get("data") or {}
            content = data.get("content") or []
            for item in content:
                md5 = ""
                hi = item.get("hash_info")
                if isinstance(hi, dict):
                    md5 = str(hi.get("md5") or "").strip().lower()
                if not md5 and item.get("hashinfo"):
                    try:
                        parsed = json.loads(item["hashinfo"])
                        if isinstance(parsed, dict):
                            md5 = str(parsed.get("md5") or "").strip().lower()
                    except Exception:
                        pass
                entries.append(
                    RemoteEntry(
                        name=str(item.get("name") or ""),
                        is_dir=bool(item.get("is_dir")),
                        size=int(item.get("size") or 0),
                        modified=str(item.get("modified") or ""),
                        md5=md5,
                    )
                )
            total = int(data.get("total") or len(entries))
            if len(entries) >= total or not content:
                break
            page += 1
        self._known_dirs.add(norm)
        return entries

    def remove(self, remote_dir: str, names: List[str]) -> None:
        if not names:
            return
        norm = "/" + remote_dir.strip("/")
        # Batch in chunks of 50 to avoid overly large requests
        for i in range(0, len(names), 50):
            batch = names[i : i + 50]
            body = self._post_json("/api/fs/remove", {"dir": norm, "names": batch}, timeout=30)
            code = body.get("code")
            msg = str(body.get("message") or "").lower()
            if code != 200 and "not found" not in msg:
                raise OpenListError(f"删除远端文件失败 {norm}/{batch}: {body.get('message')}")

    def upload_file(
        self,
        local_path: Path,
        remote_path: str,
        replace_existing: bool = False,
        on_progress: Optional[Callable[[int, int], None]] = None,
        cancel_check: Optional[Callable[[], bool]] = None,
    ) -> None:
        """Stream-upload a file of any size (including >4GB) to OpenList /api/fs/put with retries."""
        norm = "/" + remote_path.strip("/")
        parent_dir, filename = norm.rsplit("/", 1)
        if not parent_dir:
            parent_dir = "/"
        self.mkdir(parent_dir)

        if replace_existing:
            try:
                self.remove(parent_dir, [filename])
            except Exception:
                pass

        encoded_path = urllib.parse.quote(norm, safe="/")
        file_size = local_path.stat().st_size

        last_err: Optional[Exception] = None
        for attempt in range(4):
            if cancel_check and cancel_check():
                raise OpenListError("Upload cancelled/paused by user")
            self.login(force=(attempt > 0))
            reader = _StreamingFileReader(
                local_path,
                chunk_size=1024 * 1024,
                on_progress=on_progress,
                cancel_check=cancel_check,
            )
            try:
                headers = {
                    "Authorization": self._token,
                    "File-Path": encoded_path,
                    "As-Task": "false",
                    "Overwrite": "true",
                    "Content-Type": "application/octet-stream",
                    "Content-Length": str(file_size),
                }
                # Large files need generous read timeout while 123pan finalizes chunk assembly
                read_timeout = max(120, min(1800, int(file_size / (256 * 1024)) + 120))
                r = self._session.put(
                    f"{self.base_url}/api/fs/put",
                    data=reader,
                    headers=headers,
                    timeout=(30, read_timeout),
                )
                body = r.json()
                code = body.get("code")
                if code == 200:
                    if on_progress:
                        on_progress(file_size, file_size)
                    return
                if code == 401 and attempt < 3:
                    self.login(force=True)
                    continue
                msg = str(body.get("message") or f"HTTP {r.status_code}")
                # If driver complains about duplicate/existing file, remove and retry
                if ("exist" in msg.lower() or "duplicate" in msg.lower()) and attempt < 3:
                    try:
                        self.remove(parent_dir, [filename])
                    except Exception:
                        pass
                    time.sleep(1.0)
                    continue
                last_err = OpenListError(f"上传失败 ({code}): {msg}")
            except OpenListError as exc:
                if "cancelled" in str(exc).lower() or "paused" in str(exc).lower():
                    raise
                last_err = exc
            except Exception as exc:
                last_err = exc
            finally:
                reader.close()

            if attempt < 3:
                time.sleep(min(15, 2 ** (attempt + 1)))

        raise OpenListError(f"上传 {norm} 重试后仍失败: {last_err}")
