#!/usr/bin/env python3
"""
legacy_cli.py -- prototype legacy compatibility layer for loly (lolz v22c4b).

Translates the original positional command lines into the modern `loly` CLI:

  lolz_x64.exe [legacy options...] INPUT OUTPUT
      -> loly a [--output OUTPUT] [codec switches] INPUT

  cls-lolz_x64.exe [CLS.ini overrides...] INPUT OUTPUT
      -> loly x [--output OUTPUT] [--max-output=0] INPUT

The script is intentionally dependency-free (Python stdlib only) and lives
outside the production sources: see docs/compat.md for the requirement matrix,
mapping rules, CLS transfer-mode analysis and the recommended FPC/C design.

Invocation as `lolz_x64.exe`, `cls-lolz_x64.exe`, `cls-lolz_x86.exe` (wrapper
scripts in this directory) selects the mode from argv[0].  Explicit:
`legacy_cli.py --mode pack|unpack ...`.

The CLS mapping/transfer mode (`cls-lolz_x64.exe d - - -idx=NN`) needs Win32
named events and file mappings; for that mode this Linux prototype recognises
the invocation and reports the limitation.  `cls_protocol_mock.py` simulates
the complete wire protocol and exercises it with the real loly decoder.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys
from typing import Dict, List, Optional, Sequence, Tuple


# --------------------------------------------------------------------------
# Constants and small helpers
# --------------------------------------------------------------------------

LOLY_VERSION = "0.5.2"
EXIT_OK = 0
EXIT_FILE_ERROR = 1
EXIT_USAGE_ERROR = 2
EXIT_INTERNAL_ERROR = 3

# CLS.ini defaults/limits (docs/re/x86-and-cls.md section 2.4)
CLS_DEFAULT_BUFSIZE = "1024k"
CLS_DEFAULT_READ_BUFSIZE = "512k"
CLS_DEFAULT_WRITE_BUFSIZE = "1024k"
CLS_DEFAULT_MAX_THREADS = "75%"
CLS_DEFAULT_MAX_MEMORY = "75%"
CLS_DEFAULT_LDMF_MAX_MEMORY = "75%"
CLS_DEFAULT_DELETE_TMP = "1"  # missing key means 1 in the original worker

CLS_FLOOR_BUFSIZE = 0x80000        # 512 KiB
CLS_CAP_BUFSIZE = 0x10000000       # 256 MiB (handshake clamp)
CLS_FLOOR_TRANSFER = 0x10000       # 64 KiB
CLS_FLOOR_MEMORY = 0x2000000       # 32 MiB

CLS_KEYS = [
    "Bufsize",
    "transfer_ReadBufsize",
    "transfer_WriteBufsize",
    "MaxThreadsUsage",
    "MaxMemoryUsage",
    "ldmfTempPath",
    "ldmfMaxMemoryUsage",
    "ldmfDeleteTmp",
]

# Original defaults of the packer options relevant to mapping.
PACK_DEFAULTS = {
    "dict_mb": 64,
    "threads": 1,
    "lmode": 0,
    "block_mb": 32,
    "parser_paths": 4,
    "oh": 12,
    "os": 8,
    "fba": 256,
    "fbb": 0,
    "ldmf": 1,
    "ldl": 8,
    "lde": 0,
    "ldc": 1,
    "detect": 1,
    # detection sub-flags
    "dt": 1,
    "dtw": 1,
    "dtp": 1,
    "dtb": 0,
    "dto": 1,
    "dta": 0,
    "dtm": 1,
    "dtf": 0,
    "dtd": 1,
    # accepted but not mapped to the modern CLI
    "cm": 1,
    "pc": 2,
    "dmx": 3,
    "dmy": 4,
    "gm": 0,
    "al": 1,
    "slow_x": 0,
    "ac": 0,
    "mc": 128,
    "bc": 4,
    "bm": 4,
    "blo": 8,
    "blr": 4,
    "bll": 8,
    "lm": 0,
    "rt": 0,
    "rd_mb": 64,
    "rmc": 256,
    "mtb": 32,
    "ldmf_raw": 1,
}


class CliError(Exception):
    def __init__(self, message: str, code: int = EXIT_USAGE_ERROR):
        super().__init__(message)
        self.message = message
        self.code = code


class UsageError(CliError):
    def __init__(self, message: str):
        super().__init__(message, EXIT_USAGE_ERROR)


class FileError(CliError):
    def __init__(self, message: str):
        super().__init__(message, EXIT_FILE_ERROR)


def c_atoi(text: str) -> int:
    """C atoi-like decimal prefix conversion (leading whitespace/sign, stops at
    the first non-digit).  The original packer uses atoi/strtol-style parsing
    for every option value and discards any trailing text (e.g. the 'm' in
    `-d16m` or the `:mt3` in `-mtt0:mt3:d64m`)."""
    s = text.lstrip(" \t\r\n\f\v")
    sign = 1
    if s.startswith("+"):
        s = s[1:]
    elif s.startswith("-"):
        sign = -1
        s = s[1:]
    i = 0
    while i < len(s) and "0" <= s[i] <= "9":
        i += 1
    if i == 0:
        return 0
    try:
        return sign * int(s[:i], 10)
    except ValueError:
        return 0


def clamp(v: int, lo: int, hi: int) -> int:
    return lo if v < lo else hi if v > hi else v


def _available_memory_bytes() -> int:
    """Best-effort host available-memory estimate for percent CLS.ini values.

    The original uses GlobalMemoryStatusEx (min of available physical and
    virtual memory).  Here we only need a plausible base because the parser
    values are informational in the Linux prototype and the handshake sizes
    use the byte/k/m forms.  Tests can override with LOLY_COMPAT_MEM_AVAIL."""
    override = os.environ.get("LOLY_COMPAT_MEM_AVAIL")
    if override:
        try:
            return max(0, int(override, 10))
        except ValueError:
            pass
    try:
        pages = os.sysconf("SC_AVPHYS_PAGES")
        page_size = os.sysconf("SC_PAGE_SIZE")
        if pages > 0 and page_size > 0:
            return pages * page_size
    except (ValueError, OSError):
        pass
    try:
        with open("/proc/meminfo", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("MemAvailable:"):
                    parts = line.split()
                    if len(parts) >= 2:
                        return int(parts[1]) * 1024
    except (OSError, ValueError):
        pass
    return 4 * 1024 * 1024 * 1024  # deterministic fallback


def parse_cls_size(value: str, base: int, floor: int = 0) -> int:
    """Parse the CLS.ini / CLS CLI numeric syntax: decimal integer with
    optional k/K, m/M, g/G suffix or %/p percentage (clamped to 100% of base),
    then clamp against `floor`."""
    m = re.match(r"\s*([+-]?\d+)\s*([kKmMgG%pP]?)", value or "")
    if not m:
        n = 0
    else:
        try:
            n = int(m.group(1), 10)
        except ValueError:
            n = 0
        suffix = m.group(2).lower()
        if suffix == "k":
            n *= 1024
        elif suffix == "m":
            n *= 1024 * 1024
        elif suffix == "g":
            n *= 1024 * 1024 * 1024
        elif suffix in ("%", "p"):
            pct = clamp(n, 0, 100)
            n = (base * pct) // 100
    if n < floor:
        n = floor
    return n


def parse_cls_threads_usage(value: str, cpu_count: int, floor: int = 0) -> int:
    m = re.match(r"\s*([+-]?\d+)\s*([kKmMgG%pP]?)", value or "")
    n = 0
    suffix = ""
    if m:
        try:
            n = int(m.group(1), 10)
        except ValueError:
            n = 0
        suffix = m.group(2).lower()
    if suffix in ("%", "p"):
        pct = clamp(n, 0, 100)
        n = (cpu_count * pct) // 100
    elif suffix:
        # helper is a percent-capable parser; a byte suffix is unusual here
        n = n  # keep integer value
    if n < floor:
        n = floor
    return clamp(n, 1, max(1, cpu_count))


def normalize_ldmf_temp_path(value: str) -> str:
    if not value:
        return ""
    if not (value.endswith("\\") or value.endswith("/")):
        value += "\\"
    return value


class ClsConfig:
    """Parsed/effective CLS.ini configuration for section `[lolz]`."""

    def __init__(self, raw: Dict[str, str], values: Dict[str, object],
                 source: Optional[str] = None):
        self.raw = raw
        self.values = values
        self.source = source

    def to_json(self) -> Dict[str, object]:
        return {
            "source": self.source,
            "raw": dict(self.raw),
            "values": {
                "Bufsize": self.values["Bufsize"],
                "transfer_ReadBufsize": self.values["transfer_ReadBufsize"],
                "transfer_WriteBufsize": self.values["transfer_WriteBufsize"],
                "MaxThreadsUsage": self.values["MaxThreadsUsage"],
                "MaxMemoryUsage": self.values["MaxMemoryUsage"],
                "ldmfTempPath": self.values["ldmfTempPath"],
                "ldmfMaxMemoryUsage": self.values["ldmfMaxMemoryUsage"],
                "ldmfDeleteTmp": self.values["ldmfDeleteTmp"],
            },
        }


_CLS_KEY_LOOKUP = {k.lower(): k for k in CLS_KEYS}


def parse_cls_ini_overrides(tokens: Sequence[str]) -> Dict[str, str]:
    """Extract CLS.ini key overrides from worker CLI tokens.

    Original syntax: a token starting with '-' followed by the key name,
    optionally `=`s, then the value attached in the same token
    (`-Bufsize=512k`, `-Bufsize512k`).  The original compares CLI key names
    case-sensitively and expects the lowercase `s` spelling
    `transfer_ReadBufsize`; we accept case-insensitive key names as a small
    compatibility improvement (documented in docs/compat.md).
    """
    out: Dict[str, str] = {}
    keys = sorted(CLS_KEYS, key=len, reverse=True)
    for tok in tokens:
        if not tok.startswith("-") or tok.startswith("--") or tok == "-":
            continue
        body = tok[1:]
        low = body.lower()
        for key in keys:
            kl = key.lower()
            if low.startswith(kl):
                rest = body[len(key):]
                # Skip one or more '=' (the original matcher skips '=' chars)
                rest = rest.lstrip("=")
                out[_CLS_KEY_LOOKUP[kl]] = rest
                break
    return out


def parse_ini_section_text(text: str, wanted_section: str) -> Dict[str, str]:
    """Tiny INI parser sufficient for CLS.ini/arc.ini (case-insensitive
    section/key like GetPrivateProfileString; comments ; and #)."""
    wanted = wanted_section.lower()
    section = None
    out: Dict[str, str] = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith(";") or line.startswith("#"):
            continue
        if line.startswith("[") and "]" in line:
            section = line[1:line.index("]")].strip().lower()
            continue
        if section != wanted or "=" not in line:
            continue
        k, v = line.split("=", 1)
        out[k.strip().lower()] = v.strip()
    return out


def derive_exe_names(exe_path: Optional[str]) -> Tuple[str, str]:
    """Return (base, section) matching the original naming conventions.

    cls-lolz_x64.exe -> base 'cls-lolz', section 'lolz'.  Anything else falls
    back to base 'cls-lolz' / section 'lolz' (overridable with --section)."""
    if not exe_path:
        return "cls-lolz", "lolz"
    stem = os.path.splitext(os.path.basename(exe_path))[0]
    if stem.lower().startswith("cls-") and len(stem) > 8:
        base = stem[:-4]
        section = stem[4:-4]
        if base and section:
            return base, section
    return "cls-lolz", "lolz"


def find_cls_ini(exe_path: Optional[str], explicit: Optional[str]) -> Optional[str]:
    if explicit:
        return explicit
    env = os.environ.get("LOLY_COMPAT_CLS_INI")
    if env:
        return env
    candidates: List[str] = []
    if exe_path:
        exe_dir = os.path.dirname(os.path.abspath(exe_path))
        candidates.append(os.path.join(exe_dir, "CLS.ini"))
    else:
        candidates.append(os.path.join(os.path.dirname(os.path.abspath(sys.argv[0])), "CLS.ini"))
    # Convenience fallback for scripts that run a wrapper from a directory
    # holding their CLS.ini (the original only checks the exe directory).
    candidates.append(os.path.join(os.getcwd(), "CLS.ini"))
    for c in candidates:
        if os.path.isfile(c):
            return c
    return None


def load_cls_config(exe_path: Optional[str], explicit_ini: Optional[str],
                     section: str, overrides: Optional[Dict[str, str]] = None,
                     cpu_count: Optional[int] = None,
                     available_memory: Optional[int] = None) -> ClsConfig:
    ini_path = find_cls_ini(exe_path, explicit_ini)
    raw: Dict[str, str] = {
        "Bufsize": CLS_DEFAULT_BUFSIZE,
        "transfer_ReadBufsize": CLS_DEFAULT_READ_BUFSIZE,
        "transfer_WriteBufsize": CLS_DEFAULT_WRITE_BUFSIZE,
        "MaxThreadsUsage": CLS_DEFAULT_MAX_THREADS,
        "MaxMemoryUsage": CLS_DEFAULT_MAX_MEMORY,
        "ldmfTempPath": "",
        "ldmfMaxMemoryUsage": CLS_DEFAULT_LDMF_MAX_MEMORY,
        "ldmfDeleteTmp": CLS_DEFAULT_DELETE_TMP,
    }
    source = None
    if ini_path:
        try:
            with open(ini_path, "r", encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            text = ""
        if text:
            source = ini_path
            sec = parse_ini_section_text(text, section)
            for key in CLS_KEYS:
                kl = key.lower()
                if kl in sec:
                    raw[key] = sec[kl]
                # a missing ldmfDeleteTmp keeps default 1
    if overrides:
        for key, val in overrides.items():
            if key in raw:
                raw[key] = val
    cpu = cpu_count if cpu_count is not None else (os.cpu_count() or 1)
    cpu = max(1, cpu)
    avail = available_memory if available_memory is not None else _available_memory_bytes()
    bufsize = min(parse_cls_size(raw["Bufsize"], avail, CLS_FLOOR_BUFSIZE), CLS_CAP_BUFSIZE)
    read_buf = parse_cls_size(raw["transfer_ReadBufsize"], avail, CLS_FLOOR_TRANSFER)
    write_buf = parse_cls_size(raw["transfer_WriteBufsize"], avail, CLS_FLOOR_TRANSFER)
    values: Dict[str, object] = {
        "Bufsize": bufsize,
        "transfer_ReadBufsize": read_buf,
        "transfer_WriteBufsize": write_buf,
        "MaxThreadsUsage": parse_cls_threads_usage(raw["MaxThreadsUsage"], cpu),
        "MaxMemoryUsage": parse_cls_size(raw["MaxMemoryUsage"], avail, CLS_FLOOR_MEMORY),
        "ldmfTempPath": normalize_ldmf_temp_path(raw["ldmfTempPath"]),
        "ldmfMaxMemoryUsage": parse_cls_size(raw["ldmfMaxMemoryUsage"], avail, CLS_FLOOR_MEMORY),
        "ldmfDeleteTmp": c_atoi(raw["ldmfDeleteTmp"]) != 0,
    }
    return ClsConfig(raw, values, source)


# --------------------------------------------------------------------------
# Legacy packer option parsing (lolz_x64.exe)
# --------------------------------------------------------------------------

class PackConfig:
    def __init__(self) -> None:
        for k, v in PACK_DEFAULTS.items():
            setattr(self, k, v)
        self.given: set[str] = set()
        self.ignored: List[str] = []
        self.warnings: List[str] = []
        self.os_raw: int = PACK_DEFAULTS["os"]
        self.fba_last: Optional[str] = None
        self.dt_given = False
        self.dt_sub_given = False

    def note_ignored(self, tok: str) -> None:
        if tok not in self.ignored:
            self.ignored.append(tok)

    def effective_detect(self) -> int:
        # Original validation: dto=dta=dtm=dtf=dtd=0 forces detection off.
        alive = (self.dto or self.dta or self.dtm or self.dtf or self.dtd)
        return 1 if (self.dt > 0 and alive) else 0

    def effective_ldmf(self) -> int:
        # Original mtt1 validation forces ldmf off.
        if self.lmode == 1:
            return 0
        return 1 if self.ldmf > 0 else 0

    def modern_args(self) -> List[str]:
        args: List[str] = []
        if "dict" in self.given:
            args.append(f"--dict={self.dict_mb}M")
        if "block" in self.given:
            args.append(f"--block-size={self.block_mb}M")
        if "lmode" in self.given:
            args.append(f"--lmode={self.lmode}")
        if "threads" in self.given:
            args.append(f"--threads={self.threads}")
        if "tt" in self.given:
            args.append(f"--parser-paths={self.parser_paths}")
        if "ldmf" in self.given or self.lmode == 1:
            args.append("--ldmf=" + ("on" if self.effective_ldmf() else "off"))
        if "ldl" in self.given:
            args.append(f"--ldmf-min-len={self.ldl}")
        if "ldc" in self.given:
            args.append(f"--ldmf-memory={self.ldc}")
        if "lde" in self.given:
            args.append(f"--ldmf-parser={self.lde}")
        if self.dt_given or self.dt_sub_given:
            args.append("--detect=" + ("on" if self.effective_detect() else "off"))
        if "oh" in self.given:
            args.append(f"--oh={self.oh}")
        if "os" in self.given:
            args.append(f"--os={self.os}")
        if self.fba_last == "fba":
            args.append(f"--fba={self.fba}")
        elif self.fba_last == "fbb":
            args.append(f"--fbb={self.fbb}")
        return args


def _parse_dt(cfg: PackConfig, tok: str) -> None:
    rest = tok[3:]  # after '-dt'
    sub_letters = "w p b o a m f d".replace(" ", "")
    if rest and rest[0] in sub_letters and len(rest) >= 1:
        letter = rest[0]
        n = c_atoi(rest[1:])
        val = 1 if n > 0 else 0
        mapping = {
            "w": "dtw", "p": "dtp", "b": "dtb", "o": "dto", "a": "dta",
            "m": "dtm", "f": "dtf", "d": "dtd",
        }
        setattr(cfg, mapping[letter], val)
        cfg.dt_sub_given = True
        return
    # main -dt<n>: only the character immediately after -dt matters; anything
    # other than '0' (including no third character) means enabled.
    ch = rest[0] if rest else ""
    cfg.dt = 0 if ch == "0" else 1
    cfg.dt_given = True


def parse_legacy_pack_option(cfg: PackConfig, tok: str) -> None:
    if len(tok) < 3:
        raise UsageError(f'invalid option token "{tok}" (the original rejects options shorter than 3 characters)')
    if ":" in tok and not tok.startswith("--"):
        cfg.warnings.append(
            f'option token "{tok}" contains ":" FreeArc normally splits method options on ":"; '
            f'the original packer truncates at atoi() and ignores the rest'
        )
    ch = tok[1]
    if ch == "a":
        if tok.startswith("-al"):
            n = c_atoi(tok[3:])
            cfg.al = 1 if n > 0 else 0
            cfg.given.add("al")
        elif tok.startswith("-ac"):
            n = c_atoi(tok[3:])
            cfg.ac = 1 if n > 0 else 0
            cfg.given.add("ac")
        else:
            cfg.note_ignored(tok)
    elif ch == "b":
        # longest prefixes first
        for prefix, attr, lo, hi in (
            ("-bll", "bll", 0, 8),
            ("-blo", "blo", 0, 8),
            ("-blr", "blr", 0, 8),
            ("-bc", "bc", 0, 6),
            ("-bm", "bm", 0, 15),
        ):
            if tok.startswith(prefix):
                n = c_atoi(tok[len(prefix):])
                setattr(cfg, attr, clamp(n, lo, hi))
                cfg.given.add(attr)
                return
        cfg.note_ignored(tok)
    elif ch == "c":
        if tok.startswith("-cm"):
            n = c_atoi(tok[3:])
            cfg.cm = 1 if n > 0 else 0
            cfg.given.add("cm")
        else:
            cfg.note_ignored(tok)
    elif ch == "d":
        if tok.startswith("-dm") and len(tok) >= 4 and tok[3].isdigit():
            x = int(tok[3])
            y = int(tok[4]) if len(tok) >= 5 and tok[4].isdigit() else 0
            cfg.dmx = min(x, 3)
            cfg.dmy = min(y, 4)
            cfg.given.add("dm")
        elif tok.startswith("-dt"):
            _parse_dt(cfg, tok)
        else:
            n = c_atoi(tok[2:])
            code = n >> 4
            if n < 0:
                code = 1
            code = clamp(code, 1, 127)
            cfg.dict_mb = code * 16
            cfg.given.add("dict")
    elif ch in "ehijknqsuvw":
        # Original no-op jump-table entries; silently ignored.
        cfg.note_ignored(tok)
    elif ch == "f":
        if tok.startswith("-fba"):
            n = clamp(c_atoi(tok[4:]), 0, 4096)
            cfg.fba = n
            cfg.fbb = 0
            cfg.fba_last = "fba"
            cfg.given.add("fba")
        elif tok.startswith("-fbb"):
            n = clamp(c_atoi(tok[4:]), 0, 4096)
            cfg.fbb = n
            cfg.fba = 0
            cfg.fba_last = "fbb"
            cfg.given.add("fbb")
        else:
            cfg.note_ignored(tok)
    elif ch == "g":
        if tok.startswith("-gm") and len(tok) >= 4 and tok[3].isdigit():
            x = int(tok[3])
            y = int(tok[4]) if len(tok) >= 5 and tok[4].isdigit() else 0
            cfg.gm = min(7, 2 * x + y)
            cfg.given.add("gm")
        else:
            cfg.note_ignored(tok)
    elif ch == "l":
        if tok.startswith("-ldmf"):
            n = c_atoi(tok[5:])
            cfg.ldmf = 1 if n > 0 else 0
            cfg.given.add("ldmf")
        elif tok.startswith("-ldl"):
            n = c_atoi(tok[4:])
            # stored code = n-5 as u8, validation clamps to 0..7 => 5..12;
            # values below 5 wrap to 12 like the original.
            cfg.ldl = n if 5 <= n <= 12 else 12
            cfg.given.add("ldl")
        elif tok.startswith("-lde"):
            n = c_atoi(tok[4:])
            cfg.lde = 0 if n < 0 else min(2, n)
            cfg.given.add("lde")
        elif tok.startswith("-ldc"):
            n = c_atoi(tok[4:])
            cfg.ldc = 9 if n < 0 else min(9, n)
            cfg.given.add("ldc")
        elif tok.startswith("-lm"):
            n = c_atoi(tok[3:])
            cfg.lm = clamp(n, 0, 4)
            cfg.given.add("lm")
        else:
            cfg.note_ignored(tok)
    elif ch == "m":
        if tok.startswith("-mtt"):
            n = c_atoi(tok[4:])
            cfg.lmode = 1 if n > 0 else 0
            cfg.given.add("lmode")
        elif tok.startswith("-mtb"):
            n = c_atoi(tok[4:])
            code = (n >> 1) - 1
            if n < 2:
                code = 0
            code = clamp(code, 0, 255)
            cfg.block_mb = 2 * code + 2
            cfg.given.add("block")
        elif tok.startswith("-mt"):
            n = c_atoi(tok[3:])
            stored = (n - 1) & 0xFF
            cfg.threads = clamp(stored, 0, 15) + 1
            cfg.given.add("threads")
        elif tok.startswith("-mc"):
            n = c_atoi(tok[3:])
            cfg.mc = 1023 if n < 0 else clamp(n, 2, 1023)
            cfg.given.add("mc")
        elif tok.startswith("-m="):
            # FreeArc's own -m=lolz:... method syntax, never passed to the
            # packer by arc.exe; if seen directly it is ignored.
            cfg.warnings.append(
                f'"{tok}" is FreeArc method syntax (-m=method:...), handled by arc.exe, not the packer; ignored'
            )
        else:
            cfg.note_ignored(tok)
    elif ch == "o":
        if tok.startswith("-oh"):
            n = c_atoi(tok[3:])
            cfg.oh = clamp(n, 8, 14)
            cfg.given.add("oh")
        elif tok.startswith("-os"):
            n = c_atoi(tok[3:])
            cfg.os_raw = n
            cfg.given.add("os")
        else:
            cfg.note_ignored(tok)
    elif ch == "p":
        if tok.startswith("-pc"):
            n = c_atoi(tok[3:])
            cfg.pc = clamp(n, 0, 4)
            cfg.given.add("pc")
        else:
            cfg.note_ignored(tok)
    elif ch == "r":
        if tok.startswith("-rmc"):
            n = c_atoi(tok[4:])
            cfg.rmc = clamp(n, 2, 1023)
            cfg.given.add("rmc")
        elif tok.startswith("-rd"):
            n = c_atoi(tok[3:])
            cfg.rd_mb = max(2, 2 * (n >> 1))  # displayed 2*code+2; approximate
            cfg.given.add("rd")
        elif tok.startswith("-rt"):
            n = c_atoi(tok[3:])
            cfg.rt = clamp(n, 0, 2)
            cfg.given.add("rt")
        else:
            cfg.note_ignored(tok)
    elif ch == "t":
        if tok.startswith("-tt"):
            n = c_atoi(tok[3:])
            cfg.parser_paths = clamp(n, 1, 256)
            cfg.given.add("tt")
        else:
            # e.g. -trace: original only matches -tt (arg[2] == 't')
            cfg.note_ignored(tok)
    elif ch == "x":
        if tok.startswith("-x") and len(tok) >= 3:
            n = c_atoi(tok[2:])
            cfg.slow_x = 2 if n >= 2 else (0 if n < 0 else n)
            cfg.given.add("x")
        else:
            cfg.note_ignored(tok)
    else:
        cfg.note_ignored(tok)


def parse_legacy_pack_args(tokens: Sequence[str]) -> Tuple[PackConfig, List[str]]:
    cfg = PackConfig()
    positionals: List[str] = []
    endopts = False
    for tok in tokens:
        if endopts:
            positionals.append(tok)
            continue
        if tok == "--":
            endopts = True
            continue
        if tok == "-" or (not tok.startswith("-")):
            positionals.append(tok)
            continue
        if tok.startswith("--"):
            # Unknown double-dash token: original ignores tokens it does not
            # know; be tolerant.
            cfg.note_ignored(tok)
            continue
        parse_legacy_pack_option(cfg, tok)
    # Final os clamp against effective oh (original validation min(os, oh)).
    if "os" in cfg.given:
        if cfg.os_raw < 0:
            cfg.os = cfg.oh
        else:
            cfg.os = clamp(cfg.os_raw, 0, cfg.oh)
    return cfg, positionals


# --------------------------------------------------------------------------
# Legacy decoder option parsing (cls-lolz_x64.exe file mode / mapping mode)
# --------------------------------------------------------------------------

class UnpackParse:
    def __init__(self) -> None:
        self.positionals: List[str] = []
        self.overrides: Dict[str, str] = {}
        self.ignored: List[str] = []
        self.cls_mode = False
        self.suffix: Optional[str] = None
        self.direction: Optional[str] = None
        self.placeholders = 0


def parse_legacy_unpack_args(tokens: Sequence[str]) -> UnpackParse:
    res = UnpackParse()
    # Detect mapping mode first: the worker's parser sets mapping mode when a
    # literal "-" token (state 2) and a -idx=NN token are present.
    idx_tokens = [t for t in tokens if t.startswith("-idx=")]
    has_placeholder = any(t == "-" for t in tokens)
    if idx_tokens and has_placeholder:
        tok = idx_tokens[0]
        suffix = tok[5:7]
        res.cls_mode = True
        res.suffix = suffix
    elif has_placeholder and any(t in ("d", "e") for t in tokens):
        # Look like a transfer invocation even if -idx was malformed/missing.
        res.cls_mode = True

    overrides = parse_cls_ini_overrides(tokens)
    res.overrides.update(overrides)

    endopts = False
    ordinary: List[str] = []
    for tok in tokens:
        if endopts:
            ordinary.append(tok)
            continue
        if tok == "--":
            endopts = True
            continue
        if tok == "-":
            res.placeholders += 1
            continue
        if tok.startswith("-"):
            if tok.startswith("-idx="):
                continue
            if tok.startswith("--"):
                res.ignored.append(tok)
                continue
            # Recognised CLS.ini key override?  parse_cls_ini_overrides covers
            # it above; unknown option tokens are tolerated like the original.
            if _is_cls_override_token(tok):
                continue
            res.ignored.append(tok)
            continue
        ordinary.append(tok)

    if res.cls_mode:
        # Original mapping invocation: exe <e|d> - - -idx=NN; the e/d token is
        # ignored by the x86 worker.  Capture whatever ordinary tokens exist.
        for tok in ordinary:
            if res.direction is None and tok in ("d", "e"):
                res.direction = tok
            else:
                res.positionals.append(tok)
        if res.suffix is None:
            res.suffix = ""
    else:
        res.positionals = ordinary
    return res


def _is_cls_override_token(tok: str) -> bool:
    if not tok.startswith("-") or tok.startswith("--"):
        return False
    low = tok[1:].lower()
    for key in CLS_KEYS:
        if low.startswith(key.lower()):
            return True
        if low.startswith(key.lower() + "="):
            return True
    return False


# --------------------------------------------------------------------------
# Control-file (arc.ini) helpers
# --------------------------------------------------------------------------

def parse_arc_ini(path: str, method: str = "lolz") -> Dict[str, Dict[str, str]]:
    """Parse arc.ini external-compressor sections for documentation/tests.

    Returns {section_lower: {key: value}} for `[External compressor:<method>]`
    and also any `[<method>]`-like entries; values keep the original strings
    including {options} and $$arc...$$ placeholders."""
    out: Dict[str, Dict[str, str]] = {}
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
    except OSError:
        return out
    section = None
    for raw_line in lines:
        line = raw_line.strip()
        if not line or line.startswith(";") or line.startswith("#"):
            continue
        if line.startswith("[") and "]" in line:
            section = line[1:line.index("]")].strip()
            continue
        if section is None or "=" not in line:
            continue
        k, v = line.split("=", 1)
        out.setdefault(section.lower(), {})[k.strip().lower()] = v.strip()
    return out


def expand_freearc_method_options(method_spec: str) -> List[str]:
    """Expand FreeArc's own `-m=<method>:<opt>:<opt>...` method syntax into
    the separate `-<opt>` argv tokens arc.exe passes to an external packer.

    This mirrors what arc.exe does before invoking `packcmd`; the original
    packer itself never sees `-m=lolz:...` (docs/re/encoder-options.md)."""
    parts = (method_spec or "").split(":")
    out: List[str] = []
    for p in parts[1:]:
        if not p:
            continue
        out.append(p if p.startswith("-") else "-" + p)
    return out


def _arc_expand_template(cmd: str, options: Sequence[str],
                         input_placeholder: str, input_path: str,
                         output_placeholder: str, output_path: str) -> List[str]:
    if not cmd:
        return []
    # FreeArc command templates use Windows-style spacing; shlex with posix
    # keeps backslashes in paths intact when we split on whitespace manually.
    tokens = cmd.split()
    argv: List[str] = []
    for t in tokens:
        if t == "{options}":
            argv.extend(options)
        elif t == input_placeholder or t == input_placeholder + ".tmp":
            argv.append(input_path)
        elif t == output_placeholder or t == output_placeholder + ".tmp":
            argv.append(output_path)
        elif t == "$$arcdatafile$$.tmp":
            argv.append(input_path)
        elif t == "$$arcpackedfile$$.tmp":
            argv.append(output_path)
        else:
            argv.append(t)
    return argv


def arc_packcmd_context(entry: Dict[str, str], options: Sequence[str],
                        input_path: str, output_path: str) -> List[str]:
    """Expand a FreeArc packcmd template for testing/simulation.

    Placeholders: {options} -> options tokens; $$arcdatafile$$.tmp -> input;
    $$arcpackedfile$$.tmp -> output.  The original arc.ini entry is
    `packcmd = lolz_x64.exe {options} $$arcdatafile$$.tmp $$arcpackedfile$$.tmp`. """
    cmd = entry.get("packcmd") or ""
    return _arc_expand_template(cmd, options,
                                "$$arcdatafile$$", input_path,
                                "$$arcpackedfile$$", output_path)


def arc_unpackcmd_context(entry: Dict[str, str], options: Sequence[str],
                          packed_path: str, output_path: str) -> List[str]:
    """Expand a FreeArc unpackcmd template for testing/simulation.

    Typical external-decompressor form:
      unpackcmd = cls-lolz_x64.exe $${options?} $$arcpackedfile$$.tmp $$arcdatafile$$.tmp
    (or an explicit `lolz_x64.exe`-style unpacker placing the packed input
    first and the restored output second).  Placeholders are expanded in the
    same order as packcmd: $$arcpackedfile$$.tmp -> packed input,
    $$arcdatafile$$.tmp -> restored output."""
    cmd = entry.get("unpackcmd") or ""
    return _arc_expand_template(cmd, options,
                                "$$arcpackedfile$$", packed_path,
                                "$$arcdatafile$$", output_path)


# --------------------------------------------------------------------------
# Default path / naming helpers
# --------------------------------------------------------------------------

def default_loly_bin(script_path: Optional[str] = None) -> str:
    env = os.environ.get("LOLY_COMPAT_BIN") or os.environ.get("LOLY_BIN")
    if env:
        return env
    sp = script_path or os.path.abspath(__file__)
    root = os.path.abspath(os.path.join(os.path.dirname(sp), "..", ".."))
    cand = os.path.join(root, "build", "loly")
    if os.path.isfile(cand):
        return cand
    # fall back to build/loly relative to cwd or PATH
    for c in ("build/loly", "loly"):
        if os.path.isfile(c) and os.access(c, os.X_OK):
            return os.path.abspath(c)
    return cand


def validate_legacy_output(output_path: str) -> None:
    if output_path == "":
        raise UsageError("output path must not be empty")
    # The original opens the output path as a FILE with "wb"; a directory or
    # a path ending in a separator fails.  Modern `-o` treats directories as
    # output dirs, so refuse early to keep legacy semantics.
    if output_path.endswith(os.sep) or (os.altsep and output_path.endswith(os.altsep)):
        raise FileError(f'output path "{output_path}" names a directory')
    try:
        if os.path.isdir(output_path):
            raise FileError(f'output path "{output_path}" is a directory')
    except OSError:
        pass


# --------------------------------------------------------------------------
# Translation commands
# --------------------------------------------------------------------------

def build_pack_command(cfg: PackConfig, loly_bin: str, input_path: str,
                       output_path: str, force: bool = True,
                       quiet: bool = False, extra_modern: Optional[List[str]] = None,
                       verify: bool = True, no_sync: bool = False,
                       extra_args_after_codec: Optional[List[str]] = None) -> List[str]:
    validate_legacy_output(output_path)
    if input_path == "":
        raise UsageError("input path must not be empty")
    cmd = [loly_bin, "a"]
    if quiet:
        cmd.append("-q")
    if force:
        cmd.append("-f")
    if not verify:
        cmd.append("--no-verify")
    if no_sync:
        cmd.append("--no-sync")
    if extra_modern:
        cmd.extend(extra_modern)
    cmd.extend(cfg.modern_args())
    if extra_args_after_codec:
        cmd.extend(extra_args_after_codec)
    cmd.extend(["--output", output_path, "--", input_path])
    return cmd


def build_unpack_command(res: UnpackParse, cls_cfg: ClsConfig, loly_bin: str,
                         input_path: str, output_path: str, force: bool = True,
                         quiet: bool = False, max_output: Optional[str] = "0",
                         threads: Optional[str] = None,
                         no_sync: bool = False,
                         extra_modern: Optional[List[str]] = None) -> List[str]:
    validate_legacy_output(output_path)
    if input_path == "":
        raise UsageError("input path must not be empty")
    cmd = [loly_bin, "x"]
    if quiet:
        cmd.append("-q")
    if force:
        cmd.append("-f")
    if no_sync:
        cmd.append("--no-sync")
    if max_output is not None:
        cmd.append(f"--max-output={max_output}")
    if threads is not None:
        cmd.append(f"--threads={threads}")
    if extra_modern:
        cmd.extend(extra_modern)
    cmd.extend(["--output", output_path, "--", input_path])
    return cmd


# --------------------------------------------------------------------------
# CLI front end
# --------------------------------------------------------------------------

HELP_TEXT = """\
loly legacy compatibility layer (prototype)
usage (wrapper names):
  lolz_x64.exe [legacy options...] INPUT OUTPUT
  cls-lolz_x64.exe [CLS.ini overrides...] INPUT OUTPUT
  legacy_cli.py --mode pack|unpack [compat options] [legacy options...] INPUT OUTPUT

compat options (extension; legacy options stay single-dash):
  --mode=pack|unpack    select mode (default from argv[0] / wrapper name)
  --loly=PATH           loly binary (default: ../../build/loly; env LOLY_BIN)
  --cls-ini=PATH        CLS.ini path (default: next to exe, then cwd)
  --section=NAME        CLS.ini section (default derived: lolz)
  --exe-path=PATH       invoked executable path (used by wrappers for section/dir)
  --no-overwrite        do not pass -f (default: legacy overwrite semantics)
  --no-verify           pass --no-verify to loly a (default: verify on)
  --quiet               pass -q to loly
  --max-output=SIZE     unpack max-output (default 0 = unlimited, legacy)
  --threads=N           extra --threads override
  --print-command       print the translated loly command line and exit
  --print-json          print a JSON translation record and exit
  --verbose             print parsed config and ignored options to stderr
  --help, --version

Legacy packer options mapped to modern switches:
  -d<MB> -> --dict ; -mtb<MB> -> --block-size ; -mtt<0|1> -> --lmode
  -mt<N> -> --threads ; -tt<N> -> --parser-paths ; -oh/-os/-fba/-fbb
  -ldmf/-ldl/-ldc/-lde ; -dt -> --detect
Other recognised packer options (-pc/-cm/-dmXY/-gmXY/-al/-x/-ac/-mc/-bc/-bm/
-bl*/-lm/-rt/-rd/-rmc) and unknown tokens are accepted/ignored like the
original (the modern encoder has no switch for those model/tuning fields).
"""


def extract_compat_options(argv: Sequence[str]):
    opts = {
        "mode": None,
        "loly": None,
        "cls_ini": None,
        "section": None,
        "exe_path": None,
        "verbose": False,
        "quiet": False,
        "print_command": False,
        "print_json": False,
        "no_overwrite": False,
        "no_verify": False,
        "no_sync": False,
        "max_output": "0",
        "threads": None,
        "level": None,
        "help": False,
        "version": False,
    }
    rest: List[str] = []
    i = 0
    end_compat = False

    def take_value(tok: str, name: str, eq: bool) -> Optional[str]:
        nonlocal i
        if eq:
            return tok[len(name) + 1:]
        if i + 1 < len(argv):
            i += 1
            return argv[i]
        raise UsageError(f"{name} needs a value")

    while i < len(argv):
        tok = argv[i]
        if end_compat:
            rest.append(tok)
            i += 1
            continue
        if tok == "--":
            end_compat = True
            rest.append(tok)
            i += 1
            continue
        matched = False
        for name, key, takes in (
            ("--mode", "mode", True),
            ("--loly", "loly", True),
            ("--cls-ini", "cls_ini", True),
            ("--section", "section", True),
            ("--exe-path", "exe_path", True),
            ("--max-output", "max_output", True),
            ("--threads", "threads", True),
            ("--level", "level", True),
        ):
            if tok == name or tok.startswith(name + "="):
                eq = tok.startswith(name + "=")
                opts[key] = take_value(tok, name, eq)
                matched = True
                break
        if matched:
            i += 1
            continue
        if tok == "--verbose":
            opts["verbose"] = True
        elif tok == "--quiet":
            opts["quiet"] = True
        elif tok == "--print-command":
            opts["print_command"] = True
        elif tok == "--print-json":
            opts["print_json"] = True
        elif tok == "--no-overwrite":
            opts["no_overwrite"] = True
        elif tok == "--no-verify":
            opts["no_verify"] = True
        elif tok == "--no-sync":
            opts["no_sync"] = True
        elif tok in ("--help", "-h") and not rest:
            opts["help"] = True
        elif tok == "--version":
            opts["version"] = True
        else:
            rest.append(tok)
        i += 1

    # Optional subcommand form: legacy_cli.py pack|unpack ...
    if opts["mode"] is None and rest and rest[0] in ("pack", "unpack"):
        opts["mode"] = rest[0]
        rest = rest[1:]
    if opts["mode"] == "cls":
        opts["mode"] = "cls-transfer"
    if opts["mode"] not in (None, "pack", "unpack", "cls-transfer"):
        raise UsageError(f'unknown --mode "{opts["mode"]}": pack, unpack or cls')
    return opts, rest


def infer_mode(opts, exe_path: Optional[str]) -> str:
    if opts["mode"]:
        return opts["mode"]
    name = os.path.basename(exe_path or sys.argv[0] or "").lower()
    if "unpack" in name or name.startswith("cls-"):
        return "unpack"
    if "pack" in name or "lolz_x64" in name or name.startswith("lolz"):
        return "pack"
    return "pack"


def print_legacy_banner(mode: str) -> None:
    print(f"loly-compat {LOLY_VERSION} -- lolz v22c4b legacy CLI ({mode} mode)")
    if mode == "pack":
        print("lolz v22c4b settings: -d64m -mtb32m -mt1 -mtt0 -tt4 -oh12 -os8 -ldmf1 -ldl8 -ldc1 -lde0 -dt1")
        print("usage: lolz_x64.exe [options] input output   (translated to: loly a --output out -- in)")
    else:
        print("usage: cls-lolz_x64.exe [CLS.ini overrides] input output   (translated to: loly x --output out -- in)")
        print("CLS mapping mode: cls-lolz_x64.exe d|e - - -idx=NN (see docs/compat.md)")


def _print_json_record(record: Dict[str, object]) -> None:
    print(json.dumps(record, sort_keys=True))


def _verbose_config(opts, cfg: Optional[PackConfig], cls_cfg: Optional[ClsConfig],
                    res: Optional[UnpackParse], mode: str, ignored: List[str]) -> None:
    if not opts["verbose"]:
        return
    if cfg is not None:
        mapped = {
            "dict_mb": cfg.dict_mb, "block_mb": cfg.block_mb, "threads": cfg.threads,
            "lmode": cfg.lmode, "parser_paths": cfg.parser_paths, "oh": cfg.oh,
            "os": cfg.os, "fba": cfg.fba, "fbb": cfg.fbb,
            "ldmf": cfg.effective_ldmf(), "ldl": cfg.ldl, "lde": cfg.lde,
            "ldc": cfg.ldc, "detect": cfg.effective_detect(),
        }
        print(f"legacy-cli: mapped config: {json.dumps(mapped, sort_keys=True)}", file=sys.stderr)
        for w in cfg.warnings:
            print(f"legacy-cli: note: {w}", file=sys.stderr)
    if cls_cfg is not None:
        print(f"legacy-cli: CLS.ini source={cls_cfg.source!r} values={json.dumps(cls_cfg.to_json()['values'], sort_keys=True)}", file=sys.stderr)
    if ignored:
        print(f"legacy-cli: ignored/recognised-unmapped tokens: {json.dumps(ignored)}", file=sys.stderr)


def run_loly(cmd: List[str]) -> int:
    if not os.path.isfile(cmd[0]) or not os.access(cmd[0], os.X_OK):
        raise FileError(f'loly binary not found or not executable: {cmd[0]} (build with make or use --loly=PATH)')
    try:
        p = subprocess.run(cmd)
    except OSError as e:
        raise FileError(f"failed to run {cmd[0]}: {e}")
    return p.returncode


def main(argv: Optional[Sequence[str]] = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    try:
        opts, rest = extract_compat_options(argv)
        if opts["help"]:
            print(HELP_TEXT, end="")
            return EXIT_OK
        if opts["version"]:
            print(f"loly-compat {LOLY_VERSION} (lolz v22c4b legacy CLI prototype; modern loly {LOLY_VERSION})")
            return EXIT_OK
        exe_path = opts["exe_path"] or sys.argv[0]
        mode = infer_mode(opts, exe_path)
        loly_bin = opts["loly"] or default_loly_bin()
        base, derived_section = derive_exe_names(exe_path)
        section = opts["section"] or derived_section

        if mode == "pack":
            cfg, positionals = parse_legacy_pack_args(rest)
            if not rest and not opts["print_command"] and not opts["print_json"]:
                print_legacy_banner("pack")
                return EXIT_OK
            if len(positionals) != 2:
                if len(positionals) == 0:
                    raise UsageError("missing input and output files")
                if len(positionals) == 1:
                    raise UsageError("missing output file (expected: [options] input output)")
                raise UsageError(f"too many file arguments ({len(positionals)}): only input and output are allowed")
            input_path, output_path = positionals
            extra_modern: List[str] = []
            if opts["level"] is not None:
                extra_modern.append(f"--level={opts['level']}")
            cmd = build_pack_command(
                cfg, loly_bin, input_path, output_path,
                force=not opts["no_overwrite"],
                quiet=opts["quiet"],
                extra_modern=extra_modern,
                verify=not opts["no_verify"],
                no_sync=opts["no_sync"],
            )
            ignored = list(cfg.ignored)
            if opts["print_json"]:
                _print_json_record({
                    "mode": "pack", "loly": loly_bin, "argv": cmd,
                    "legacy_argv": list(rest), "input": input_path, "output": output_path,
                    "pack_config": {
                        "dict_mb": cfg.dict_mb, "block_mb": cfg.block_mb,
                        "threads": cfg.threads, "lmode": cfg.lmode,
                        "parser_paths": cfg.parser_paths, "oh": cfg.oh, "os": cfg.os,
                        "fba": cfg.fba, "fbb": cfg.fbb, "ldmf": cfg.effective_ldmf(),
                        "ldl": cfg.ldl, "lde": cfg.lde, "ldc": cfg.ldc,
                        "detect": cfg.effective_detect(),
                        "unmapped": {k: getattr(cfg, k) for k in
                                     ("cm", "pc", "dmx", "dmy", "gm", "al", "slow_x", "ac", "mc",
                                      "bc", "bm", "blo", "blr", "bll", "lm", "rt", "rmc")},
                    },
                    "ignored": ignored, "warnings": cfg.warnings,
                })
                return EXIT_OK
            if opts["print_command"]:
                print(shlex.join(cmd))
                return EXIT_OK
            _verbose_config(opts, cfg, None, None, "pack", ignored)
            return run_loly(cmd)

        # unpack mode
        res = parse_legacy_unpack_args(rest)
        cls_cfg = load_cls_config(exe_path, opts["cls_ini"], section, res.overrides)
        if res.cls_mode:
            if opts["print_json"]:
                _print_json_record({
                    "mode": "cls-transfer", "loly": loly_bin,
                    "legacy_argv": list(rest), "base": base, "section": section,
                    "suffix": res.suffix, "direction": res.direction,
                    "placeholders": res.placeholders, "positionals": res.positionals,
                    "overrides": res.overrides, "cls_ini": cls_cfg.to_json(),
                    "ignored": list(res.ignored),
                    "note": "Win32 named events/mappings required; see docs/compat.md",
                })
                return EXIT_OK
            if opts["print_command"]:
                print(f"# CLS transfer mode requires Windows named events/mappings; "
                      f"would run worker for base={base} section={section} idx={res.suffix} dir={res.direction}")
                return EXIT_OK
            raise FileError(
                "CLS transfer mapping mode (-idx=...) requires Win32 named events and file mappings; "
                "this Linux prototype implements file mode only (see docs/compat.md; "
                "tools/compat/cls_protocol_mock.py --test simulates the protocol)"
            )
        if not rest and not opts["print_command"] and not opts["print_json"]:
            print_legacy_banner("unpack")
            return EXIT_OK
        if len(res.positionals) != 2:
            if len(res.positionals) == 0:
                raise UsageError("missing input and output files")
            if len(res.positionals) == 1:
                raise UsageError("missing output file (expected: [options] input output)")
            raise UsageError(f"too many file arguments ({len(res.positionals)}): only input and output are allowed")
        input_path, output_path = res.positionals
        cmd = build_unpack_command(
            res, cls_cfg, loly_bin, input_path, output_path,
            force=not opts["no_overwrite"],
            quiet=opts["quiet"],
            max_output=opts["max_output"],
            threads=opts["threads"],
            no_sync=opts["no_sync"],
        )
        if opts["print_json"]:
            _print_json_record({
                "mode": "unpack", "loly": loly_bin, "argv": cmd,
                "legacy_argv": list(rest), "input": input_path, "output": output_path,
                "cls_ini": cls_cfg.to_json(), "overrides": res.overrides,
                "ignored": list(res.ignored),
            })
            return EXIT_OK
        if opts["print_command"]:
            print(shlex.join(cmd))
            return EXIT_OK
        _verbose_config(opts, None, cls_cfg, res, "unpack", res.ignored)
        return run_loly(cmd)
    except CliError as e:
        print(f"ERROR: {e.message}", file=sys.stderr)
        return e.code
    except BrokenPipeError:
        return EXIT_FILE_ERROR
    except Exception as e:  # pragma: no cover - defensive
        print(f"ERROR: internal error: {e}", file=sys.stderr)
        return EXIT_INTERNAL_ERROR


if __name__ == "__main__":
    sys.exit(main())
