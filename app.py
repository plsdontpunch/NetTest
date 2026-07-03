from __future__ import annotations

import json
import queue
import threading
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, ttk

from nettest_core import DEFAULT_CONFIG, TestConfig, run_suite, summarize_comparison


APP_TITLE = "NetTest - Internet Quality Checker"


class NetTestApp(tk.Tk):
    def __init__(self) -> None:
        super().__init__()
        self.title(APP_TITLE)
        self.geometry("1080x720")
        self.minsize(920, 620)

        self.event_queue: queue.Queue[tuple[str, object]] = queue.Queue()
        self.last_results: dict[str, object] | None = None
        self.worker: threading.Thread | None = None

        self._build_style()
        self._build_variables()
        self._build_ui()
        self.after(100, self._drain_events)

    def _build_style(self) -> None:
        style = ttk.Style(self)
        if "vista" in style.theme_names():
            style.theme_use("vista")
        style.configure("Header.TLabel", font=("Segoe UI", 15, "bold"))
        style.configure("Status.TLabel", font=("Segoe UI", 10))
        style.configure("Run.TButton", font=("Segoe UI", 10, "bold"))
        style.configure("Treeview", rowheight=25)

    def _build_variables(self) -> None:
        self.ping_host = tk.StringVar(value=DEFAULT_CONFIG["ping_host"])
        self.dns_host = tk.StringVar(value=DEFAULT_CONFIG["dns_host"])
        self.tcp_host = tk.StringVar(value=DEFAULT_CONFIG["tcp_host"])
        self.tcp_port = tk.IntVar(value=DEFAULT_CONFIG["tcp_port"])
        self.http_url = tk.StringVar(value=DEFAULT_CONFIG["http_url"])
        self.download_url = tk.StringVar(value=DEFAULT_CONFIG["download_url"])
        self.timeout = tk.DoubleVar(value=DEFAULT_CONFIG["timeout"])
        self.ping_count = tk.IntVar(value=DEFAULT_CONFIG["ping_count"])
        self.download_limit_mb = tk.DoubleVar(value=DEFAULT_CONFIG["download_limit_mb"])
        self.proxy_enabled = tk.BooleanVar(value=False)
        self.proxy_url = tk.StringVar(value="")
        self.status_text = tk.StringVar(value="Ready")

    def _build_ui(self) -> None:
        root = ttk.Frame(self, padding=14)
        root.pack(fill=tk.BOTH, expand=True)

        header = ttk.Frame(root)
        header.pack(fill=tk.X)
        ttk.Label(header, text="NetTest", style="Header.TLabel").pack(side=tk.LEFT)
        ttk.Label(
            header,
            textvariable=self.status_text,
            style="Status.TLabel",
            anchor=tk.E,
        ).pack(side=tk.RIGHT, fill=tk.X, expand=True)

        body = ttk.PanedWindow(root, orient=tk.HORIZONTAL)
        body.pack(fill=tk.BOTH, expand=True, pady=(12, 8))

        config_panel = ttk.Frame(body, padding=(0, 0, 12, 0))
        body.add(config_panel, weight=1)
        self._build_config_panel(config_panel)

        output_panel = ttk.Frame(body)
        body.add(output_panel, weight=3)
        self._build_output_panel(output_panel)

        footer = ttk.Frame(root)
        footer.pack(fill=tk.X)
        self.run_button = ttk.Button(
            footer,
            text="Run Comparison",
            style="Run.TButton",
            command=self.start_tests,
        )
        self.run_button.pack(side=tk.LEFT)
        ttk.Button(footer, text="Save Report", command=self.save_report).pack(side=tk.LEFT, padx=8)
        ttk.Button(footer, text="Clear", command=self.clear_results).pack(side=tk.LEFT)

    def _build_config_panel(self, parent: ttk.Frame) -> None:
        ttk.Label(parent, text="Targets", font=("Segoe UI", 11, "bold")).pack(anchor=tk.W)
        form = ttk.Frame(parent)
        form.pack(fill=tk.X, pady=(8, 16))

        self._entry(form, "Ping host", self.ping_host, 0)
        self._entry(form, "DNS host", self.dns_host, 1)
        self._entry(form, "TCP host", self.tcp_host, 2)
        self._entry(form, "TCP port", self.tcp_port, 3)
        self._entry(form, "HTTP URL", self.http_url, 4)
        self._entry(form, "Download URL", self.download_url, 5)

        ttk.Separator(parent).pack(fill=tk.X, pady=8)
        ttk.Label(parent, text="Limits", font=("Segoe UI", 11, "bold")).pack(anchor=tk.W)
        limits = ttk.Frame(parent)
        limits.pack(fill=tk.X, pady=(8, 16))
        self._entry(limits, "Timeout, sec", self.timeout, 0)
        self._entry(limits, "Ping count", self.ping_count, 1)
        self._entry(limits, "Download cap, MB", self.download_limit_mb, 2)

        ttk.Separator(parent).pack(fill=tk.X, pady=8)
        ttk.Label(parent, text="Proxy Profile", font=("Segoe UI", 11, "bold")).pack(anchor=tk.W)
        proxy_box = ttk.Frame(parent)
        proxy_box.pack(fill=tk.X, pady=(8, 0))
        ttk.Checkbutton(proxy_box, text="Enable proxy comparison", variable=self.proxy_enabled).pack(anchor=tk.W)
        self._entry(proxy_box, "Proxy URL", self.proxy_url, 1)

        ttk.Label(
            parent,
            text=(
                "A real VPN changes the system route, so run once connected and once disconnected. "
                "HTTP proxy comparison affects HTTP/download checks only."
            ),
            wraplength=300,
            foreground="#555555",
        ).pack(anchor=tk.W, pady=(14, 0))

    def _entry(self, parent: ttk.Frame, label: str, variable: tk.Variable, row: int) -> None:
        ttk.Label(parent, text=label).grid(row=row, column=0, sticky=tk.W, pady=4)
        ttk.Entry(parent, textvariable=variable, width=38).grid(row=row, column=1, sticky=tk.EW, pady=4, padx=(8, 0))
        parent.columnconfigure(1, weight=1)

    def _build_output_panel(self, parent: ttk.Frame) -> None:
        notebook = ttk.Notebook(parent)
        notebook.pack(fill=tk.BOTH, expand=True)

        results_tab = ttk.Frame(notebook, padding=8)
        compare_tab = ttk.Frame(notebook, padding=8)
        log_tab = ttk.Frame(notebook, padding=8)
        notebook.add(results_tab, text="Results")
        notebook.add(compare_tab, text="Comparison")
        notebook.add(log_tab, text="Log")

        columns = ("profile", "test", "metric", "value", "status")
        self.results_tree = ttk.Treeview(results_tab, columns=columns, show="headings")
        headings = {
            "profile": "Profile",
            "test": "Test",
            "metric": "Metric",
            "value": "Value",
            "status": "Status",
        }
        widths = {"profile": 110, "test": 130, "metric": 150, "value": 220, "status": 90}
        for col in columns:
            self.results_tree.heading(col, text=headings[col])
            self.results_tree.column(col, width=widths[col], anchor=tk.W)
        self.results_tree.pack(fill=tk.BOTH, expand=True)

        self.compare_text = tk.Text(compare_tab, wrap=tk.WORD, height=12, font=("Consolas", 10))
        self.compare_text.pack(fill=tk.BOTH, expand=True)
        self.compare_text.configure(state=tk.DISABLED)

        self.log_text = tk.Text(log_tab, wrap=tk.WORD, height=12, font=("Consolas", 10))
        self.log_text.pack(fill=tk.BOTH, expand=True)
        self.log_text.configure(state=tk.DISABLED)

    def start_tests(self) -> None:
        if self.worker and self.worker.is_alive():
            messagebox.showinfo(APP_TITLE, "Tests are already running.")
            return

        try:
            config = self._read_config()
        except ValueError as exc:
            messagebox.showerror(APP_TITLE, str(exc))
            return

        self.clear_results()
        self.status_text.set("Running tests...")
        self.run_button.configure(state=tk.DISABLED)
        self.worker = threading.Thread(target=self._run_worker, args=(config,), daemon=True)
        self.worker.start()

    def _read_config(self) -> TestConfig:
        proxy_url = self.proxy_url.get().strip()
        if self.proxy_enabled.get() and not proxy_url:
            raise ValueError("Proxy is enabled, but Proxy URL is empty.")

        return TestConfig(
            ping_host=self.ping_host.get().strip(),
            dns_host=self.dns_host.get().strip(),
            tcp_host=self.tcp_host.get().strip(),
            tcp_port=int(self.tcp_port.get()),
            http_url=self.http_url.get().strip(),
            download_url=self.download_url.get().strip(),
            timeout=float(self.timeout.get()),
            ping_count=int(self.ping_count.get()),
            download_limit_mb=float(self.download_limit_mb.get()),
            proxy_url=proxy_url if self.proxy_enabled.get() else "",
        )

    def _run_worker(self, config: TestConfig) -> None:
        def emit(message: str) -> None:
            self.event_queue.put(("log", message))

        try:
            results = run_suite(config, emit)
            self.event_queue.put(("done", results))
        except Exception as exc:
            self.event_queue.put(("error", str(exc)))

    def _drain_events(self) -> None:
        while True:
            try:
                kind, payload = self.event_queue.get_nowait()
            except queue.Empty:
                break

            if kind == "log":
                self.append_log(str(payload))
            elif kind == "done":
                self.last_results = payload  # type: ignore[assignment]
                self.render_results(payload)  # type: ignore[arg-type]
                self.status_text.set("Completed")
                self.run_button.configure(state=tk.NORMAL)
            elif kind == "error":
                self.status_text.set("Failed")
                self.run_button.configure(state=tk.NORMAL)
                messagebox.showerror(APP_TITLE, str(payload))

        self.after(100, self._drain_events)

    def render_results(self, results: dict[str, object]) -> None:
        for item in self.results_tree.get_children():
            self.results_tree.delete(item)

        profiles = results.get("profiles", {})
        if isinstance(profiles, dict):
            for profile_name, profile_data in profiles.items():
                if not isinstance(profile_data, dict):
                    continue
                tests = profile_data.get("tests", {})
                if not isinstance(tests, dict):
                    continue
                for test_name, test_data in tests.items():
                    if not isinstance(test_data, dict):
                        continue
                    status = "OK" if test_data.get("ok") else "ERROR"
                    metrics = test_data.get("metrics", {})
                    error = test_data.get("error")
                    if isinstance(metrics, dict) and metrics:
                        for metric, value in metrics.items():
                            self.results_tree.insert("", tk.END, values=(profile_name, test_name, metric, value, status))
                    if error:
                        self.results_tree.insert("", tk.END, values=(profile_name, test_name, "error", error, status))

        summary = summarize_comparison(results)
        self.compare_text.configure(state=tk.NORMAL)
        self.compare_text.delete("1.0", tk.END)
        self.compare_text.insert(tk.END, summary)
        self.compare_text.configure(state=tk.DISABLED)

    def append_log(self, message: str) -> None:
        self.log_text.configure(state=tk.NORMAL)
        self.log_text.insert(tk.END, message + "\n")
        self.log_text.see(tk.END)
        self.log_text.configure(state=tk.DISABLED)

    def clear_results(self) -> None:
        for item in self.results_tree.get_children():
            self.results_tree.delete(item)
        for widget in (self.compare_text, self.log_text):
            widget.configure(state=tk.NORMAL)
            widget.delete("1.0", tk.END)
            widget.configure(state=tk.DISABLED)
        self.last_results = None
        self.status_text.set("Ready")

    def save_report(self) -> None:
        if not self.last_results:
            messagebox.showinfo(APP_TITLE, "There is no report to save yet.")
            return

        default_path = Path.cwd() / "nettest-report.json"
        file_name = filedialog.asksaveasfilename(
            title="Save report",
            initialfile=default_path.name,
            defaultextension=".json",
            filetypes=(("JSON files", "*.json"), ("All files", "*.*")),
        )
        if not file_name:
            return

        Path(file_name).write_text(json.dumps(self.last_results, indent=2), encoding="utf-8")
        messagebox.showinfo(APP_TITLE, f"Report saved:\n{file_name}")


if __name__ == "__main__":
    NetTestApp().mainloop()
