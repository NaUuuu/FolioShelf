"""FolioShelf CalibreSync Windows GUI & System Tray Application."""
from __future__ import annotations

import ctypes
import queue
import sys
import threading
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, ttk
from typing import Optional

import pystray
from PIL import Image, ImageDraw

from config_store import SyncConfig, get_icon_path, is_autostart_enabled, set_autostart
from lan_backup_server import LANBackupWebDAVServer, detect_lan_ip
from openlist_client import OpenListClient
from sync_engine import CalibreSyncEngine, SyncStatusSnapshot

APP_TITLE = "FolioShelf 书库实时同步"
MUTEX_NAME = "Global\\FolioShelfCalibreSyncSingleInstanceMutex"


def acquire_single_instance_mutex() -> Optional[int]:
    if sys.platform != "win32":
        return 1
    kernel32 = ctypes.windll.kernel32
    handle = kernel32.CreateMutexW(None, False, MUTEX_NAME)
    if kernel32.GetLastError() == 183:  # ERROR_ALREADY_EXISTS
        return None
    return handle


def load_tray_image() -> Image.Image:
    icon_path = get_icon_path()
    if icon_path and icon_path.exists():
        try:
            return Image.open(icon_path).convert("RGBA")
        except Exception:
            pass
    img = Image.new("RGBA", (64, 64), (30, 120, 240, 255))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle([10, 10, 54, 54], radius=12, fill=(255, 255, 255, 255))
    return img


def fmt_bytes(n: float) -> str:
    if n < 1024:
        return f"{int(n)} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    if n < 1024 * 1024 * 1024:
        return f"{n / 1024 / 1024:.2f} MB"
    return f"{n / 1024 / 1024 / 1024:.2f} GB"


class SyncAppGUI:
    def __init__(self, start_minimized: bool = False):
        self.config = SyncConfig.load()
        self.log_queue: "queue.Queue[str]" = queue.Queue()
        self.status_queue: "queue.Queue[SyncStatusSnapshot]" = queue.Queue()
        self._tray_icon: Optional[pystray.Icon] = None
        self._lan_backup_server: Optional[LANBackupWebDAVServer] = None
        self._is_quitting = False

        self.root = tk.Tk()
        self.root.title(APP_TITLE)
        self.root.geometry("760x580")
        self.root.minsize(680, 500)

        icon_path = get_icon_path()
        if icon_path and icon_path.exists():
            try:
                self.root.iconbitmap(default=str(icon_path))
            except Exception:
                pass

        self._build_ui()
        self.root.protocol("WM_DELETE_WINDOW", self.hide_to_tray)

        self.engine = CalibreSyncEngine(
            config=self.config,
            on_log=lambda line: self.log_queue.put(line),
            on_status=lambda snap: self.status_queue.put(snap),
        )
        self.engine.start()
        self._restart_lan_backup_server()
        self._start_tray()

        if start_minimized:
            self.root.withdraw()

        self._poll_queues()

    def _build_ui(self) -> None:
        style = ttk.Style(self.root)
        try:
            style.theme_use("vista")
        except Exception:
            pass

        notebook = ttk.Notebook(self.root)
        notebook.pack(fill=tk.BOTH, expand=True, padx=10, pady=10)

        # --- Tab 1: Dashboard & Live Logs ---
        dash = ttk.Frame(notebook, padding=12)
        notebook.add(dash, text="实时同步状态")

        top_card = ttk.LabelFrame(dash, text="同步概览", padding=12)
        top_card.pack(fill=tk.X)

        self.var_state = tk.StringVar(value="初始化中…")
        self.var_file = tk.StringVar(value="无")
        self.var_speed = tk.StringVar(value="0 B/s")
        self.var_stats = tk.StringVar(value="已追踪: 0 · 队列: 0 · 本次上传: 0 · 跳过: 0")
        self.var_last = tk.StringVar(value="最近同步: 尚未同步")

        row1 = ttk.Frame(top_card)
        row1.pack(fill=tk.X)
        ttk.Label(row1, text="当前状态:", font=("Microsoft YaHei UI", 10, "bold")).pack(side=tk.LEFT)
        ttk.Label(row1, textvariable=self.var_state, foreground="#0b66c3", font=("Microsoft YaHei UI", 10, "bold")).pack(side=tk.LEFT, padx=(6, 20))
        ttk.Label(row1, textvariable=self.var_speed, foreground="#2e7d32").pack(side=tk.RIGHT)

        row2 = ttk.Frame(top_card)
        row2.pack(fill=tk.X, pady=(6, 4))
        ttk.Label(row2, text="当前文件:").pack(side=tk.LEFT)
        ttk.Label(row2, textvariable=self.var_file).pack(side=tk.LEFT, padx=(6, 0))

        self.progress = ttk.Progressbar(top_card, mode="determinate", maximum=100)
        self.progress.pack(fill=tk.X, pady=(4, 6))

        ttk.Label(top_card, textvariable=self.var_stats, foreground="#444").pack(anchor=tk.W)
        ttk.Label(top_card, textvariable=self.var_last, foreground="#666").pack(anchor=tk.W, pady=(2, 0))

        # Action bar
        btn_bar = ttk.Frame(dash)
        btn_bar.pack(fill=tk.X, pady=10)
        ttk.Button(btn_bar, text="立即全量核对同步", command=self._on_full_sync).pack(side=tk.LEFT, padx=(0, 8))
        self.btn_pause = ttk.Button(btn_bar, text="暂停同步", command=self._on_toggle_pause)
        self.btn_pause.pack(side=tk.LEFT, padx=(0, 8))

        self.var_autostart = tk.BooleanVar(value=is_autostart_enabled())
        ttk.Checkbutton(
            btn_bar,
            text="开机自动启动（最小化到托盘）",
            variable=self.var_autostart,
            command=self._on_toggle_autostart,
        ).pack(side=tk.LEFT, padx=(12, 0))

        ttk.Button(btn_bar, text="最小化到托盘", command=self.hide_to_tray).pack(side=tk.RIGHT)

        # Logs
        log_frame = ttk.LabelFrame(dash, text="同步日志", padding=8)
        log_frame.pack(fill=tk.BOTH, expand=True)
        self.log_text = tk.Text(log_frame, height=14, wrap=tk.WORD, state=tk.DISABLED, font=("Consolas", 9))
        scroll = ttk.Scrollbar(log_frame, orient=tk.VERTICAL, command=self.log_text.yview)
        self.log_text.configure(yscrollcommand=scroll.set)
        self.log_text.pack(side=tk.LEFT, fill=tk.BOTH, expand=True)
        scroll.pack(side=tk.RIGHT, fill=tk.Y)

        # --- Tab 2: Settings ---
        cfg_tab = ttk.Frame(notebook, padding=14)
        notebook.add(cfg_tab, text="连接与目录设置")

        self.var_lib = tk.StringVar(value=self.config.library_path)
        self.var_url = tk.StringVar(value=self.config.openlist_url)
        self.var_user = tk.StringVar(value=self.config.username)
        self.var_pass = tk.StringVar(value=self.config.password)
        self.var_token = tk.StringVar(value=self.config.api_token)
        self.var_remote = tk.StringVar(value=self.config.remote_root)
        self.var_proxy = tk.StringVar(value=self.config.http_proxy)
        self.var_debounce = tk.StringVar(value=str(self.config.debounce_seconds))
        self.var_interval = tk.StringVar(value=str(self.config.reconcile_interval_minutes))
        self.var_workers = tk.StringVar(value=str(self.config.upload_workers))
        self.var_delete = tk.BooleanVar(value=self.config.delete_remote_orphans)

        def add_row(r: int, label: str, var: tk.StringVar, show: str = "", browse: bool = False) -> None:
            ttk.Label(cfg_tab, text=label).grid(row=r, column=0, sticky=tk.W, pady=6, padx=(0, 10))
            entry = ttk.Entry(cfg_tab, textvariable=var, width=52, show=show)
            entry.grid(row=r, column=1, sticky=tk.EW, pady=6)
            if browse:
                ttk.Button(cfg_tab, text="浏览…", command=self._browse_library).grid(row=r, column=2, padx=(8, 0))

        cfg_tab.columnconfigure(1, weight=1)
        add_row(0, "本地 Calibre 书库目录:", self.var_lib, browse=True)
        add_row(1, "OpenList 地址:", self.var_url)
        add_row(2, "OpenList 用户名:", self.var_user)
        add_row(3, "OpenList 密码:", self.var_pass, show="*")
        add_row(4, "OpenList 令牌 Token (推荐，填后免登录):", self.var_token)
        add_row(5, "远端目标目录:", self.var_remote)
        add_row(6, "HTTP 代理 (本地留空):", self.var_proxy)
        add_row(7, "编辑防抖等待 (秒):", self.var_debounce)
        add_row(8, "定时全量核对 (分钟):", self.var_interval)
        add_row(9, "并发上传数 (1-4):", self.var_workers)

        ttk.Checkbutton(
            cfg_tab,
            text="单向镜像：本地删除的书籍同步从远端清理（保留 sync_manifest.json）",
            variable=self.var_delete,
        ).grid(row=10, column=0, columnspan=3, sticky=tk.W, pady=(8, 12))

        cfg_btns = ttk.Frame(cfg_tab)
        cfg_btns.grid(row=11, column=0, columnspan=3, sticky=tk.W)
        ttk.Button(cfg_btns, text="测试 OpenList 连接", command=self._on_test_conn).pack(side=tk.LEFT, padx=(0, 10))
        ttk.Button(cfg_btns, text="保存并立即应用", command=self._on_save_config).pack(side=tk.LEFT)

        # --- Tab 3: Local PC LAN Backup Receiver (WebDAV for FolioShelf iPhone) ---
        lan_tab = ttk.Frame(notebook, padding=14)
        notebook.add(lan_tab, text="手机数据本机备份（局域网）")
        lan_tab.columnconfigure(1, weight=1)

        self.var_lan_enabled = tk.BooleanVar(value=self.config.lan_backup_enabled)
        self.var_lan_dir = tk.StringVar(value=self.config.lan_backup_dir)
        self.var_lan_port = tk.StringVar(value=str(self.config.lan_backup_port))
        self.var_lan_user = tk.StringVar(value=self.config.lan_backup_username)
        self.var_lan_pass = tk.StringVar(value=self.config.lan_backup_password)
        self.var_lan_url_preview = tk.StringVar(value=self._format_lan_backup_url())

        ttk.Checkbutton(
            lan_tab,
            text="启用局域网 WebDAV 备份接收服务（供 iPhone 在局域网时自动双写到本机，保留最近 10 份历史快照）",
            variable=self.var_lan_enabled,
        ).grid(row=0, column=0, columnspan=3, sticky=tk.W, pady=(0, 10))

        ttk.Label(lan_tab, text="本机备份保存目录:").grid(row=1, column=0, sticky=tk.W, pady=6, padx=(0, 10))
        ttk.Entry(lan_tab, textvariable=self.var_lan_dir, width=50).grid(row=1, column=1, sticky=tk.EW, pady=6)
        ttk.Button(lan_tab, text="浏览…", command=self._browse_lan_backup_dir).grid(row=1, column=2, padx=(8, 0))

        ttk.Label(lan_tab, text="局域网监听端口:").grid(row=2, column=0, sticky=tk.W, pady=6, padx=(0, 10))
        ttk.Entry(lan_tab, textvariable=self.var_lan_port, width=20).grid(row=2, column=1, sticky=tk.W, pady=6)

        ttk.Label(lan_tab, text="备份用户名:").grid(row=3, column=0, sticky=tk.W, pady=6, padx=(0, 10))
        ttk.Entry(lan_tab, textvariable=self.var_lan_user, width=30).grid(row=3, column=1, sticky=tk.W, pady=6)

        ttk.Label(lan_tab, text="备份密码:").grid(row=4, column=0, sticky=tk.W, pady=6, padx=(0, 10))
        ttk.Entry(lan_tab, textvariable=self.var_lan_pass, width=30, show="*").grid(row=4, column=1, sticky=tk.W, pady=6)

        ttk.Label(lan_tab, text="手机端填写地址:").grid(row=5, column=0, sticky=tk.W, pady=10, padx=(0, 10))
        ttk.Entry(lan_tab, textvariable=self.var_lan_url_preview, state="readonly").grid(row=5, column=1, sticky=tk.EW, pady=10)
        ttk.Button(lan_tab, text="复制地址", command=self._copy_lan_url).grid(row=5, column=2, padx=(8, 0))

        ttk.Button(lan_tab, text="保存并重启本机备份服务", command=self._on_save_config).grid(row=6, column=0, columnspan=2, sticky=tk.W, pady=(8, 0))

    def _browse_library(self) -> None:
        chosen = filedialog.askdirectory(initialdir=self.var_lib.get() or None)
        if chosen:
            self.var_lib.set(chosen)

    def _browse_lan_backup_dir(self) -> None:
        chosen = filedialog.askdirectory(initialdir=self.var_lan_dir.get() or None)
        if chosen:
            self.var_lan_dir.set(chosen)

    def _format_lan_backup_url(self) -> str:
        ip = detect_lan_ip()
        port = self.config.lan_backup_port
        return f"http://{ip}:{port}/dav"

    def _copy_lan_url(self) -> None:
        url = self.var_lan_url_preview.get()
        self.root.clipboard_clear()
        self.root.clipboard_append(url)
        self.log_queue.put(f"[本机备份] 已复制局域网 WebDAV 地址: {url}")

    def _restart_lan_backup_server(self) -> None:
        if self._lan_backup_server:
            self._lan_backup_server.stop()
            self._lan_backup_server = None
        if not self.config.lan_backup_enabled:
            return
        bdir = Path(self.config.lan_backup_dir) if self.config.lan_backup_dir else (Path.home() / "FolioShelfBackup")
        try:
            srv = LANBackupWebDAVServer(
                backup_dir=bdir,
                port=int(self.config.lan_backup_port),
                username=self.config.lan_backup_username,
                password=self.config.lan_backup_password,
                on_log=lambda line: self.log_queue.put(line),
            )
            srv.start()
            self._lan_backup_server = srv
            self.var_lan_url_preview.set(self._format_lan_backup_url())
        except Exception as exc:
            self.log_queue.put(f"[本机备份] 启动失败: {exc}")

    def _on_full_sync(self) -> None:
        self.engine.trigger_full_sync(remote_audit=True)

    def _on_toggle_pause(self) -> None:
        snap = self.engine.get_status()
        self.engine.set_paused(not snap.paused)
        self.btn_pause.configure(text="继续同步" if not snap.paused else "暂停同步")

    def _on_toggle_autostart(self) -> None:
        try:
            set_autostart(self.var_autostart.get())
            self.log_queue.put(f"[系统] 开机自启动已{'开启' if self.var_autostart.get() else '关闭'}")
        except Exception as exc:
            messagebox.showerror("设置失败", str(exc))

    def _collect_config_from_ui(self) -> SyncConfig:
        cfg = SyncConfig.load()
        cfg.library_path = self.var_lib.get().strip()
        cfg.openlist_url = self.var_url.get().strip().rstrip("/")
        cfg.username = self.var_user.get().strip()
        cfg.password = self.var_pass.get()
        cfg.api_token = self.var_token.get().strip()
        cfg.remote_root = "/" + self.var_remote.get().strip().strip("/")
        cfg.http_proxy = self.var_proxy.get().strip()
        cfg.debounce_seconds = max(2, int(self.var_debounce.get() or "8"))
        cfg.reconcile_interval_minutes = max(1, int(self.var_interval.get() or "15"))
        cfg.upload_workers = max(1, min(4, int(self.var_workers.get() or "2")))
        cfg.delete_remote_orphans = bool(self.var_delete.get())
        cfg.lan_backup_enabled = bool(self.var_lan_enabled.get())
        cfg.lan_backup_dir = self.var_lan_dir.get().strip()
        cfg.lan_backup_port = max(1024, min(65535, int(self.var_lan_port.get() or "22021")))
        cfg.lan_backup_username = self.var_lan_user.get().strip()
        cfg.lan_backup_password = self.var_lan_pass.get()
        return cfg

    def _on_test_conn(self) -> None:
        try:
            cfg = self._collect_config_from_ui()
        except Exception as exc:
            messagebox.showerror("参数错误", str(exc))
            return

        def worker() -> None:
            try:
                client = OpenListClient(cfg.openlist_url, cfg.username, cfg.password, cfg.http_proxy, cfg.api_token)
                msg = client.test_connection(cfg.remote_root)
                self.root.after(0, lambda: messagebox.showinfo("连接成功", msg))
            except Exception as exc:
                err = str(exc)
                self.root.after(0, lambda: messagebox.showerror("连接失败", err))

        threading.Thread(target=worker, daemon=True).start()

    def _on_save_config(self) -> None:
        try:
            cfg = self._collect_config_from_ui()
            cfg.save()
            self.config = cfg
            self.engine.update_config(cfg)
            self._restart_lan_backup_server()
            messagebox.showinfo("已保存", "配置已保存并立即生效。")
        except Exception as exc:
            messagebox.showerror("保存失败", str(exc))

    def _poll_queues(self) -> None:
        if self._is_quitting:
            return
        while True:
            try:
                line = self.log_queue.get_nowait()
            except queue.Empty:
                break
            self.log_text.configure(state=tk.NORMAL)
            self.log_text.insert(tk.END, line + "\n")
            # Keep last ~400 lines in widget
            lines = int(self.log_text.index("end-1c").split(".")[0])
            if lines > 450:
                self.log_text.delete("1.0", f"{lines - 400}.0")
            self.log_text.see(tk.END)
            self.log_text.configure(state=tk.DISABLED)

        latest: Optional[SyncStatusSnapshot] = None
        while True:
            try:
                latest = self.status_queue.get_nowait()
            except queue.Empty:
                break
        if latest:
            self.var_state.set(latest.state)
            self.var_file.set(latest.current_file or "无")
            if latest.current_total > 0:
                pct = min(100.0, latest.current_sent * 100.0 / latest.current_total)
                self.progress["value"] = pct
                self.var_speed.set(f"{fmt_bytes(latest.current_sent)} / {fmt_bytes(latest.current_total)} ({fmt_bytes(latest.speed_bps)}/s)")
            else:
                self.progress["value"] = 0
                self.var_speed.set("")
            self.var_stats.set(
                f"已追踪: {latest.total_tracked} · 待传队列: {latest.queue_remaining} · "
                f"本次上传: {latest.uploaded_session} · 跳过: {latest.skipped_session} · "
                f"清理: {latest.deleted_session} · 异常: {latest.error_count}"
            )
            self.var_last.set(f"最近完成同步: {latest.last_sync_time}")
            self.btn_pause.configure(text="继续同步" if latest.paused else "暂停同步")

        self.root.after(250, self._poll_queues)

    def _start_tray(self) -> None:
        menu = pystray.Menu(
            pystray.MenuItem("打开主界面", lambda icon, item: self.root.after(0, self.show_window), default=True),
            pystray.MenuItem("立即全量核对同步", lambda icon, item: self.engine.trigger_full_sync(remote_audit=True)),
            pystray.MenuItem("暂停 / 继续", lambda icon, item: self.root.after(0, self._on_toggle_pause)),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("退出程序", lambda icon, item: self.root.after(0, self.quit_app)),
        )
        self._tray_icon = pystray.Icon("FolioShelfSync", load_tray_image(), APP_TITLE, menu)
        threading.Thread(target=self._tray_icon.run, daemon=True).start()

    def hide_to_tray(self) -> None:
        self.root.withdraw()

    def show_window(self) -> None:
        self.root.deiconify()
        self.root.lift()
        self.root.focus_force()

    def quit_app(self) -> None:
        self._is_quitting = True
        if self._tray_icon:
            try:
                self._tray_icon.stop()
            except Exception:
                pass
        if self._lan_backup_server:
            self._lan_backup_server.stop()
        self.engine.stop()
        self.root.destroy()

    def run(self) -> None:
        self.root.mainloop()


def main() -> None:
    mutex = acquire_single_instance_mutex()
    if mutex is None:
        # Already running
        sys.exit(0)
    start_minimized = "--minimized" in sys.argv
    app = SyncAppGUI(start_minimized=start_minimized)
    app.run()


if __name__ == "__main__":
    main()
