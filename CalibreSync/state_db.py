"""Local SQLite state database and lock-safe Calibre metadata.db hot-snapshot utilities."""
from __future__ import annotations

import hashlib
import os
import sqlite3
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Dict, Optional


@dataclass
class TrackedFile:
    rel_path: str
    local_size: int
    local_mtime_ns: int
    local_md5: str
    remote_md5: str
    synced_at: float


def compute_file_md5(
    path: Path,
    chunk_size: int = 2 * 1024 * 1024,
    cancel_check: Optional[Callable[[], bool]] = None,
) -> str:
    h = hashlib.md5()
    with path.open("rb") as fp:
        while True:
            if cancel_check and cancel_check():
                raise RuntimeError("Cancelled")
            chunk = fp.read(chunk_size)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest().lower()


def snapshot_sqlite_db(source_db: Path, dest_snapshot: Path) -> Path:
    """Create a 100%-consistent, lock-safe hot backup of Calibre's live metadata.db."""
    dest_snapshot.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest_snapshot.with_suffix(".db.tmp")
    if tmp.exists():
        tmp.unlink()

    # Open source in read-only URI mode so we never block or mutate Calibre desktop
    src_uri = f"file:{source_db.as_posix()}?mode=ro"
    src_conn = sqlite3.connect(src_uri, uri=True, timeout=30.0)
    dst_conn = sqlite3.connect(str(tmp), timeout=30.0)
    try:
        src_conn.backup(dst_conn, pages=256, sleep=0.01)
        dst_conn.commit()
    finally:
        dst_conn.close()
        src_conn.close()

    os.replace(tmp, dest_snapshot)
    return dest_snapshot


class SyncStateDB:
    """Persistent SQLite state store tracking exact local/remote MD5 hashes."""

    def __init__(self, db_path: Path):
        self.db_path = db_path
        self._lock = threading.Lock()
        self._conn = sqlite3.connect(str(db_path), check_same_thread=False)
        self._conn.execute("PRAGMA journal_mode=WAL")
        self._conn.execute("PRAGMA synchronous=NORMAL")
        self._init_schema()

    def _init_schema(self) -> None:
        with self._lock:
            self._conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS files (
                    rel_path TEXT PRIMARY KEY,
                    local_size INTEGER NOT NULL,
                    local_mtime_ns INTEGER NOT NULL,
                    local_md5 TEXT NOT NULL,
                    remote_md5 TEXT NOT NULL,
                    synced_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS meta (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
                """
            )
            self._conn.commit()

    def close(self) -> None:
        with self._lock:
            try:
                self._conn.close()
            except Exception:
                pass

    def get_all_files(self) -> Dict[str, TrackedFile]:
        with self._lock:
            cur = self._conn.execute(
                "SELECT rel_path, local_size, local_mtime_ns, local_md5, remote_md5, synced_at FROM files"
            )
            out: Dict[str, TrackedFile] = {}
            for row in cur.fetchall():
                out[row[0]] = TrackedFile(*row)
            return out

    def get_file(self, rel_path: str) -> Optional[TrackedFile]:
        with self._lock:
            cur = self._conn.execute(
                "SELECT rel_path, local_size, local_mtime_ns, local_md5, remote_md5, synced_at FROM files WHERE rel_path = ?",
                (rel_path,),
            )
            row = cur.fetchone()
            return TrackedFile(*row) if row else None

    def upsert_file(
        self,
        rel_path: str,
        local_size: int,
        local_mtime_ns: int,
        local_md5: str,
        remote_md5: str,
    ) -> None:
        with self._lock:
            self._conn.execute(
                """
                INSERT INTO files (rel_path, local_size, local_mtime_ns, local_md5, remote_md5, synced_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(rel_path) DO UPDATE SET
                    local_size=excluded.local_size,
                    local_mtime_ns=excluded.local_mtime_ns,
                    local_md5=excluded.local_md5,
                    remote_md5=excluded.remote_md5,
                    synced_at=excluded.synced_at
                """,
                (rel_path, local_size, local_mtime_ns, local_md5, remote_md5, time.time()),
            )
            self._conn.commit()

    def delete_file(self, rel_path: str) -> None:
        with self._lock:
            self._conn.execute("DELETE FROM files WHERE rel_path = ?", (rel_path,))
            self._conn.commit()

    def count_files(self) -> int:
        with self._lock:
            row = self._conn.execute("SELECT COUNT(*) FROM files").fetchone()
            return int(row[0]) if row else 0

    def get_meta(self, key: str, default: str = "") -> str:
        with self._lock:
            row = self._conn.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
            return str(row[0]) if row else default

    def set_meta(self, key: str, value: str) -> None:
        with self._lock:
            self._conn.execute(
                "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                (key, value),
            )
            self._conn.commit()
