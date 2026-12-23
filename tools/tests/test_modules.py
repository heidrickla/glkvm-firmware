#!/usr/bin/env python3
"""Tests for the patched kvmd modules that need no KVM. selftest.sh runs them.

The modules import the rest of kvmd, which is not in this repository, so small
stand-ins take its place.
"""

import asyncio
import errno
import importlib.util
import os
import queue
import sys
import tempfile
import threading
import time
import types
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "patches")


class HttpError(Exception):
    pass


def exposed_http(methods, path, **_):
    def wrap(handler):
        handler.route = (methods, path)
        return handler
    return wrap


class Flags:
    def __init__(self, initial, _notifier):
        self.state = dict(initial)

    def update(self, **kwargs):
        self.state.update(kwargs)


class ClearEvent:
    pass


def stub(name, **attrs):
    module = types.ModuleType(name)
    module.__path__ = []
    module.__dict__.update(attrs)
    sys.modules[name] = module
    return module


def load(rel):
    name = rel[:-3].replace("/", ".")
    parts = name.split(".")
    for i in range(1, len(parts)):
        if ".".join(parts[:i]) not in sys.modules:
            stub(".".join(parts[:i]))
    spec = importlib.util.spec_from_file_location(name, os.path.join(ROOT, rel))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


class Logger:
    def __getattr__(self, _):
        return lambda *args, **kwargs: None


def install_stubs():
    stub("kvmd")
    stub("kvmd.logging", get_logger=lambda *_: Logger())
    kvmd = sys.modules["kvmd"]
    kvmd.tools = stub("kvmd.tools", efmt=str, clear_queue=lambda q: None, sorted_kvs=lambda d: sorted(d.items()))
    kvmd.aiotools = stub("kvmd.aiotools")
    kvmd.aiomulti = stub("kvmd.aiomulti", AioSharedFlags=Flags, AioProcessNotifier=object)
    kvmd.aioproc = stub("kvmd.aioproc", settle=lambda *_: Logger())
    kvmd.usb = stub("kvmd.usb", U_STATE="state", get_udc_path=lambda udc, *_: "/nonexistent/" + udc)
    stub("kvmd.htserver", BadGatewayError=HttpError, BadRequestError=HttpError, exposed_http=exposed_http,
         make_json_response=lambda result=None: result, make_json_exception=lambda ex, status=0: (ex, status))
    stub("aiohttp")
    stub("aiohttp.web", Request=object, Response=object)
    stub("chardet")
    stub("async_lru", alru_cache=lambda **_: (lambda f: f))
    stub("kvmd.plugins")
    stub("kvmd.plugins.atx", BaseAtx=object)
    stub("kvmd.plugins.ugpio", UserGpioModes=object)
    stub("kvmd.apps")
    stub("kvmd.apps.kvmd")
    stub("kvmd.apps.kvmd.info", InfoManager=object)
    stub("kvmd.apps.kvmd.ugpio", UserGpio=object)
    stub("kvmd.plugins.hid")
    stub("kvmd.plugins.hid.otg")
    stub("kvmd.plugins.hid.otg.events", BaseEvent=object, ClearEvent=ClearEvent)


install_stubs()
device = load("kvmd/plugins/hid/otg/device.py")
repeater = load("kvmd/apps/kvmd/api/repeater.py")
export = load("kvmd/apps/kvmd/api/export.py")


class Request:
    def __init__(self, data, content_type="application/json"):
        self.data = data
        self.content_type = content_type

    async def json(self):
        if isinstance(self.data, Exception):
            raise self.data
        return self.data


class StaticAddress(unittest.TestCase):
    """The WiFi API may pass addresses to the repeater service, and nothing else."""

    def connect(self, **fields):
        calls = []

        async def ubus(*args):
            calls.append(args)
            return {"err_code": 0}

        repeater.ubus_call_async = ubus
        api = repeater.RepeaterApi()
        handler = api._RepeaterApi__connect_wifi_handler
        asyncio.run(handler(Request({"ssid": "home", "key": "k;$(x)", **fields})))
        return calls[0][2]

    def test_commands_are_refused(self):
        for field in ("ip", "netmask", "gateway", "dns"):
            for value in ("1.2.3.4;reboot", "$(reboot)", "1.2.3.4 `id`", "1.2.3.4\nreboot", "1.2.3.4|id",
                          "-h", "::1", "host", "1.2.3", 5, ["1.2.3.4"], {"a": 1}):
                with self.subTest(field=field, value=value):
                    with self.assertRaises(HttpError):
                        self.connect(**{field: value})

    def test_addresses_pass(self):
        sent = self.connect(ip="192.168.1.9", netmask="255.255.255.0", gateway="192.168.1.1", dns="1.1.1.1, 8.8.8.8\n")
        self.assertEqual(sent, {"ssid": "home", "key": "k;$(x)", "ip": "192.168.1.9", "netmask": "255.255.255.0",
                                "gateway": "192.168.1.1", "dns": "1.1.1.1,8.8.8.8"})

    def test_without_a_static_address(self):
        self.assertEqual(self.connect(), {"ssid": "home", "key": "k;$(x)"})
        self.assertEqual(self.connect(ip="", dns=None), {"ssid": "home", "key": "k;$(x)", "ip": "", "dns": None})


class Keyboard(device.BaseDeviceProcess):
    def _process_event(self, event):
        yield (b"release" if isinstance(event, ClearEvent) else event)


class WakeUp(unittest.TestCase):
    """A sleeping computer gets no automatic release, and gets it when it wakes."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.link = os.path.join(self.dir.name, "link_state")
        self.fifo = os.path.join(self.dir.name, "hidg0")
        os.mkfifo(self.fifo)
        self.host = os.open(self.fifo, os.O_RDWR | os.O_NONBLOCK)
        self.addCleanup(os.close, self.host)
        self.dev = Keyboard("keyboard", 0, {}, None, self.fifo, 0.01, 0.01, 3, False)
        self.dev._BaseDeviceProcess__link_state_path = self.link

    def run_device(self):
        thread = threading.Thread(target=self.dev.run, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 5)
        self.addCleanup(self.dev._BaseDeviceProcess__stop_event.set)

    def set_link(self, state):
        with open(self.link + ".new", "w") as file:
            file.write(state + "\n")
        os.replace(self.link + ".new", self.link)

    def got(self, wait=0.4):
        time.sleep(wait)
        try:
            return os.read(self.host, 100)
        except OSError as ex:
            self.assertEqual(ex.errno, errno.EAGAIN)
            return b""

    def test_release_waits_for_the_computer(self):
        self.set_link("Suspend")
        self.run_device()
        self.dev._queue_event(ClearEvent())
        self.assertEqual(self.got(), b"")
        self.set_link("On")
        self.assertEqual(self.got(), b"release")
        self.assertEqual(self.got(), b"")

    def test_a_key_press_still_wakes_it(self):
        self.set_link("Suspend")
        self.run_device()
        self.dev._queue_event(ClearEvent())
        self.dev._queue_event(b"key")
        self.assertEqual(self.got(), b"key")

    def test_release_is_written_while_awake_or_unknown(self):
        self.run_device()  # No link_state file.
        self.dev._queue_event(ClearEvent())
        self.assertEqual(self.got(), b"release")
        self.set_link("On")
        self.dev._queue_event(ClearEvent())
        self.assertEqual(self.got(), b"release")

    def test_stopping_kvmd(self):
        self.dev.is_alive = lambda: False
        self.set_link("Suspend")
        self.dev._cleanup_write(b"release")
        self.assertEqual(self.got(0), b"")
        self.set_link("On")
        self.dev._cleanup_write(b"release")
        self.assertEqual(self.got(0), b"release")


class SshSwitch(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        export._CONF_PATH = os.path.join(self.dir.name, "ssh.conf")
        self.running = True
        self.commands = []
        self.api = export.ExportApi(None, None, None)

        async def run(*cmd):
            self.commands.append(cmd)
            if cmd == (export._INIT_PATH, "start"):
                self.running = True
            elif cmd[0] == "killall":
                self.running = False

        self.api._SshApi__run = run
        self.api._SshApi__is_running = lambda: self.running

    def status(self):
        return asyncio.run(self.api._SshApi__ssh_status_handler(None))

    def switch(self, data, **kwargs):
        return asyncio.run(self.api._SshApi__ssh_enabled_handler(Request(data, **kwargs)))

    def test_on_without_a_file(self):
        self.assertEqual(self.status(), {"enabled": True, "running": True})

    def test_off_and_on(self):
        self.assertEqual(self.switch({"enabled": False}), {"enabled": False, "running": False})
        with open(export._CONF_PATH) as file:
            self.assertEqual(file.read(), "enabled=0\n")
        self.assertIn(("killall", "-q", "dropbear"), self.commands)
        self.assertEqual(self.switch({"enabled": True}), {"enabled": True, "running": True})
        with open(export._CONF_PATH) as file:
            self.assertEqual(file.read(), "enabled=1\n")

    def test_bad_requests_change_nothing(self):
        for data, kwargs in (({"enabled": "false"}, {}), ({}, {}), ([], {}), (ValueError("bad"), {}),
                             ({"enabled": False}, {"content_type": "text/plain"})):
            with self.subTest(data=data):
                with self.assertRaises(HttpError):
                    self.switch(data, **kwargs)
        self.assertEqual(self.commands, [])
        self.assertFalse(os.path.exists(export._CONF_PATH))


if __name__ == "__main__":
    unittest.main()
