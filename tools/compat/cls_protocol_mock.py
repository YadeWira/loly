#!/usr/bin/env python3
"""
cls_protocol_mock.py -- Linux protocol simulator for the CLS v0.10 transfer
mode used by cls-lolz.dll <-> cls-lolz_x64.exe / cls-lolz_x86.exe.

This is NOT a Windows implementation of named kernel objects and cannot be
used as a drop-in worker on Windows.  It emulates the exact shared-memory
wire protocol (docs/re/x86-and-cls.md sections 1.4-1.6, 2.5-2.7):

  * worker argv emitted by the DLL: "<exe> <e|d> - - -idx=NN"
  * DLL creates session-local IOEvent_<base><NN>, IOCompleteEvent_<base><NN>,
    IO_MapFile_<base><NN> (256 bytes) and waits up to 30 s for the handshake
  * worker opens those, creates Global\\Read_MapFile_<base><NN> and
    Global\\Write_MapFile_<base><NN>, writes map[0..2] = (Bufsize,
    ReadBufsize, WriteBufsize), signals IOEvent, waits IOCompleteEvent
  * DLL reads handshake, acks, opens the two Global mappings, allocates four
    ring slots (Bufsize/4), starts the callback reader (CLS_FULL_READ=0x1000)
  * command loop: worker writes map[0]=cmd, map[4]=arg, SetEvent(IOEvent),
    waits IOCompleteEvent, reads map[8]=result:
      cmd 1: DLL copies up to arg bytes of compressed input into Read view
             (fed by the 4-slot ring from callback CLS_FULL_READ)
      cmd 2: DLL invokes callback(CLS_FULL_WRITE=0x1800, Write view, arg)
      cmd 3: finish; map[4] = worker result; DLL returns it from ClsMain

The mock's worker parses CLS.ini/CLI overrides, reads the compressed stream
in chunks through cmd 1, decodes with the real `build/loly x` into a private
temporary file, and pushes the decoded bytes through cmd 2.  This exercises
the protocol state machine, chunking, ring buffers, event handshake and the
real loly decoder without needing Windows.

Run `python3 tools/compat/cls_protocol_mock.py --test` for self-tests.
"""

from __future__ import annotations

import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
from typing import Callable, Dict, List, Optional, Sequence, Tuple

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import legacy_cli as lc  # noqa: E402  (sibling prototype module)

# CLS callback opcodes / constants (from cls.h and docs/re/x86-and-cls.md)
CLS_INIT = 1
CLS_DONE = 2
CLS_COMPRESS = 3
CLS_DECOMPRESS = 4
CLS_PREPARE_METHOD = 5
CLS_ERROR_NOT_IMPLEMENTED = -2
CLS_FULL_READ = 0x1000
CLS_FULL_WRITE = 0x1800
WAIT_OBJECT_0 = 0
WAIT_TIMEOUT = 0x102

IO_MAP_SIZE = 0x100
HANDSHAKE_CAP = 0x10000000  # 256 MiB cap on Bufsize in the worker

_U32 = struct.Struct("<I")
_I32 = struct.Struct("<i")


def _rd_u32(buf: bytearray, off: int) -> int:
    return _U32.unpack_from(buf, off)[0]


def _wr_u32(buf: bytearray, off: int, value: int) -> None:
    _U32.pack_into(buf, off, value & 0xFFFFFFFF)


def _rd_i32(buf: bytearray, off: int) -> int:
    return _I32.unpack_from(buf, off)[0]


def _wr_i32(buf: bytearray, off: int, value: int) -> None:
    _I32.pack_into(buf, off, value)


class SimEvent:
    """Auto-reset manual event with Windows wait/set semantics (single
    process, thread-safe)."""

    def __init__(self, auto_reset: bool = True, name: str = ""):
        self.name = name
        self.auto_reset = auto_reset
        self._set = False
        self._cv = threading.Condition()

    def set(self) -> None:
        with self._cv:
            self._set = True
            self._cv.notify_all()

    def wait(self, timeout_ms: Optional[int] = None) -> int:
        if timeout_ms is None or timeout_ms == 0xFFFFFFFF:
            timeout = None
        else:
            timeout = timeout_ms / 1000.0
        deadline = None if timeout is None else time.monotonic() + timeout
        with self._cv:
            while not self._set:
                if deadline is None:
                    self._cv.wait()
                else:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        return WAIT_TIMEOUT
                    self._cv.wait(remaining)
            if self.auto_reset:
                self._set = False
            return WAIT_OBJECT_0


class MappingView:
    """A view of a named file mapping; slices access the shared backing."""

    def __init__(self, buf: bytearray, size: int, name: str = ""):
        self.buf = buf
        self.size = size
        self.name = name

    def __len__(self) -> int:
        return self.size

    def __getitem__(self, key):
        if isinstance(key, slice):
            return bytes(self.buf[:self.size][key])
        return self.buf[key]

    def __setitem__(self, key, value) -> None:
        if isinstance(key, slice):
            data = bytes(value)
            target = key.indices(self.size)
            start, stop, step = target
            if step != 1:
                raise ValueError("MappingView slice assignment needs step 1")
            if len(data) != stop - start:
                raise ValueError("slice length mismatch")
            self.buf[start:stop] = data
        else:
            self.buf[key] = value

    def u32(self, off: int) -> int:
        return _rd_u32(self.buf, off)

    def i32(self, off: int) -> int:
        return _rd_i32(self.buf, off)

    def set_u32(self, off: int, value: int) -> None:
        _wr_u32(self.buf, off, value)

    def set_i32(self, off: int, value: int) -> None:
        _wr_i32(self.buf, off, value)


class SimRegistry:
    """Named kernel-object namespace emulation (session objects + Global\\)."""

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self.events: Dict[str, SimEvent] = {}
        self.mappings: Dict[str, bytearray] = {}
        self.created_events: List[str] = []
        self.created_mappings: List[str] = []

    def event_exists(self, name: str) -> bool:
        with self._lock:
            return name in self.events

    def create_event(self, name: str, auto_reset: bool = True) -> SimEvent:
        with self._lock:
            ev = self.events.get(name)
            if ev is None:
                ev = SimEvent(auto_reset=auto_reset, name=name)
                self.events[name] = ev
                self.created_events.append(name)
            return ev

    def open_event(self, name: str) -> Optional[SimEvent]:
        with self._lock:
            return self.events.get(name)

    def create_mapping(self, name: str, size: int) -> MappingView:
        with self._lock:
            buf = self.mappings.get(name)
            if buf is None:
                buf = bytearray(size)
                self.mappings[name] = buf
                self.created_mappings.append(name)
            return MappingView(buf, size, name)

    def open_mapping(self, name: str, size: Optional[int] = None) -> Optional[MappingView]:
        with self._lock:
            buf = self.mappings.get(name)
            if buf is None:
                return None
            return MappingView(buf, len(buf) if size is None else min(size, len(buf)), name)


# --------------------------------------------------------------------------
# Callback reader / 4-slot ring
# --------------------------------------------------------------------------

class _Slot:
    __slots__ = ("buf", "state", "length", "offset", "error")

    def __init__(self, size: int):
        self.buf = bytearray(size)
        self.state = "free"   # free | ready | eof | error | eof_consumed
        self.length = 0
        self.offset = 0
        self.error = 0


class RingReader:
    """Four-slot ring compatible with the DLL's callback-reader thread.

    The reader thread calls callback(instance, CLS_FULL_READ, slot_buffer,
    slot_size), fills slots round-robin and blocks when all four are busy.
    The service side consumes bytes in order through `read_into` and frees
    slots for refilling; a short callback return marks EOF.
    """

    def __init__(self, slot_size: int, callback: Callable, instance,
                 registry: SimRegistry, trace: List[dict]):
        if slot_size <= 0:
            raise ValueError("slot_size must be positive")
        self.slot_size = slot_size
        self.callback = callback
        self.instance = instance
        self.registry = registry
        self.trace = trace
        self._cv = threading.Condition()
        self._slots = [_Slot(slot_size) for _ in range(4)]
        self._produce = 0
        self._consume = 0
        self._stop = False
        self._eof_seen = False
        self._error: Optional[int] = None
        self._thread = threading.Thread(target=self._reader_loop, name="cls-callback-reader", daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        with self._cv:
            self._stop = True
            self._cv.notify_all()
        self._thread.join(timeout=2.0)

    def _reader_loop(self) -> None:
        while True:
            with self._cv:
                while not self._stop and self._slots[self._produce].state != "free":
                    self._cv.wait()
                if self._stop:
                    return
                idx = self._produce
                slot = self._slots[idx]
                slot.state = "filling"
                slot.offset = 0
                slot.length = 0
            ret = self.callback(self.instance, CLS_FULL_READ, slot.buf, self.slot_size)
            try:
                ret = int(ret)
            except Exception:
                ret = -1
            with self._cv:
                if self._stop:
                    return
                if ret == self.slot_size:
                    slot.state = "ready"
                    slot.length = self.slot_size
                elif ret < 0:
                    slot.state = "error"
                    slot.error = ret
                    slot.length = 0
                else:
                    # shorter/zero: final chunk; deliver `ret` bytes then EOF
                    slot.state = "eof"
                    slot.length = max(0, min(ret, self.slot_size))
                self._produce = (idx + 1) % 4
                self._cv.notify_all()
            if ret != self.slot_size:
                return

    def read_into(self, view: MappingView, want: int) -> int:
        """Copy up to `want` bytes of input into Read_MapFile view.
        Returns byte count (>=0), or a negative error code.  EOF is 0."""
        copied = 0
        with self._cv:
            while copied < want:
                if self._eof_seen:
                    break
                slot = self._slots[self._consume]
                if slot.state == "free" or slot.state == "filling":
                    self._cv.wait(timeout=5.0)
                    if slot.state == "free" and not self._thread.is_alive() and not self._eof_seen:
                        # producer died unexpectedly
                        return -1 if copied == 0 else copied
                    continue
                if slot.state == "error":
                    if copied == 0:
                        return slot.error if slot.error < 0 else -1
                    break
                if slot.state == "eof_consumed":
                    self._eof_seen = True
                    break
                if slot.state == "eof":
                    avail = slot.length - slot.offset
                    if avail <= 0:
                        slot.state = "eof_consumed"
                        self._eof_seen = True
                        break
                    take = min(want - copied, avail)
                    view[copied:copied + take] = slot.buf[slot.offset:slot.offset + take]
                    slot.offset += take
                    copied += take
                    if slot.offset >= slot.length:
                        slot.state = "eof_consumed"
                        self._eof_seen = True
                    continue
                # state == ready
                avail = slot.length - slot.offset
                take = min(want - copied, avail)
                view[copied:copied + take] = slot.buf[slot.offset:slot.offset + take]
                slot.offset += take
                copied += take
                if slot.offset >= slot.length:
                    slot.state = "free"
                    slot.offset = 0
                    self._consume = (self._consume + 1) % 4
                    self._cv.notify_all()
                if copied >= want:
                    break
        return copied


# --------------------------------------------------------------------------
# Worker side (emulates cls-lolz_x64.exe mapping mode)
# --------------------------------------------------------------------------

class WorkerError(Exception):
    pass


class MockClsWorker:
    def __init__(self, registry: SimRegistry, argv: List[str], exe_dir: str,
                 loly_bin: str, ini_path: Optional[str],
                 decoder: Optional[Callable[[bytes], bytes]] = None,
                 temp_dir: Optional[str] = None):
        self.registry = registry
        self.argv = argv
        self.exe_dir = exe_dir
        self.loly_bin = loly_bin
        self.ini_path = ini_path
        self.decoder = decoder
        self.temp_dir = temp_dir
        self.trace: List[dict] = []
        self.worker_result: Optional[int] = None
        self.error: Optional[str] = None
        self.config: Optional[lc.ClsConfig] = None

    def _cmd_read(self, io: MappingView, io_ev: SimEvent, complete: SimEvent,
                  read_view: MappingView, read_size: int, n: int) -> Optional[bytes]:
        if n <= 0:
            return b""
        if n > read_size:
            n = read_size
        io.set_u32(0, 1)
        io.set_u32(4, n)
        io_ev.set()
        if complete.wait(30000) != WAIT_OBJECT_0:
            raise WorkerError("timeout waiting for IOCompleteEvent (cmd 1)")
        r = io.i32(8)
        if r < 0:
            raise WorkerError(f"DLL read error {r}")
        if r > n:
            raise WorkerError(f"DLL returned {r} > requested {n}")
        data = bytes(read_view[:r])
        self.trace.append({"event": "worker_cmd1", "request": n, "result": r})
        return data

    def _cmd_write(self, io: MappingView, io_ev: SimEvent, complete: SimEvent,
                   write_view: MappingView, write_size: int, data: bytes) -> int:
        if len(data) > write_size:
            raise WorkerError("output chunk exceeds Write_MapFile size")
        io.set_u32(0, 2)
        io.set_u32(4, len(data))
        write_view[0:len(data)] = data
        io_ev.set()
        if complete.wait(30000) != WAIT_OBJECT_0:
            raise WorkerError("timeout waiting for IOCompleteEvent (cmd 2)")
        r = io.i32(8)
        self.trace.append({"event": "worker_cmd2", "length": len(data), "return": r})
        if r < 0:
            raise WorkerError(f"DLL write callback error {r}")
        return r

    def _cmd_finish(self, io: MappingView, io_ev: SimEvent, complete: SimEvent,
                    result: int) -> None:
        io.set_u32(0, 3)
        io.set_i32(4, result)
        io_ev.set()
        if complete.wait(30000) != WAIT_OBJECT_0:
            raise WorkerError("timeout waiting for IOCompleteEvent (cmd 3)")
        self.trace.append({"event": "worker_cmd3", "result": result})

    def run(self) -> None:
        argv = self.argv
        exe = os.path.basename(argv[0]) if argv else ""
        stem = os.path.splitext(exe)[0]
        if not stem.startswith("cls-") or len(stem) <= 8 or stem[-4:] not in ("_x86", "_x64"):
            self.error = f"invalid CLS worker exe name {exe!r}"
            return
        base = stem[:-4]
        section = stem[4:-4]
        suffix = None
        direction = None
        overrides: Dict[str, str] = {}
        for tok in argv[1:]:
            if tok.startswith("-idx=") and len(tok) >= 7:
                suffix = tok[5:7]
            elif tok in ("d", "e"):
                direction = tok
        overrides = lc.parse_cls_ini_overrides(argv[1:])
        # The original always reads <exe dir>\CLS.ini (section derived from exe).
        ini = self.ini_path if self.ini_path is not None else os.path.join(self.exe_dir, "CLS.ini")
        self.config = lc.load_cls_config(argv[0], ini, section, overrides)
        self.trace.append({
            "event": "worker_ctx", "base": base, "section": section,
            "suffix": suffix, "direction": direction, "overrides": overrides,
        })
        if suffix is None or len(suffix) < 2:
            self.error = "worker invoked without -idx=NN"
            return

        io_ev = self.registry.open_event("IOEvent_" + base + suffix)
        complete = self.registry.open_event("IOCompleteEvent_" + base + suffix)
        io_map = self.registry.open_mapping("IO_MapFile_" + base + suffix, IO_MAP_SIZE)
        if io_ev is None or complete is None or io_map is None:
            self.error = "cannot open DLL i/o events or IO map"
            return

        read_size = int(self.config.values["transfer_ReadBufsize"])
        write_size = int(self.config.values["transfer_WriteBufsize"])
        bufsize = min(int(self.config.values["Bufsize"]), HANDSHAKE_CAP)

        read_name = "Global\\Read_MapFile_" + base + suffix
        write_name = "Global\\Write_MapFile_" + base + suffix
        read_view = self.registry.create_mapping(read_name, read_size)
        write_view = self.registry.create_mapping(write_name, write_size)

        # Handshake: map[0]=Bufsize, map[4]=ReadBufsize, map[8]=WriteBufsize
        io_map.set_u32(0, bufsize)
        io_map.set_u32(4, read_size)
        io_map.set_u32(8, write_size)
        io_ev.set()
        if complete.wait(30000) != WAIT_OBJECT_0:
            self.error = "timeout waiting for handshake ack"
            return
        self.trace.append({
            "event": "worker_handshake", "bufsize": bufsize,
            "read_bufsize": read_size, "write_bufsize": write_size,
        })

        result = 0
        try:
            # Read 9-byte header, then stream chunks <= transfer_ReadBufsize.
            header = self._cmd_read(io_map, io_ev, complete, read_view, read_size, 9)
            if header is None or len(header) != 9:
                raise WorkerError("short stream header")
            compressed = bytearray(header)
            while True:
                chunk = self._cmd_read(io_map, io_ev, complete, read_view, read_size, read_size)
                if chunk is None:
                    raise WorkerError("read returned None")
                if not chunk:
                    break
                compressed.extend(chunk)
            if self.decoder is not None:
                output = self.decoder(bytes(compressed))
            else:
                output = self._decode_with_loly(bytes(compressed))
            off = 0
            while off < len(output):
                part = output[off:off + write_size]
                self._cmd_write(io_map, io_ev, complete, write_view, write_size, part)
                off += len(part)
        except Exception as e:  # decode error or protocol error
            self.error = str(e)
            result = -1
        self.worker_result = result
        try:
            self._cmd_finish(io_map, io_ev, complete, result)
        except Exception as e:
            self.error = (self.error + "; " if self.error else "") + str(e)

    def _decode_with_loly(self, compressed: bytes) -> bytes:
        td = self.temp_dir or tempfile.mkdtemp(prefix="loly-cls-mock-")
        cleanup = self.temp_dir is None
        try:
            in_path = os.path.join(td, "stream.lolz")
            out_path = os.path.join(td, "decoded.bin")
            with open(in_path, "wb") as f:
                f.write(compressed)
            cmd = [self.loly_bin, "x", "-f", "--max-output=0", "--output", out_path, "--", in_path]
            p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if p.returncode != 0:
                err = p.stderr.decode("utf-8", "replace").strip()
                raise WorkerError(f"loly x failed (rc={p.returncode}): {err}")
            if not os.path.exists(out_path):
                return b""
            with open(out_path, "rb") as f:
                return f.read()
        finally:
            if cleanup:
                shutil.rmtree(td, ignore_errors=True)


# --------------------------------------------------------------------------
# DLL side (emulates cls-lolz.dll ClsMain + service loop)
# --------------------------------------------------------------------------

class SimulationResult:
    def __init__(self) -> None:
        self.return_value: int = -1
        self.success: bool = False
        self.output: bytes = b""
        self.handshake: Optional[Tuple[int, int, int]] = None
        self.slot_size: int = 0
        self.suffix: str = ""
        self.base: str = "cls-lolz"
        self.section: str = "lolz"
        self.launched_argv: List[str] = []
        self.launched_cwd: str = ""
        self.trace: List[dict] = []
        self.cls_config: Optional[dict] = None
        self.worker_trace: List[dict] = []
        self.worker_error: Optional[str] = None
        self.callback_read_sizes: List[int] = []
        self.callback_write_sizes: List[int] = []
        self.input_cmd_sizes: List[int] = []
        self.output_cmd_sizes: List[int] = []
        self.error: Optional[str] = None


class ClsBridgeSimulator:
    """Emulates ClsMain(op, callback, instance) over the simulated protocol."""

    def __init__(self, registry: SimRegistry, stream_source: bytes,
                 ini_path: Optional[str] = None, exe_dir: Optional[str] = None,
                 base: str = "cls-lolz", section: str = "lolz", arch: str = "x64",
                 loly_bin: Optional[str] = None,
                 decoder: Optional[Callable[[bytes], bytes]] = None,
                 timeout_ms: int = 30000,
                 extra_worker_args: Optional[List[str]] = None,
                 temp_dir: Optional[str] = None,
                 result: Optional[SimulationResult] = None):
        self.registry = registry
        self.stream_source = stream_source
        self.ini_path = ini_path
        self.base = base
        self.section = section
        self.arch = arch
        self.loly_bin = loly_bin or lc.default_loly_bin()
        self.decoder = decoder
        self.timeout_ms = timeout_ms
        self.extra_worker_args = list(extra_worker_args or [])
        self.result = result or SimulationResult()
        self.exe_dir = exe_dir or tempfile.mkdtemp(prefix="loly-cls-exedir-")
        self._own_exe_dir = exe_dir is None
        self.temp_dir = temp_dir
        self._worker: Optional[MockClsWorker] = None
        self._worker_thread: Optional[threading.Thread] = None
        self._ring: Optional[RingReader] = None

    def cleanup(self) -> None:
        if self._ring is not None:
            try:
                self._ring.stop()
            except Exception:
                pass
        if self._own_exe_dir:
            shutil.rmtree(self.exe_dir, ignore_errors=True)

    def cls_main(self, op: int, callback: Callable, instance) -> int:
        res = self.result
        res.base = self.base
        res.section = self.section
        if op in (CLS_INIT, CLS_DONE):
            return 0
        if op not in (CLS_COMPRESS, CLS_DECOMPRESS):
            return CLS_ERROR_NOT_IMPLEMENTED
        try:
            return self._run(callback, instance, op)
        finally:
            self.cleanup()

    def _probe_suffix(self) -> str:
        for n in range(100):
            suffix = f"{n:02d}"
            if not self.registry.event_exists("IOEvent_" + self.base + suffix):
                return suffix
        raise WorkerError("no free IOEvent suffix 00..99")

    def _run(self, callback: Callable, instance, op: int) -> int:
        res = self.result
        trace = res.trace
        try:
            suffix = self._probe_suffix()
            res.suffix = suffix
        except WorkerError as e:
            res.error = str(e)
            return -1
        base = self.base
        io_ev = self.registry.create_event("IOEvent_" + base + suffix, True)
        complete = self.registry.create_event("IOCompleteEvent_" + base + suffix, True)
        io_map = self.registry.create_mapping("IO_MapFile_" + base + suffix, IO_MAP_SIZE)
        exe_name = base + ("_x64" if self.arch == "x64" else "_x86") + ".exe"
        exe_path = os.path.join(self.exe_dir, exe_name)
        direction = "d" if op == CLS_DECOMPRESS else "e"
        argv = [exe_path, direction, "-", "-", "-idx=" + suffix] + self.extra_worker_args
        res.launched_argv = argv
        res.launched_cwd = self.exe_dir
        trace.append({"event": "launch", "argv": argv, "cwd": self.exe_dir})

        worker = MockClsWorker(self.registry, argv, self.exe_dir, self.loly_bin,
                               self.ini_path, self.decoder, self.temp_dir)
        self._worker = worker
        wthread = threading.Thread(target=worker.run, name="cls-worker-sim", daemon=True)
        self._worker_thread = wthread
        wthread.start()

        # DLL waits up to 30s for the worker handshake on IOEvent.
        deadline = time.monotonic() + self.timeout_ms / 1000.0
        got = False
        while True:
            remaining_ms = int(max(0.0, (deadline - time.monotonic()) * 1000))
            rc = io_ev.wait(min(50, remaining_ms) if remaining_ms > 0 else 0)
            if rc == WAIT_OBJECT_0:
                got = True
                break
            if not wthread.is_alive():
                res.error = "worker exited before handshake: " + (worker.error or "unknown error")
                return -1
            if time.monotonic() >= deadline:
                res.error = "worker did not respond within 30 s"
                return -1
        if not got:
            return -1

        hs_buf = io_map.u32(0)
        hs_read = io_map.u32(4)
        hs_write = io_map.u32(8)
        res.handshake = (hs_buf, hs_read, hs_write)
        trace.append({"event": "handshake", "bufsize": hs_buf, "read": hs_read, "write": hs_write})
        complete.set()

        read_view = self.registry.open_mapping("Global\\Read_MapFile_" + base + suffix, hs_read)
        write_view = self.registry.open_mapping("Global\\Write_MapFile_" + base + suffix, hs_write)
        if read_view is None or write_view is None:
            res.error = "worker did not create Global Read/Write mappings"
            return -1
        if hs_buf <= 0 or hs_read <= 0 or hs_write <= 0:
            res.error = "invalid handshake sizes"
            return -1
        slot_size = hs_buf >> 2
        res.slot_size = slot_size

        # Source reader state is independent of callback invocations.
        source = _BytesSource(self.stream_source)

        def read_cb(inst, cbop, ptr, n):
            if cbop != CLS_FULL_READ:
                return -1
            res.callback_read_sizes.append(n)
            return source.read_into(ptr, n)

        self._ring = RingReader(slot_size, read_cb, instance, self.registry, trace)
        self._ring.start()

        out_chunks: List[bytes] = []
        write_error: List[int] = []

        def write_cb(inst, cbop, ptr, n):
            if cbop != CLS_FULL_WRITE:
                return -1
            res.callback_write_sizes.append(n)
            data = bytes(ptr[:n])
            out_chunks.append(data)
            return n

        finished = False
        result_value = -1
        service_deadline = time.monotonic() + max(60.0, self.timeout_ms / 1000.0 * 2)
        while not finished:
            rc = io_ev.wait(100)
            if rc == WAIT_TIMEOUT:
                if not wthread.is_alive() and not finished:
                    # Watcher thread synthetic finish: map[4] = -1, map[0] = 3.
                    trace.append({"event": "watcher_synthetic_finish", "result": -1})
                    io_map.set_i32(4, -1)
                    io_map.set_u32(0, 3)
                    io_map.set_u32(8, 0)
                    result_value = -1
                    finished = True
                    break
                if time.monotonic() > service_deadline:
                    res.error = "service loop timeout waiting for worker command"
                    return -1
                continue
            cmd = io_map.u32(0)
            arg = io_map.i32(4) if cmd == 3 else io_map.u32(4)
            if cmd == 1:
                n = arg if isinstance(arg, int) else 0
                if n < 0:
                    n = 0
                if n > hs_read:
                    n = hs_read
                copied = self._ring.read_into(read_view, n)
                if copied < 0:
                    io_map.set_i32(8, copied)
                else:
                    io_map.set_u32(8, copied)
                res.input_cmd_sizes.append(n)
                trace.append({"event": "cmd1", "request": n, "result": copied})
                complete.set()
                continue
            if cmd == 2:
                n = arg if isinstance(arg, int) else 0
                if n < 0 or n > hs_write:
                    io_map.set_i32(8, -1)
                    trace.append({"event": "cmd2", "length": n, "return": -1})
                    complete.set()
                    continue
                ret = write_cb(instance, CLS_FULL_WRITE, write_view, n)
                try:
                    ret = int(ret)
                except Exception:
                    ret = -1
                io_map.set_i32(8, ret)
                res.output_cmd_sizes.append(n)
                trace.append({"event": "cmd2", "length": n, "return": ret})
                complete.set()
                continue
            if cmd == 3:
                result_value = _rd_i32(io_map.buf, 4)
                io_map.set_u32(8, 0)
                trace.append({"event": "cmd3", "result": result_value})
                complete.set()
                finished = True
                continue
            trace.append({"event": "unknown_cmd", "cmd": cmd, "arg": arg})
            complete.set()

        wthread.join(timeout=2.0)
        self._ring.stop()
        res.output = b"".join(out_chunks)
        res.return_value = result_value
        res.success = result_value == 0 and worker.worker_result == 0
        res.worker_trace = worker.trace
        res.worker_error = worker.error
        if worker.config is not None:
            res.cls_config = worker.config.to_json()
        return result_value


class _BytesSource:
    def __init__(self, data: bytes):
        self.data = data
        self.pos = 0
        self.lock = threading.Lock()

    def read_into(self, ptr, n: int) -> int:
        with self.lock:
            if self.pos >= len(self.data):
                return 0
            k = min(n, len(self.data) - self.pos)
            ptr[0:k] = self.data[self.pos:self.pos + k]
            self.pos += k
            return k


def run_simulation(stream_bytes: bytes, *, ini_path: Optional[str] = None,
                   extra_worker_args: Optional[List[str]] = None,
                   op: int = CLS_DECOMPRESS,
                   decoder: Optional[Callable[[bytes], bytes]] = None,
                   loly_bin: Optional[str] = None,
                   exe_dir: Optional[str] = None,
                   temp_dir: Optional[str] = None,
                   timeout_ms: int = 30000,
                   ini_text: Optional[str] = None,
                   ini_name: str = "lolz") -> SimulationResult:
    """Run a full simulated ClsMain decompress round-trip."""
    registry = SimRegistry()
    tmp_ini_dir = None
    if ini_text is not None:
        tmp_ini_dir = tempfile.mkdtemp(prefix="loly-cls-ini-")
        ini_path = os.path.join(tmp_ini_dir, "CLS.ini")
        with open(ini_path, "w", encoding="utf-8") as f:
            f.write(ini_text)
    if exe_dir is None:
        exe_dir = tempfile.mkdtemp(prefix="loly-cls-exedir-")
        own_exe = True
    else:
        own_exe = False
    # ensure worker sees the exe path in its directory (only name matters)
    result = SimulationResult()
    try:
        bridge = ClsBridgeSimulator(
            registry, stream_bytes, ini_path=ini_path, exe_dir=exe_dir,
            loly_bin=loly_bin, decoder=decoder, timeout_ms=timeout_ms,
            extra_worker_args=extra_worker_args, temp_dir=temp_dir, result=result,
            section=ini_name,
        )
        inst = {"output": []}
        rc = bridge.cls_main(op, lambda i, o, p, n: n, inst)
        result.return_value = rc
        # bridge sets result fields; success already set inside _run
        return result
    finally:
        if own_exe:
            shutil.rmtree(exe_dir, ignore_errors=True)
        if tmp_ini_dir:
            shutil.rmtree(tmp_ini_dir, ignore_errors=True)


# --------------------------------------------------------------------------
# Self-tests
# --------------------------------------------------------------------------

SHIPPED_STYLE_INI = """\
[Srep]
Bufsize=24m
transfer_ReadBufSize=512k
transfer_WriteBufSize=512k
Memory=80%-512m
TempPath=.\\

[lolz]
Bufsize=512k
transfer_ReadBufSize=512k
transfer_WriteBufSize=512k
MaxThreadsUsage=75%
MaxMemoryUsage=75%
ldmfTempPath=.\\
ldmfMaxMemoryUsage=32m
ldmfDeleteTmp=0
"""


def _check(cond: bool, label: str, failures: List[str]) -> None:
    if cond:
        print(f"PASS  {label}")
    else:
        print(f"FAIL  {label}")
        failures.append(label)


def _make_stream(loly_bin: str, data: bytes, tmpdir: str, level: int = 1) -> bytes:
    inp = os.path.join(tmpdir, "input.bin")
    out = os.path.join(tmpdir, "input.lolz")
    with open(inp, "wb") as f:
        f.write(data)
    cmd = [loly_bin, "a", "-q", "-f", f"--level={level}", "--output", out, "--", inp]
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise RuntimeError(f"loly a failed rc={p.returncode}: {p.stderr.decode('utf-8','replace')}")
    with open(out, "rb") as f:
        return f.read()


def run_tests() -> int:
    failures: List[str] = []
    loly_bin = lc.default_loly_bin()
    print(f"loly binary: {loly_bin}")
    work = tempfile.mkdtemp(prefix="loly-cls-mock-test-")
    try:
        # 1. CLS.ini parsing / defaults / floors / CLI overrides
        cfg = lc.load_cls_config("cls-lolz_x64.exe", None, "lolz")
        _check(cfg.values["Bufsize"] == 1024 * 1024, "missing CLS.ini: default Bufsize 1024k", failures)
        _check(cfg.values["transfer_ReadBufsize"] == 512 * 1024, "default ReadBufsize 512k", failures)
        _check(cfg.values["transfer_WriteBufsize"] == 1024 * 1024, "default WriteBufsize 1024k", failures)
        _check(cfg.values["ldmfDeleteTmp"] is True, "missing CLS.ini: ldmfDeleteTmp defaults true", failures)

        ini_path = os.path.join(work, "CLS.ini")
        with open(ini_path, "w", encoding="utf-8") as f:
            f.write(SHIPPED_STYLE_INI)
        cfg2 = lc.load_cls_config("cls-lolz_x64.exe", ini_path, "lolz")
        _check(cfg2.values["Bufsize"] == 0x80000, "shipped CLS.ini: Bufsize=512k", failures)
        _check(cfg2.values["transfer_ReadBufsize"] == 0x80000, "shipped CLS.ini: Read=512k", failures)
        _check(cfg2.values["transfer_WriteBufsize"] == 0x80000, "shipped CLS.ini: Write=512k", failures)
        _check(cfg2.values["ldmfTempPath"] == ".\\", "shipped CLS.ini: ldmfTempPath=.\\", failures)
        _check(cfg2.values["ldmfDeleteTmp"] is False, "shipped CLS.ini: ldmfDeleteTmp=0", failures)

        cfg3 = lc.load_cls_config("cls-lolz_x64.exe", ini_path, "lolz",
                                  {"Bufsize": "64k", "transfer_ReadBufsize": "32k",
                                   "transfer_WriteBufsize": "2m"})
        _check(cfg3.values["Bufsize"] == 0x80000, "CLI override Bufsize below floor clamps to 512k", failures)
        _check(cfg3.values["transfer_ReadBufsize"] == 0x10000, "CLI override Read below floor clamps 64k", failures)
        _check(cfg3.values["transfer_WriteBufsize"] == 2 * 1024 * 1024, "CLI override Write=2m", failures)

        ov = lc.parse_cls_ini_overrides(["d", "-", "-", "-idx=07", "-Bufsize=1m", "-transfer_ReadBufsize=64k"])
        _check(ov.get("Bufsize") == "1m" and ov.get("transfer_ReadBufsize") == "64k",
               "CLS CLI overrides attached with =" , failures)
        ov2 = lc.parse_cls_ini_overrides(["-Bufsize1m", "-MaxThreadsUsage50%"])
        _check(ov2.get("Bufsize") == "1m" and ov2.get("MaxThreadsUsage") == "50%",
               "CLS CLI overrides without =", failures)

        # 2. ClsMain op dispatch returns (op 1/2 -> 0, op 5 -> -2) without worker
        reg0 = SimRegistry()
        br = ClsBridgeSimulator(reg0, b"", exe_dir=work)
        _check(br.cls_main(CLS_INIT, lambda *a: 0, None) == 0, "ClsMain op 1 (INIT) returns 0", failures)
        _check(br.cls_main(CLS_DONE, lambda *a: 0, None) == 0, "ClsMain op 2 (DONE) returns 0", failures)
        _check(br.cls_main(CLS_PREPARE_METHOD, lambda *a: 0, None) == -2,
               "ClsMain op 5 returns -2 (not implemented)", failures)

        # 3. End-to-end protocol + real loly decode with shipped-style buffers
        payload = bytes((i * 37 + (i >> 3) * 11) & 0xFF for i in range(150000))
        payload = payload + b"loly cls mock protocol data " * 600
        stream = _make_stream(loly_bin, payload, work, level=1)
        _check(len(stream) > 0 and stream[:3] == b"DH(", "built valid v22c4b stream via loly a", failures)

        # 512k mapping buffers; compressed and output are both < 512k here, so
        # one cmd1 for header + one/few body reads, one/few writes.
        r = run_simulation(stream, ini_text=SHIPPED_STYLE_INI, loly_bin=loly_bin, temp_dir=work)
        _check(r.success and r.return_value == 0, "simulated ClsMain decompress returns 0", failures)
        _check(r.handshake == (0x80000, 0x80000, 0x80000),
               f"handshake (Bufsize,Read,Write) = (512k,512k,512k), got {r.handshake}", failures)
        _check(r.slot_size == 0x20000, "ring slot size = Bufsize/4 = 128 KiB", failures)
        _check(r.launched_argv[0].endswith("cls-lolz_x64.exe") and
               r.launched_argv[1:5] == ["d", "-", "-", "-idx=" + r.suffix],
               f"DLL launches cls-lolz_x64.exe d - - -idx=NN: {r.launched_argv}", failures)
        _check(r.output == payload, "round-trip output byte-exact through loly x", failures)
        _check(any(e["event"] == "cmd1" for e in r.trace), "protocol used cmd1 input", failures)
        _check(any(e["event"] == "cmd2" for e in r.trace), "protocol used cmd2 output", failures)
        _check(r.trace[-1]["event"] == "cmd3" and r.trace[-1]["result"] == 0,
               "protocol finished with cmd3 result 0", failures)
        _check(r.worker_trace and r.worker_trace[-1]["event"] == "worker_cmd3",
               "worker sent finish", failures)
        _check(all(n <= 0x80000 for n in r.callback_read_sizes),
               "all callback reads <= slot size", failures)
        _check(all(n <= 0x80000 for n in r.output_cmd_sizes),
               "all cmd2 write chunks <= WriteBufsize", failures)

        # 4. Small transfer buffers (64 KiB floors) force multiple cmd1/cmd2
        big = bytes((i * 73 + 19) & 0xFF for i in range(700000))
        # ensure compressed stream > 64k: make data mostly incompressible
        import hashlib
        big = b"".join(hashlib.sha256(i.to_bytes(4, "little")).digest() for i in range(9000))
        big = big[:280000]
        stream_big = _make_stream(loly_bin, big, work, level=1)
        _check(len(stream_big) > 0x10000, f"incompressible stream >64k (len {len(stream_big)})", failures)
        small_ini = """\
[lolz]
Bufsize=512k
transfer_ReadBufSize=64k
transfer_WriteBufSize=64k
"""
        r2 = run_simulation(stream_big, ini_text=small_ini, loly_bin=loly_bin, temp_dir=work)
        _check(r2.success and r2.return_value == 0, "small 64k buffers: ClsMain returns 0", failures)
        _check(r2.handshake == (0x80000, 0x10000, 0x10000),
               f"small buffers handshake = (512k,64k,64k), got {r2.handshake}", failures)
        _check(r2.output == big, "small buffers: output byte-exact", failures)
        body_reads = [e for e in r2.trace if e["event"] == "cmd1" and e["request"] == 0x10000]
        _check(len(body_reads) >= 2, f"small ReadBufsize yields multiple cmd1 reads ({len(body_reads)})", failures)
        write_cmds = [e for e in r2.trace if e["event"] == "cmd2"]
        _check(len(write_cmds) >= 2, f"small WriteBufsize yields multiple cmd2 writes ({len(write_cmds)})", failures)
        _check(all(e["length"] <= 0x10000 for e in write_cmds), "all cmd2 chunks <= 64k", failures)
        _check(r2.input_cmd_sizes[0] == 9, "worker first cmd1 request is 9-byte header", failures)

        # 5. CLI override via extra worker argv (DLL normally emits no options,
        # but worker parser accepts attached overrides anywhere).
        r3 = run_simulation(stream, ini_text=SHIPPED_STYLE_INI, loly_bin=loly_bin,
                            extra_worker_args=["-Bufsize=1m", "-transfer_WriteBufsize=64k"],
                            temp_dir=work)
        _check(r3.success and r3.handshake == (0x100000, 0x80000, 0x10000),
               f"worker CLI overrides affect handshake sizes, got {r3.handshake}", failures)
        _check(r3.output == payload, "CLI override run output byte-exact", failures)
        _check(r3.suffix == "00", f"fresh registry chooses suffix 00, got {r3.suffix}", failures)

        # 6. Sequential / concurrent suffix allocation: two live bridges get 00, 01.
        reg = SimRegistry()
        reg.create_event("IOEvent_cls-lolz00", True)  # reserve 00 like a live DLL
        r6 = SimulationResult()
        b2 = ClsBridgeSimulator(reg, stream, ini_path=ini_path, exe_dir=work,
                                loly_bin=loly_bin, temp_dir=work, result=r6)
        rc = b2.cls_main(CLS_DECOMPRESS, lambda *a: 0, None)
        _check(rc == 0 and r6.suffix == "01", f"busy suffix 00 probes to 01 (got {r6.suffix})", failures)
        _check(r6.output == payload, "suffix 01 run output byte-exact", failures)

        # 7. Invalid stream: loly x rejects -> worker finishes with -1; DLL returns -1
        bad = bytes([0x44, 0x48, 0x28, 0x6E, 0x1F, 0x20, 0x00, 0x00, 0x01]) + b"\x00" * 20
        r7 = run_simulation(bad, ini_text=SHIPPED_STYLE_INI, loly_bin=loly_bin, temp_dir=work)
        _check(r7.return_value == -1 and not r7.success,
               f"invalid stream yields ClsMain result -1 (got {r7.return_value})", failures)
        _check(r7.output == b"", "invalid stream produces no output callback", failures)
        _check(any(e["event"] == "cmd3" and e["result"] == -1 for e in r7.trace),
               "worker sends cmd3 result -1 on decode failure", failures)

        # 8. op 3 (compress) uses 'e' in argv; original worker ignores direction
        # and decodes the same stream (documented vestigial mode char).
        r8 = run_simulation(stream, ini_text=SHIPPED_STYLE_INI, loly_bin=loly_bin,
                            op=CLS_COMPRESS, temp_dir=work)
        _check(r8.launched_argv[1] == "e", "op 3 launches worker with 'e'", failures)
        _check(r8.output == payload,
               "mock worker ignores e/d mode char and decodes stream (like original)", failures)

        # 9. CLS.ini percent parsing and thread clamp
        cfg4 = lc.load_cls_config("cls-lolz_x64.exe", ini_path, "lolz",
                                  {"MaxThreadsUsage": "200%", "MaxMemoryUsage": "1m"},
                                  cpu_count=8, available_memory=4 * 1024**3)
        _check(cfg4.values["MaxThreadsUsage"] == 8, "MaxThreadsUsage=200% clamps to CPU count 8", failures)
        _check(cfg4.values["MaxMemoryUsage"] == 0x2000000, "MaxMemoryUsage=1m clamps floor 32M", failures)
        cfg5 = lc.load_cls_config("cls-lolz_x64.exe", ini_path, "lolz",
                                  {"MaxThreadsUsage": "0%"}, cpu_count=8)
        _check(cfg5.values["MaxThreadsUsage"] == 1, "MaxThreadsUsage=0% clamps to 1", failures)

        # 10. ClsMain op with missing worker / worker failure fast -> -1 without hang
        # (simulated by passing an invalid exe name is internal to worker setup;
        #  here test an unreachable decoder callback)
        def bad_decoder(_c):
            raise RuntimeError("synthetic decode error")
        r10 = run_simulation(stream, ini_text=SHIPPED_STYLE_INI, loly_bin=loly_bin,
                             decoder=bad_decoder, temp_dir=work)
        _check(r10.return_value == -1 and r10.worker_error is not None,
               "worker decode exception maps to result -1", failures)

    finally:
        shutil.rmtree(work, ignore_errors=True)

    print()
    if failures:
        print(f"FAILED {len(failures)} test(s):")
        for f in failures:
            print("  -", f)
        return 1
    print("All cls_protocol_mock tests passed.")
    return 0


def main(argv: Optional[Sequence[str]] = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    if not argv or "--test" in argv:
        return run_tests()
    if "--help" in argv or "-h" in argv:
        print("usage: cls_protocol_mock.py [--test]")
        print("  --test  run the Linux protocol simulation self-tests")
        return 0
    print("usage: cls_protocol_mock.py [--test]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
