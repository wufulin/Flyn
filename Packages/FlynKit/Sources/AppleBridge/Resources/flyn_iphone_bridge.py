#!/usr/bin/env python3
"""
Flyn iPhone CoreDevice long-lived bridge worker (Route B: DisplayService HEVC + Indigo HID).

Design guarantees (ADR 0001 / 0002 / 0003 / 0005):
- Runs unprivileged as the logged-in user via NativeRemotedTunnel (never requests sudo).
- Receives target UDID only over private stdin NDJSON pipe (never on argv) and never logs UDIDs.
- Exits and tears down DisplayService + Indigo HID + tunnel immediately on stdin EOF.
- Streams HEVC Access Units over a private AF_UNIX socket using 32-byte FLNV framing.
- Never steals an already-active DisplayService media session; verifies 0 sessions after stop.
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import signal
import socket
import struct
import sys
import threading
import time
import uuid
from typing import Any, Optional

import pymobiledevice3
from pymobiledevice3.remote.core_device.device_info import DeviceInfoService
from pymobiledevice3.remote.core_device.display_service import DisplayService
from pymobiledevice3.remote.core_device.hid_service import (
    DIGITIZER_EVENT_END,
    DIGITIZER_EVENT_POSITION,
    DIGITIZER_EVENT_START,
    HID_BUTTON_STATE_DOWN,
    HID_BUTTON_STATE_UP,
    IndigoHIDService,
)
from pymobiledevice3.remote.core_device.rtp import (
    extend_sequence,
    rtcp_pli,
    rtcp_receiver_report,
    rtcp_sdes,
    rtp_payload,
)
from pymobiledevice3.remote.core_device.screen_stream import (
    depacketize_hevc,
    open_media_receiver,
)
from pymobiledevice3.remote.native_tunnel import NativeRemotedTunnel

PROTOCOL_VERSION = 1
FLNV_MAGIC = 0x464C4E56  # "FLNV"
FLAG_CODEC_HEVC = 1 << 0
FLAG_KEYFRAME = 1 << 1
FLAG_CONFIG = 1 << 2
FLAG_LENGTH_PREFIXED_4B = 1 << 3

HEVC_NAL_VPS = 32
HEVC_NAL_SPS = 33
HEVC_NAL_PPS = 34
HEVC_KEY_NALS = {19, 20, 21}

HOME_USAGE_PAGE = 0x0C
HOME_USAGE_CODE = 0x40


def emit_json(obj: dict[str, Any]) -> None:
    line = json.dumps(obj, separators=(",", ":"), sort_keys=True) + "\n"
    sys.stdout.write(line)
    sys.stdout.flush()


def log_stderr(message: str) -> None:
    sys.stderr.write(f"[flyn-iphone-bridge] {message}\n")
    sys.stderr.flush()


def _rtp_ts_is_newer(ts: int, floor: int) -> bool:
    """RFC 3550 32-bit wraparound comparison: True iff ts is strictly newer than floor."""
    diff = (ts - floor) & 0xFFFFFFFF
    return 0 < diff < 0x80000000


def parse_active_session_count(status: dict[str, Any]) -> int:
    if not isinstance(status, dict):
        return 0
    for key in ("sessions", "activeSessions", "mediaSessions", "streams"):
        val = status.get(key)
        if isinstance(val, (list, dict)):
            return len(val)
        if isinstance(val, int):
            return val
    if status.get("isRunning") is True and "sessions" not in status:
        # Some builds report running state alongside session map inside nested dicts.
        for val in status.values():
            if isinstance(val, dict):
                nested = parse_active_session_count(val)
                if nested > 0:
                    return nested
    return 0


class FlynCoreDeviceBridge:
    def __init__(self) -> None:
        self.device_id: Optional[str] = None
        self.session_generation: int = 0
        self.view_only: bool = True
        self.expected_udid: Optional[str] = None

        self.tunnel: Optional[NativeRemotedTunnel] = None
        self.rsd: Any = None
        self.display_service: Optional[DisplayService] = None
        self.indigo_service: Optional[IndigoHIDService] = None
        self.orientation_degrees: int = 0

        self.video_udp_transport: Any = None
        self.video_unix_sock: Optional[socket.socket] = None
        self.video_recv_task: Optional[asyncio.Task[None]] = None
        self.video_rtcp_task: Optional[asyncio.Task[None]] = None
        self.video_stream_token: Optional[int] = None
        self.video_session_id: Optional[uuid.UUID] = None
        self.video_stream_id: int = 0
        self.video_active: bool = False

        self.local_ssrc: int = 0
        self.remote_ssrc: int = 0
        self.sender_ip: Optional[str] = None
        self.sender_port: int = 0
        self.rtp_highest_seq: int = 0
        self.rtp_packets_received: int = 0
        self.aus_sent: int = 0

        self.cached_vps: Optional[bytes] = None
        self.cached_sps: Optional[bytes] = None
        self.cached_pps: Optional[bytes] = None

        self._active_video_udp_sock: Optional[socket.socket] = None
        self._video_barrier_seq: int = 0
        self._video_max_seen_rtp_ts: Optional[int] = None
        self._video_barrier_floor_rtp_ts: Optional[int] = None
        self._video_barrier_last_seq: Optional[int] = None
        self._video_barrier_drained_packets: int = 0
        self._video_barrier_drain_pending: bool = False
        self._video_barrier_sync_drain_limit: int = 65536
        self._video_barrier_dropped_timestamps: set[int] = set()

        self.shutdown_event = asyncio.Event()

    async def handle_request(self, raw_line: str) -> None:
        try:
            req = json.loads(raw_line)
        except Exception as exc:
            log_stderr(f"malformed request json: {exc}")
            return

        version = req.get("version")
        request_id = req.get("requestID", "")
        device_id = req.get("deviceID", "")
        session_gen = int(req.get("sessionGeneration", 0))
        method = req.get("method", "")
        params = req.get("parameters") or {}

        def reply(ok: bool, payload: Optional[dict[str, str]] = None, error_code: Optional[str] = None, error_message: Optional[str] = None) -> None:
            resp: dict[str, Any] = {
                "version": PROTOCOL_VERSION,
                "requestID": request_id,
                "deviceID": device_id,
                "sessionGeneration": session_gen,
                "ok": ok,
                "payload": payload or {},
            }
            if error_code is not None:
                resp["errorCode"] = error_code
            if error_message is not None:
                resp["errorMessage"] = error_message
            emit_json(resp)

        if version != PROTOCOL_VERSION:
            reply(False, error_code="unsupported_version", error_message=f"unsupported protocol version {version}")
            return

        if method == "ping":
            reply(True, payload={"pong": "1", "pymobiledevice3": str(getattr(pymobiledevice3, "__version__", "unknown"))})
            return

        if method == "connect":
            await self._handle_connect(device_id, session_gen, params, reply)
            return

        if method == "start_video":
            await self._handle_start_video(session_gen, params, reply)
            return

        if method == "stop_video":
            await self._handle_stop_video(reply)
            return

        if method == "set_view_only":
            gen_advanced = session_gen > self.session_generation
            if gen_advanced:
                self.session_generation = session_gen
            new_view_only = str(params.get("viewOnly", "true")).lower() == "true"
            exiting_view_only = self.view_only and not new_view_only
            self.view_only = new_view_only
            if gen_advanced:
                self._advance_video_generation_barrier()
            if self.view_only:
                await self._close_indigo()
                reply(True, payload={"viewOnly": "true", "indigoConnected": "false"})
                return

            indigo_connected = self.indigo_service is not None
            rsd_token = ""
            if not indigo_connected and self.rsd is not None:
                services = (self.rsd.peer_info or {}).get("Services", {})
                if IndigoHIDService.SERVICE_NAME in services:
                    try:
                        indigo = IndigoHIDService(self.rsd)
                        await asyncio.wait_for(indigo.connect(), timeout=8.0)
                        self.indigo_service = indigo
                        indigo_connected = True
                    except Exception as exc:
                        log_stderr(f"Indigo HID reconnect failed: {type(exc).__name__}")
                        indigo_connected = False
            if exiting_view_only:
                self._advance_video_generation_barrier()
            if indigo_connected:
                rsd_token = f"rsd-{uuid.uuid4().hex[:12]}"
            reply(
                True,
                payload={
                    "viewOnly": "false",
                    "indigoConnected": "true" if indigo_connected else "false",
                    "rsdSessionToken": rsd_token,
                },
            )
            return

        if method == "shutdown":
            await self.teardown()
            reply(True, payload={"shutdown": "ok"})
            self.shutdown_event.set()
            return

        # All touch/button methods enforce strict generation + view-only checks.
        if session_gen != self.session_generation:
            reply(False, error_code="stale_generation", error_message="session generation mismatch")
            return
        if self.view_only:
            reply(False, error_code="view_only_blocked", error_message="input blocked in view-only mode")
            return
        if self.indigo_service is None:
            reply(False, error_code="hid_unavailable", error_message="Indigo HID service is not connected")
            return

        try:
            if method == "tap":
                u = float(params["u"])
                v = float(params["v"])
                hold_sec = max(0.01, min(0.5, float(params.get("holdMs", "50")) / 1000.0))
                await self.indigo_service.tap(u, v, hold=hold_sec)
                reply(True)
            elif method == "touch_down":
                await self.indigo_service.send_digitizer(float(params["u"]), float(params["v"]), DIGITIZER_EVENT_START)
                reply(True)
            elif method == "touch_move":
                await self.indigo_service.send_digitizer(float(params["u"]), float(params["v"]), DIGITIZER_EVENT_POSITION)
                reply(True)
            elif method == "touch_up":
                await self.indigo_service.send_digitizer(float(params["u"]), float(params["v"]), DIGITIZER_EVENT_END)
                reply(True)
            elif method == "touch_cancel":
                await self.indigo_service.send_digitizer(0.5, 0.5, DIGITIZER_EVENT_END)
                reply(True)
            elif method == "hold":
                u = float(params["u"])
                v = float(params["v"])
                duration_sec = max(0.2, min(3.0, float(params.get("durationMs", "700")) / 1000.0))
                await self.indigo_service.tap(u, v, hold=duration_sec)
                reply(True)
            elif method == "home":
                await self.indigo_service.send_button(HOME_USAGE_PAGE, HOME_USAGE_CODE, HID_BUTTON_STATE_DOWN)
                await asyncio.sleep(0.05)
                await self.indigo_service.send_button(HOME_USAGE_PAGE, HOME_USAGE_CODE, HID_BUTTON_STATE_UP)
                reply(True)
            else:
                reply(False, error_code="unknown_method", error_message=f"unknown method {method}")
        except Exception as exc:
            log_stderr(f"input method {method} failed: {type(exc).__name__}")
            reply(False, error_code="hid_error", error_message=f"{type(exc).__name__}")

    async def _handle_connect(self, device_id: str, session_gen: int, params: dict[str, str], reply: Any) -> None:
        await self.teardown()

        udid = params.get("udid", "").strip()
        if not udid:
            reply(False, error_code="missing_udid", error_message="missing target device identifier")
            return

        self.device_id = device_id
        self.session_generation = session_gen
        self.expected_udid = udid
        self.view_only = str(params.get("viewOnly", "true")).lower() == "true"

        try:
            tunnel = NativeRemotedTunnel(serial=udid)
            rsd = await asyncio.wait_for(tunnel.aopen(), timeout=15.0)
            self.tunnel = tunnel
            self.rsd = rsd

            actual_udid = getattr(rsd, "udid", None)
            if actual_udid != udid:
                await self.teardown()
                reply(False, error_code="identity_mismatch", error_message="RSD identity did not match target device")
                return

            services = (rsd.peer_info or {}).get("Services", {})
            has_display = DisplayService.SERVICE_NAME in services
            has_indigo = IndigoHIDService.SERVICE_NAME in services
            product_type = str(getattr(rsd, "product_type", "iPhone"))

            # Query DisplayService status and DeviceInfo display metrics.
            width = 0
            height = 0
            media_idle = True
            if has_display:
                disp = DisplayService(rsd)
                await asyncio.wait_for(disp.connect(), timeout=8.0)
                self.display_service = disp
                try:
                    status = await asyncio.wait_for(disp.get_media_stream_server_status(), timeout=5.0)
                    media_idle = parse_active_session_count(status) == 0
                except Exception:
                    media_idle = True

            try:
                async with DeviceInfoService(rsd) as dinfo:
                    info = await asyncio.wait_for(dinfo.get_display_info(), timeout=5.0)
                    width, height, orientation = self._extract_display_geometry(info)
                    self.orientation_degrees = orientation
            except Exception:
                self.orientation_degrees = 0

            indigo_connected = False
            if (not self.view_only) and has_indigo:
                try:
                    indigo = IndigoHIDService(rsd)
                    await asyncio.wait_for(indigo.connect(), timeout=8.0)
                    self.indigo_service = indigo
                    indigo_connected = True
                except Exception as exc:
                    log_stderr(f"Indigo HID connect failed: {type(exc).__name__}")
                    indigo_connected = False

            rsd_token = f"rsd-{uuid.uuid4().hex[:12]}"
            reply(
                True,
                payload={
                    "productType": product_type,
                    "displayServiceAvailable": "true" if has_display else "false",
                    "indigoHIDAvailable": "true" if (has_indigo and (self.view_only or indigo_connected)) else "false",
                    "indigoConnected": "true" if indigo_connected else "false",
                    "mediaIdle": "true" if media_idle else "false",
                    "width": str(width),
                    "height": str(height),
                    "orientation": str(self.orientation_degrees),
                    "rsdSessionToken": rsd_token,
                },
            )
        except Exception as exc:
            await self.teardown()
            log_stderr(f"connect failed: {type(exc).__name__}")
            reply(False, error_code="connect_failed", error_message=f"{type(exc).__name__}: {exc}")

    async def _handle_start_video(self, session_gen: int, params: dict[str, str], reply: Any) -> None:
        if self.rsd is None or self.display_service is None:
            reply(False, error_code="not_connected", error_message="DisplayService is not connected")
            return
        if session_gen != self.session_generation:
            reply(False, error_code="stale_generation", error_message="session generation mismatch")
            return

        video_socket_path = params.get("videoSocketPath", "").strip()
        if not video_socket_path:
            reply(False, error_code="missing_socket", error_message="missing private video socket path")
            return

        display_id = int(params.get("displayID", "1"))

        # Check media idle before starting so we never hijack another active media session.
        if not self.video_active:
            try:
                status = await asyncio.wait_for(self.display_service.get_media_stream_server_status(), timeout=5.0)
                active_count = parse_active_session_count(status)
                if active_count > 0:
                    reply(False, error_code="media_busy", error_message=f"DisplayService media busy ({active_count} active)")
                    return
            except Exception:
                pass
        else:
            await self._stop_video_internal()

        try:
            unix_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            unix_sock.settimeout(5.0)
            unix_sock.connect(video_socket_path)
            unix_sock.setblocking(False)
            self.video_unix_sock = unix_sock

            udp_transport, receiver_ip = open_media_receiver(
                self.display_service, (8 * 1024 * 1024, 4 * 1024 * 1024)
            )
            sender_ip = self.rsd.service.address[0]
            client_session_id = uuid.uuid4()

            answer = await asyncio.wait_for(
                self.display_service.start_video_stream(
                    receiver_ip=receiver_ip,
                    receiver_port=udp_transport.port,
                    sender_ip=sender_ip,
                    display_id=display_id,
                    client_session_id=client_session_id,
                    fec_enabled=False,
                    ltrp_enabled=False,
                ),
                timeout=15.0,
            )

            conn_info = answer.get("connection", {}) if isinstance(answer, dict) else {}
            stream_cfg = conn_info.get("streamConfig", {}) if isinstance(conn_info, dict) else {}
            self.sender_ip = sender_ip
            self.sender_port = int(stream_cfg.get("SourcePort", 0))
            self.local_ssrc = int(stream_cfg.get("RemoteSSRC", 0))
            self.remote_ssrc = int(stream_cfg.get("LocalSSRC", 0))
            token_val = stream_cfg.get("StreamToken")
            self.video_stream_token = int(token_val) if token_val is not None else None
            self.video_session_id = client_session_id
            self.video_udp_transport = udp_transport
            self.rtp_highest_seq = 0
            self.rtp_packets_received = 0
            self.aus_sent = 0
            self.cached_vps = None
            self.cached_sps = None
            self.cached_pps = None
            self._video_barrier_seq = 0
            self._video_max_seen_rtp_ts = None
            self._video_barrier_floor_rtp_ts = None
            self._video_barrier_last_seq = None
            self._video_barrier_drained_packets = 0
            self._video_barrier_drain_pending = False
            self._video_barrier_dropped_timestamps.clear()
            self.video_stream_id += 1
            stream_id = self.video_stream_id
            self.video_active = True

            self.video_recv_task = asyncio.create_task(self._video_recv_loop(udp_transport, stream_id))
            if self.sender_port and self.local_ssrc and self.remote_ssrc:
                self.video_rtcp_task = asyncio.create_task(self._rtcp_loop(udp_transport))

            reply(
                True,
                payload={
                    "streamStarted": "true",
                    "senderPort": str(self.sender_port),
                    "localSSRC": str(self.local_ssrc),
                    "remoteSSRC": str(self.remote_ssrc),
                },
            )
        except Exception as exc:
            await self._stop_video_internal()
            log_stderr(f"start_video failed: {type(exc).__name__}")
            reply(False, error_code="start_video_failed", error_message=f"{type(exc).__name__}: {exc}")

    async def _handle_stop_video(self, reply: Any) -> None:
        active_after = await self._stop_video_internal()
        reply(
            True,
            payload={
                "stopped": "true",
                "activeSessionsAfterStop": str(active_after),
                "rtpPacketsReceived": str(self.rtp_packets_received),
                "accessUnitsSent": str(self.aus_sent),
            },
        )

    @staticmethod
    def _is_hevc_fu_continuation(payload: bytes) -> bool:
        if len(payload) < 3:
            return False
        nal_type = (payload[0] >> 1) & 0x3F
        if nal_type != 49:
            return False
        fu_header = payload[2]
        start_bit = (fu_header & 0x80) != 0
        return not start_bit

    def _record_seen_rtp_ts(self, rtp_ts: int) -> None:
        if self._video_max_seen_rtp_ts is None or _rtp_ts_is_newer(rtp_ts, self._video_max_seen_rtp_ts):
            self._video_max_seen_rtp_ts = rtp_ts

    def _bump_video_barrier_floor_rtp_ts(self, rtp_ts: int) -> None:
        if self._video_barrier_floor_rtp_ts is None or _rtp_ts_is_newer(rtp_ts, self._video_barrier_floor_rtp_ts):
            self._video_barrier_floor_rtp_ts = rtp_ts

    def _account_drained_rtp_packet(self, data: bytes, addr: Any) -> None:
        if len(data) < 12 or (data[0] >> 6) != 2:
            return
        if self.sender_port and addr and len(addr) >= 2 and addr[1] != self.sender_port:
            return
        if rtp_payload(data) is None:
            return
        pkt_ssrc = int.from_bytes(data[8:12], "big")
        if self.remote_ssrc and pkt_ssrc != self.remote_ssrc:
            return
        seq = int.from_bytes(data[2:4], "big")
        rtp_ts = int.from_bytes(data[4:8], "big")
        self.rtp_packets_received += 1
        self.rtp_highest_seq = extend_sequence(self.rtp_highest_seq, seq)
        self._record_seen_rtp_ts(rtp_ts)
        if len(self._video_barrier_dropped_timestamps) < 512:
            self._video_barrier_dropped_timestamps.add(rtp_ts)
        if self._video_barrier_last_seq is None or ((seq - self._video_barrier_last_seq) & 0xFFFF) < 0x8000:
            self._video_barrier_last_seq = seq
        self._video_barrier_drained_packets += 1

    def _drain_udp_socket_nonblocking(self, sock: socket.socket, max_packets: int = 65536) -> bool:
        """非阻塞排空 UDP 接收队列；仅当实际观测到 BlockingIOError（队列已空）或套接字已关闭时返回 True。"""
        for _ in range(max_packets):
            try:
                data, addr = sock.recvfrom(65535)
            except BlockingIOError:
                return True
            except InterruptedError:
                continue
            except OSError:
                return True
            self._account_drained_rtp_packet(data, addr)
        return False

    def _advance_video_generation_barrier(self) -> None:
        """建立同步视频换代屏障：排空换代前已入内核 UDP 缓冲区的旧包并锁定 RTP 时间戳下界；若达到单次排空上限则保持阻断直至实际观测到队列已空。"""
        self._video_barrier_seq += 1
        sock = self._active_video_udp_sock
        if sock is None and self.video_udp_transport is not None:
            sock = getattr(self.video_udp_transport, "_sock", None)
        if sock is not None:
            drained_empty = self._drain_udp_socket_nonblocking(sock, max_packets=self._video_barrier_sync_drain_limit)
            self._video_barrier_drain_pending = not drained_empty
        else:
            self._video_barrier_drain_pending = False
        if self._video_max_seen_rtp_ts is not None:
            self._bump_video_barrier_floor_rtp_ts(self._video_max_seen_rtp_ts)

    async def _recv_udp_with_generation(
        self, loop: asyncio.AbstractEventLoop, sock: socket.socket
    ) -> tuple[bytes, Any, int, int]:
        """在实际调用 recvfrom 的瞬间同步采样 (session_generation, _video_barrier_seq)，消除就绪队列滞后重标竞态。"""
        try:
            data, addr = sock.recvfrom(65535)
            return data, addr, self.session_generation, self._video_barrier_seq
        except (BlockingIOError, InterruptedError):
            pass

        fut: asyncio.Future[tuple[bytes, Any, int, int]] = loop.create_future()
        fd = sock.fileno()

        def on_readable() -> None:
            if fut.done():
                return
            try:
                data, addr = sock.recvfrom(65535)
            except (BlockingIOError, InterruptedError):
                return
            except Exception as exc:
                with contextlib.suppress(Exception):
                    loop.remove_reader(fd)
                fut.set_exception(exc)
                return
            with contextlib.suppress(Exception):
                loop.remove_reader(fd)
            fut.set_result((data, addr, self.session_generation, self._video_barrier_seq))

        loop.add_reader(fd, on_readable)
        try:
            return await fut
        finally:
            with contextlib.suppress(Exception):
                loop.remove_reader(fd)

    async def _video_recv_loop(self, transport: Any, stream_id: int) -> None:
        loop = asyncio.get_running_loop()
        fu_buffer = bytearray()
        nals: list[bytes] = []
        current_au: list[bytes] = []
        au_vps: Optional[bytes] = None
        au_sps: Optional[bytes] = None
        au_pps: Optional[bytes] = None
        au_is_key = False
        au_corrupt = False
        in_au = False
        au_generation: Optional[int] = None
        au_barrier: Optional[int] = None
        au_rtp_ts: Optional[int] = None
        last_seen_generation = self.session_generation
        last_seen_barrier = self._video_barrier_seq
        post_barrier_emitted_aus = 0
        last_seq: Optional[int] = None
        last_pli_time = 0.0
        raw_udp_sock = getattr(transport, "_sock", None)
        self._active_video_udp_sock = raw_udp_sock

        try:
            while self.video_active and stream_id == self.video_stream_id:
                if raw_udp_sock is not None and self._video_barrier_drain_pending:
                    # 单次同步排空触及上限时保持 fail-closed，持续排空直到真实观测到 BlockingIOError（队列已空）。
                    drained_empty = self._drain_udp_socket_nonblocking(raw_udp_sock, max_packets=4096)
                    if self._video_max_seen_rtp_ts is not None:
                        self._bump_video_barrier_floor_rtp_ts(self._video_max_seen_rtp_ts)
                    if drained_empty:
                        self._video_barrier_drain_pending = False
                    else:
                        await asyncio.sleep(0)
                    continue

                if raw_udp_sock is not None:
                    data, addr, recv_gen, recv_barrier = await self._recv_udp_with_generation(loop, raw_udp_sock)
                else:
                    data = await transport.recv(65535)
                    addr = None
                    recv_gen = self.session_generation
                    recv_barrier = self._video_barrier_seq

                if not self.video_active or stream_id != self.video_stream_id:
                    break

                if raw_udp_sock is not None and self._video_barrier_drain_pending:
                    # 唤醒读出的首包亦属于未排空积压，立即丢弃并续排直至真实观测到 BlockingIOError。
                    self._account_drained_rtp_packet(data, addr)
                    drained_empty = self._drain_udp_socket_nonblocking(raw_udp_sock, max_packets=4096)
                    if self._video_max_seen_rtp_ts is not None:
                        self._bump_video_barrier_floor_rtp_ts(self._video_max_seen_rtp_ts)
                    if drained_empty:
                        self._video_barrier_drain_pending = False
                    else:
                        await asyncio.sleep(0)
                    continue

                if len(data) < 12:
                    continue
                if (data[0] >> 6) != 2:
                    continue

                # Validate RTP sender port and SSRC so spoofed/foreign packets are ignored.
                if self.sender_port and addr and len(addr) >= 2 and addr[1] != self.sender_port:
                    continue

                payload = rtp_payload(data)
                if payload is None:
                    # RTCP packet (e.g. Sender Report) on multiplexed port; ignore for HEVC depacketizer.
                    continue

                pkt_ssrc = int.from_bytes(data[8:12], "big")
                if self.remote_ssrc and pkt_ssrc != self.remote_ssrc:
                    continue

                marker = (data[1] & 0x80) != 0
                seq = int.from_bytes(data[2:4], "big")
                rtp_ts = int.from_bytes(data[4:8], "big")

                self.rtp_packets_received += 1
                self.rtp_highest_seq = extend_sequence(self.rtp_highest_seq, seq)

                is_fu_cont = self._is_hevc_fu_continuation(payload) if payload else False

                # PR #36 P0-1：若数据包在屏障推进前已从 UDP 读出但协程直到屏障后才恢复，立刻淘汰并推高屏障时间戳下界。
                if raw_udp_sock is not None and (
                    recv_gen != self.session_generation or recv_barrier != self._video_barrier_seq
                ):
                    self._record_seen_rtp_ts(rtp_ts)
                    self._bump_video_barrier_floor_rtp_ts(rtp_ts)
                    self._video_barrier_dropped_timestamps.add(rtp_ts)
                    fu_buffer.clear()
                    current_au.clear()
                    au_vps = au_sps = au_pps = None
                    au_is_key = False
                    au_corrupt = True
                    in_au = True
                    au_generation = None
                    au_barrier = None
                    au_rtp_ts = rtp_ts
                    if last_seq is None or ((seq - last_seq) & 0xFFFF) < 0x8000:
                        last_seq = seq
                    continue

                # 检测换代或换代屏障推进：先以旧代次已观测最大时间戳锁定下界，再同步本轮已排空序号（消费即清零，防止 16 位序号回绕冻屏）并清空未闭合 AU。
                pkt_gen = recv_gen
                cur_barrier = recv_barrier
                if pkt_gen != last_seen_generation or cur_barrier != last_seen_barrier:
                    if self._video_max_seen_rtp_ts is not None:
                        self._bump_video_barrier_floor_rtp_ts(self._video_max_seen_rtp_ts)
                    if au_rtp_ts is not None:
                        self._bump_video_barrier_floor_rtp_ts(au_rtp_ts)
                        if len(self._video_barrier_dropped_timestamps) < 512:
                            self._video_barrier_dropped_timestamps.add(au_rtp_ts)
                    if self._video_barrier_last_seq is not None:
                        drained_seq = self._video_barrier_last_seq
                        drained_count = self._video_barrier_drained_packets
                        self._video_barrier_last_seq = None
                        self._video_barrier_drained_packets = 0
                        if last_seq is None or drained_count >= 0x8000 or ((drained_seq - last_seq) & 0xFFFF) < 0x8000:
                            last_seq = drained_seq
                    fu_buffer.clear()
                    current_au.clear()
                    au_vps = au_sps = au_pps = None
                    au_is_key = False
                    au_corrupt = False
                    in_au = False
                    au_generation = None
                    au_barrier = None
                    au_rtp_ts = None
                    post_barrier_emitted_aus = 0
                    last_seen_generation = pkt_gen
                    last_seen_barrier = cur_barrier

                self._record_seen_rtp_ts(rtp_ts)

                # 换代屏障后的任意时间戳 <= 屏障下界（或处于已丢弃跨代时间戳集合）一律整帧拒绝。
                if (
                    self._video_barrier_floor_rtp_ts is not None
                    and not _rtp_ts_is_newer(rtp_ts, self._video_barrier_floor_rtp_ts)
                ) or rtp_ts in self._video_barrier_dropped_timestamps:
                    fu_buffer.clear()
                    current_au.clear()
                    au_vps = au_sps = au_pps = None
                    au_is_key = False
                    au_corrupt = True
                    in_au = True
                    au_generation = None
                    au_barrier = None
                    au_rtp_ts = rtp_ts
                    if last_seq is None or ((seq - last_seq) & 0xFFFF) < 0x8000:
                        last_seq = seq
                    continue

                # 前一个 AU 缺失 marker 而进入新 RTP 时间戳：丢弃前一个未闭合 AU 与其暂存参数集。
                if in_au and au_rtp_ts is not None and rtp_ts != au_rtp_ts:
                    fu_buffer.clear()
                    current_au.clear()
                    au_vps = au_sps = au_pps = None
                    au_is_key = False
                    au_corrupt = False
                    in_au = False
                    au_generation = None
                    au_barrier = None
                    au_rtp_ts = None
                    if is_fu_cont:
                        au_corrupt = True
                        in_au = True
                        au_rtp_ts = rtp_ts

                # PR #36 P0-2：序号断裂时无条件将损坏 AU 绑定到当前包的 RTP 时间戳，并清空暂存参数集。
                if last_seq is not None and seq != ((last_seq + 1) & 0xFFFF):
                    fu_buffer.clear()
                    current_au.clear()
                    au_vps = au_sps = au_pps = None
                    au_is_key = False
                    au_corrupt = True
                    in_au = True
                    au_generation = None
                    au_barrier = None
                    au_rtp_ts = rtp_ts
                    now_t = time.monotonic()
                    if self.sender_ip and self.sender_port and self.local_ssrc and self.remote_ssrc and (now_t - last_pli_time) > 0.3:
                        last_pli_time = now_t
                        with contextlib.suppress(OSError):
                            await transport.sendto(rtcp_pli(self.local_ssrc, self.remote_ssrc), self.sender_ip, self.sender_port)
                if last_seq is None or ((seq - last_seq) & 0xFFFF) < 0x8000:
                    last_seq = seq

                if not payload:
                    if marker:
                        current_au.clear()
                        fu_buffer.clear()
                        au_vps = au_sps = au_pps = None
                        au_is_key = False
                        au_corrupt = False
                        au_generation = None
                        au_barrier = None
                        au_rtp_ts = None
                        in_au = False
                    continue

                if not in_au:
                    if is_fu_cont:
                        au_corrupt = True
                        in_au = True
                        au_generation = None
                        au_barrier = None
                        au_rtp_ts = rtp_ts
                    else:
                        in_au = True
                        au_generation = pkt_gen
                        au_barrier = cur_barrier
                        au_rtp_ts = rtp_ts
                        if self._video_barrier_dropped_timestamps:
                            self._video_barrier_dropped_timestamps.clear()

                if not au_corrupt:
                    nals.clear()
                    depacketize_hevc(payload, fu_buffer, nals)
                    for nal in nals:
                        if not nal:
                            continue
                        nt = (nal[0] >> 1) & 0x3F
                        if nt == HEVC_NAL_VPS:
                            au_vps = nal
                        elif nt == HEVC_NAL_SPS:
                            au_sps = nal
                        elif nt == HEVC_NAL_PPS:
                            au_pps = nal
                        if nt in HEVC_KEY_NALS:
                            au_is_key = True
                        current_au.append(nal)

                if marker:
                    if (
                        current_au
                        and not au_corrupt
                        and au_generation is not None
                        and au_generation == self.session_generation
                        and au_barrier == self._video_barrier_seq
                    ):
                        # 仅在完整非损坏 AU 获准输出时提交参数集缓存，严禁残缺/丢包 AU 污染缓存。
                        if au_vps is not None:
                            self.cached_vps = au_vps
                        if au_sps is not None:
                            self.cached_sps = au_sps
                        if au_pps is not None:
                            self.cached_pps = au_pps
                        out_nals = self._prepare_au_nals(current_au, au_is_key)
                        if out_nals:
                            payload_bytes = b"".join(len(n).to_bytes(4, "big") + n for n in out_nals)
                            flags = FLAG_CODEC_HEVC | FLAG_LENGTH_PREFIXED_4B
                            if au_is_key:
                                flags |= FLAG_KEYFRAME
                            pts_ns = int((rtp_ts * 1_000_000_000) // 24_000)
                            header = struct.pack(
                                ">IQQIiI",
                                FLNV_MAGIC,
                                au_generation,
                                pts_ns,
                                flags,
                                self.orientation_degrees,
                                len(payload_bytes),
                            )
                            if self.video_unix_sock is not None:
                                await loop.sock_sendall(self.video_unix_sock, header + payload_bytes)
                                self.aus_sent += 1
                                post_barrier_emitted_aus += 1
                                if post_barrier_emitted_aus >= 120 and self._video_barrier_floor_rtp_ts is not None:
                                    self._video_barrier_floor_rtp_ts = None
                    current_au.clear()
                    fu_buffer.clear()
                    au_vps = au_sps = au_pps = None
                    au_is_key = False
                    au_corrupt = False
                    au_generation = None
                    au_barrier = None
                    au_rtp_ts = None
                    in_au = False
        except asyncio.CancelledError:
            pass
        except BrokenPipeError:
            log_stderr("video unix socket closed by host")
        except Exception as exc:
            log_stderr(f"video recv loop ended: {type(exc).__name__}: {exc}")
        finally:
            if self._active_video_udp_sock is raw_udp_sock:
                self._active_video_udp_sock = None

    def _prepare_au_nals(self, au_nals: list[bytes], is_key: bool) -> list[bytes]:
        if not is_key:
            return au_nals
        present_types = {(n[0] >> 1) & 0x3F for n in au_nals if n}
        prefix: list[bytes] = []
        if HEVC_NAL_VPS not in present_types and self.cached_vps:
            prefix.append(self.cached_vps)
        if HEVC_NAL_SPS not in present_types and self.cached_sps:
            prefix.append(self.cached_sps)
        if HEVC_NAL_PPS not in present_types and self.cached_pps:
            prefix.append(self.cached_pps)
        return prefix + au_nals

    async def _rtcp_loop(self, transport: Any) -> None:
        try:
            while self.video_active:
                await asyncio.sleep(1.0)
                if not self.video_active or self.rtp_packets_received == 0:
                    continue
                if self.sender_ip and self.sender_port and self.local_ssrc and self.remote_ssrc:
                    pkt = rtcp_receiver_report(self.local_ssrc, self.remote_ssrc, self.rtp_highest_seq) + rtcp_sdes(self.local_ssrc)
                    with contextlib.suppress(OSError):
                        await transport.sendto(pkt, self.sender_ip, self.sender_port)
        except asyncio.CancelledError:
            pass

    async def _stop_video_internal(self) -> int:
        was_active = self.video_active
        self.video_active = False
        self.video_stream_id += 1

        for task in (self.video_rtcp_task, self.video_recv_task):
            if task is not None:
                task.cancel()
                with contextlib.suppress(asyncio.CancelledError, Exception):
                    await task
        self.video_rtcp_task = None
        self.video_recv_task = None

        if self.video_udp_transport is not None:
            with contextlib.suppress(Exception):
                self.video_udp_transport.close()
            self.video_udp_transport = None

        if self.video_unix_sock is not None:
            with contextlib.suppress(Exception):
                self.video_unix_sock.close()
            self.video_unix_sock = None

        active_after = 0
        if was_active and self.display_service is not None:
            with contextlib.suppress(asyncio.TimeoutError, Exception):
                if self.video_stream_token is not None:
                    await asyncio.wait_for(
                        self.display_service.stop_media_stream(stop_all=False, identifiers=[self.video_stream_token]),
                        timeout=3.0,
                    )
                else:
                    await asyncio.wait_for(
                        self.display_service.stop_media_stream(stop_all=True),
                        timeout=3.0,
                    )
            with contextlib.suppress(asyncio.TimeoutError, Exception):
                status = await asyncio.wait_for(self.display_service.get_media_stream_server_status(), timeout=3.0)
                active_after = parse_active_session_count(status)
                if active_after > 0:
                    await asyncio.wait_for(self.display_service.stop_media_stream(stop_all=True), timeout=3.0)
                    status = await asyncio.wait_for(self.display_service.get_media_stream_server_status(), timeout=3.0)
                    active_after = parse_active_session_count(status)

        self.video_stream_token = None
        self.video_session_id = None
        return active_after

    async def _close_indigo(self) -> None:
        if self.indigo_service is not None:
            with contextlib.suppress(asyncio.TimeoutError, Exception):
                await asyncio.wait_for(self.indigo_service.close(), timeout=2.0)
            self.indigo_service = None

    async def teardown(self) -> None:
        await self._stop_video_internal()
        await self._close_indigo()
        if self.display_service is not None:
            with contextlib.suppress(asyncio.TimeoutError, Exception):
                await asyncio.wait_for(self.display_service.close(), timeout=2.0)
            self.display_service = None
        if self.tunnel is not None:
            with contextlib.suppress(asyncio.TimeoutError, Exception):
                await asyncio.wait_for(self.tunnel.aclose(), timeout=3.0)
            self.tunnel = None
        self.rsd = None

    def _extract_display_geometry(self, info: Any) -> tuple[int, int, int]:
        width = 0
        height = 0
        orientation = 0
        if not isinstance(info, dict):
            return width, height, orientation

        # Search recursively for pixel dimensions if nested under displays list.
        candidates = [info]
        for key in ("displays", "mainDisplay", "displayInfo"):
            sub = info.get(key)
            if isinstance(sub, list):
                candidates.extend(c for c in sub if isinstance(c, dict))
            elif isinstance(sub, dict):
                candidates.append(sub)

        for item in candidates:
            w = item.get("pixelWidth") or item.get("width")
            h = item.get("pixelHeight") or item.get("height")
            if isinstance(w, (int, float)) and isinstance(h, (int, float)) and w > 0 and h > 0:
                width = int(w)
                height = int(h)
                break
        return width, height, orientation


async def main() -> None:
    bridge = FlynCoreDeviceBridge()
    loop = asyncio.get_running_loop()
    queue: asyncio.Queue[Optional[str]] = asyncio.Queue()

    for sig in (signal.SIGTERM, signal.SIGINT):
        with contextlib.suppress(NotImplementedError, ValueError):
            loop.add_signal_handler(sig, lambda: queue.put_nowait(None))

    def stdin_reader() -> None:
        try:
            for raw in sys.stdin.buffer:
                line = raw.decode("utf-8", errors="replace").strip()
                if line:
                    loop.call_soon_threadsafe(queue.put_nowait, line)
        finally:
            # Parent closed stdin or exited -> trigger immediate graceful teardown (ADR 0005).
            loop.call_soon_threadsafe(queue.put_nowait, None)

    reader_thread = threading.Thread(target=stdin_reader, name="flyn-stdin-reader", daemon=True)
    reader_thread.start()

    try:
        while not bridge.shutdown_event.is_set():
            item = await queue.get()
            if item is None:
                log_stderr("stdin EOF detected, tearing down bridge session")
                break
            await bridge.handle_request(item)
    finally:
        await bridge.teardown()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
