#!/usr/bin/env python3
"""UU 隐私屏助手（Linux X11 被控端）

远程控制时由 Moonlight 悬浮球通过 Tailscale 发来 LOCK / UNLOCK：
  - LOCK：把所有显示器的伽马表压成全黑。伽马在显示输出时才生效，
          Sunshine 截到的画面不受影响，远程照常看到桌面。
  - 本机的键盘鼠标从 X 里摘下（xinput float），不再控制桌面；
    Sunshine 的虚拟设备（libvirtualhid）和 XTEST 保留，远程照常操作。
  - 被摘下的键盘仍由本助手读取：在被控机键盘上输入当前用户的密码并回车即可解锁。
    因为屏幕是黑的，每按一个键屏幕闪一下灰色，密码错误闪红色。
  - 远程连接意外断开时保持锁定。

协议同 Windows 版：TCP 47900，按行文本，只接受本机和 Tailscale（100.64.0.0/10）。
  客户端 -> LOCK | UNLOCK | STATUS | PING
  助手   -> STATE LOCKED | STATE UNLOCKED | EVENT LOCAL_UNLOCK | PONG

只依赖 Python 3 标准库、xinput、xmodmap 和 libXrandr。
`uu-privacy.py --restore` 恢复所有输入设备和伽马（systemd 停止服务时调用）。
"""

import ctypes
import ctypes.util
import ipaddress
import os
import pwd
import re
import selectors
import signal
import socket
import subprocess
import sys
import threading
import time

PORT = 47900
TAILNET = ipaddress.ip_network("100.64.0.0/10")
KEEP_DEVICE = re.compile(r"XTEST|libvirtualhid|passthrough|Sunshine", re.I)
USER = pwd.getpwuid(os.getuid()).pw_name


def log(text):
    print(time.strftime("%Y-%m-%d %H:%M:%S ") + text, flush=True)


# ---------------------------------------------------------------- gamma (Xrandr)

class XRRScreenResources(ctypes.Structure):
    _fields_ = [("timestamp", ctypes.c_ulong), ("configTimestamp", ctypes.c_ulong),
                ("ncrtc", ctypes.c_int), ("crtcs", ctypes.POINTER(ctypes.c_ulong)),
                ("noutput", ctypes.c_int), ("outputs", ctypes.POINTER(ctypes.c_ulong)),
                ("nmode", ctypes.c_int), ("modes", ctypes.c_void_p)]


class XRRCrtcGamma(ctypes.Structure):
    _fields_ = [("size", ctypes.c_int), ("red", ctypes.POINTER(ctypes.c_ushort)),
                ("green", ctypes.POINTER(ctypes.c_ushort)), ("blue", ctypes.POINTER(ctypes.c_ushort))]


class Gamma:
    """Whole-screen solid colour through the CRTC gamma ramps."""

    def __init__(self):
        self.x11 = ctypes.CDLL(ctypes.util.find_library("X11"))
        self.xrr = ctypes.CDLL(ctypes.util.find_library("Xrandr"))
        self.x11.XOpenDisplay.restype = ctypes.c_void_p
        self.x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
        self.x11.XDefaultRootWindow.restype = ctypes.c_ulong
        self.x11.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
        self.x11.XFlush.argtypes = [ctypes.c_void_p]
        self.xrr.XRRGetScreenResourcesCurrent.restype = ctypes.POINTER(XRRScreenResources)
        self.xrr.XRRGetScreenResourcesCurrent.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        self.xrr.XRRFreeScreenResources.argtypes = [ctypes.c_void_p]
        self.xrr.XRRGetCrtcGammaSize.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        self.xrr.XRRGetCrtcGamma.restype = ctypes.POINTER(XRRCrtcGamma)
        self.xrr.XRRGetCrtcGamma.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        self.xrr.XRRAllocGamma.restype = ctypes.POINTER(XRRCrtcGamma)
        self.xrr.XRRAllocGamma.argtypes = [ctypes.c_int]
        self.xrr.XRRSetCrtcGamma.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(XRRCrtcGamma)]
        self.xrr.XRRFreeGamma.argtypes = [ctypes.POINTER(XRRCrtcGamma)]
        self.dpy = self.x11.XOpenDisplay(None)
        if not self.dpy:
            raise RuntimeError("无法连接 X 显示 %s" % os.environ.get("DISPLAY"))
        self.saved = {}     # crtc -> (r, g, b) lists
        self.lock = threading.Lock()

    def _crtcs(self):
        res = self.xrr.XRRGetScreenResourcesCurrent(self.dpy, self.x11.XDefaultRootWindow(self.dpy))
        crtcs = [res.contents.crtcs[i] for i in range(res.contents.ncrtc)]
        self.xrr.XRRFreeScreenResources(res)
        return [c for c in crtcs if self.xrr.XRRGetCrtcGammaSize(self.dpy, c) > 0]

    def save(self):
        with self.lock:
            self.saved = {}
            for crtc in self._crtcs():
                g = self.xrr.XRRGetCrtcGamma(self.dpy, crtc)
                n = g.contents.size
                self.saved[crtc] = (g.contents.red[:n], g.contents.green[:n], g.contents.blue[:n])
                self.xrr.XRRFreeGamma(g)

    def _set(self, crtc, red, green, blue):
        n = len(red)
        g = self.xrr.XRRAllocGamma(n)
        for i in range(n):
            g.contents.red[i] = red[i]
            g.contents.green[i] = green[i]
            g.contents.blue[i] = blue[i]
        self.xrr.XRRSetCrtcGamma(self.dpy, crtc, g)
        self.xrr.XRRFreeGamma(g)

    def solid(self, r, g, b):
        """Every pixel shows (r, g, b), 0..65535, whatever the screen contains."""
        with self.lock:
            for crtc in self._crtcs():
                n = self.xrr.XRRGetCrtcGammaSize(self.dpy, crtc)
                self._set(crtc, [r] * n, [g] * n, [b] * n)
            self.x11.XFlush(self.dpy)

    def restore(self):
        with self.lock:
            crtcs = self._crtcs()
            for crtc in crtcs:
                if crtc in self.saved:
                    self._set(crtc, *self.saved[crtc])
                else:
                    n = self.xrr.XRRGetCrtcGammaSize(self.dpy, crtc)
                    ramp = [min(65535, i * 65536 // n) for i in range(n)]
                    self._set(crtc, ramp, ramp, ramp)
            self.x11.XFlush(self.dpy)


# ---------------------------------------------------------------- input devices

def list_devices():
    """[(id, name, role, master)] role: pointer/keyboard/floating"""
    out = subprocess.run(["xinput", "list", "--short"], capture_output=True, text=True).stdout
    devices = []
    for line in out.splitlines():
        m = re.search(r"[↳∼]\s*(.*?)\s+id=(\d+)\s+\[(slave\s+(pointer|keyboard)\s+\((\d+)\)|floating slave)\]", line)
        if m:
            name, dev = m.group(1).strip(), int(m.group(2))
            if m.group(3) == "floating slave":
                devices.append((dev, name, "floating", None))
            else:
                devices.append((dev, name, m.group(4), int(m.group(5))))
    return devices


def keymap():
    """keycode -> (normal, shifted) characters"""
    names = {"space": " ", "minus": "-", "equal": "=", "bracketleft": "[", "bracketright": "]",
             "backslash": "\\", "semicolon": ";", "apostrophe": "'", "grave": "`", "comma": ",",
             "period": ".", "slash": "/", "exclam": "!", "at": "@", "numbersign": "#", "dollar": "$",
             "percent": "%", "asciicircum": "^", "ampersand": "&", "asterisk": "*", "parenleft": "(",
             "parenright": ")", "underscore": "_", "plus": "+", "braceleft": "{", "braceright": "}",
             "bar": "|", "colon": ":", "quotedbl": "\"", "asciitilde": "~", "less": "<", "greater": ">",
             "question": "?"}

    def char(sym):
        if len(sym) == 1:
            return sym
        return names.get(sym)

    table = {}
    out = subprocess.run(["xmodmap", "-pke"], capture_output=True, text=True).stdout
    for line in out.splitlines():
        m = re.match(r"keycode\s+(\d+)\s*=\s*(.*)", line)
        if not m or not m.group(2).strip():
            continue
        syms = m.group(2).split()
        table[int(m.group(1))] = (char(syms[0]), char(syms[1]) if len(syms) > 1 else None, syms[0])
    return table


def check_password(password):
    # unix_chkpwd checks the calling user's own password; it reads it from stdin
    for helper in ("/usr/sbin/unix_chkpwd", "/sbin/unix_chkpwd"):
        if os.path.exists(helper):
            try:
                p = subprocess.run([helper, USER, "nullok"], input=password.encode() + b"\0",
                                   capture_output=True, timeout=10)
                return p.returncode == 0
            except Exception as e:
                log("密码校验失败: %s" % e)
                return False
    return False


class Locker:
    def __init__(self):
        self.gamma = Gamma()
        self.mutex = threading.RLock()
        self.locked = False
        self.floated = {}          # id -> master
        self.readers = {}          # id -> Popen of `xinput test`
        self.password = []
        self.shift = set()
        self.caps = False
        self.failures = 0
        self.cooldown_until = 0
        self.verifying = False
        self.flash_until = 0
        self.flash_color = (0, 0, 0)
        self.listeners = []        # callables(text)
        self.keys = keymap()
        threading.Thread(target=self._keeper, daemon=True).start()

    def broadcast(self, text):
        for fn in list(self.listeners):
            try:
                fn(text)
            except Exception:
                pass

    # --- lock / unlock

    def lock(self):
        with self.mutex:
            if self.locked:
                return
            self.keys = keymap()
            self.gamma.save()
            self.locked = True
            self.password = []
            self.failures = 0
            self.shift.clear()
            self.gamma.solid(0, 0, 0)
            self._float_devices()
            log("已锁定")
        self.broadcast("STATE LOCKED")

    def unlock(self, local=False):
        with self.mutex:
            if not self.locked:
                return
            self.locked = False
            for dev, master in list(self.floated.items()):
                subprocess.run(["xinput", "reattach", str(dev), str(master)], capture_output=True)
            self.floated.clear()
            for proc in self.readers.values():
                proc.kill()
            self.readers.clear()
            self.gamma.restore()
            self.password = []
            log("本机输入密码解锁" if local else "已解锁")
        self.broadcast("STATE UNLOCKED")
        if local:
            self.broadcast("EVENT LOCAL_UNLOCK")

    def _float_devices(self):
        for dev, name, role, master in list_devices():
            if role == "floating" or KEEP_DEVICE.search(name) or dev in self.floated:
                continue
            r = subprocess.run(["xinput", "float", str(dev)], capture_output=True, text=True)
            if r.returncode == 0:
                self.floated[dev] = master
                log("摘下设备 %d %s" % (dev, name))
                if role == "keyboard":
                    self._read_keys(dev)

    def _read_keys(self, dev):
        proc = subprocess.Popen(["xinput", "test", str(dev)], stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.readers[dev] = proc

        def pump():
            for line in proc.stdout:
                m = re.match(r"key (press|release)\s+(\d+)", line.strip())
                if m:
                    self._on_key(int(m.group(2)), m.group(1) == "press")
        threading.Thread(target=pump, daemon=True).start()

    # Keep the screen black (GNOME may reset gamma) and catch hot-plugged devices
    def _keeper(self):
        while True:
            time.sleep(0.4)
            with self.mutex:
                if not self.locked:
                    continue
                try:
                    if time.time() < self.flash_until:
                        self.gamma.solid(*self.flash_color)
                    else:
                        self.gamma.solid(0, 0, 0)
                    self._float_devices()
                except Exception as e:
                    log("keeper: %s" % e)

    def _flash(self, color, seconds):
        self.flash_color = color
        self.flash_until = time.time() + seconds
        self.gamma.solid(*color)
        threading.Timer(seconds, lambda: self.locked and time.time() >= self.flash_until
                        and self.gamma.solid(0, 0, 0)).start()

    # --- password entry on the local keyboard

    def _on_key(self, code, down):
        with self.mutex:
            if not self.locked:
                return
            entry = self.keys.get(code)
            sym = entry[2] if entry else ""
            if sym.startswith("Shift"):
                (self.shift.add if down else self.shift.discard)(code)
                return
            if not down:
                return
            if sym == "Caps_Lock":
                self.caps = not self.caps
                return
            if self.verifying:
                return
            if sym in ("Return", "KP_Enter"):
                self._try_unlock()
            elif sym == "BackSpace":
                if self.password:
                    self.password.pop()
                self._flash((9000, 9000, 9000), 0.08)
            elif sym == "Escape":
                self.password = []
                self._flash((9000, 9000, 9000), 0.25)
            elif entry and len(self.password) < 128:
                normal, shifted = entry[0], entry[1]
                ch = shifted if (self.shift and shifted) else normal
                if ch and len(ch) == 1:
                    if self.caps and ch.isalpha():
                        ch = ch.swapcase()
                    self.password.append(ch)
                    self._flash((14000, 14000, 14000), 0.06)

    def _try_unlock(self):
        if time.time() < self.cooldown_until or not self.password:
            self._flash((40000, 0, 0), 0.4)
            return
        password = "".join(self.password)
        self.password = []
        self.verifying = True
        self.flash_color = (0, 0, 12000)
        self.flash_until = time.time() + 30
        self.gamma.solid(0, 0, 12000)

        def work():
            ok = check_password(password)
            with self.mutex:
                self.verifying = False
                self.flash_until = 0
                if not self.locked:
                    return
                if ok:
                    pass
                else:
                    self.failures += 1
                    log("本机密码错误（第 %d 次）" % self.failures)
                    if self.failures % 5 == 0:
                        self.cooldown_until = time.time() + 30
                    self._flash((45000, 0, 0), 0.6)
            if ok:
                self.unlock(local=True)
        threading.Thread(target=work, daemon=True).start()


# ---------------------------------------------------------------- network

def allowed(addr):
    ip = ipaddress.ip_address(addr)
    if ip.version == 6 and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    return ip.is_loopback or (ip.version == 4 and ip in TAILNET)


def serve_client(conn, addr, locker):
    who = "%s:%d" % (addr[0], addr[1])
    log("连接 " + who)
    send_lock = threading.Lock()

    def send(text):
        with send_lock:
            conn.sendall((text + "\n").encode())

    locker.listeners.append(send)
    try:
        buf = b""
        while True:
            data = conn.recv(4096)
            if not data:
                break
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                cmd = line.decode(errors="ignore").strip().upper()
                if cmd == "PING":
                    send("PONG")
                elif cmd in ("LOCK", "UNLOCK", "STATUS"):
                    if cmd == "LOCK":
                        locker.lock()
                    elif cmd == "UNLOCK":
                        locker.unlock()
                    if cmd != "STATUS":
                        log("%s %s" % (who, cmd))
                    send("STATE LOCKED" if locker.locked else "STATE UNLOCKED")
    except Exception:
        pass
    finally:
        locker.listeners.remove(send)
        conn.close()
        # 断开时故意保持锁定
        log("断开 " + who)


def restore_all():
    """Undo everything a crashed helper may have left behind."""
    for dev, name, role, master in list_devices():
        if role == "floating" and not KEEP_DEVICE.search(name):
            # pointer devices go back to the core pointer (2), keyboards to the core keyboard (3)
            props = subprocess.run(["xinput", "list", str(dev)], capture_output=True, text=True).stdout
            target = "3" if ("XIKeyClass" in props or "Keycode" in props) and "XIButtonClass" not in props else "2"
            subprocess.run(["xinput", "reattach", str(dev), target], capture_output=True)
    try:
        Gamma().restore()
    except Exception:
        subprocess.run(["sh", "-c", "for o in $(xrandr | awk '/ connected/{print $1}'); do xrandr --output $o --brightness 1; done"])


def main():
    if "--restore" in sys.argv:
        restore_all()
        return

    locker = Locker()

    def on_exit(*_):
        locker.unlock()
        os._exit(0)
    signal.signal(signal.SIGTERM, on_exit)
    signal.signal(signal.SIGINT, on_exit)

    server = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    server.bind(("::", PORT))
    server.listen(8)
    log("UU 隐私屏助手已启动，用户 %s，DISPLAY=%s，监听 TCP %d" % (USER, os.environ.get("DISPLAY"), PORT))

    if "--test-lock" in sys.argv:
        locker.lock()

    while True:
        conn, addr = server.accept()
        if not allowed(addr[0]):
            log("拒绝连接 %s" % addr[0])
            conn.close()
            continue
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        threading.Thread(target=serve_client, args=(conn, addr, locker), daemon=True).start()


if __name__ == "__main__":
    main()
