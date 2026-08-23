"""Desktop widget view — a concrete `MetricObserver`.

Frameless, semi-transparent tkinter window pinned to the macOS desktop
window level (via pyobjc) so it sits below app windows like a real
desktop widget. Renders rolling CPU/RAM sparklines.
"""
from __future__ import annotations

import tkinter as tk
from collections import deque

from .metrics import MetricObserver, MetricSample, MetricSource

_W, _H = 260, 160
_PAD = 20
_HISTORY = 60

_BG = "#0d1117"
_CPU = "#58a6ff"
_RAM = "#3fb950"
_DIM = "#30363d"

_CPU_Y1, _CPU_Y2 = 28, 68
_RAM_Y1, _RAM_Y2 = 96, 136


class DesktopWidget(MetricObserver):
    def __init__(self, source: MetricSource, interval_ms: int = 1000) -> None:
        self._source = source
        self._interval = interval_ms
        self._cpu = deque([0.0] * _HISTORY, maxlen=_HISTORY)
        self._ram = deque([0.0] * _HISTORY, maxlen=_HISTORY)

        self._root = tk.Tk()
        self._root.overrideredirect(True)
        self._root.attributes("-alpha", 0.88)
        self._root.attributes("-topmost", False)
        self._root.configure(bg=_BG)
        sw = self._root.winfo_screenwidth()
        self._root.geometry(f"{_W}x{_H}+{sw - _W - _PAD}+{_PAD + 24}")

        self._pin_to_desktop()

        self._cv = tk.Canvas(self._root, width=_W, height=_H, bg=_BG,
                             highlightthickness=0)
        self._cv.pack()
        self._draw_grid(_CPU_Y1, _CPU_Y2)
        self._draw_grid(_RAM_Y1, _RAM_Y2)
        self._bind_drag()

        source.attach(self)

    # ── Observer hook ─────────────────────────────────────────────────────────
    def on_sample(self, sample: MetricSample) -> None:
        self._cpu.append(sample.cpu_percent)
        self._ram.append(sample.ram_percent)
        self._render()

    # ── lifecycle ─────────────────────────────────────────────────────────────
    def run(self) -> None:
        self._tick()
        self._root.mainloop()

    def _tick(self) -> None:
        self._source.poll()  # notifies -> on_sample -> render
        self._root.after(self._interval, self._tick)

    # ── rendering ─────────────────────────────────────────────────────────────
    @staticmethod
    def _y(pct: float, y1: int, y2: int) -> float:
        return y2 - (pct / 100) * (y2 - y1)

    def _draw_grid(self, y1: int, y2: int) -> None:
        for pct in (25, 50, 75):
            y = self._y(pct, y1, y2)
            self._cv.create_line(10, y, _W - 10, y, fill=_DIM, dash=(2, 4))

    def _points(self, data: deque, y1: int, y2: int) -> list[float]:
        n = len(data)
        pts: list[float] = []
        for i, v in enumerate(data):
            pts.append(10 + (_W - 20) * i / (n - 1))
            pts.append(self._y(v, y1, y2))
        return pts

    def _series(self, data: deque, color: str, y1: int, y2: int,
                label: str) -> None:
        pts = self._points(data, y1, y2)
        poly = pts + [_W - 10, y2, 10, y2]
        self._cv.create_polygon(poly, fill=color, stipple="gray25",
                                outline="", tags="dynamic")
        self._cv.create_line(pts, fill=color, width=1.5, smooth=True,
                             tags="dynamic")
        self._cv.create_text(10, y1 - 2, anchor="sw",
                             text=f"{label}  {data[-1]:.0f}%", fill=color,
                             font=("Menlo", 11, "bold"), tags="dynamic")

    def _render(self) -> None:
        self._cv.delete("dynamic")
        self._series(self._cpu, _CPU, _CPU_Y1, _CPU_Y2, "CPU")
        self._series(self._ram, _RAM, _RAM_Y1, _RAM_Y2, "RAM")

    # ── macOS desktop pinning ─────────────────────────────────────────────────
    def _pin_to_desktop(self) -> None:
        try:
            from AppKit import NSApplication

            self._root.update()
            windows = NSApplication.sharedApplication().windows()
            if windows:
                win = windows[-1]
                win.setLevel_(-1)  # kCGDesktopWindowLevel
                win.setCollectionBehavior_((1 << 0) | (1 << 4) | (1 << 3))
        except Exception:
            pass  # still shows, just not pinned below apps

    # ── drag to reposition ────────────────────────────────────────────────────
    def _bind_drag(self) -> None:
        drag: dict[str, int] = {}

        def press(e: tk.Event) -> None:
            drag["x"], drag["y"] = e.x, e.y

        def move(e: tk.Event) -> None:
            self._root.geometry(
                f"+{self._root.winfo_x() + e.x - drag['x']}"
                f"+{self._root.winfo_y() + e.y - drag['y']}"
            )

        self._cv.bind("<ButtonPress-1>", press)
        self._cv.bind("<B1-Motion>", move)
