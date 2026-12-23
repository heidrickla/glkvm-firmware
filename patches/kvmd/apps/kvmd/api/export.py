# ========================================================================== #
#                                                                            #
#    KVMD - The main PiKVM daemon.                                           #
#                                                                            #
#    Copyright (C) 2018-2024  Maxim Devaev <mdevaev@gmail.com>               #
#                                                                            #
#    This program is free software: you can redistribute it and/or modify    #
#    it under the terms of the GNU General Public License as published by    #
#    the Free Software Foundation, either version 3 of the License, or       #
#    (at your option) any later version.                                     #
#                                                                            #
#    This program is distributed in the hope that it will be useful,         #
#    but WITHOUT ANY WARRANTY; without even the implied warranty of          #
#    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the           #
#    GNU General Public License for more details.                            #
#                                                                            #
#    You should have received a copy of the GNU General Public License       #
#    along with this program.  If not, see <https://www.gnu.org/licenses/>.  #
#                                                                            #
# ========================================================================== #


# ---------------------------------------------------------------------------
# LOCAL PATCH (glkvm-firmware repo), 2026-09-01
#
# GET /api/export/prometheus/metrics returned HTTP 500 on a stock unit:
#
#     File ".../kvmd/apps/kvmd/info/__init__.py", line 65, in get_state
#     KeyError: 'fan'
#
# GL.iNet commented the "fan" submanager out of InfoManager.__subs but left
# this module asking get_state(["health", "fan"]) for it. Nothing else in the
# product hits that path, so the Prometheus endpoint has simply never worked.
#
# Fixed here rather than by re-registering "fan", because this hardware has no
# kvmd-fan daemon (kvmd.info.fan.unix is '') -- a fan submanager would only
# ever report {"monitored": false, "state": null}. Asking for what exists is
# also self-healing if a fan is ever wired up.
#
# NOTE ON PROVENANCE: the device runs firmware 1.8.1 and this source is from
# 1.10.0. Both call themselves kvmd 4.82, but they are NOT the same code --
# compiling the 1.10.0 source and comparing bytecode against the shipped .pyc
# shows every module differs. For THIS module the structure matches exactly
# (same functions, same metric-name constants, verified by disassembling the
# device's export.pyc), so the swap is safe. Do not assume that of other
# modules without running the same comparison.
#
# 2026-12-23, A SWITCH FOR THE SSH SERVER (class SshApi). It lives in this file
# because kvmd's server builds a fixed list of API objects and this repo already
# replaces this one, so the server itself needs no patch.
#
#   GET  /api/system/ssh_status                       {"enabled", "running"}
#   POST /api/system/ssh_enabled  {"enabled": false}  the same, afterwards
#
# The choice is one line, enabled=0 or enabled=1, in /etc/kvmd/user/ssh.conf,
# which a firmware update keeps; rootfs/etc/init.d/S50dropbear reads it at boot.
# The paths and the file are the ones GL.iNet's 1.11.0 beta uses, with one
# difference: without the file SSH is on here and off there, so write enabled=1
# before moving a unit to 1.11 if SSH is needed afterwards.
#
# Turning SSH off ends open SSH sessions too. The request must be JSON, which a
# browser does not let another site send, because a unit may run with the
# sign-in off.
#
# Apply with: tools/apply-module.sh <ip> patches/kvmd/apps/kvmd/api/export.py
# ---------------------------------------------------------------------------

import asyncio
import os

from typing import Any

import async_lru

from aiohttp.web import Request
from aiohttp.web import Response

from .... import tools

from ....htserver import BadGatewayError
from ....htserver import BadRequestError
from ....htserver import exposed_http
from ....htserver import make_json_response

from ....plugins.atx import BaseAtx
from ....plugins.ugpio import UserGpioModes

from ..info import InfoManager
from ..ugpio import UserGpio

# =====
_CONF_PATH = "/etc/kvmd/user/ssh.conf"
_PID_PATH = "/var/run/dropbear.pid"
_INIT_PATH = "/etc/init.d/S50dropbear"


# =====
class SshApi:
    __lock = asyncio.Lock()

    @exposed_http("GET", "/system/ssh_status")
    async def __ssh_status_handler(self, _: Request) -> Response:
        return make_json_response(self.__get_ssh_status())

    @exposed_http("POST", "/system/ssh_enabled")
    async def __ssh_enabled_handler(self, req: Request) -> Response:
        if req.content_type != "application/json":
            raise BadRequestError("Expected a JSON body")
        try:
            data = await req.json()
        except ValueError as ex:
            raise BadRequestError("Expected a JSON body") from ex
        if not isinstance(data, dict) or not isinstance(data.get("enabled"), bool):
            raise BadRequestError("Expected enabled to be true or false")
        enabled: bool = data["enabled"]

        async with self.__lock:
            self.__save(enabled)
            if enabled:
                if not self.__is_running():
                    await self.__run(_INIT_PATH, "start")
            else:
                await self.__run(_INIT_PATH, "stop")
                await self.__run("killall", "-q", "dropbear")
            for _ in range(20):
                if self.__is_running() == enabled:
                    return make_json_response(self.__get_ssh_status())
                await asyncio.sleep(0.1)
        raise BadGatewayError(f"The setting is saved, but the SSH server did not {'start' if enabled else 'stop'}")

    # =====

    def __get_ssh_status(self) -> dict:
        try:
            with open(_CONF_PATH) as file:
                enabled = (file.read().strip() != "enabled=0")
        except FileNotFoundError:
            enabled = True
        return {"enabled": enabled, "running": self.__is_running()}

    def __is_running(self) -> bool:
        try:
            with open(_PID_PATH) as file:
                pid = int(file.read())
            with open(f"/proc/{pid}/comm") as file:
                return (file.read().strip() == "dropbear")
        except (OSError, ValueError):
            return False

    def __save(self, enabled: bool) -> None:
        tmp_path = f"{_CONF_PATH}.new"
        with open(tmp_path, "w") as file:
            file.write(f"enabled={int(enabled)}\n")
            file.flush()
            os.fsync(file.fileno())
        os.replace(tmp_path, _CONF_PATH)

    async def __run(self, *cmd: str) -> None:
        proc = await asyncio.create_subprocess_exec(
            *cmd,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.DEVNULL,
        )
        await proc.wait()


# =====
class ExportApi(SshApi):
    def __init__(self, info_manager: InfoManager, atx: BaseAtx, user_gpio: UserGpio) -> None:
        self.__info_manager = info_manager
        self.__atx = atx
        self.__user_gpio = user_gpio

    # =====

    @exposed_http("GET", "/export/prometheus/metrics")
    async def __prometheus_metrics_handler(self, _: Request) -> Response:
        return Response(text=(await self.__get_prometheus_metrics()))

    @async_lru.alru_cache(maxsize=1, ttl=5)
    async def __get_prometheus_metrics(self) -> str:
        # LOCAL PATCH: ask InfoManager only for submanagers it actually
        # registered. See the banner at the top of this file.
        fields = sorted({"health", "fan"} & self.__info_manager.get_subs())
        (atx_state, info_state, gpio_state) = await asyncio.gather(*[
            self.__atx.get_state(),
            self.__info_manager.get_state(fields),
            self.__user_gpio.get_state(),
        ])
        rows: list[str] = []

        self.__append_prometheus_rows(rows, atx_state["enabled"], "pikvm_atx_enabled")  # type: ignore
        self.__append_prometheus_rows(rows, atx_state["leds"]["power"], "pikvm_atx_power")  # type: ignore

        for mode in sorted(UserGpioModes.ALL):
            for (channel, ch_state) in gpio_state["state"][f"{mode}s"].items():  # type: ignore
                if not channel.startswith("__"):  # Hide special GPIOs
                    for key in ["online", "state"]:
                        self.__append_prometheus_rows(rows, ch_state["state"], f"pikvm_gpio_{mode}_{key}_{channel}")

        # LOCAL PATCH: emit only what we asked for, so a submanager the fork
        # disabled costs a missing metric rather than the whole endpoint.
        for (field, prefix) in (("health", "pikvm_hw"), ("fan", "pikvm_fan")):
            if field in info_state:
                self.__append_prometheus_rows(rows, info_state[field], prefix)  # type: ignore

        return "\n".join(rows)

    def __append_prometheus_rows(self, rows: list[str], value: Any, path: str) -> None:
        if isinstance(value, bool):
            value = int(value)
        if isinstance(value, (int, float)):
            rows.extend([
                f"# TYPE {path} gauge",
                f"{path} {value}",
                "",
            ])
        elif isinstance(value, dict):
            for (sub_key, sub_value) in tools.sorted_kvs(value):
                sub_path = (f"{path}_{sub_key}" if sub_key != "parsed_flags" else path)
                self.__append_prometheus_rows(rows, sub_value, sub_path)
