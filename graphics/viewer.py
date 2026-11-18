"""Display MuMu's framebuffer and send touch/key events over the local ADB connection."""
import math
import queue
import struct
import subprocess
import sys
import threading
import time

import gi
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GdkPixbuf, GLib, Gtk


class Desktop(Gtk.Window):
    def __init__(self, serial):
        super().__init__(title="MuMu · Android 15")
        self.adb = ["adb", "-s", serial]
        self.closed = threading.Event()
        self.commands = queue.Queue()
        self.frame = None
        self.press = None
        self.set_default_size(405, 760)
        layout = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.add(layout)
        self.screen = Gtk.DrawingArea()
        layout.pack_start(self.screen, True, True, 0)
        self.screen.add_events(Gdk.EventMask.BUTTON_PRESS_MASK | Gdk.EventMask.BUTTON_RELEASE_MASK)
        self.screen.connect("draw", self.draw_screen)
        self.screen.connect("button-press-event", self.on_press)
        self.screen.connect("button-release-event", self.on_release)
        controls = Gtk.Box(spacing=4)
        layout.pack_start(controls, False, False, 0)
        for label, key in [("返回", 4), ("主屏幕", 3), ("最近任务", 187)]:
            button = Gtk.Button.new_with_label(label)
            button.set_can_focus(False)
            button.connect("clicked", lambda _, key=key: self.key(key))
            controls.pack_start(button, True, True, 0)
        self.connect("key-press-event", self.on_key)
        self.connect("destroy", self.close_viewer)
        threading.Thread(target=self.read_screen, daemon=True).start()
        threading.Thread(target=self.send_input, daemon=True).start()

    def close_viewer(self, *_):
        self.closed.set()
        self.commands.put(None)
        Gtk.main_quit()

    def fail(self, error):
        if not self.closed.is_set():
            print(error, file=sys.stderr, flush=True)
            self.destroy()
        return False

    def read_screen(self):
        failures = 0
        while not self.closed.is_set():
            try:
                raw = subprocess.check_output(self.adb + ["exec-out", "screencap"], timeout=6)
                width, height, fmt, _ = struct.unpack_from("<4I", raw)
                if fmt not in (1, 2) or len(raw) != 16 + width * height * 4:
                    raise ValueError("MuMu 返回了未支持的屏幕像素格式")
                pixels = GLib.Bytes.new(raw[16:])
                frame = GdkPixbuf.Pixbuf.new_from_bytes(
                    pixels, GdkPixbuf.Colorspace.RGB, True, 8, width, height, width * 4)
                GLib.idle_add(self.update_frame, frame)
                failures = 0
            except (subprocess.SubprocessError, ValueError, struct.error) as error:
                failures += 1
                if failures >= 4:
                    GLib.idle_add(self.fail, f"读取 MuMu 屏幕失败：{error}")
                    return
            self.closed.wait(0.10 if failures == 0 else 0.5)

    def update_frame(self, frame):
        if self.frame is None:
            print(f"已显示 MuMu 桌面 {frame.get_width()}×{frame.get_height()}", flush=True)
        self.frame = frame
        self.screen.queue_draw()
        return False

    def geometry(self):
        w, h = self.frame.get_width(), self.frame.get_height()
        a, b = self.screen.get_allocated_width(), self.screen.get_allocated_height()
        scale = min(a / w, b / h)
        return scale, (a - scale * w) / 2, (b - scale * h) / 2

    def draw_screen(self, _, cr):
        cr.set_source_rgb(0.07, 0.07, 0.07)
        cr.paint()
        if self.frame:
            scale, x, y = self.geometry()
            cr.translate(x, y)
            cr.scale(scale, scale)
            Gdk.cairo_set_source_pixbuf(cr, self.frame, 0, 0)
            cr.paint()

    def coords(self, event):
        scale, dx, dy = self.geometry()
        x, y = math.floor((event.x - dx) / scale), math.floor((event.y - dy) / scale)
        if 0 <= x < self.frame.get_width() and 0 <= y < self.frame.get_height():
            return x, y
        return None

    def on_press(self, _, event):
        if event.button == 3:
            self.key(4)
        elif event.button == 1 and self.frame:
            self.press = self.coords(event), time.monotonic()

    def on_release(self, _, event):
        if event.button != 1 or not self.press:
            return
        start, before = self.press
        self.press = None
        end = self.coords(event)
        if not start or not end:
            return
        duration = int((time.monotonic() - before) * 1000)
        if math.dist(start, end) < 6 and duration < 450:
            self.commands.put(["tap", *start])
        else:
            self.commands.put(["swipe", *start, *end, min(3000, max(100, duration))])

    def key(self, code):
        self.commands.put(["keyevent", code])

    def on_key(self, _, event):
        name = Gdk.keyval_name(event.keyval) or ""
        codes = {"Escape": 4, "Home": 3, "BackSpace": 67, "Return": 66,
                 "space": 62, "Left": 21, "Right": 22, "Up": 19, "Down": 20, "Tab": 61}
        if name in codes:
            self.key(codes[name])
        elif len(name) == 1 and name.isascii() and name.isalnum():
            self.commands.put(["text", name])
        else:
            return False
        return True

    def send_input(self):
        while not self.closed.is_set():
            args = self.commands.get()
            if args is None:
                return
            try:
                subprocess.run(self.adb + ["shell", "input", *map(str, args)], timeout=8, check=True)
            except subprocess.SubprocessError as error:
                print(f"输入事件失败：{error}", file=sys.stderr, flush=True)


if __name__ == "__main__":
    if not Gtk.init_check()[0]:
        sys.exit("请在 Ubuntu 图形桌面的终端运行，或用 desktop.sh --headless 启动。")
    window = Desktop(sys.argv[1])
    window.show_all()
    Gtk.main()
