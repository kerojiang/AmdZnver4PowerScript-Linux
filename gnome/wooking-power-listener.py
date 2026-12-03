#!/usr/bin/env python3
"""WOOKING X16：GNOME 电源模式变化时同步 EC TDPF + ryzenadj PPT。

由 XDG autostart 随 GNOME 会话启动，不是 systemd 服务，也不是 GNOME Shell 扩展。
触发源是 power-profiles-daemon 的 D-Bus 信号 PropertiesChanged。
"""
import subprocess
import sys
from datetime import datetime
from pathlib import Path

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

BUS_NAME = "org.freedesktop.UPower.PowerProfiles"
OBJECT_PATH = "/org/freedesktop/UPower/PowerProfiles"
IFACE = "org.freedesktop.UPower.PowerProfiles"
PROPS_IFACE = "org.freedesktop.DBus.Properties"

PROFILES = {
    "power-saver": ("省电模式", 35),
    "balanced": ("平衡模式", 45),
    "performance": ("性能模式", 55),
}
SUDO = "/usr/bin/sudo"
WOO = "/usr/local/bin/wooking-power"
NOTIFY = "/usr/bin/notify-send"
DEBOUNCE_MS = 600

LOG_DIR = Path.home() / ".local" / "share" / "wooking-power"
LOG_FILE = LOG_DIR / "listener.log"


def log(message):
    line = f"{datetime.now():%Y-%m-%d %H:%M:%S} {message}"
    print(line, flush=True)
    try:
        LOG_DIR.mkdir(parents=True, exist_ok=True)
        with LOG_FILE.open("a", encoding="utf-8") as handle:
            handle.write(line + "\n")
    except OSError:
        pass


def notify(title, body):
    subprocess.run(
        [NOTIFY, "-a", "WOOKING Power", "-t", "5000", title, body],
        check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )


def read_profile(bus):
    reply = bus.call_sync(
        BUS_NAME, OBJECT_PATH, PROPS_IFACE, "Get",
        GLib.Variant("(ss)", (IFACE, "ActiveProfile")),
        None, Gio.DBusCallFlags.NONE, 5000, None,
    )
    value = reply.unpack()[0]
    if isinstance(value, GLib.Variant):
        value = value.unpack()
    return value


class Listener:
    def __init__(self):
        self.bus = None
        self.sid = None
        self.watch_id = None
        self.timer = None
        self.last = None
        self.loop = GLib.MainLoop()

    def start(self):
        # 等待 PPD 在 D-Bus 上取得名称所有者后再监听和同步；
        # bus_watch_name 是名称出现事件驱动，不是轮询。
        self.watch_id = Gio.bus_watch_name(
            Gio.BusType.SYSTEM, BUS_NAME, Gio.BusNameWatcherFlags.NONE,
            self.on_ppd_appeared, self.on_ppd_vanished,
        )
        log("已启动，等待 power-profiles-daemon 服务就绪")
        self.loop.run()

    def on_ppd_appeared(self, connection, name, name_owner, *_args):
        if self.sid:
            return
        self.bus = connection
        self.sid = self.bus.signal_subscribe(
            BUS_NAME, PROPS_IFACE, "PropertiesChanged", OBJECT_PATH,
            None, Gio.DBusSignalFlags.NONE, self.on_signal,
        )
        log(f"PPD 已就绪 (owner={name_owner})，开始监听 ActiveProfile")
        self.apply("startup")

    def on_ppd_vanished(self, *_args):
        if self.sid and self.bus:
            self.bus.signal_unsubscribe(self.sid)
            self.sid = None
        self.last = None
        log("PPD 服务消失，等待恢复")

    def stop(self):
        if self.watch_id:
            Gio.bus_unwatch_name(self.watch_id)
            self.watch_id = None
        if self.timer:
            GLib.source_remove(self.timer)
            self.timer = None
        if self.sid and self.bus:
            self.bus.signal_unsubscribe(self.sid)
            self.sid = None
        self.loop.quit()

    def on_signal(self, *_args):
        if self.timer:
            GLib.source_remove(self.timer)
        self.timer = GLib.timeout_add(DEBOUNCE_MS, self.on_timer)

    def on_timer(self):
        self.timer = None
        self.apply("dbus")
        return GLib.SOURCE_REMOVE

    def apply(self, source):
        try:
            profile = read_profile(self.bus)
        except Exception as exc:
            log(f"读取 ActiveProfile 失败: {exc}")
            return
        if profile not in PROFILES:
            log(f"忽略未知 profile: {profile}")
            return
        if profile == self.last:
            log(f"profile={profile} 未变化，跳过重复写入")
            return
        self.last = profile
        name, watts = PROFILES[profile]
        log(f"profile={profile} source={source} -> 目标 {watts}W")
        try:
            proc = subprocess.run(
                [SUDO, "-n", WOO, "apply", profile],
                capture_output=True, text=True, timeout=30,
            )
            detail = (proc.stdout + proc.stderr).strip().replace("\n", " | ")[:200]
            ok = proc.returncode == 0
            log(f"apply rc={proc.returncode} {detail}")
        except Exception as exc:
            detail = str(exc)[:200]
            ok = False
            log(f"apply 异常: {detail}")
        if source != "startup":
            if ok:
                notify("电源模式已同步", f"{name} · 目标功耗 {watts}W")
            else:
                notify("功耗设置失败", f"{name} · {detail[:120]}")


def main():
    listener = Listener()
    try:
        listener.start()
    except KeyboardInterrupt:
        listener.stop()
    except Exception as exc:
        log(f"启动失败: {exc}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
