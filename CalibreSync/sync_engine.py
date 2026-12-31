"""Real-time one-way Calibre Library -> OpenList (123pan) Sync Engine.

Key guarantees:
1. Never trusts cloud mtime; uses local SQLite state DB + MD5 + OpenList 123pan zero-download hash_info.md5.
2. Uses sqlite3.Connection.backup() for lock-safe atomic metadata.db snapshots while Calibre is open.
3. Always uploads book files/covers FIRST, then metadata.db + sync_manifest.json LAST so VPS never sees broken links.
4. Supports streaming multi-GB files, instant pause/resume, real-time filesystem watching, and periodic reconciliation.
"""
from __future__ import annotations

import concurrent.futures
import fnmatch
import json
import os
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Dict, List, Optional, Set, Tuple

from watchdog.events import FileSystemEvent, FileSystemEventHandler
from watchdog.observers import Observer

from config_store import SyncConfig, get_app_dir
from openlist_client import OpenListAuthError, OpenListClient, OpenListError, RemoteEntry
from state_db import SyncStateDB, compute_file_md5, snapshot_sqlite_db


@dataclass
class SyncStatusSnapshot:
    state: str = "就绪"
    current_file: str = ""
    current_sent: int = 0
    current_total: int = 0
    speed_bps: float = 0.0
    total_tracked: int = 0
    queue_remaining: int = 0
    uploaded_session: int = 0
    skipped_session: int = 0
    deleted_session: int = 0
    error_count: int = 0
    last_sync_time: str = "尚未同步"
    last_error: str = ""
    paused: bool = False


class _CalibreEventHandler(FileSystemEventHandler):
    def __init__(self, on_change: Callable[[str], None]):
        self._on_change = on_change

    def on_any_event(self, event: FileSystemEvent) -> None:
        if event.is_directory:
            return
        src = getattr(event, "src_path", None)
        if src:
            self._on_change(src)
        dest = getattr(event, "dest_path", None)
        if dest:
            self._on_change(dest)


class CalibreSyncEngine:
    def __init__(
        self,
        config: SyncConfig,
        on_log: Callable[[str], None],
        on_status: Callable[[SyncStatusSnapshot], None],
    ):
        self.config = config
        self._on_log = on_log
        self._on_status = on_status

        self.app_dir = get_app_dir()
        self.state_db = SyncStateDB(self.app_dir / "sync_state.db")
        self.snapshot_dir = self.app_dir / "temp_snapshots"
        self.snapshot_dir.mkdir(parents=True, exist_ok=True)

        self._client: Optional[OpenListClient] = None
        self._observer: Optional[Observer] = None
        self._worker_thread: Optional[threading.Thread] = None

        self._stop_event = threading.Event()
        self._pause_event = threading.Event()  # set when paused
        self._auth_halted_event = threading.Event()  # stops retry spam on 401/429
        self._wake_event = threading.Event()

        self._pending_lock = threading.Lock()
        self._dirty_paths: Set[str] = set()
        self._last_fs_event_at: float = 0.0
        self._force_full_scan: bool = False
        self._force_remote_audit: bool = False

        self._status_lock = threading.Lock()
        self._status = SyncStatusSnapshot(
            total_tracked=self.state_db.count_files(),
            last_sync_time=self.state_db.get_meta("last_sync_time", "尚未同步"),
        )
        self._speed_window_bytes = 0
        self._speed_window_start = time.monotonic()

    def _log(self, msg: str) -> None:
        ts = datetime.now().strftime("%H:%M:%S")
        line = f"[{ts}] {msg}"
        try:
            log_file = self.app_dir / "sync.log"
            with log_file.open("a", encoding="utf-8") as fp:
                fp.write(line + "\n")
        except Exception:
            pass
        self._on_log(line)

    def _emit_status(self, **kwargs) -> None:
        with self._status_lock:
            for k, v in kwargs.items():
                setattr(self._status, k, v)
            snap = SyncStatusSnapshot(**self._status.__dict__)
        self._on_status(snap)

    def get_status(self) -> SyncStatusSnapshot:
        with self._status_lock:
            return SyncStatusSnapshot(**self._status.__dict__)

    def update_config(self, new_config: SyncConfig) -> None:
        self.config = new_config
        self._client = None
        self._auth_halted_event.clear()
        self._restart_watcher()
        self._log("配置已更新")
        self.trigger_full_sync(remote_audit=False)

    def start(self) -> None:
        if self._worker_thread and self._worker_thread.is_alive():
            return
        self._stop_event.clear()
        self._restart_watcher()
        self._worker_thread = threading.Thread(target=self._run_loop, name="SyncWorker", daemon=True)
        self._worker_thread.start()
        # Trigger initial reconciliation right away
        self.trigger_full_sync(remote_audit=(self.state_db.count_files() == 0))

    def stop(self) -> None:
        self._stop_event.set()
        self._wake_event.set()
        if self._observer:
            try:
                self._observer.stop()
                self._observer.join(timeout=3)
            except Exception:
                pass
            self._observer = None
        if self._worker_thread:
            self._worker_thread.join(timeout=5)
        self.state_db.close()

    def set_paused(self, paused: bool) -> None:
        if paused:
            self._pause_event.set()
            self._emit_status(paused=True, state="已暂停")
            self._log("同步已暂停")
        else:
            self._pause_event.clear()
            self._emit_status(paused=False, state="监听中")
            self._wake_event.set()
            self._log("同步已恢复")

    def trigger_full_sync(self, remote_audit: bool = True) -> None:
        self._auth_halted_event.clear()
        with self._pending_lock:
            self._force_full_scan = True
            if remote_audit:
                self._force_remote_audit = True
        self._wake_event.set()

    def _is_cancelled(self) -> bool:
        return self._stop_event.is_set() or self._pause_event.is_set()

    def _ensure_client(self) -> OpenListClient:
        if self._client is None:
            self._client = OpenListClient(
                base_url=self.config.openlist_url,
                username=self.config.username,
                password=self.config.password,
                http_proxy=self.config.http_proxy,
                api_token=self.config.api_token,
            )
        return self._client

    def _restart_watcher(self) -> None:
        if self._observer:
            try:
                self._observer.stop()
                self._observer.join(timeout=2)
            except Exception:
                pass
            self._observer = None

        lib = Path(self.config.library_path)
        if not self.config.library_path or not lib.is_dir():
            return

        try:
            obs = Observer()
            obs.schedule(_CalibreEventHandler(self._handle_fs_event), str(lib), recursive=True)
            obs.start()
            self._observer = obs
            self._log(f"已开启实时目录监听: {lib}")
        except Exception as exc:
            self._log(f"目录监听启动失败: {exc}")

    def _should_ignore(self, rel_posix: str) -> bool:
        parts = rel_posix.split("/")
        name = parts[-1]
        for part in parts:
            if part.startswith("."):
                return True
        for pat in self.config.ignored_patterns:
            if fnmatch.fnmatch(name, pat) or fnmatch.fnmatch(rel_posix, pat):
                return True
        return False

    def _handle_fs_event(self, abs_path: str) -> None:
        lib = Path(self.config.library_path)
        try:
            rel = Path(abs_path).resolve().relative_to(lib.resolve()).as_posix()
        except Exception:
            return
        if self._should_ignore(rel):
            # Still wake debounce if WAL/SHM changed because metadata.db was touched
            if rel.startswith("metadata.db-"):
                rel = "metadata.db"
            else:
                return
        with self._pending_lock:
            self._dirty_paths.add(rel)
            self._last_fs_event_at = time.monotonic()
        self._wake_event.set()

    def _run_loop(self) -> None:
        last_reconcile = time.monotonic()
        while not self._stop_event.is_set():
            self._wake_event.wait(timeout=2.0)
            self._wake_event.clear()

            if self._stop_event.is_set():
                break
            if self._pause_event.is_set():
                self._emit_status(state="已暂停", speed_bps=0.0)
                continue
            if self._auth_halted_event.is_set():
                continue

            if not self.config.library_path or not Path(self.config.library_path).is_dir():
                self._emit_status(state="未配置书库路径")
                continue
            if not self.config.openlist_url or (not self.config.username and not self.config.api_token):
                self._emit_status(state="未配置 OpenList 账号或令牌")
                continue

            now = time.monotonic()
            reconcile_sec = max(60, int(self.config.reconcile_interval_minutes) * 60)

            do_full = False
            do_remote_audit = False
            dirty_batch: Set[str] = set()

            with self._pending_lock:
                if self._force_full_scan:
                    do_full = True
                    do_remote_audit = self._force_remote_audit
                    self._force_full_scan = False
                    self._force_remote_audit = False
                    self._dirty_paths.clear()
                elif (now - last_reconcile) >= reconcile_sec:
                    do_full = True
                    do_remote_audit = False
                    self._dirty_paths.clear()
                elif self._dirty_paths:
                    elapsed = now - self._last_fs_event_at
                    if elapsed >= max(2, int(self.config.debounce_seconds)):
                        dirty_batch = set(self._dirty_paths)
                        self._dirty_paths.clear()
                    else:
                        # Still debouncing while Calibre finishes editing
                        self._emit_status(state=f"检测到变更，等待稳定 ({int(self.config.debounce_seconds - elapsed) + 1}s)…")
                        continue

            if not do_full and not dirty_batch:
                self._emit_status(state="实时监听中", current_file="", speed_bps=0.0, queue_remaining=0)
                continue

            try:
                if do_full:
                    self._run_full_reconcile(remote_audit=do_remote_audit)
                    last_reconcile = time.monotonic()
                else:
                    self._run_incremental(dirty_batch)
            except OpenListAuthError as exc:
                self._auth_halted_event.set()
                self._log(f"认证失败（已停止自动重试，避免触发 429 锁定）: {exc}")
                self._emit_status(
                    state="OpenList 账号密码错误（请在设置页核对后保存）",
                    last_error=str(exc),
                    error_count=self.get_status().error_count + 1,
                    speed_bps=0.0,
                )
            except OpenListError as exc:
                if self._is_cancelled():
                    continue
                self._log(f"同步出错: {exc}")
                self._emit_status(
                    state="同步异常（将自动重试）",
                    last_error=str(exc),
                    error_count=self.get_status().error_count + 1,
                    speed_bps=0.0,
                )
            except Exception as exc:
                if self._is_cancelled():
                    continue
                self._log(f"未预期异常: {exc}")
                self._emit_status(
                    state="同步异常",
                    last_error=str(exc),
                    error_count=self.get_status().error_count + 1,
                    speed_bps=0.0,
                )

    def _remote_path_for(self, rel_posix: str) -> str:
        root = "/" + self.config.remote_root.strip("/")
        return f"{root}/{rel_posix.lstrip('/')}"

    def _fetch_remote_tree(self, client: OpenListClient) -> Dict[str, RemoteEntry]:
        """Recursively inspect remote 123pan directory metadata (0 bytes downloaded; reads hash_info.md5)."""
        root = "/" + self.config.remote_root.strip("/")
        result: Dict[str, RemoteEntry] = {}
        queue: List[Tuple[str, str]] = [(root, "")]
        while queue and not self._is_cancelled():
            rdir, prefix = queue.pop(0)
            entries = client.list_dir(rdir, refresh=True)
            if entries is None:
                continue
            for item in entries:
                rel = f"{prefix}/{item.name}" if prefix else item.name
                if item.is_dir:
                    queue.append((f"{rdir}/{item.name}", rel))
                else:
                    result[rel] = item
        return result

    def _scan_local_files(self) -> Tuple[Dict[str, Tuple[Path, int, int]], List[str]]:
        lib = Path(self.config.library_path)
        files: Dict[str, Tuple[Path, int, int]] = {}
        authors: List[str] = []
        for entry in sorted(lib.iterdir(), key=lambda p: p.name):
            if entry.is_dir() and not entry.name.startswith("."):
                authors.append(entry.name)
        for dp, dn, fn in os.walk(lib):
            dn[:] = [d for d in dn if not d.startswith(".")]
            for name in fn:
                p = Path(dp) / name
                rel = p.relative_to(lib).as_posix()
                if self._should_ignore(rel):
                    continue
                try:
                    st = p.stat()
                    files[rel] = (p, st.st_size, st.st_mtime_ns)
                except OSError:
                    continue
        return files, authors

    def _run_full_reconcile(self, remote_audit: bool) -> None:
        client = self._ensure_client()
        self._emit_status(state="正在登录 OpenList…", last_error="")
        client.login()
        client.mkdir(self.config.remote_root)

        self._emit_status(state="正在扫描本地书库…")
        local_files, authors = self._scan_local_files()
        tracked = self.state_db.get_all_files()

        remote_tree: Optional[Dict[str, RemoteEntry]] = None
        if remote_audit:
            self._emit_status(state="正在零下载核对远端 123盘 MD5…")
            self._log("开始全量远端 MD5 核对（仅拉取目录元数据，不下载文件）…")
            remote_tree = self._fetch_remote_tree(client)
            self._log(f"远端已有 {len(remote_tree)} 个文件，本地共 {len(local_files)} 个文件")

        if self._is_cancelled():
            return

        # Separate regular content files from metadata.db (metadata.db MUST go last!)
        to_upload: List[Tuple[str, Path, int, int, str, bool]] = []
        skipped_now = 0

        for rel, (path, size, mtime_ns) in local_files.items():
            if self._is_cancelled():
                return
            if rel == "metadata.db":
                continue

            rec = tracked.get(rel)
            rem = remote_tree.get(rel) if remote_tree is not None else None

            # Fast path: unchanged local stat & already synced (and if remote_audit, verified on remote)
            if rec and rec.local_size == size and rec.local_mtime_ns == mtime_ns:
                if remote_tree is None:
                    skipped_now += 1
                    continue
                if rem and ((rem.md5 and rem.md5 == rec.local_md5) or (not rem.md5 and rem.size == size)):
                    skipped_now += 1
                    continue

            # Compute local MD5 (only when new or mtime/size changed or missing remotely)
            self._emit_status(state=f"校验本地 MD5: {rel}")
            local_md5 = compute_file_md5(path, cancel_check=self._is_cancelled)

            # Check against remote hash_info.md5 (zero-download match!)
            if rem and rem.md5 and rem.md5 == local_md5:
                self.state_db.upsert_file(rel, size, mtime_ns, local_md5, rem.md5)
                skipped_now += 1
                continue

            # Check against state DB when not doing remote audit
            if remote_tree is None and rec and rec.remote_md5 == local_md5:
                # Only local mtime changed; content identical -> skip upload!
                self.state_db.upsert_file(rel, size, mtime_ns, local_md5, rec.remote_md5)
                skipped_now += 1
                continue

            replace_existing = (rem is not None) or (rec is not None)
            to_upload.append((rel, path, size, mtime_ns, local_md5, replace_existing))

        # Sort uploads: small covers/metadata.opf/epubs first so library becomes usable ASAP, multi-GB files last
        to_upload.sort(key=lambda x: x[2])

        # Determine remote deletions (one-way mirror)
        to_delete: List[str] = []
        if self.config.delete_remote_orphans:
            known_remote = set(remote_tree.keys()) if remote_tree is not None else set(tracked.keys())
            for rel in known_remote:
                if rel in ("metadata.db", "sync_manifest.json"):
                    continue
                if rel not in local_files:
                    to_delete.append(rel)

        if to_upload or to_delete:
            self._log(f"核对完成：待上传 {len(to_upload)} 个，待清理 {len(to_delete)} 个，未变更跳过 {skipped_now} 个")
        else:
            self._log(f"核对完成：全部 {skipped_now} 个内容文件均已一致")

        self._emit_status(
            skipped_session=self.get_status().skipped_session + skipped_now,
            queue_remaining=len(to_upload),
        )

        # Phase 1: Upload content files
        uploaded_any = self._upload_batch(client, to_upload)
        if self._is_cancelled():
            return

        # Phase 2: Delete removed files from remote
        deleted_any = self._delete_batch(client, to_delete)
        if self._is_cancelled():
            return

        # Phase 3: ALWAYS LAST -> Atomic hot-snapshot & upload metadata.db + sync_manifest.json
        meta_updated = self._sync_metadata_db(client, authors, remote_tree=remote_tree, force_manifest=(uploaded_any or deleted_any))

        now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        self.state_db.set_meta("last_sync_time", now_str)
        self._emit_status(
            state="实时监听中",
            current_file="",
            current_sent=0,
            current_total=0,
            speed_bps=0.0,
            queue_remaining=0,
            total_tracked=self.state_db.count_files(),
            last_sync_time=now_str,
        )
        if uploaded_any or deleted_any or meta_updated:
            self._log("本轮同步完成，远端 123盘与索引清单已更新")

    def _run_incremental(self, dirty_paths: Set[str]) -> None:
        client = self._ensure_client()
        client.login()
        lib = Path(self.config.library_path)

        to_upload: List[Tuple[str, Path, int, int, str, bool]] = []
        to_delete: List[str] = []
        need_meta = "metadata.db" in dirty_paths

        for rel in sorted(dirty_paths):
            if self._is_cancelled():
                return
            if rel == "metadata.db":
                continue
            p = lib / Path(rel)
            rec = self.state_db.get_file(rel)
            if not p.exists():
                if self.config.delete_remote_orphans and rec:
                    to_delete.append(rel)
                continue
            try:
                st = p.stat()
            except OSError:
                continue
            local_md5 = compute_file_md5(p, cancel_check=self._is_cancelled)
            if rec and rec.remote_md5 == local_md5:
                self.state_db.upsert_file(rel, st.st_size, st.st_mtime_ns, local_md5, rec.remote_md5)
                self._emit_status(skipped_session=self.get_status().skipped_session + 1)
                continue
            to_upload.append((rel, p, st.st_size, st.st_mtime_ns, local_md5, rec is not None))

        if not to_upload and not to_delete and not need_meta:
            return

        self._log(f"实时增量同步：上传 {len(to_upload)} 个，删除 {len(to_delete)} 个，数据库变更={need_meta}")
        self._emit_status(queue_remaining=len(to_upload))

        uploaded_any = self._upload_batch(client, to_upload)
        if self._is_cancelled():
            return
        deleted_any = self._delete_batch(client, to_delete)
        if self._is_cancelled():
            return

        if need_meta or uploaded_any or deleted_any:
            authors = [e.name for e in sorted(lib.iterdir(), key=lambda p: p.name) if e.is_dir() and not e.name.startswith(".")]
            self._sync_metadata_db(client, authors, remote_tree=None, force_manifest=(uploaded_any or deleted_any))

        now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        self.state_db.set_meta("last_sync_time", now_str)
        self._emit_status(
            state="实时监听中",
            current_file="",
            current_sent=0,
            current_total=0,
            speed_bps=0.0,
            queue_remaining=0,
            total_tracked=self.state_db.count_files(),
            last_sync_time=now_str,
        )

    def _upload_batch(
        self,
        client: OpenListClient,
        items: List[Tuple[str, Path, int, int, str, bool]],
    ) -> bool:
        if not items:
            return False

        uploaded_any = False
        remaining = len(items)
        rem_lock = threading.Lock()

        def upload_one(item: Tuple[str, Path, int, int, str, bool]) -> None:
            nonlocal uploaded_any, remaining
            rel, path, size, mtime_ns, local_md5, replace_existing = item
            if self._is_cancelled():
                return
            remote_path = self._remote_path_for(rel)
            last_bytes = [0]
            start_t = time.monotonic()

            def on_prog(sent: int, total: int) -> None:
                delta = sent - last_bytes[0]
                last_bytes[0] = sent
                elapsed = max(0.05, time.monotonic() - start_t)
                speed = sent / elapsed
                self._emit_status(
                    state="正在上传至 123盘…",
                    current_file=rel,
                    current_sent=sent,
                    current_total=total,
                    speed_bps=speed,
                )

            self._log(f"上传: {rel} ({size / 1024 / 1024:.2f} MB)")
            client.upload_file(
                local_path=path,
                remote_path=remote_path,
                replace_existing=replace_existing,
                on_progress=on_prog,
                cancel_check=self._is_cancelled,
            )
            self.state_db.upsert_file(rel, size, mtime_ns, local_md5, local_md5)
            with rem_lock:
                uploaded_any = True
                remaining -= 1
                self._emit_status(
                    uploaded_session=self.get_status().uploaded_session + 1,
                    queue_remaining=remaining,
                    total_tracked=self.state_db.count_files(),
                )

        # Split small/medium files (<150MB) for modest concurrency and huge files sequentially
        small = [x for x in items if x[2] < 150 * 1024 * 1024]
        large = [x for x in items if x[2] >= 150 * 1024 * 1024]

        workers = max(1, min(4, int(self.config.upload_workers)))
        if small:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                futs = [pool.submit(upload_one, it) for it in small]
                for fut in concurrent.futures.as_completed(futs):
                    fut.result()  # propagate errors cleanly

        for it in large:
            if self._is_cancelled():
                break
            upload_one(it)

        return uploaded_any

    def _delete_batch(self, client: OpenListClient, rel_paths: List[str]) -> bool:
        if not rel_paths:
            return False
        by_dir: Dict[str, List[str]] = {}
        for rel in rel_paths:
            remote_path = self._remote_path_for(rel)
            parent, name = remote_path.rsplit("/", 1)
            by_dir.setdefault(parent, []).append((name, rel))

        deleted_any = False
        for parent, pairs in by_dir.items():
            if self._is_cancelled():
                break
            names = [p[0] for p in pairs]
            self._log(f"清理远端已删除文件 ({len(names)} 个): {parent}")
            client.remove(parent, names)
            for _, rel in pairs:
                self.state_db.delete_file(rel)
            deleted_any = True
            self._emit_status(deleted_session=self.get_status().deleted_session + len(names))
        return deleted_any

    def _sync_metadata_db(
        self,
        client: OpenListClient,
        authors: List[str],
        remote_tree: Optional[Dict[str, RemoteEntry]],
        force_manifest: bool,
    ) -> bool:
        lib = Path(self.config.library_path)
        src_db = lib / "metadata.db"
        if not src_db.exists():
            return False

        self._emit_status(state="正在安全快照 metadata.db…", current_file="metadata.db")
        snap_path = self.snapshot_dir / "metadata.db"
        snapshot_sqlite_db(src_db, snap_path)
        snap_md5 = compute_file_md5(snap_path, cancel_check=self._is_cancelled)
        snap_size = snap_path.stat().st_size

        last_meta_md5 = self.state_db.get_meta("last_metadata_md5", "")
        rem_meta = remote_tree.get("metadata.db") if remote_tree is not None else None
        remote_matches = (rem_meta is not None and rem_meta.md5 == snap_md5) if remote_tree is not None else (last_meta_md5 == snap_md5)

        updated = False
        if not remote_matches:
            self._log(f"上传一致性快照 metadata.db ({snap_size / 1024 / 1024:.2f} MB, md5={snap_md5[:10]}…)")
            client.upload_file(
                local_path=snap_path,
                remote_path=self._remote_path_for("metadata.db"),
                replace_existing=True,
                cancel_check=self._is_cancelled,
            )
            st = src_db.stat()
            self.state_db.upsert_file("metadata.db", st.st_size, st.st_mtime_ns, snap_md5, snap_md5)
            self.state_db.set_meta("last_metadata_md5", snap_md5)
            updated = True

        # Always publish sync_manifest.json when metadata.db or any content file changed
        if updated or force_manifest or (remote_tree is not None and "sync_manifest.json" not in remote_tree):
            manifest = {
                "version": 1,
                "updated_at": datetime.now(timezone.utc).isoformat(),
                "metadata_md5": snap_md5,
                "metadata_size": snap_size,
                "tracked_files": self.state_db.count_files(),
                "authors": authors,
            }
            manifest_path = self.snapshot_dir / "sync_manifest.json"
            manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
            client.upload_file(
                local_path=manifest_path,
                remote_path=self._remote_path_for("sync_manifest.json"),
                replace_existing=True,
                cancel_check=self._is_cancelled,
            )
            self._log(f"已发布同步清单 sync_manifest.json (md5={snap_md5[:10]}…, 作者目录={len(authors)})")
            updated = True

        return updated
