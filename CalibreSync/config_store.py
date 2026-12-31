"""Configuration storage and Windows Auto-Start helper for FolioShelf CalibreSync."""
from __future__ import annotations

import json
import os
import sys
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import List

try:
    import winreg
except ImportError:
    winreg = None

AUTOSTART_REG_PATH = r"Software\Microsoft\Windows\CurrentVersion\Run"
AUTOSTART_VALUE_NAME = "FolioShelfSync"


def get_app_dir() -> Path:
    """Return directory containing the EXE (frozen) or script (source)."""
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


def get_icon_path() -> Path | None:
    """Locate bundled or repo icon file."""
    candidates = []
    if getattr(sys, "frozen", False) and hasattr(sys, "_MEIPASS"):
        candidates.append(Path(sys._MEIPASS) / "IMG_7666.ico")
    app_dir = get_app_dir()
    candidates.extend([
        app_dir / "IMG_7666.ico",
        app_dir.parent / "Assets" / "IMG_7666.ico",
    ])
    for p in candidates:
        if p.exists():
            return p
    return None


@dataclass
class SyncConfig:
    library_path: str = ""
    openlist_url: str = "http://localhost:5244"
    username: str = ""
    password: str = ""
    api_token: str = ""
    remote_root: str = "/123pan/calibre"
    http_proxy: str = ""
    debounce_seconds: int = 8
    reconcile_interval_minutes: int = 15
    upload_workers: int = 2
    delete_remote_orphans: bool = True
    lan_backup_enabled: bool = True
    lan_backup_dir: str = ""
    lan_backup_port: int = 22021
    lan_backup_username: str = "admin"
    lan_backup_password: str = ""
    ignored_patterns: List[str] = field(default_factory=lambda: [
        "metadata.db-wal",
        "metadata.db-shm",
        "metadata.db-journal",
        "metadata-*.db",
        "*.tmp",
        "*.part",
        "*.crdownload",
        ".DS_Store",
        "Thumbs.db",
        "desktop.ini",
        "sync_manifest.json",
    ])

    @classmethod
    def config_file(cls) -> Path:
        return get_app_dir() / "config.json"

    @classmethod
    def load(cls) -> "SyncConfig":
        path = cls.config_file()
        if not path.exists():
            return cls()
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
            cfg = cls()
            for k, v in raw.items():
                if hasattr(cfg, k):
                    setattr(cfg, k, v)
            return cfg
        except Exception:
            return cls()

    def save(self) -> None:
        path = self.config_file()
        path.write_text(
            json.dumps(asdict(self), ensure_ascii=False, indent=2),
            encoding="utf-8",
        )


def is_autostart_enabled() -> bool:
    if winreg is None:
        return False
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, AUTOSTART_REG_PATH, 0, winreg.KEY_READ) as key:
            val, _ = winreg.QueryValueEx(key, AUTOSTART_VALUE_NAME)
            return bool(val)
    except OSError:
        return False


def set_autostart(enabled: bool) -> None:
    if winreg is None:
        return
    with winreg.OpenKey(
        winreg.HKEY_CURRENT_USER,
        AUTOSTART_REG_PATH,
        0,
        winreg.KEY_SET_VALUE | winreg.KEY_READ,
    ) as key:
        if enabled:
            if getattr(sys, "frozen", False):
                cmd = f'"{Path(sys.executable).resolve()}" --minimized'
            else:
                script = (get_app_dir() / "app_gui.py").resolve()
                pythonw = Path(sys.executable).with_name("pythonw.exe")
                exe = pythonw if pythonw.exists() else Path(sys.executable)
                cmd = f'"{exe}" "{script}" --minimized'
            winreg.SetValueEx(key, AUTOSTART_VALUE_NAME, 0, winreg.REG_SZ, cmd)
        else:
            try:
                winreg.DeleteValue(key, AUTOSTART_VALUE_NAME)
            except FileNotFoundError:
                pass
