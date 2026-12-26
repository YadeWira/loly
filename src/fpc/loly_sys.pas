{
  loly_sys -- operating-system layer: signals, checked input open, atomic
  output (temp file in the destination directory, fsync, publish without
  clobbering unless --force), and safe cleanup of stale loly temporaries.

  Portable implementation: Unix (Linux x86_64) and Windows x64.  FPC scalar
  range and overflow checks are mandatory (checked in loly.lpr / Makefile).
}
unit loly_sys;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, ctypes, loly_defs, loly_util
  {$ifdef UNIX}, BaseUnix{$endif}
  {$ifdef WINDOWS}, Windows{$endif};

type
  TAtomicOut = record
    Active: Boolean;
    Fd: cint;          { Unix CRT/file descriptor (unused on Windows) }
    {$ifdef WINDOWS}
    Handle: THandle;   { Windows file handle for the open temp file }
    {$endif}
    TmpPath: string;
    DestPath: string;
  end;

  { One entry returned by ListDirectory.  Symlinks are reported as such and
    never followed; only IsDir/IsRegular are set for non-links. }
  TDirEntry = record
    Name: string;
    IsDir: Boolean;
    IsRegular: Boolean;
    IsSymlink: Boolean;
    { Why the entry cannot be examined or archived ('' when it can).  Such an
      entry is listed anyway, with every flag False: a caller that archives
      must fail on it, never skip it. }
    Error: string;
  end;
  TDirEntries = array of TDirEntry;

  { No-follow stat metadata used by the container metadata layer. Mode is the
    raw permission/type low bits; callers mask to rwx/sticky bits. }
  TEntryStatInfo = record
    Dev: QWord;
    Ino: QWord;
    NLink: LongWord;
    Mode: LongWord;
    Uid: LongWord;
    Gid: LongWord;
    MtimeSec: Int64;
    MtimeNsec: LongWord;
  end;

  TXattrRaw = record
    Name: string;
    Value: string;
  end;
  TXattrList = array of TXattrRaw;

{ Monotonic-ish wall clock in microseconds (for --stats). }
function MonoUs: QWord;

{ True when stderr is an interactive terminal/console (progress auto-enable). }
function StdErrIsTTY: Boolean;
{ Set by AtomicWrite when a write fails for lack of space; the caller clears
  it. }
var
  DiskFullSeen: Boolean = False;

{ Width of the terminal on stderr, 0 when unknown. }
function StdErrColumns: Integer;

{ The terminal of stdout (toOut) or stderr. }
type
  TTermColor = (tcDefault, tcGreen, tcCyan);

function StreamIsTTY(toOut: Boolean): Boolean;
function StreamColumns(toOut: Boolean): Integer;   { 0: unknown }
function StdErrRows: Integer;                      { 0: unknown }
{ Whether the terminal can be expected to show the line-drawing characters:
  a UTF-8 locale on Unix; on Windows only Windows Terminal (the classic
  console has no font fallback). }
function TermUnicode: Boolean;
{ Color and cursor control; call only for a stream that is a terminal. }
procedure TermColor(toOut: Boolean; color: TTermColor);
procedure TermUp(lines: Integer);       { stderr: up, to column 0 }
procedure TermClearEOL;                 { stderr: to the end of the line }
procedure TermClearBelow;               { stderr: to the end of the screen }
{ Peak resident memory of this process, 0 when it cannot be measured. }
function PeakMemoryBytes: QWord;

{ Signal/console-stop handling: SIGINT, SIGTERM, SIGHUP on Unix; Ctrl-C,
  Ctrl-Break, close and shutdown console events on Windows set a flag; stop
  is checked between files, in the sink callback and via the codec progress
  callback.  On stop, temporaries are removed and the process exits 128 +
  mapped signal (2 for Ctrl-C, 15 for the other console events). }
procedure InstallSignalHandlers;
function StopRequested: Boolean;
function StopSignal: cint;
procedure HaltIfStopped;
procedure CleanupAllTemps;

{ Checked input opening: must be an existing regular file (not a directory,
  FIFO, device or socket).  Caller closes fd with CloseFd. }
function OpenInputFile(const path: string; out fd: cint; out size: QWord;
  out errMsg: string): Boolean;

{ Portable descriptor helpers used by the FPC safety layer (the C core reads
  descriptors through _read/read directly, so Windows descriptors are real
  CRT descriptors created via _open_osfhandle).  ReadFd returns False with a
  reason in errMsg; n = 0 means end of file. }
function ReadFd(fd: cint; var buf; len: csize_t; out n: csize_t;
  out errMsg: string): Boolean;
{ Binary stdin/stdout helpers for streaming pipes (the CLI spools stdin to a
  temp file and emits raw output bytes through the OS handles directly, so no
  CRLF/text translation happens on any platform).  Return False with errMsg on
  I/O errors; n = 0 means EOF. }
function ReadStdinChunk(var buf; len: csize_t; out n: csize_t;
  out errMsg: string): Boolean;
function WriteStdoutAll(const buf; len: csize_t; out errMsg: string): Boolean;
function SeekFd(fd: cint; offset: QWord; out errMsg: string): Boolean;
procedure CloseFd(fd: cint);
function CurrentPid: QWord;

{ Portable filesystem helpers for the safety layer. }
function EntryIsRegularFollowing(const path: string): Boolean;
function TryMkdirNew(const path: string; out alreadyExists: Boolean): Boolean;
function TryMkdirDefault(const path: string; out alreadyExists: Boolean): Boolean;
procedure RemoveFileQuiet(const path: string);
procedure RemoveDirQuiet(const path: string);

{ Directory support (containers). }
function ListDirectory(const dir: string; out entries: TDirEntries;
  out errMsg: string): Boolean;
function EnsureDirPath(const path: string; out errMsg: string): Boolean;
{ Recursively remove a path without following symlinks (used for staging
  directories); returns True when the path is gone. }
function RemoveTreeQuiet(const path: string): Boolean;
procedure RegisterTempDir(const p: string);
procedure UnregisterTempDir(const p: string);
function MoveDirNoReplace(const src, dst: string; out errMsg: string): Boolean;
function MovePathReplace(const src, dst: string; out errMsg: string): Boolean;
procedure SyncParentOf(const path: string);
{ True when the canonical path `child` is strictly under directory `parent`. }
function PathIsWithin(const child, parent: string): Boolean;

{ Atomic output.  Begin creates a fresh .loly-tmp-<pid>-<seq> in the
  destination's directory; Write appends; Commit fsyncs (unless noSync),
  closes and publishes (no clobber unless force) and syncs the directory;
  Abort / Commit failure closes and unlinks the temporary.  Commit consumes
  the record either way.  All three return False with errMsg on failure. }
function AtomicBegin(var a: TAtomicOut; const destPath: string;
  out errMsg: string): Boolean;
function AtomicWrite(var a: TAtomicOut; const data; len: csize_t;
  out errMsg: string): Boolean;
function AtomicCommit(var a: TAtomicOut; force, noSync: Boolean;
  out errMsg: string): Boolean;
procedure AtomicAbort(var a: TAtomicOut);
{ Read len bytes at offset of the temporary being written; the next
  AtomicWrite still appends. }
function AtomicReadAt(var a: TAtomicOut; offset: QWord; var data; len: csize_t;
  out errMsg: string): Boolean;

{ Publish an already fsynced/closed regular file `src` to `dest`: with
  `force` replace an existing regular file/symlink atomically, otherwise
  refuse to clobber (RENAME_NOREPLACE / link+unlink / MoveFileExW without
  replace).  Syncs the destination directory unless `noSync`.  Used for split
  volume parts staged inside a private staging directory. }
function PublishFile(const src, dest: string; force, noSync: Boolean;
  out errMsg: string): Boolean;

{ --clean-temps: delete stale loly temporaries in one directory.  Only names
  matching .loly-tmp-<pid>-<seq>, only regular files or real staging
  directories (lstat, never links/reparse points; directories are removed
  recursively without following links), only owned by this euid (Unix), only
  older than one hour and not future-dated, and never a live/current pid/own
  run.  Windows has no uid check and rejects reparse points. }
function CleanOldTempsInDir(const dir: string; var removed: Integer): Boolean;
function ParseLolyTempName(const name: string; out pid, seq: QWord): Boolean;

{ Bytes available to this user on the filesystem that holds directory `dir`,
  or its nearest existing ancestor when it does not exist yet.  False when the
  system cannot tell (query error or a filesystem reporting no size). }
function QueryFreeSpace(const dir: string; out avail: QWord): Boolean;

{ Path checks. }
function PathKey(const path: string): string;
function SameFilePath(const a, b: string): Boolean;
function EntryExists(const path: string): Boolean;
function EntryIsDirectory(const path: string): Boolean;
function EntryIsRegularNoFollow(const path: string): Boolean;
function EntryIsSymlinkNoFollow(const path: string): Boolean;

{ Container metadata helpers (WP44). All are safe no-follow/best-effort
  operations on Unix and harmless stubs where the platform lacks support. }
function MetadataPlatformFeatures: LongWord;
function EntryStatNoFollow(const path: string; out info: TEntryStatInfo): Boolean;
function EntryReadLink(const path: string; out target: string;
  out errMsg: string): Boolean;
function EntryCreateSymlink(const target, linkPath: string;
  out errMsg: string): Boolean;
function EntryCreateHardlink(const existingPath, newPath: string;
  out errMsg: string): Boolean;
function EntrySetMetaMode(const path: string; mode: LongWord;
  out errMsg: string): Boolean;
function EntrySetMetaTime(const path: string; sec: Int64; nsec: LongWord;
  noFollow: Boolean; out errMsg: string): Boolean;
function EntrySetMetaOwner(const path: string; uid, gid: LongWord;
  out errMsg: string): Boolean;
function EntryListXattrs(const path: string; out attrs: TXattrList;
  out errMsg: string): Boolean;
function EntrySetXattr(const path, name, value: string;
  out errMsg: string): Boolean;

{ Process text setup, arguments and environment.  On Windows every string in
  the program is UTF-8: InitPlatformText (call it first) makes the RTL treat
  AnsiStrings as UTF-8, writes Output/StdErr as raw UTF-8 when redirected and
  through WriteConsoleW on a console, and SysArgStr/EnvStr read the wide Win32
  APIs.  On Unix these are ParamCount/ParamStr/GetEnvironmentVariable. }
procedure InitPlatformText;
{ Windows: the RTL Text files are per thread, and a thread it did not start
  (the C codec workers, which run the progress callbacks) gets them back with
  the console codepage and no WriteConsoleW: call before writing from code
  that may run there.  Nothing to do on Unix. }
procedure ThreadTextSetup;
{ Call once, after InitPlatformText: a standard output that is full or closed
  becomes an error line and exit code 1 instead of an EInOutError, and on Unix
  a closed standard descriptor is kept from being reused by a file the
  program opens. }
procedure GuardStdStreams;
function SysArgCount: Integer;
function SysArgStr(i: Integer): string;
function EnvStr(const name: string): string;

implementation

{$ifdef UNIX}
uses
  Unix
  {$ifdef linux}, initc{$endif}
  {$if defined(linux) and defined(CPUI386)}, syscall{$ifend};
type
  TUnixTimeSpec = record
    tv_sec: {$ifdef CPU64}Int64{$else}LongInt{$endif};
    tv_nsec: {$ifdef CPU64}Int64{$else}LongInt{$endif};
  end;
function isatty(fd: cint): cint; cdecl; external 'c' name 'isatty';
type
  TWinSize = record
    ws_row, ws_col, ws_xpixel, ws_ypixel: Word;
  end;
const
  WINSIZE_IOCTL = {$ifdef darwin}$40087468{$else}$5413{$endif};
function utimensat(dirfd: cint; pathname: PChar; times: Pointer;
  flags: cint): cint; cdecl; external 'c' name 'utimensat';
function lchown(path: PChar; owner, group: LongWord): cint; cdecl;
  external 'c' name 'lchown';
{$ifdef linux}
function listxattr(path, list: PChar; size: csize_t): PtrInt; cdecl;
  external 'c' name 'listxattr';
function getxattr(path, name: PChar; value: Pointer; size: csize_t): PtrInt;
  cdecl; external 'c' name 'getxattr';
function setxattr(path, name: PChar; value: Pointer; size: csize_t;
  flags: cint): cint; cdecl; external 'c' name 'setxattr';
{$endif}
{$endif}

const
  TEMP_MAX_AGE_SECONDS = 3600;
  {$ifdef linux}
  ESysENOTSUP_ = 95;
  {$else}
  {$ifdef UNIX}
  ESysENOTSUP_ = 45;
  {$endif}
  {$endif}
  {$ifdef linux}
  O_CLOEXEC_ = $80000;
  {$else}
  {$ifdef UNIX}
  O_CLOEXEC_ = 0;
  {$endif}
  {$endif}

var
  GStopSignal: cint = 0;
  GActiveTemps: array of string;
  GActiveTempCount: Integer = 0;
  GActiveTempDirs: array of string;
  GActiveTempDirCount: Integer = 0;

{$ifdef WINDOWS}
const
  _O_RDONLY_ = $0000;
  _O_BINARY_ = $8000;
  FILE_READ_ATTRIBUTES_ = $00000080;
  FILE_WRITE_ATTRIBUTES_ = $00000100;
  { Set in the tags of reparse points that stand for another path (symlinks,
    junctions and the like).  The rest (cloud files, deduplication, ...) are
    ordinary files and directories to read through. }
  REPARSE_NAME_SURROGATE_ = $20000000;
  MOVEFILE_WRITE_THROUGH_ = 8;
  WIN_EXISTS_ERR = 183;
  EPOCH100NS = QWord(116444736000000000);

function _open_osfhandle(osfhandle: PtrInt; flags: cint): cint; cdecl;
  external 'msvcrt.dll' name '_open_osfhandle';
function _setmode(fd: cint; mode: cint): cint; cdecl;
  external 'msvcrt.dll' name '_setmode';
function _read(fd: cint; buf: Pointer; count: cuint): cint; cdecl;
  external 'msvcrt.dll' name '_read';
function _lseeki64(fd: cint; offset: Int64; whence: cint): Int64; cdecl;
  external 'msvcrt.dll' name '_lseeki64';
function _close(fd: cint): cint; cdecl;
  external 'msvcrt.dll' name '_close';
function _errno: pcint; cdecl;
  external 'msvcrt.dll' name '_errno';

{ string <-> UTF-16 conversion for Win32 wide APIs.  Input strings are valid
  UTF-8 when they contain UTF-8, otherwise the system ANSI codepage (matching
  FPC's ANSI ParamStr bytes); strings returned from the OS use UTF-8.  ASCII
  paths are identical in both conventions. }
function AnsiToWide(const s: string): UnicodeString;
var
  n, cp, flags: Integer;
begin
  Result := '';
  if s = '' then Exit;
  cp := CP_UTF8;
  flags := MB_ERR_INVALID_CHARS;
  n := MultiByteToWideChar(cp, flags, PAnsiChar(s), Length(s), nil, 0);
  if n <= 0 then
  begin
    cp := CP_ACP;
    flags := 0;
    n := MultiByteToWideChar(cp, flags, PAnsiChar(s), Length(s), nil, 0);
    if n <= 0 then Exit;
  end;
  SetLength(Result, n);
  MultiByteToWideChar(cp, flags, PAnsiChar(s), Length(s),
    PWideChar(Result), n);
end;

function WideBufToUtf8(p: PWideChar; len: Integer): string;
var
  n: Integer;
begin
  Result := '';
  if len <= 0 then Exit;
  n := WideCharToMultiByte(CP_UTF8, 0, p, len, nil, 0, nil, nil);
  if n <= 0 then Exit;
  SetLength(Result, n);
  WideCharToMultiByte(CP_UTF8, 0, p, len, PAnsiChar(Result), n, nil, nil);
end;

function WideToUtf8(const w: UnicodeString): string;
begin
  Result := WideBufToUtf8(PWideChar(w), Length(w));
end;

function WideZToUtf8(p: PWideChar): string;
var
  n: Integer;
begin
  n := 0;
  while p[n] <> #0 do Inc(n);
  Result := WideBufToUtf8(p, n);
end;

{ Win32 paths accept both separators in most APIs, but normalizing '/' to
  '\' keeps our JoinPath-generated paths consistent everywhere. }
{$endif}

{$ifdef UNIX}
procedure InitPlatformText;
begin
end;

procedure ThreadTextSetup;
begin
end;

function SysArgCount: Integer;
begin
  Result := ParamCount;
end;

function SysArgStr(i: Integer): string;
begin
  Result := ParamStr(i);
end;

function EnvStr(const name: string): string;
begin
  Result := GetEnvironmentVariable(name);
end;
{$endif}

{$ifdef WINDOWS}
var
  GArgs: array of string;
  { bytes of a UTF-8 sequence split between two console writes (0: stdout,
    1: stderr) }
  GConPend: array[0..1] of record
    Len: Integer;
    Bytes: array[0..3] of Byte;
  end;

{ InOutFunc/FlushFunc of a Text file that is a console. }
procedure ConsoleTextWrite(var t: TextRec);
var
  raw: array of Byte;
  w: array of WideChar;
  slot, n, total, keep, lead, need, wlen, done: Integer;
  written: DWORD;
begin
  if t.BufPos = 0 then Exit;
  if t.Handle = StdErrorHandle then slot := 1 else slot := 0;
  n := t.BufPos;
  total := GConPend[slot].Len + n;
  SetLength(raw, total);
  if GConPend[slot].Len > 0 then
    Move(GConPend[slot].Bytes[0], raw[0], GConPend[slot].Len);
  Move(t.BufPtr^, raw[GConPend[slot].Len], n);
  t.BufPos := 0;
  keep := 0;
  lead := total - 1;
  while (lead > 0) and (total - lead < 4) and ((raw[lead] and $C0) = $80) do
    Dec(lead);
  case raw[lead] of
    $C2..$DF: need := 2;
    $E0..$EF: need := 3;
    $F0..$F4: need := 4;
  else
    need := 1;
  end;
  if total - lead < need then keep := total - lead;
  GConPend[slot].Len := keep;
  if keep > 0 then Move(raw[total - keep], GConPend[slot].Bytes[0], keep);
  total := total - keep;
  if total = 0 then Exit;
  SetLength(w, total);
  wlen := MultiByteToWideChar(CP_UTF8, 0, PAnsiChar(@raw[0]), total,
    PWideChar(@w[0]), total);
  done := 0;
  while done < wlen do
  begin
    written := 0;
    if (not WriteConsoleW(t.Handle, @w[done], wlen - done, written, nil)) or
       (written = 0) then Break;
    Inc(done, Integer(written));
  end;
end;

procedure SetupText(var f: Text);
var
  mode: DWORD;
begin
  Flush(f);
  SetTextCodePage(f, CP_UTF8);
  if GetConsoleMode(TextRec(f).Handle, @mode) then
  begin
    TextRec(f).InOutFunc := @ConsoleTextWrite;
    if TextRec(f).FlushFunc <> nil then
      TextRec(f).FlushFunc := @ConsoleTextWrite;
  end;
end;

{ GetCommandLineW split with the rules of the FPC 3.2.2 startup code (which
  only offers the ANSI codepage, losing other characters). }
procedure LoadArgs;
var
  p, start: PWideChar;
  quote: Boolean;
  arg: UnicodeString;
  modName: array[0..32767] of WideChar;
  count: Integer;
  n: DWORD;
begin
  n := GetModuleFileNameW(0, @modName[0], Length(modName));
  SetLength(GArgs, 1);
  GArgs[0] := WideBufToUtf8(@modName[0], Integer(n));
  count := 0;
  p := GetCommandLineW;
  while p^ <> #0 do
  begin
    while (p^ <> #0) and (p^ <= ' ') do Inc(p);
    if p^ = #0 then Break;
    quote := False;
    arg := '';
    start := p;
    while (p^ <> #0) and (quote or (p^ > ' ')) do
    begin
      if p^ = '"' then
      begin
        if p[1] <> '"' then
          quote := not quote
        else
          Inc(p);   { "" adds nothing, as in FPC 3.2.2 }
      end
      else
        arg := arg + p^;
      Inc(p);
    end;
    if (count > 0) and (p > start) then
    begin
      SetLength(GArgs, count + 1);
      GArgs[count] := WideToUtf8(arg);
    end;
    Inc(count);
  end;
end;

threadvar
  GThreadTextReady: Boolean;

procedure ThreadTextSetup;
begin
  if GThreadTextReady then Exit;
  GThreadTextReady := True;
  SetupText(Output);
  SetupText(StdOut);
  SetupText(StdErr);
  SetupText(ErrOutput);
  { LF like the Linux build, so redirected output matches byte for byte }
  SetTextLineEnding(Output, #10);
  SetTextLineEnding(StdErr, #10);
end;

procedure InitPlatformText;
begin
  SetMultiByteConversionCodePage(CP_UTF8);
  SetMultiByteRTLFileSystemCodePage(CP_UTF8);
  ThreadTextSetup;
  LoadArgs;
end;

function SysArgCount: Integer;
begin
  Result := Length(GArgs) - 1;
end;

function SysArgStr(i: Integer): string;
begin
  if (i >= 0) and (i < Length(GArgs)) then
    Result := GArgs[i]
  else
    Result := '';
end;

function EnvStr(const name: string): string;
begin
  Result := WideToUtf8(SysUtils.GetEnvironmentVariable(UnicodeString(name)));
end;
{$endif}

{$ifdef WINDOWS}
function PathW(const s: string): UnicodeString;
var
  i: Integer;
begin
  Result := AnsiToWide(s);
  for i := 1 to Length(Result) do
    if Result[i] = '/' then
      Result[i] := '\';
end;

function MapWinErr(code: DWORD): string;
begin
  case code of
    ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND: Result := 'file not found';
    ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION: Result := 'permission denied';
    ERROR_INVALID_NAME: Result := 'invalid file name';
    206: Result := 'file name too long';
  else
    Result := 'cannot open: ' + SysErrorMessage(code);
  end;
end;

function WinFileAlive(pid: QWord): Boolean;
var
  h: THandle;
  code: DWORD;
  err: DWORD;
begin
  if (pid = 0) or (pid > QWord(High(DWORD))) then Exit(False);
  h := OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, DWORD(pid));
  if h = 0 then
  begin
    err := GetLastError;
    Result := (err = ERROR_ACCESS_DENIED);
    Exit;
  end;
  code := 0;
  if GetExitCodeProcess(h, code) then
    Result := (code = STILL_ACTIVE)
  else
    Result := True;
  CloseHandle(h);
end;

function FileTimeToUnixSec(ft: TFileTime): QWord;
var
  v: QWord;
begin
  v := (QWord(ft.dwHighDateTime) shl 32) or QWord(ft.dwLowDateTime);
  if v < EPOCH100NS then
    Result := 0
  else
    Result := (v - EPOCH100NS) div 10000000;
end;

{ Wine marks Unix directory links as reparse points without a usable tag, so
  there every reparse point has to be taken for a link. }
function TagIsLink(tag: DWORD): Boolean;
var
  ntdll: HMODULE;
begin
  if (tag and REPARSE_NAME_SURROGATE_) <> 0 then Exit(True);
  ntdll := GetModuleHandle('ntdll.dll');
  Result := (ntdll <> 0) and (GetProcAddress(ntdll, 'wine_get_version') <> nil);
end;

function GetReparseTag(const path: string; out tag: DWORD): Boolean;
var
  w: UnicodeString;
  wfd: TWIN32FindDataW;
  h: THandle;
begin
  Result := False;
  tag := 0;
  { FindFirstFileW finds nothing for "dir\" }
  w := PathW(TrimTrailingSeparators(path));
  h := FindFirstFileW(PWideChar(w), wfd);
  if h = INVALID_HANDLE_VALUE then Exit;
  try
    if (wfd.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) <> 0 then
    begin
      tag := wfd.dwReserved0;
      Result := True;
    end;
  finally
    FindClose(h);
  end;
end;
{$endif}

{$ifdef UNIX}
procedure OnSignal(sig: longint); cdecl;
begin
  if GStopSignal = 0 then
    GStopSignal := cint(sig);
end;

procedure InstallSignalHandlers;
begin
  fpSignal(SIGINT, @OnSignal);
  fpSignal(SIGTERM, @OnSignal);
  fpSignal(SIGHUP, @OnSignal);
  { Let a closed stdout pipe surface as EPIPE in our checked writes so the
    streaming path reports a clean nonzero error and cleans temporaries
    instead of dying silently on SIGPIPE. }
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));
end;
{$endif}

{$ifdef WINDOWS}
function ConsoleCtrlHandler(ctrlType: DWORD): WINBOOL; stdcall;
begin
  case ctrlType of
    CTRL_C_EVENT:
      if GStopSignal = 0 then GStopSignal := 2;   { SIGINT }
    CTRL_BREAK_EVENT, CTRL_CLOSE_EVENT, CTRL_LOGOFF_EVENT,
    CTRL_SHUTDOWN_EVENT:
      if GStopSignal = 0 then GStopSignal := 15;  { SIGTERM }
  end;
  Result := True;
end;

procedure InstallSignalHandlers;
begin
  SetConsoleCtrlHandler(@ConsoleCtrlHandler, True);
end;
{$endif}

function StopRequested: Boolean;
begin
  Result := GStopSignal <> 0;
end;

function StopSignal: cint;
begin
  Result := GStopSignal;
end;

procedure RegisterTemp(const p: string);
begin
  if GActiveTempCount >= Length(GActiveTemps) then
    SetLength(GActiveTemps, GActiveTempCount + 8);
  GActiveTemps[GActiveTempCount] := p;
  Inc(GActiveTempCount);
end;

procedure UnregisterTemp(const p: string);
var
  i, j: Integer;
begin
  for i := 0 to GActiveTempCount - 1 do
    if GActiveTemps[i] = p then
    begin
      for j := i to GActiveTempCount - 2 do
        GActiveTemps[j] := GActiveTemps[j + 1];
      Dec(GActiveTempCount);
      GActiveTemps[GActiveTempCount] := '';
      Exit;
    end;
end;

procedure CleanupAllTemps;
var
  i: Integer;
begin
  for i := 0 to GActiveTempCount - 1 do
    if GActiveTemps[i] <> '' then
      RemoveFileQuiet(GActiveTemps[i]);
  GActiveTempCount := 0;
  for i := 0 to GActiveTempDirCount - 1 do
    if GActiveTempDirs[i] <> '' then
      RemoveTreeQuiet(GActiveTempDirs[i]);
  GActiveTempDirCount := 0;
end;

procedure RegisterTempDir(const p: string);
begin
  if p = '' then Exit;
  if GActiveTempDirCount >= Length(GActiveTempDirs) then
    SetLength(GActiveTempDirs, GActiveTempDirCount + 8);
  GActiveTempDirs[GActiveTempDirCount] := p;
  Inc(GActiveTempDirCount);
end;

procedure UnregisterTempDir(const p: string);
var
  i, j: Integer;
begin
  for i := 0 to GActiveTempDirCount - 1 do
    if GActiveTempDirs[i] = p then
    begin
      for j := i to GActiveTempDirCount - 2 do
        GActiveTempDirs[j] := GActiveTempDirs[j + 1];
      Dec(GActiveTempDirCount);
      GActiveTempDirs[GActiveTempDirCount] := '';
      Exit;
    end;
end;

procedure HaltIfStopped;
var
  sig: cint;
begin
  sig := GStopSignal;
  if sig = 0 then Exit;
  CleanupAllTemps;
  if Assigned(BeforeMessage) then BeforeMessage();
  WriteLn(StdErr, 'ERROR: interrupted by signal ', sig);
  Flush(Output);
  Flush(StdErr);
  Halt(EXIT_SIGNAL_BASE + sig);
end;

{$ifdef WINDOWS}
{ Fallback clock only (QPC does not fail on XP or later).  SysUtils resolves
  GetTickCount64 at run time and returns the 32-bit GetTickCount before
  Vista (never the static import in unit Windows): extend it past the 49.7
  day wrap so differences stay non-negative. }
var
  GTickLast: QWord = 0;
  GTickHigh: QWord = 0;

function TickMs: QWord;
var
  t: QWord;
begin
  t := SysUtils.GetTickCount64;
  if t < GTickLast then Inc(GTickHigh, QWord(1) shl 32);
  GTickLast := t;
  Result := GTickHigh + t;
end;
{$endif}

function MonoUs: QWord;
{$ifdef UNIX}
var
  tv: TTimeVal;
{$endif}
{$ifdef WINDOWS}
var
  freq, cnt, f, c: Int64;
{$endif}
begin
  {$ifdef UNIX}
  if fpgettimeofday(@tv, nil) = 0 then
    Result := QWord(tv.tv_sec) * 1000000 + QWord(tv.tv_usec)
  else
    Result := GetTickCount64 * 1000;
  {$endif}
  {$ifdef WINDOWS}
  if (not QueryPerformanceFrequency(freq)) or (freq <= 0) or
     (not QueryPerformanceCounter(cnt)) then
  begin
    Result := TickMs * 1000;
    Exit;
  end;
  f := freq;
  c := cnt;
  Result := QWord(c div f) * 1000000 +
            QWord((c mod f) * 1000000) div QWord(f);
  {$endif}
end;

function StdErrIsTTY: Boolean;
{$ifdef UNIX}
var
  r: cint;
begin
  r := isatty(2);
  Result := r <> 0;
end;
{$endif}
{$ifdef WINDOWS}
var
  h: THandle;
  mode: DWORD;
begin
  h := GetStdHandle(STD_ERROR_HANDLE);
  if (h = 0) or (h = INVALID_HANDLE_VALUE) then
    Result := False
  else if GetConsoleMode(h, @mode) then
    Result := True
  else
    Result := False;
end;
{$endif}

function StdErrColumns: Integer;
{$ifdef UNIX}
var
  ws: TWinSize;
begin
  Result := 0;
  FillChar(ws, SizeOf(ws), 0);
  if FpIOCtl(2, WINSIZE_IOCTL, @ws) >= 0 then
    Result := ws.ws_col;
end;
{$endif}
{$ifdef WINDOWS}
var
  info: TConsoleScreenBufferInfo;
begin
  Result := 0;
  FillChar(info, SizeOf(info), 0);
  if GetConsoleScreenBufferInfo(GetStdHandle(STD_ERROR_HANDLE), info) then
  begin
    Result := info.srWindow.Right - info.srWindow.Left + 1;
    if (info.dwSize.X > 0) and (info.dwSize.X < Result) then
      Result := info.dwSize.X;
  end;
end;
{$endif}

{$ifdef UNIX}
function OpenInputFile(const path: string; out fd: cint; out size: QWord;
  out errMsg: string): Boolean;
var
  st: Stat;
  err: cint;
begin
  Result := False;
  fd := -1;
  size := 0;
  errMsg := '';
  if path = '' then
  begin
    errMsg := 'empty file name';
    Exit;
  end;
  if Pos(#0, path) > 0 then
  begin
    errMsg := 'file name contains NUL';
    Exit;
  end;
  repeat
    fd := fpOpen(PChar(path), O_RDONLY or O_CLOEXEC_, 0);
    if fd >= 0 then Break;
    err := fpgeterrno;
    if err = ESysEINTR then Continue;
    case err of
      ESysENOENT: errMsg := 'file not found';
      ESysEACCES, ESysEPERM: errMsg := 'permission denied';
      ESysEISDIR: errMsg := 'is a directory';
      ESysENOTDIR: errMsg := 'a path component is not a directory';
      ESysENAMETOOLONG: errMsg := 'file name too long';
    else
      errMsg := 'cannot open: ' + SysErrorMessage(err);
    end;
    Exit(False);
  until False;
  if fpFStat(fd, st) <> 0 then
  begin
    errMsg := 'cannot stat: ' + SysErrorMessage(fpgeterrno);
    fpClose(fd);
    fd := -1;
    Exit(False);
  end;
  if fpS_ISDIR(st.st_mode) then
  begin
    errMsg := 'is a directory';
    fpClose(fd);
    fd := -1;
    Exit(False);
  end;
  if not fpS_ISREG(st.st_mode) then
  begin
    errMsg := 'not a regular file';
    fpClose(fd);
    fd := -1;
    Exit(False);
  end;
  if st.st_size < 0 then
  begin
    errMsg := 'invalid file size';
    fpClose(fd);
    fd := -1;
    Exit(False);
  end;
  size := QWord(st.st_size);
  Result := True;
end;
{$endif}

{$ifdef WINDOWS}
function OpenInputFile(const path: string; out fd: cint; out size: QWord;
  out errMsg: string): Boolean;
var
  w: UnicodeString;
  h: THandle;
  attrs, ftype, err, tag: DWORD;
  fbi: BY_HANDLE_FILE_INFORMATION;
  fsz: Int64;
  cfd: cint;
begin
  Result := False;
  fd := -1;
  size := 0;
  errMsg := '';
  if path = '' then
  begin
    errMsg := 'empty file name';
    Exit;
  end;
  if Pos(#0, path) > 0 then
  begin
    errMsg := 'file name contains NUL';
    Exit;
  end;
  w := PathW(path);
  attrs := GetFileAttributesW(PWideChar(w));
  if attrs = INVALID_FILE_ATTRIBUTES then
  begin
    errMsg := MapWinErr(GetLastError);
    Exit;
  end;
  if (attrs and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
  begin
    errMsg := 'is a directory';
    Exit;
  end;
  h := CreateFileW(PWideChar(w), GENERIC_READ,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if h = INVALID_HANDLE_VALUE then
  begin
    errMsg := MapWinErr(GetLastError);
    if ((attrs and FILE_ATTRIBUTE_REPARSE_POINT) <> 0) and
       GetReparseTag(path, tag) then
      errMsg := errMsg + ' (reparse point, tag 0x' + IntToHex(tag, 8) + ')';
    Exit;
  end;
  if not GetFileInformationByHandle(h, fbi) then
  begin
    err := GetLastError;
    errMsg := 'cannot stat: ' + SysErrorMessage(err);
    CloseHandle(h);
    Exit;
  end;
  if (fbi.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
  begin
    errMsg := 'is a directory';
    CloseHandle(h);
    Exit;
  end;
  ftype := GetFileType(h);
  if ftype <> FILE_TYPE_DISK then
  begin
    errMsg := 'not a regular file';
    CloseHandle(h);
    Exit;
  end;
  fsz := (Int64(fbi.nFileSizeHigh) shl 32) or Int64(fbi.nFileSizeLow);
  if fsz < 0 then
  begin
    errMsg := 'invalid file size';
    CloseHandle(h);
    Exit;
  end;
  cfd := _open_osfhandle(PtrInt(h), _O_RDONLY_ or _O_BINARY_);
  if cfd < 0 then
  begin
    CloseHandle(h);
    errMsg := 'cannot open input file';
    Exit;
  end;
  _setmode(cfd, _O_BINARY_);
  size := QWord(fsz);
  fd := cfd;
  Result := True;
end;
{$endif}

function ReadFd(fd: cint; var buf; len: csize_t; out n: csize_t;
  out errMsg: string): Boolean;
{$ifdef UNIX}
var
  r: TSsize;
{$endif}
{$ifdef WINDOWS}
var
  r: cint;
  req: cuint;
  e: cint;
{$endif}
begin
  errMsg := '';
  n := 0;
  if len = 0 then
  begin
    Result := True;
    Exit;
  end;
  {$ifdef UNIX}
  repeat
    r := fpRead(fd, buf, TSize(len));
  until (r >= 0) or (fpgeterrno <> ESysEINTR);
  if r < 0 then
  begin
    errMsg := SysErrorMessage(fpgeterrno);
    Exit(False);
  end;
  n := csize_t(r);
  Result := True;
  {$endif}
  {$ifdef WINDOWS}
  req := cuint(len);
  if req > $7FFFFFFF then req := $7FFFFFFF;
  repeat
    r := _read(fd, @buf, req);
    if r >= 0 then Break;
    e := _errno^;
    if e = 4 then Continue; { EINTR }
    errMsg := 'read failed (CRT errno ' + IntToStr(e) + ')';
    Exit(False);
  until False;
  n := csize_t(r);
  Result := True;
  {$endif}
end;

function ReadStdinChunk(var buf; len: csize_t; out n: csize_t;
  out errMsg: string): Boolean;
{$ifdef UNIX}
var
  r: TSsize;
begin
  Result := False;
  errMsg := '';
  n := 0;
  if len = 0 then
  begin
    Result := True;
    Exit;
  end;
  repeat
    r := fpRead(0, buf, TSize(len));
    if (r < 0) and (fpgeterrno = ESysEINTR) and (GStopSignal <> 0) then
    begin
      { A stop signal interrupted a blocked pipe read: report EOF so the
        caller can observe StopRequested and abort/clean its spool. }
      n := 0;
      Exit(True);
    end;
  until (r >= 0) or (fpgeterrno <> ESysEINTR);
  if r < 0 then
  begin
    errMsg := 'read stdin failed: ' + SysErrorMessage(fpgeterrno);
    Exit(False);
  end;
  n := csize_t(r);
  Result := True;
end;
{$endif}
{$ifdef WINDOWS}
var
  h: THandle;
  got: DWORD;
  req: DWORD;
  code: DWORD;
begin
  Result := False;
  errMsg := '';
  n := 0;
  if len = 0 then
  begin
    Result := True;
    Exit;
  end;
  h := GetStdHandle(STD_INPUT_HANDLE);
  if (h = 0) or (h = INVALID_HANDLE_VALUE) then
  begin
    errMsg := 'stdin is not available';
    Exit(False);
  end;
  if len > csize_t($7FFFFFFF) then
    req := $7FFFFFFF
  else
    req := DWORD(len);
  got := 0;
  if not ReadFile(h, buf, req, got, nil) then
  begin
    code := GetLastError;
    if (code = ERROR_BROKEN_PIPE) or (code = 995) or (GStopSignal <> 0) then
    begin
      n := 0;
      Result := True;
      Exit;
    end;
    errMsg := 'read stdin failed: ' + SysErrorMessage(code);
    Exit(False);
  end;
  n := csize_t(got);
  Result := True;
end;
{$endif}

function WriteStdoutAll(const buf; len: csize_t; out errMsg: string): Boolean;
{$ifdef UNIX}
var
  p: PByte;
  done: csize_t;
  w: TSsize;
  err: cint;
begin
  Result := False;
  errMsg := '';
  if len = 0 then
  begin
    Result := True;
    Exit;
  end;
  p := @buf;
  done := 0;
  while done < len do
  begin
    w := fpWrite(1, p^, TSize(len - done));
    if w < 0 then
    begin
      err := fpgeterrno;
      if err = ESysEINTR then Continue;
      errMsg := 'write stdout failed: ' + SysErrorMessage(err);
      Exit(False);
    end;
    if w = 0 then
    begin
      errMsg := 'write stdout failed: write returned 0';
      Exit(False);
    end;
    Inc(p, w);
    Inc(done, csize_t(w));
  end;
  Result := True;
end;
{$endif}
{$ifdef WINDOWS}
var
  h: THandle;
  p: PByte;
  done: csize_t;
  chunk: DWORD;
  written: DWORD;
  code: DWORD;
begin
  Result := False;
  errMsg := '';
  if len = 0 then
  begin
    Result := True;
    Exit;
  end;
  h := GetStdHandle(STD_OUTPUT_HANDLE);
  if (h = 0) or (h = INVALID_HANDLE_VALUE) then
  begin
    errMsg := 'stdout is not available';
    Exit(False);
  end;
  p := @buf;
  done := 0;
  while done < len do
  begin
    chunk := DWORD(len - done);
    if chunk > $40000000 then chunk := $40000000;
    written := 0;
    if not WriteFile(h, p^, chunk, written, nil) then
    begin
      code := GetLastError;
      errMsg := 'write stdout failed: ' + SysErrorMessage(code);
      Exit(False);
    end;
    if written = 0 then
    begin
      errMsg := 'write stdout failed: write returned 0';
      Exit(False);
    end;
    Inc(p, written);
    Inc(done, csize_t(written));
  end;
  Result := True;
end;
{$endif}

procedure CloseFd(fd: cint);
begin
  {$ifdef UNIX}
  if fd >= 0 then fpClose(fd);
  {$endif}
  {$ifdef WINDOWS}
  if fd >= 0 then _close(fd);
  {$endif}
end;

function SeekFd(fd: cint; offset: QWord; out errMsg: string): Boolean;
{$ifdef UNIX}
var
  r: Int64;
  err: cint;
{$endif}
{$ifdef WINDOWS}
var
  r: Int64;
{$endif}
begin
  Result := False;
  errMsg := '';
  if fd < 0 then
  begin
    errMsg := 'invalid file descriptor';
    Exit;
  end;
  if offset > QWord(High(Int64)) then
  begin
    errMsg := 'file offset too large';
    Exit;
  end;
  {$ifdef UNIX}
  repeat
    r := fpLSeek(fd, Int64(offset), 0);
    if r >= 0 then Break;
    err := fpgeterrno;
    if err = ESysEINTR then Continue;
    errMsg := 'seek failed: ' + SysErrorMessage(err);
    Exit(False);
  until False;
  if QWord(r) <> offset then
  begin
    errMsg := 'seek failed: unexpected file position';
    Exit(False);
  end;
  Result := True;
  {$endif}
  {$ifdef WINDOWS}
  r := _lseeki64(fd, Int64(offset), 0);
  if (r < 0) or (QWord(r) <> offset) then
  begin
    errMsg := 'seek failed (CRT errno ' + IntToStr(_errno^) + ')';
    Exit(False);
  end;
  Result := True;
  {$endif}
end;

function CurrentPid: QWord;
begin
  {$ifdef UNIX}
  Result := QWord(fpGetPid);
  {$endif}
  {$ifdef WINDOWS}
  Result := QWord(GetCurrentProcessId);
  {$endif}
end;

{$ifdef UNIX}
function EntryIsRegularFollowing(const path: string): Boolean;
var
  st: Stat;
begin
  Result := (path <> '') and (Pos(#0, path) = 0) and
    (fpStat(PChar(path), st) = 0) and fpS_ISREG(st.st_mode);
end;

function TryMkdirNew(const path: string; out alreadyExists: Boolean): Boolean;
var
  err: cint;
begin
  alreadyExists := False;
  Result := fpMkdir(PChar(path), &700) = 0;
  if not Result then
  begin
    err := fpgeterrno;
    alreadyExists := err = ESysEEXIST;
  end;
end;

function TryMkdirDefault(const path: string; out alreadyExists: Boolean): Boolean;
var
  err: cint;
begin
  alreadyExists := False;
  Result := fpMkdir(PChar(path), &777) = 0;
  if not Result then
  begin
    err := fpgeterrno;
    alreadyExists := err = ESysEEXIST;
  end;
end;

procedure RemoveFileQuiet(const path: string);
begin
  if path <> '' then fpUnlink(PChar(path));
end;

procedure RemoveDirQuiet(const path: string);
begin
  if path <> '' then fpRmdir(PChar(path));
end;
{$endif}

{$ifdef WINDOWS}
function EntryIsRegularFollowing(const path: string): Boolean;
var
  w: UnicodeString;
  h: THandle;
  fbi: BY_HANDLE_FILE_INFORMATION;
  ftype: DWORD;
begin
  Result := False;
  if (path = '') or (Pos(#0, path) > 0) then Exit;
  w := PathW(path);
  h := CreateFileW(PWideChar(w), FILE_READ_ATTRIBUTES_,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0);
  if h = INVALID_HANDLE_VALUE then Exit;
  try
    ftype := GetFileType(h);
    if ftype <> FILE_TYPE_DISK then Exit;
    if not GetFileInformationByHandle(h, fbi) then Exit;
    Result := (fbi.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) = 0;
  finally
    CloseHandle(h);
  end;
end;

function TryMkdirNew(const path: string; out alreadyExists: Boolean): Boolean;
var
  w: UnicodeString;
  code: DWORD;
begin
  alreadyExists := False;
  if (path = '') or (Pos(#0, path) > 0) then Exit(False);
  w := PathW(path);
  if CreateDirectoryW(PWideChar(w), nil) then
    Result := True
  else
    Result := False;
  if not Result then
  begin
    code := GetLastError;
    alreadyExists := (code = ERROR_ALREADY_EXISTS) or
      (code = ERROR_FILE_EXISTS);
  end;
end;

function TryMkdirDefault(const path: string; out alreadyExists: Boolean): Boolean;
begin
  Result := TryMkdirNew(path, alreadyExists);
end;

procedure RemoveFileQuiet(const path: string);
var
  w: UnicodeString;
begin
  if (path = '') or (Pos(#0, path) > 0) then Exit;
  w := PathW(path);
  DeleteFileW(PWideChar(w));
end;

procedure RemoveDirQuiet(const path: string);
var
  w: UnicodeString;
begin
  if (path = '') or (Pos(#0, path) > 0) then Exit;
  w := PathW(path);
  RemoveDirectoryW(PWideChar(w));
end;
{$endif}

{$ifdef linux}
const
  AT_FDCWD = -100;
  RENAME_NOREPLACE = 1;
function renameat2(olddirfd: cint; oldpath: PChar; newdirfd: cint;
  newpath: PChar; flags: cuint): cint; cdecl; external 'c' name 'renameat2';
{$endif}

{ Move temp to dest without replacing an existing name: renameat2 with
  RENAME_NOREPLACE where available (Linux 3.15+), else link()+unlink().
  Windows uses MoveFileExW without MOVEFILE_REPLACE_EXISTING. }
function MoveNoReplace(const a, b: string; out code: cint): Boolean;
{$ifdef UNIX}
var
  e: cint;
{$endif}
{$ifdef WINDOWS}
var
  wa, wb: UnicodeString;
  wcode: DWORD;
{$endif}
begin
  {$ifdef UNIX}
  {$ifdef linux}
  if renameat2(AT_FDCWD, PChar(a), AT_FDCWD, PChar(b), RENAME_NOREPLACE) = 0 then
  begin
    code := 0;
    Exit(True);
  end;
  e := fpgetCerrno;
  if e = ESysEEXIST then
  begin
    code := e;
    Exit(False);
  end;
  { ENOSYS / EINVAL / EXDEV etc.: try link() below }
  {$endif}
  if fpLink(PChar(a), PChar(b)) = 0 then
  begin
    code := 0;
    fpUnlink(PChar(a));
    Exit(True);
  end;
  code := fpgeterrno;
  Result := False;
  {$endif}
  {$ifdef WINDOWS}
  wa := PathW(a);
  wb := PathW(b);
  if MoveFileExW(PWideChar(wa), PWideChar(wb), 0) then
  begin
    code := 0;
    Exit(True);
  end;
  wcode := GetLastError;
  if (wcode = ERROR_FILE_EXISTS) or (wcode = ERROR_ALREADY_EXISTS) then
    code := WIN_EXISTS_ERR
  else
    code := cint(wcode);
  Result := False;
  {$endif}
end;

{ ------------------------------------------------------------------------- }
{ Directory support                                                          }
{ ------------------------------------------------------------------------- }
function EnsureDirPath(const path: string; out errMsg: string): Boolean;
var
  p, parent: string;
  already: Boolean;
begin
  Result := False;
  errMsg := '';
  p := path;
  while (Length(p) > 1) and (p[Length(p)] in PathSeparators) do
    Delete(p, Length(p), 1);
  if (p = '') or (p = '.') then
  begin
    Result := True;
    Exit;
  end;
  if (Length(p) = 1) and (p[1] in PathSeparators) then
  begin
    if EntryIsDirectory(p) then
    begin
      Result := True;
      Exit;
    end;
    errMsg := 'directory does not exist: ' + p;
    Exit;
  end;
  {$ifdef WINDOWS}
  if ((Length(p) = 2) and (p[2] = ':')) or
     ((Length(p) = 3) and (p[2] = ':') and (p[3] in ['/', '\'])) then
  begin
    if EntryIsDirectory(p) then
    begin
      Result := True;
      Exit;
    end;
    errMsg := 'drive does not exist: ' + p;
    Exit;
  end;
  {$endif}
  if EntryIsSymlinkNoFollow(p) then
  begin
    errMsg := 'path is a symlink: ' + p;
    Exit;
  end;
  if EntryIsDirectory(p) then
  begin
    Result := True;
    Exit;
  end;
  if EntryExists(p) then
  begin
    errMsg := 'path exists and is not a directory: ' + p;
    Exit;
  end;
  parent := ExtractFileDir(p);
  if (parent <> '') and (parent <> p) and (parent <> '.') then
    if not EnsureDirPath(parent, errMsg) then Exit;
  if TryMkdirDefault(p, already) then
  begin
    Result := True;
    Exit;
  end;
  if already and EntryIsDirectory(p) and not EntryIsSymlinkNoFollow(p) then
  begin
    Result := True;
    Exit;
  end;
  errMsg := 'cannot create directory: ' + p;
end;

function RemoveTreeQuiet(const path: string): Boolean;
var
  entries: TDirEntries;
  err: string;
  i: Integer;
  child: string;
begin
  if path = '' then Exit(True);
  if EntryIsSymlinkNoFollow(path) then
  begin
    RemoveFileQuiet(path);
    { On Windows a directory symlink/reparse point needs RemoveDirectory. }
    if EntryIsSymlinkNoFollow(path) then
      RemoveDirQuiet(path);
    Result := not EntryIsSymlinkNoFollow(path);
    Exit;
  end;
  if not EntryExists(path) then Exit(True);
  if not EntryIsDirectory(path) then
  begin
    RemoveFileQuiet(path);
    Result := not EntryExists(path);
    Exit;
  end;
  if ListDirectory(path, entries, err) then
    for i := 0 to Length(entries) - 1 do
    begin
      child := JoinPath(path, entries[i].Name);
      RemoveTreeQuiet(child);
    end;
  RemoveDirQuiet(path);
  Result := not EntryExists(path) and not EntryIsSymlinkNoFollow(path);
end;

function MoveDirNoReplace(const src, dst: string; out errMsg: string): Boolean;
{$ifdef UNIX}
var
  e: cint;
{$endif}
{$ifdef WINDOWS}
var
  wsrc, wdst: UnicodeString;
  code: DWORD;
{$endif}
begin
  Result := False;
  errMsg := '';
  {$ifdef UNIX}
  {$ifdef linux}
  if renameat2(AT_FDCWD, PChar(src), AT_FDCWD, PChar(dst), RENAME_NOREPLACE) = 0 then
  begin
    Result := True;
    Exit;
  end;
  e := fpgetCerrno;
  if e = ESysEEXIST then
  begin
    errMsg := 'output already exists (use -f to replace): ' + dst;
    Exit;
  end;
  {$endif}
  if EntryExists(dst) or EntryIsSymlinkNoFollow(dst) then
  begin
    errMsg := 'output already exists (use -f to replace): ' + dst;
    Exit;
  end;
  if fpRename(PChar(src), PChar(dst)) = 0 then
  begin
    Result := True;
    Exit;
  end;
  e := fpgeterrno;
  errMsg := 'cannot publish directory ' + dst + ': ' + SysErrorMessage(e);
  {$endif}
  {$ifdef WINDOWS}
  wsrc := PathW(src);
  wdst := PathW(dst);
  if MoveFileExW(PWideChar(wsrc), PWideChar(wdst), 0) then
  begin
    Result := True;
    Exit;
  end;
  code := GetLastError;
  if (code = ERROR_ALREADY_EXISTS) or (code = ERROR_FILE_EXISTS) then
    errMsg := 'output already exists (use -f to replace): ' + dst
  else
    errMsg := 'cannot publish directory ' + dst + ': ' + SysErrorMessage(code);
  {$endif}
end;

function MovePathReplace(const src, dst: string; out errMsg: string): Boolean;
{$ifdef UNIX}
var
  e: cint;
{$endif}
{$ifdef WINDOWS}
var
  wsrc, wdst: UnicodeString;
  code: DWORD;
{$endif}
begin
  Result := False;
  errMsg := '';
  {$ifdef UNIX}
  if fpRename(PChar(src), PChar(dst)) = 0 then
  begin
    Result := True;
    Exit;
  end;
  e := fpgeterrno;
  errMsg := 'cannot move ' + src + ' to ' + dst + ': ' + SysErrorMessage(e);
  {$endif}
  {$ifdef WINDOWS}
  wsrc := PathW(src);
  wdst := PathW(dst);
  if MoveFileExW(PWideChar(wsrc), PWideChar(wdst),
                 MOVEFILE_REPLACE_EXISTING) then
  begin
    Result := True;
    Exit;
  end;
  code := GetLastError;
  errMsg := 'cannot move ' + src + ' to ' + dst + ': ' + SysErrorMessage(code);
  {$endif}
end;

function PathIsWithin(const child, parent: string): Boolean;
var
  c, p, sep: string;
begin
  c := PathKey(child);
  p := PathKey(parent);
  if (c = '') or (p = '') then Exit(False);
  {$ifdef WINDOWS}
  sep := '\';
  {$else}
  sep := '/';
  {$endif}
  if not EndsWithSeparator(p) then
    p := p + sep;
  Result := (Length(c) > Length(p)) and (Copy(c, 1, Length(p)) = p);
end;

{$ifdef UNIX}
{ readdir rather than FindFirst: names are taken as the bytes the filesystem
  holds, and both a failed read and a failed stat are reported. }
function ListDirectory(const dir: string; out entries: TDirEntries;
  out errMsg: string): Boolean;
var
  d: pDir;
  ent: pDirent;
  full, name: string;
  st: Stat;
  e: TDirEntry;
  cnt: Integer;
  err: cint;
begin
  Result := False;
  entries := nil;
  errMsg := '';
  if dir = '' then
  begin
    errMsg := 'empty directory name';
    Exit;
  end;
  d := fpOpenDir(PChar(dir));
  if d = nil then
  begin
    errMsg := 'cannot open directory: ' + SysErrorMessage(fpgeterrno);
    Exit;
  end;
  cnt := 0;
  err := 0;
  try
    repeat
      fpseterrno(0);
      ent := fpReadDir(d^);
      if ent = nil then
      begin
        err := fpgeterrno;
        Break;
      end;
      name := StrPas(PChar(@ent^.d_name[0]));
      if (name = '.') or (name = '..') then Continue;
      full := JoinPath(dir, name);
      e.Name := name;
      e.IsSymlink := False;
      e.IsDir := False;
      e.IsRegular := False;
      e.Error := '';
      if fpLStat(PChar(full), st) <> 0 then
        e.Error := SysErrorMessage(fpgeterrno)
      else
      begin
        e.IsSymlink := fpS_ISLNK(st.st_mode);
        e.IsDir := (not e.IsSymlink) and fpS_ISDIR(st.st_mode);
        e.IsRegular := (not e.IsSymlink) and fpS_ISREG(st.st_mode);
      end;
      if cnt >= Length(entries) then
        SetLength(entries, cnt * 2 + 16);
      entries[cnt] := e;
      Inc(cnt);
    until False;
  finally
    fpCloseDir(d^);
  end;
  if err <> 0 then
  begin
    entries := nil;
    errMsg := 'cannot read directory: ' + SysErrorMessage(err);
    Exit;
  end;
  SetLength(entries, cnt);
  Result := True;
end;
{$endif}

{$ifdef WINDOWS}
function ListDirectory(const dir: string; out entries: TDirEntries;
  out errMsg: string): Boolean;
var
  mask: UnicodeString;
  wfd: TWIN32FindDataW;
  hFind: THandle;
  name: string;
  e: TDirEntry;
  cnt: Integer;
  attrs: DWORD;
  code: DWORD;
begin
  Result := False;
  entries := nil;
  errMsg := '';
  if dir = '' then
  begin
    errMsg := 'empty directory name';
    Exit;
  end;
  mask := PathW(JoinPath(dir, '*'));
  hFind := FindFirstFileW(PWideChar(mask), wfd);
  if hFind = INVALID_HANDLE_VALUE then
  begin
    { only "no match" means an empty directory (the root of an empty drive);
      access denied and the rest are errors }
    code := GetLastError;
    if (code = ERROR_FILE_NOT_FOUND) and EntryIsDirectory(dir) then
    begin
      Result := True;
      Exit;
    end;
    errMsg := 'cannot open directory: ' + SysErrorMessage(code);
    Exit;
  end;
  cnt := 0;
  code := ERROR_SUCCESS;
  try
    repeat
      name := WideZToUtf8(PWideChar(@wfd.cFileName[0]));
      if (name <> '.') and (name <> '..') then
      begin
        attrs := wfd.dwFileAttributes;
        e.Name := name;
        e.IsSymlink := ((attrs and FILE_ATTRIBUTE_REPARSE_POINT) <> 0) and
          TagIsLink(wfd.dwReserved0);
        e.IsDir := ((attrs and FILE_ATTRIBUTE_DIRECTORY) <> 0) and not e.IsSymlink;
        e.IsRegular := (not e.IsSymlink) and (not e.IsDir) and
          ((attrs and FILE_ATTRIBUTE_DEVICE) = 0);
        e.Error := '';
        { Win32 drops a trailing dot or space, so the path would open another file }
        if (name <> '') and (name[Length(name)] in ['.', ' ']) then
          e.Error := 'name ends with a dot or a space';
        if e.Error <> '' then
        begin
          e.IsSymlink := False;
          e.IsDir := False;
          e.IsRegular := False;
        end;
        if cnt >= Length(entries) then
          SetLength(entries, cnt * 2 + 16);
        entries[cnt] := e;
        Inc(cnt);
      end;
      code := ERROR_SUCCESS;
      if not FindNextFileW(hFind, wfd) then code := GetLastError;
    until code <> ERROR_SUCCESS;
  finally
    Windows.FindClose(hFind);
  end;
  if code <> ERROR_NO_MORE_FILES then
  begin
    entries := nil;
    errMsg := 'cannot read directory: ' + SysErrorMessage(code);
    Exit;
  end;
  SetLength(entries, cnt);
  Result := True;
end;
{$endif}

{$ifdef UNIX}
function MetadataPlatformFeatures: LongWord;
begin
  Result := METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE or
    METADATA_FEATURE_OWNER or METADATA_FEATURE_HARDLINK or
    METADATA_FEATURE_SYMLINK;
  {$ifdef linux}
  Result := Result or METADATA_FEATURE_XATTR;
  {$endif}
end;

function EntryStatNoFollow(const path: string; out info: TEntryStatInfo): Boolean;
var
  st: Stat;
  nsec: QWord;
begin
  Result := False;
  FillChar(info, SizeOf(info), 0);
  if (path = '') or (Pos(#0, path) > 0) then Exit;
  if fpLStat(PChar(path), st) <> 0 then Exit;
  info.Dev := QWord(st.st_dev);
  info.Ino := QWord(st.st_ino);
  if QWord(st.st_nlink) > QWord(High(LongWord)) then
    info.NLink := High(LongWord)
  else
    info.NLink := LongWord(st.st_nlink);
  info.Mode := LongWord(st.st_mode) and $FFF;
  info.Uid := LongWord(st.st_uid);
  info.Gid := LongWord(st.st_gid);
  info.MtimeSec := Int64(st.st_mtime);
  {$ifdef DARWIN}
  nsec := 0; { FPC's Darwin Stat record has no nanosecond field }
  {$else}
  nsec := QWord(st.st_mtime_nsec);
  {$endif}
  if nsec > 999999999 then nsec := nsec mod 1000000000;
  info.MtimeNsec := LongWord(nsec);
  Result := True;
end;

function EntryReadLink(const path: string; out target: string;
  out errMsg: string): Boolean;
var
  buf: array[0..METADATA_MAX_SYMLINK_TARGET] of Char;
  got: cint;
begin
  Result := False;
  errMsg := '';
  target := '';
  if (path = '') or (Pos(#0, path) > 0) then
  begin
    errMsg := 'invalid symlink path';
    Exit;
  end;
  FillChar(buf, SizeOf(buf), 0);
  got := fpReadLink(PChar(path), @buf[0], csize_t(SizeOf(buf)));
  if got < 0 then
  begin
    errMsg := 'cannot read symlink: ' + SysErrorMessage(fpgeterrno);
    Exit;
  end;
  if got >= cint(SizeOf(buf)) then
  begin
    errMsg := 'symlink target is too long';
    Exit;
  end;
  SetLength(target, Integer(got));
  if got > 0 then
    Move(buf[0], target[1], Integer(got));
  Result := True;
end;

function EntryCreateSymlink(const target, linkPath: string;
  out errMsg: string): Boolean;
begin
  Result := False;
  errMsg := '';
  if (target = '') or (Pos(#0, target) > 0) or (linkPath = '') or
     (Pos(#0, linkPath) > 0) then
  begin
    errMsg := 'invalid symlink arguments';
    Exit;
  end;
  if fpSymlink(PChar(target), PChar(linkPath)) = 0 then
  begin
    Result := True;
    Exit;
  end;
  errMsg := 'cannot create symlink: ' + SysErrorMessage(fpgeterrno);
end;

function EntryCreateHardlink(const existingPath, newPath: string;
  out errMsg: string): Boolean;
begin
  Result := False;
  errMsg := '';
  if (existingPath = '') or (Pos(#0, existingPath) > 0) or
     (newPath = '') or (Pos(#0, newPath) > 0) then
  begin
    errMsg := 'invalid hardlink arguments';
    Exit;
  end;
  if fpLink(PChar(existingPath), PChar(newPath)) = 0 then
  begin
    Result := True;
    Exit;
  end;
  errMsg := 'cannot create hardlink: ' + SysErrorMessage(fpgeterrno);
end;

function EntrySetMetaMode(const path: string; mode: LongWord;
  out errMsg: string): Boolean;
begin
  Result := False;
  errMsg := '';
  if (path = '') or (Pos(#0, path) > 0) then
  begin
    errMsg := 'invalid path';
    Exit;
  end;
  if FpChmod(PChar(path), TMode(mode and $3FF)) = 0 then
  begin
    Result := True;
    Exit;
  end;
  errMsg := 'cannot set mode: ' + SysErrorMessage(fpgeterrno);
end;

function EntrySetMetaTime(const path: string; sec: Int64; nsec: LongWord;
  noFollow: Boolean; out errMsg: string): Boolean;
var
  times: array[0..1] of TUnixTimeSpec;
  flags: cint;
  s32: Int64;
begin
  Result := False;
  errMsg := '';
  if (path = '') or (Pos(#0, path) > 0) then
  begin
    errMsg := 'invalid path';
    Exit;
  end;
  if nsec > 999999999 then
  begin
    errMsg := 'invalid nanosecond timestamp';
    Exit;
  end;
  {$ifdef CPU64}
  times[0].tv_sec := 0;
  times[0].tv_nsec := 1073741822; { UTIME_OMIT: preserve atime }
  times[1].tv_sec := sec;
  times[1].tv_nsec := nsec;
  {$else}
  if (sec < Low(LongInt)) or (sec > High(LongInt)) then
  begin
    errMsg := 'timestamp out of 32-bit range';
    Exit;
  end;
  s32 := sec;
  times[0].tv_sec := LongInt(s32);
  times[0].tv_nsec := 1073741822;
  times[1].tv_sec := LongInt(s32);
  times[1].tv_nsec := LongInt(nsec);
  {$endif}
  if noFollow then
    flags := $100 { AT_SYMLINK_NOFOLLOW }
  else
    flags := 0;
  if utimensat(-100 { AT_FDCWD }, PChar(path), @times[0], flags) = 0 then
  begin
    Result := True;
    Exit;
  end;
  errMsg := 'cannot set timestamp: ' + SysErrorMessage(fpgeterrno);
end;

function EntrySetMetaOwner(const path: string; uid, gid: LongWord;
  out errMsg: string): Boolean;
begin
  Result := False;
  errMsg := '';
  if (path = '') or (Pos(#0, path) > 0) then
  begin
    errMsg := 'invalid path';
    Exit;
  end;
  if lchown(PChar(path), uid, gid) = 0 then
  begin
    Result := True;
    Exit;
  end;
  errMsg := 'cannot set owner: ' + SysErrorMessage(fpgeterrno);
end;

{$ifdef linux}
function EntryListXattrs(const path: string; out attrs: TXattrList;
  out errMsg: string): Boolean;
var
  listBuf: string;
  sz, got: PtrInt;
  listPos, start, len, idx: SizeInt;
  name: string;
  vlen, r: PtrInt;
  err: cint;
begin
  Result := False;
  attrs := nil;
  errMsg := '';
  if (path = '') or (Pos(#0, path) > 0) then
  begin
    errMsg := 'invalid path';
    Exit;
  end;
  sz := listxattr(PChar(path), nil, 0);
  if sz < 0 then
  begin
    err := fpgetCerrno;
    if (err = ESysENOTSUP_) or (err = ESysENOSYS) then
      Result := True { the filesystem has no attributes }
    else
      errMsg := 'cannot list them: ' + SysErrorMessage(err);
    Exit;
  end;
  if sz = 0 then
  begin
    Result := True;
    Exit;
  end;
  if sz > 1048576 then
  begin
    errMsg := 'extended attribute name list is too large';
    Exit;
  end;
  SetLength(listBuf, SizeInt(sz));
  got := listxattr(PChar(path), PChar(listBuf), csize_t(sz));
  if got < 0 then
  begin
    errMsg := 'cannot list them: ' + SysErrorMessage(fpgetCerrno);
    Exit;
  end;
  if got > sz then got := sz;
  listPos := 1;
  while listPos <= SizeInt(got) do
  begin
    start := listPos;
    while (listPos <= SizeInt(got)) and (listBuf[listPos] <> #0) do Inc(listPos);
    len := listPos - start;
    Inc(listPos); { skip NUL }
    if len <= 0 then Continue;
    name := Copy(listBuf, start, len);
    if Copy(name, 1, 5) <> 'user.' then Continue;
    if Length(name) > METADATA_MAX_XATTR_NAME then
    begin
      errMsg := 'extended attribute name is too long';
      Exit;
    end;
    if Length(attrs) >= METADATA_MAX_XATTR_COUNT then
    begin
      errMsg := 'too many extended attributes';
      Exit;
    end;
    vlen := getxattr(PChar(path), PChar(name), nil, 0);
    if vlen < 0 then
    begin
      errMsg := 'cannot read ' + name + ': ' + SysErrorMessage(fpgetCerrno);
      Exit;
    end;
    if QWord(vlen) > QWord(METADATA_MAX_XATTR_VALUE) then
    begin
      errMsg := 'extended attribute value is too large';
      Exit;
    end;
    idx := Length(attrs);
    SetLength(attrs, idx + 1);
    attrs[idx].Name := name;
    attrs[idx].Value := '';
    if vlen > 0 then
    begin
      SetLength(attrs[idx].Value, SizeInt(vlen));
      r := getxattr(PChar(path), PChar(name),
        @attrs[idx].Value[1], csize_t(vlen));
      if r < 0 then
      begin
        errMsg := 'cannot read ' + name + ': ' + SysErrorMessage(fpgetCerrno);
        Exit;
      end;
      if r > vlen then r := vlen;
      if r <> vlen then SetLength(attrs[idx].Value, SizeInt(r));
    end;
  end;
  Result := True;
end;

function EntrySetXattr(const path, name, value: string;
  out errMsg: string): Boolean;
var
  vptr: Pointer;
begin
  Result := False;
  errMsg := '';
  if (path = '') or (name = '') or (Pos(#0, path) > 0) or
     (Pos(#0, name) > 0) then
  begin
    errMsg := 'invalid xattr arguments';
    Exit;
  end;
  if Length(value) > 0 then
    vptr := @value[1]
  else
    vptr := nil;
  if setxattr(PChar(path), PChar(name), vptr, csize_t(Length(value)), 0) = 0 then
  begin
    Result := True;
    Exit;
  end;
  errMsg := 'cannot set xattr: ' + SysErrorMessage(fpgeterrno);
end;
{$else}
function EntryListXattrs(const path: string; out attrs: TXattrList;
  out errMsg: string): Boolean;
begin
  attrs := nil;
  errMsg := '';
  Result := True;
end;

function EntrySetXattr(const path, name, value: string;
  out errMsg: string): Boolean;
begin
  errMsg := 'extended attributes are not supported on this platform';
  Result := False;
end;
{$endif}

{$endif}

{$ifdef UNIX}
procedure SyncDirectoryOf(const destPath: string);
var
  dir: string;
  fd: cint;
begin
  dir := ExtractFileDir(destPath);
  if dir = '' then dir := '.';
  fd := fpOpen(PChar(dir), O_RDONLY or O_CLOEXEC_, 0);
  if fd < 0 then Exit;
  repeat
  until (fpfsync(fd) = 0) or (fpgeterrno <> ESysEINTR);
  fpClose(fd);
end;
{$endif}

{$ifdef WINDOWS}
procedure SyncDirectoryOf(const destPath: string);
begin
  { Windows has no portable directory fsync; FlushFileBuffers on the temp
    handle plus MOVEFILE_WRITE_THROUGH cover the file data and rename. }
  if destPath = '' then Exit;
end;
{$endif}

procedure SyncParentOf(const path: string);
begin
  if path = '' then Exit;
  SyncDirectoryOf(path);
end;

procedure DiscardAtomic(var a: TAtomicOut);
begin
  {$ifdef UNIX}
  if a.Fd >= 0 then
  begin
    fpClose(a.Fd);
    a.Fd := -1;
  end;
  {$endif}
  {$ifdef WINDOWS}
  if a.Handle <> 0 then
  begin
    CloseHandle(a.Handle);
    a.Handle := 0;
  end;
  a.Fd := -1;
  {$endif}
  if a.Active and (a.TmpPath <> '') then
  begin
    RemoveFileQuiet(a.TmpPath);
    UnregisterTemp(a.TmpPath);
  end;
  a.Active := False;
  a.TmpPath := '';
  a.DestPath := '';
end;

{$ifdef UNIX}
function AtomicBegin(var a: TAtomicOut; const destPath: string;
  out errMsg: string): Boolean;
var
  dir, name, full: string;
  fd: cint;
  seq: Integer;
  err: cint;
begin
  Result := False;
  errMsg := '';
  a.Active := False;
  a.Fd := -1;
  a.TmpPath := '';
  a.DestPath := destPath;
  if destPath = '' then
  begin
    errMsg := 'empty output path';
    Exit;
  end;
  dir := ExtractFileDir(destPath);
  if dir = '' then dir := '.';
  if not DirectoryExists(dir) then
  begin
    errMsg := 'output directory does not exist: ' + dir;
    Exit;
  end;
  for seq := 0 to 9999 do
  begin
    name := '.loly-tmp-' + IntToStr(fpGetPid) + '-' + IntToStr(seq);
    full := JoinPath(dir, name);
    repeat
      fd := fpOpen(PChar(full), O_RDWR or O_CREAT or O_EXCL or O_CLOEXEC_, &666);
      if fd >= 0 then Break;
      err := fpgeterrno;
      if err = ESysEINTR then Continue;
      Break;
    until False;
    if fd >= 0 then
    begin
      a.Active := True;
      a.Fd := fd;
      a.TmpPath := full;
      RegisterTemp(full);
      Exit(True);
    end;
    if err <> ESysEEXIST then
    begin
      errMsg := 'cannot create temporary file in ' + dir + ': ' + SysErrorMessage(err);
      Exit(False);
    end;
  end;
  errMsg := 'cannot allocate a temporary file name in ' + dir;
end;
{$endif}

{$ifdef WINDOWS}
function AtomicBegin(var a: TAtomicOut; const destPath: string;
  out errMsg: string): Boolean;
var
  dir, name, full: string;
  w: UnicodeString;
  h: THandle;
  seq: Integer;
  code: DWORD;
begin
  Result := False;
  errMsg := '';
  a.Active := False;
  a.Fd := -1;
  a.Handle := 0;
  a.TmpPath := '';
  a.DestPath := destPath;
  if destPath = '' then
  begin
    errMsg := 'empty output path';
    Exit;
  end;
  dir := ExtractFileDir(destPath);
  if dir = '' then dir := '.';
  if not EntryIsDirectory(dir) then
  begin
    errMsg := 'output directory does not exist: ' + dir;
    Exit;
  end;
  for seq := 0 to 9999 do
  begin
    name := '.loly-tmp-' + IntToStr(CurrentPid) + '-' + IntToStr(seq);
    full := JoinPath(dir, name);
    w := PathW(full);
    h := CreateFileW(PWideChar(w), GENERIC_READ or GENERIC_WRITE,
      FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
      nil, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, 0);
    if h <> INVALID_HANDLE_VALUE then
    begin
      a.Active := True;
      a.Fd := -1;
      a.Handle := h;
      a.TmpPath := full;
      RegisterTemp(full);
      Exit(True);
    end;
    code := GetLastError;
    if (code <> ERROR_FILE_EXISTS) and (code <> ERROR_ALREADY_EXISTS) then
    begin
      errMsg := 'cannot create temporary file in ' + dir + ': ' +
        SysErrorMessage(code);
      Exit(False);
    end;
  end;
  errMsg := 'cannot allocate a temporary file name in ' + dir;
end;
{$endif}

{$ifdef UNIX}
function AtomicWrite(var a: TAtomicOut; const data; len: csize_t;
  out errMsg: string): Boolean;
var
  p: PByte;
  done: csize_t;
  n: TSsize;
  err: cint;
begin
  Result := False;
  errMsg := '';
  if (not a.Active) or (a.Fd < 0) then
  begin
    errMsg := 'temporary output is not open';
    Exit;
  end;
  if len = 0 then
  begin
    Result := True;
    Exit;
  end;
  p := @data;
  done := 0;
  while done < len do
  begin
    n := fpWrite(a.Fd, p^, len - done);
    if n < 0 then
    begin
      err := fpgeterrno;
      if err = ESysEINTR then Continue;
      errMsg := 'write failed: ' + SysErrorMessage(err);
      if (err = ESysENOSPC) or (err = ESysEDQUOT) then
        DiskFullSeen := True;
      Exit(False);
    end;
    if n = 0 then
    begin
      errMsg := 'write returned 0';
      Exit(False);
    end;
    Inc(p, n);
    Inc(done, n);
  end;
  Result := True;
end;
{$endif}

{$ifdef WINDOWS}
function AtomicWrite(var a: TAtomicOut; const data; len: csize_t;
  out errMsg: string): Boolean;
var
  p: PByte;
  done: csize_t;
  chunk: csize_t;
  written: DWORD;
  code: DWORD;
begin
  Result := False;
  errMsg := '';
  if (not a.Active) or (a.Handle = 0) then
  begin
    errMsg := 'temporary output is not open';
    Exit;
  end;
  if len = 0 then
  begin
    Result := True;
    Exit;
  end;
  p := @data;
  done := 0;
  while done < len do
  begin
    chunk := len - done;
    if chunk > csize_t($40000000) then chunk := csize_t($40000000);
    written := 0;
    if not WriteFile(a.Handle, p^, DWORD(chunk), written, nil) then
    begin
      code := GetLastError;
      errMsg := 'write failed: ' + SysErrorMessage(code);
      { ERROR_HANDLE_DISK_FULL, ERROR_DISK_FULL }
      if (code = 39) or (code = 112) then
        DiskFullSeen := True;
      Exit(False);
    end;
    if written = 0 then
    begin
      errMsg := 'write returned 0';
      Exit(False);
    end;
    Inc(p, written);
    Inc(done, csize_t(written));
  end;
  Result := True;
end;
{$endif}

{$ifdef UNIX}
function AtomicCommit(var a: TAtomicOut; force, noSync: Boolean;
  out errMsg: string): Boolean;
var
  synced: Boolean;
  err: cint;
  code: cint;
begin
  Result := False;
  errMsg := '';
  if (not a.Active) or (a.Fd < 0) then
  begin
    errMsg := 'no temporary output to commit';
    Exit;
  end;
  if not noSync then
  begin
    repeat
      synced := fpfsync(a.Fd) = 0;
      err := fpgeterrno;
    until synced or (err <> ESysEINTR);
    if not synced then
    begin
      errMsg := 'cannot sync output: ' + SysErrorMessage(err);
      DiscardAtomic(a);
      Exit(False);
    end;
  end;
  repeat
    synced := fpClose(a.Fd) = 0;
    err := fpgeterrno;
  until synced or (err <> ESysEINTR);
  a.Fd := -1;
  if not synced then
  begin
    errMsg := 'cannot close temporary output: ' + SysErrorMessage(err);
    DiscardAtomic(a);
    Exit(False);
  end;
  if force then
  begin
    if fpRename(PChar(a.TmpPath), PChar(a.DestPath)) <> 0 then
    begin
      errMsg := 'cannot replace output ' + a.DestPath + ': ' + SysErrorMessage(fpgeterrno);
      DiscardAtomic(a);
      Exit(False);
    end;
  end
  else
  begin
    if not MoveNoReplace(a.TmpPath, a.DestPath, code) then
    begin
      if code = ESysEEXIST then
        errMsg := 'output already exists (use -f to replace): ' + a.DestPath
      else
        errMsg := 'cannot publish output ' + a.DestPath + ': ' + SysErrorMessage(code);
      DiscardAtomic(a);
      Exit(False);
    end;
  end;
  UnregisterTemp(a.TmpPath);
  a.Active := False;
  a.TmpPath := '';
  if not noSync then
    SyncDirectoryOf(a.DestPath);
  a.DestPath := '';
  Result := True;
end;
{$endif}

{$ifdef WINDOWS}
function AtomicCommit(var a: TAtomicOut; force, noSync: Boolean;
  out errMsg: string): Boolean;
var
  wa, wb: UnicodeString;
  code: DWORD;
  flags: DWORD;
begin
  Result := False;
  errMsg := '';
  if (not a.Active) or (a.Handle = 0) then
  begin
    errMsg := 'no temporary output to commit';
    Exit;
  end;
  if not noSync then
  begin
    if not FlushFileBuffers(a.Handle) then
    begin
      errMsg := 'cannot sync output: ' + SysErrorMessage(GetLastError);
      DiscardAtomic(a);
      Exit(False);
    end;
  end;
  if not CloseHandle(a.Handle) then
  begin
    code := GetLastError;
    a.Handle := 0;
    errMsg := 'cannot close temporary output: ' + SysErrorMessage(code);
    DiscardAtomic(a);
    Exit(False);
  end;
  a.Handle := 0;
  wa := PathW(a.TmpPath);
  wb := PathW(a.DestPath);
  flags := 0;
  if not noSync then
    flags := flags or MOVEFILE_WRITE_THROUGH_;
  if force then
    flags := flags or MOVEFILE_REPLACE_EXISTING;
  if not MoveFileExW(PWideChar(wa), PWideChar(wb), flags) then
  begin
    code := GetLastError;
    if (not force) and
       ((code = ERROR_ALREADY_EXISTS) or (code = ERROR_FILE_EXISTS)) then
      errMsg := 'output already exists (use -f to replace): ' + a.DestPath
    else if force then
      errMsg := 'cannot replace output ' + a.DestPath + ': ' +
        SysErrorMessage(code)
    else
      errMsg := 'cannot publish output ' + a.DestPath + ': ' +
        SysErrorMessage(code);
    DiscardAtomic(a);
    Exit(False);
  end;
  UnregisterTemp(a.TmpPath);
  a.Active := False;
  a.TmpPath := '';
  if not noSync then
    SyncDirectoryOf(a.DestPath);
  a.DestPath := '';
  Result := True;
end;
{$endif}

function AtomicReadAt(var a: TAtomicOut; offset: QWord; var data; len: csize_t;
  out errMsg: string): Boolean;
var
  p: PByte;
  h: THandle;
  want, n: LongInt;
begin
  Result := False;
  errMsg := '';
  {$ifdef WINDOWS}
  h := a.Handle;
  if (not a.Active) or (h = 0) then
  {$else}
  h := a.Fd;
  if (not a.Active) or (h < 0) then
  {$endif}
  begin
    errMsg := 'temporary output is not open';
    Exit;
  end;
  if FileSeek(h, Int64(offset), fsFromBeginning) <> Int64(offset) then
  begin
    errMsg := 'seek failed: ' + SysErrorMessage(GetLastOSError);
    Exit;
  end;
  p := @data;
  while len > 0 do
  begin
    want := $40000000;
    if len < csize_t(want) then want := LongInt(len);
    n := FileRead(h, p^, want);
    if n <= 0 then
    begin
      errMsg := 'read back of temporary output failed';
      Exit;
    end;
    Inc(p, n);
    Dec(len, n);
  end;
  if FileSeek(h, Int64(0), fsFromEnd) < 0 then
  begin
    errMsg := 'seek failed: ' + SysErrorMessage(GetLastOSError);
    Exit;
  end;
  Result := True;
end;

procedure AtomicAbort(var a: TAtomicOut);
begin
  DiscardAtomic(a);
end;

function PublishFile(const src, dest: string; force, noSync: Boolean;
  out errMsg: string): Boolean;
var
  code: cint;
begin
  Result := False;
  errMsg := '';
  if (src = '') or (dest = '') then
  begin
    errMsg := 'empty output path';
    Exit;
  end;
  if force then
  begin
    if not MovePathReplace(src, dest, errMsg) then Exit;
  end
  else
  begin
    if not MoveNoReplace(src, dest, code) then
    begin
      {$ifdef WINDOWS}
      if code = WIN_EXISTS_ERR then
      {$else}
      if code = ESysEEXIST then
      {$endif}
        errMsg := 'output already exists (use -f to replace): ' + dest
      else
        errMsg := 'cannot publish output ' + dest + ': ' + SysErrorMessage(code);
      Exit;
    end;
  end;
  if not noSync then
    SyncParentOf(dest);
  Result := True;
end;

function ParseLolyTempName(const name: string; out pid, seq: QWord): Boolean;
const
  Prefix = '.loly-tmp-';
var
  rest, pStr, sStr: string;
  k, i: Integer;
begin
  Result := False;
  pid := 0;
  seq := 0;
  if Copy(name, 1, Length(Prefix)) <> Prefix then Exit;
  rest := Copy(name, Length(Prefix) + 1, MaxInt);
  k := Pos('-', rest);
  if k <= 1 then Exit;
  pStr := Copy(rest, 1, k - 1);
  sStr := Copy(rest, k + 1, MaxInt);
  if sStr = '' then Exit;
  for i := 1 to Length(pStr) do
    if not (pStr[i] in ['0'..'9']) then Exit;
  for i := 1 to Length(sStr) do
    if not (sStr[i] in ['0'..'9']) then Exit;
  if not TryStrToQWord(pStr, pid) then Exit;
  if not TryStrToQWord(sStr, seq) then Exit;
  Result := True;
end;

{$ifdef UNIX}
function PidAlive(pid: Int64): Boolean;
begin
  if (pid <= 0) or (pid > High(LongInt)) then Exit(False);
  if fpKill(TPid(pid), 0) = 0 then Exit(True);
  Result := fpgeterrno <> ESysESRCH;
end;

function CleanOldTempsInDir(const dir: string; var removed: Integer): Boolean;
var
  sr: TSearchRec;
  mask, full, name: string;
  st: Stat;
  pid, seq: QWord;
  nowT, nowSec: TTime;
  alive, isDir: Boolean;
begin
  removed := 0;
  Result := True;
  if not DirectoryExists(dir) then Exit;
  mask := JoinPath(dir, '.loly-tmp-*');
  if FindFirst(mask, faAnyFile, sr) <> 0 then Exit;
  try
    repeat
      name := UTF8Encode(sr.Name);
      if not ParseLolyTempName(name, pid, seq) then Continue;
      full := JoinPath(dir, name);
      if fpLStat(PChar(full), st) <> 0 then Continue;
      isDir := fpS_ISDIR(st.st_mode);
      if (not fpS_ISREG(st.st_mode)) and (not isDir) then Continue;
      if st.st_uid <> fpGetEuid then Continue;
      nowSec := fpTime(nowT);
      if (nowSec >= st.st_mtime) and (nowSec - st.st_mtime < TEMP_MAX_AGE_SECONDS) then Continue;
      if nowSec < st.st_mtime then Continue; { future mtime: leave it alone }
      if (pid = 0) or (pid > QWord(High(LongInt))) then Continue;
      if pid = QWord(fpGetPid) then Continue;
      alive := PidAlive(Int64(pid));
      if alive then Continue;
      if isDir then
      begin
        if RemoveTreeQuiet(full) then Inc(removed);
      end
      else if fpUnlink(PChar(full)) = 0 then Inc(removed);
    until FindNext(sr) <> 0;
  finally
    FindClose(sr);
  end;
end;
{$endif}

{$ifdef WINDOWS}
function CleanOldTempsInDir(const dir: string; var removed: Integer): Boolean;
var
  mask, full, name: string;
  wmask: UnicodeString;
  wfd: TWIN32FindDataW;
  hFind: THandle;
  pid, seq: QWord;
  nowFt: TFileTime;
  mtimeSec, nowSec: QWord;
  attrs: DWORD;
  isDir: Boolean;
begin
  removed := 0;
  Result := True;
  if not EntryIsDirectory(dir) then Exit;
  mask := JoinPath(dir, '.loly-tmp-*');
  wmask := PathW(mask);
  hFind := FindFirstFileW(PWideChar(wmask), wfd);
  if hFind = INVALID_HANDLE_VALUE then Exit;
  try
    repeat
      name := WideZToUtf8(PWideChar(@wfd.cFileName[0]));
      if not ParseLolyTempName(name, pid, seq) then Continue;
      attrs := wfd.dwFileAttributes;
      if (attrs and
          (FILE_ATTRIBUTE_REPARSE_POINT or FILE_ATTRIBUTE_DEVICE)) <> 0 then Continue;
      isDir := (attrs and FILE_ATTRIBUTE_DIRECTORY) <> 0;
      full := JoinPath(dir, name);
      GetSystemTimeAsFileTime(nowFt);
      nowSec := FileTimeToUnixSec(nowFt);
      mtimeSec := FileTimeToUnixSec(wfd.ftLastWriteTime);
      if (nowSec >= mtimeSec) and
         (nowSec - mtimeSec < QWord(TEMP_MAX_AGE_SECONDS)) then Continue;
      if nowSec < mtimeSec then Continue; { future mtime: leave it alone }
      if pid = QWord(GetCurrentProcessId) then Continue;
      if WinFileAlive(pid) then Continue;
      if isDir then
      begin
        if RemoveTreeQuiet(full) then Inc(removed);
      end
      else if DeleteFileW(PWideChar(PathW(full))) then Inc(removed);
    until not FindNextFileW(hFind, wfd);
  finally
    FindClose(hFind);
  end;
end;
{$endif}

{$ifdef UNIX}
function PathKey(const path: string): string;
begin
  Result := ExpandFileName(path);
end;

function SameFilePath(const a, b: string): Boolean;
var
  sa, sb: Stat;
begin
  if PathKey(a) = PathKey(b) then
  begin
    Result := True;
    Exit;
  end;
  if (fpStat(PChar(a), sa) = 0) and (fpStat(PChar(b), sb) = 0) then
    Result := (sa.st_dev = sb.st_dev) and (sa.st_ino = sb.st_ino)
  else
    Result := False;
end;

function EntryExists(const path: string): Boolean;
var
  st: Stat;
begin
  Result := (Pos(#0, path) = 0) and (fpLStat(PChar(path), st) = 0);
end;

function EntryIsDirectory(const path: string): Boolean;
var
  st: Stat;
begin
  Result := (Pos(#0, path) = 0) and (fpStat(PChar(path), st) = 0) and fpS_ISDIR(st.st_mode);
end;

function EntryIsRegularNoFollow(const path: string): Boolean;
var
  st: Stat;
begin
  Result := (Pos(#0, path) = 0) and (fpLStat(PChar(path), st) = 0) and fpS_ISREG(st.st_mode);
end;

function EntryIsSymlinkNoFollow(const path: string): Boolean;
var
  st: Stat;
begin
  Result := (Pos(#0, path) = 0) and (fpLStat(PChar(path), st) = 0) and fpS_ISLNK(st.st_mode);
end;
{$endif}

{$ifdef WINDOWS}
function PathKey(const path: string): string;
var
  w, buf: UnicodeString;
  n, m: DWORD;
  filePart: LPWSTR;
begin
  if path = '' then Exit('');
  w := PathW(path);
  filePart := nil;
  n := GetFullPathNameW(PWideChar(w), 0, nil, filePart);
  if n = 0 then
  begin
    Result := LowerCase(path);
    Exit;
  end;
  SetLength(buf, n + 1);
  filePart := nil;
  m := GetFullPathNameW(PWideChar(w), n + 1, PWideChar(buf), filePart);
  if (m = 0) or (m > n + 1) then
  begin
    Result := LowerCase(path);
    Exit;
  end;
  SetLength(buf, m);
  Result := LowerCase(WideToUtf8(buf));
end;

function OpenMetaHandle(const path: string; out h: THandle): Boolean;
var
  w: UnicodeString;
begin
  h := 0;
  if (path = '') or (Pos(#0, path) > 0) then Exit(False);
  w := PathW(path);
  h := CreateFileW(PWideChar(w), FILE_READ_ATTRIBUTES_,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0);
  Result := h <> INVALID_HANDLE_VALUE;
  if not Result then h := 0;
end;

function SameFilePath(const a, b: string): Boolean;
var
  ha, hb: THandle;
  fa, fb: BY_HANDLE_FILE_INFORMATION;
  oka, okb: Boolean;
begin
  if PathKey(a) = PathKey(b) then
  begin
    Result := True;
    Exit;
  end;
  oka := OpenMetaHandle(a, ha);
  okb := OpenMetaHandle(b, hb);
  try
    if oka and okb and
       GetFileInformationByHandle(ha, fa) and
       GetFileInformationByHandle(hb, fb) then
      Result := (fa.dwVolumeSerialNumber = fb.dwVolumeSerialNumber) and
        (fa.nFileIndexHigh = fb.nFileIndexHigh) and
        (fa.nFileIndexLow = fb.nFileIndexLow)
    else
      Result := False;
  finally
    if oka then CloseHandle(ha);
    if okb then CloseHandle(hb);
  end;
end;

function EntryExists(const path: string): Boolean;
var
  attrs: DWORD;
begin
  if (path = '') or (Pos(#0, path) > 0) then Exit(False);
  attrs := GetFileAttributesW(PWideChar(PathW(path)));
  Result := attrs <> INVALID_FILE_ATTRIBUTES;
end;

function EntryIsDirectory(const path: string): Boolean;
var
  attrs: DWORD;
begin
  if (path = '') or (Pos(#0, path) > 0) then Exit(False);
  attrs := GetFileAttributesW(PWideChar(PathW(path)));
  Result := (attrs <> INVALID_FILE_ATTRIBUTES) and
    ((attrs and FILE_ATTRIBUTE_DIRECTORY) <> 0);
end;

function EntryIsRegularNoFollow(const path: string): Boolean;
var
  attrs: DWORD;
begin
  if (path = '') or (Pos(#0, path) > 0) then Exit(False);
  attrs := GetFileAttributesW(PWideChar(PathW(path)));
  if attrs = INVALID_FILE_ATTRIBUTES then Exit(False);
  Result := ((attrs and FILE_ATTRIBUTE_DIRECTORY) = 0) and
    ((attrs and FILE_ATTRIBUTE_DEVICE) = 0) and
    not EntryIsSymlinkNoFollow(path);
end;

function EntryIsSymlinkNoFollow(const path: string): Boolean;
var
  attrs: DWORD;
  tag: DWORD;
begin
  if (path = '') or (Pos(#0, path) > 0) then Exit(False);
  attrs := GetFileAttributesW(PWideChar(PathW(path)));
  if (attrs = INVALID_FILE_ATTRIBUTES) then Exit(False);
  if (attrs and FILE_ATTRIBUTE_REPARSE_POINT) = 0 then Exit(False);
  if not GetReparseTag(path, tag) then
    Result := True
  else
    Result := TagIsLink(tag);
end;
{$endif}

{$ifdef WINDOWS}
function CreateHardLinkW(lpFileName, lpExistingFileName: PWideChar;
  lpSecurityAttributes: Pointer): WINBOOL; stdcall;
  external 'kernel32' name 'CreateHardLinkW';
function SetFileTimeWin(hFile: THandle; lpCreationTime, lpLastAccessTime,
  lpLastWriteTime: Pointer): WINBOOL; stdcall;
  external 'kernel32' name 'SetFileTime';

function MetadataPlatformFeatures: LongWord;
begin
  { Windows stores mtime (100ns precision) and a read-only-derived mode, plus
    NTFS hardlink identity when the filesystem reports it. Owner ids, POSIX
    xattrs and symlink entries are not stored/created on Windows. }
  Result := METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE or
    METADATA_FEATURE_HARDLINK;
end;

function EntryStatNoFollow(const path: string; out info: TEntryStatInfo): Boolean;
var
  w: UnicodeString;
  h: THandle;
  fbi: BY_HANDLE_FILE_INFORMATION;
  attrs: DWORD;
  v, delta, secs, frac: QWord;
begin
  Result := False;
  FillChar(info, SizeOf(info), 0);
  if (path = '') or (Pos(#0, path) > 0) then Exit;
  w := PathW(path);
  h := CreateFileW(PWideChar(w), FILE_READ_ATTRIBUTES_,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0);
  if h = INVALID_HANDLE_VALUE then Exit;
  try
    if not GetFileInformationByHandle(h, fbi) then Exit;
    info.Dev := QWord(fbi.dwVolumeSerialNumber);
    info.Ino := (QWord(fbi.nFileIndexHigh) shl 32) or QWord(fbi.nFileIndexLow);
    info.NLink := LongWord(fbi.nNumberOfLinks);
    attrs := fbi.dwFileAttributes;
    if (attrs and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
    begin
      if (attrs and FILE_ATTRIBUTE_READONLY) <> 0 then
        info.Mode := &555
      else
        info.Mode := &777;
    end
    else
    begin
      if (attrs and FILE_ATTRIBUTE_READONLY) <> 0 then
        info.Mode := &444
      else
        info.Mode := &666;
    end;
    info.Uid := 0;
    info.Gid := 0;
    v := (QWord(fbi.ftLastWriteTime.dwHighDateTime) shl 32) or
      QWord(fbi.ftLastWriteTime.dwLowDateTime);
    if v >= EPOCH100NS then
    begin
      delta := v - EPOCH100NS;
      secs := delta div 10000000;
      frac := delta mod 10000000;
      if secs > QWord(METADATA_MAX_MTIME_SEC) then
        info.MtimeSec := METADATA_MAX_MTIME_SEC
      else
        info.MtimeSec := Int64(secs);
      info.MtimeNsec := LongWord(frac * 100);
    end
    else
    begin
      delta := EPOCH100NS - v;
      secs := delta div 10000000;
      frac := delta mod 10000000;
      if frac > 0 then
      begin
        Inc(secs);
        frac := 10000000 - frac;
      end;
      if secs > QWord(-METADATA_MIN_MTIME_SEC) then
        info.MtimeSec := METADATA_MIN_MTIME_SEC
      else
        info.MtimeSec := -Int64(secs);
      info.MtimeNsec := LongWord(frac * 100);
    end;
    Result := True;
  finally
    CloseHandle(h);
  end;
end;

function EntryReadLink(const path: string; out target: string;
  out errMsg: string): Boolean;
begin
  target := '';
  errMsg := 'symlinks are not supported on Windows';
  Result := False;
end;

function EntryCreateSymlink(const target, linkPath: string;
  out errMsg: string): Boolean;
begin
  errMsg := 'symlinks are not supported on Windows';
  Result := False;
end;

function EntryCreateHardlink(const existingPath, newPath: string;
  out errMsg: string): Boolean;
var
  wex, wnew: UnicodeString;
  code: DWORD;
begin
  Result := False;
  errMsg := '';
  if (existingPath = '') or (newPath = '') or
     (Pos(#0, existingPath) > 0) or (Pos(#0, newPath) > 0) then
  begin
    errMsg := 'invalid hardlink arguments';
    Exit;
  end;
  wex := PathW(existingPath);
  wnew := PathW(newPath);
  if CreateHardLinkW(PWideChar(wnew), PWideChar(wex), nil) then
  begin
    Result := True;
    Exit;
  end;
  code := GetLastError;
  errMsg := 'cannot create hardlink: ' + SysErrorMessage(code);
end;

function EntrySetMetaMode(const path: string; mode: LongWord;
  out errMsg: string): Boolean;
var
  w: UnicodeString;
  attrs: DWORD;
  code: DWORD;
begin
  Result := False;
  errMsg := '';
  if (path = '') or (Pos(#0, path) > 0) then
  begin
    errMsg := 'invalid path';
    Exit;
  end;
  w := PathW(path);
  attrs := GetFileAttributesW(PWideChar(w));
  if attrs = INVALID_FILE_ATTRIBUTES then
  begin
    errMsg := 'cannot read file attributes: ' + SysErrorMessage(GetLastError);
    Exit;
  end;
  if (mode and &200) = 0 then
    attrs := attrs or FILE_ATTRIBUTE_READONLY
  else
    attrs := attrs and (not FILE_ATTRIBUTE_READONLY);
  if SetFileAttributesW(PWideChar(w), attrs) then
  begin
    Result := True;
    Exit;
  end;
  code := GetLastError;
  errMsg := 'cannot set file attributes: ' + SysErrorMessage(code);
end;

function EntrySetMetaTime(const path: string; sec: Int64; nsec: LongWord;
  noFollow: Boolean; out errMsg: string): Boolean;
var
  w: UnicodeString;
  h: THandle;
  ft: TFileTime;
  total: QWord;
  code: DWORD;
begin
  Result := False;
  errMsg := '';
  if (path = '') or (Pos(#0, path) > 0) then
  begin
    errMsg := 'invalid path';
    Exit;
  end;
  if nsec > 999999999 then
  begin
    errMsg := 'invalid nanosecond timestamp';
    Exit;
  end;
  if sec < 0 then
  begin
    errMsg := 'negative timestamps are not representable on Windows';
    Exit;
  end;
  if QWord(sec) > (High(QWord) - EPOCH100NS) div 10000000 then
  begin
    errMsg := 'timestamp out of range on Windows';
    Exit;
  end;
  total := EPOCH100NS + QWord(sec) * 10000000 + QWord(nsec div 100);
  ft.dwLowDateTime := DWORD(total and $FFFFFFFF);
  ft.dwHighDateTime := DWORD((total shr 32) and $FFFFFFFF);
  w := PathW(path);
  h := CreateFileW(PWideChar(w), FILE_WRITE_ATTRIBUTES_,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0);
  if h = INVALID_HANDLE_VALUE then
  begin
    code := GetLastError;
    errMsg := 'cannot open for timestamp: ' + SysErrorMessage(code);
    Exit;
  end;
  try
    if SetFileTimeWin(h, nil, nil, @ft) then
    begin
      Result := True;
      Exit;
    end;
    code := GetLastError;
    errMsg := 'cannot set timestamp: ' + SysErrorMessage(code);
  finally
    CloseHandle(h);
  end;
end;

function EntrySetMetaOwner(const path: string; uid, gid: LongWord;
  out errMsg: string): Boolean;
begin
  errMsg := '';
  Result := True; { numeric POSIX owner ids are not applied on Windows }
end;

function EntryListXattrs(const path: string; out attrs: TXattrList;
  out errMsg: string): Boolean;
begin
  attrs := nil;
  errMsg := '';
  Result := True;
end;

function EntrySetXattr(const path, name, value: string;
  out errMsg: string): Boolean;
begin
  errMsg := 'extended attributes are not supported on Windows';
  Result := False;
end;
{$endif}

{ ------------------------------------------------------------------------- }
{ Free space of the destination filesystem                                   }
{ ------------------------------------------------------------------------- }
{$ifdef WINDOWS}
function GetDiskFreeSpaceExWin(lpDirectoryName: PWideChar;
  lpFreeBytesAvailableToCaller, lpTotalNumberOfBytes,
  lpTotalNumberOfFreeBytes: PQWord): LongBool; stdcall;
  external 'kernel32.dll' name 'GetDiskFreeSpaceExW';
{$endif}

function ExistingDirOf(const dir: string): string;
var
  parent: string;
begin
  Result := dir;
  if Result = '' then Result := '.';
  while not EntryIsDirectory(Result) do
  begin
    parent := ExtractFileDir(TrimTrailingSeparators(Result));
    if parent = '' then parent := '.';
    if parent = Result then Break;
    Result := parent;
  end;
end;

function QueryFreeSpace(const dir: string; out avail: QWord): Boolean;
{$ifdef WINDOWS}
var
  w: UnicodeString;
  callerFree, total: QWord;
begin
  Result := False;
  avail := 0;
  w := PathW(ExistingDirOf(dir));
  { UNC share roots are only accepted with a trailing backslash. }
  if (w <> '') and (w[Length(w)] <> '\') then w := w + '\';
  callerFree := 0;
  total := 0;
  if not GetDiskFreeSpaceExWin(PWideChar(w), @callerFree, @total, nil) then Exit;
  if total = 0 then Exit;
  avail := callerFree;  { honours per-user quotas }
  Result := True;
end;
{$else}
{$ifdef linux}
{$ifdef CPUI386}
{ statfs64: the plain call fails with EOVERFLOW above 2^32 blocks (16 TiB
  with 4K blocks). }
type
  TStatfs64 = packed record
    fstype, bsize: LongWord;
    blocks, bfree, bavail, files, ffree: QWord;
    fsid: array[0..1] of LongWord;
    namelen, frsize, flags: LongWord;
    spare: array[0..3] of LongWord;
  end;
var
  path: string;
  fs: TStatfs64;
  unitSize: QWord;
begin
  Result := False;
  avail := 0;
  FillChar(fs, SizeOf(fs), 0);
  path := ExistingDirOf(dir);
  if Do_SysCall(syscall_nr_statfs64, TSysParam(PChar(path)),
    TSysParam(SizeOf(fs)), TSysParam(@fs)) <> 0 then Exit;
  unitSize := fs.frsize;
  if unitSize = 0 then unitSize := fs.bsize;
  if (fs.blocks = 0) or (unitSize = 0) then Exit;
  if fs.bavail > High(QWord) div unitSize then
    avail := High(QWord)
  else
    avail := fs.bavail * unitSize;
  Result := True;
end;
{$else}
var
  fs: TStatfs;
  unitSize, blocks, freeBlocks: QWord;
begin
  Result := False;
  avail := 0;
  FillChar(fs, SizeOf(fs), 0);
  if fpStatFS(ExistingDirOf(dir), @fs) <> 0 then Exit;
  { The fields are signed in the RTL record but unsigned in the kernel. }
  blocks := QWord(PtrUInt(fs.blocks));
  freeBlocks := QWord(PtrUInt(fs.bavail));
  if fs.frsize > 0 then
    unitSize := QWord(fs.frsize)
  else
    unitSize := QWord(PtrUInt(fs.bsize));
  if (blocks = 0) or (unitSize = 0) then Exit;
  if freeBlocks > High(QWord) div unitSize then
    avail := High(QWord)
  else
    avail := freeBlocks * unitSize;
  Result := True;
end;
{$endif}
{$else}
var
  drive: Byte;
  n: Int64;
begin
  { macOS and other Unix: the RTL's own statfs wrapper. }
  Result := False;
  avail := 0;
  drive := AddDisk(ExistingDirOf(dir));
  if DiskSize(drive) <= 0 then Exit;
  n := DiskFree(drive);
  if n < 0 then Exit;
  avail := QWord(n);
  Result := True;
end;
{$endif}
{$endif}

{ ---- terminal ------------------------------------------------------------- }

{$ifdef UNIX}
function StreamWinSize(toOut: Boolean; out ws: TWinSize): Boolean;
var
  fd: cint;
begin
  if toOut then fd := 1 else fd := 2;
  FillChar(ws, SizeOf(ws), 0);
  Result := FpIOCtl(fd, WINSIZE_IOCTL, @ws) >= 0;
end;

function StreamIsTTY(toOut: Boolean): Boolean;
begin
  if toOut then Result := isatty(1) <> 0 else Result := isatty(2) <> 0;
end;

function StreamColumns(toOut: Boolean): Integer;
var
  ws: TWinSize;
begin
  Result := 0;
  if StreamWinSize(toOut, ws) then Result := ws.ws_col;
end;

function StdErrRows: Integer;
var
  ws: TWinSize;
begin
  Result := 0;
  if StreamWinSize(False, ws) then Result := ws.ws_row;
end;

function TermUnicode: Boolean;
var
  v: string;
begin
  v := GetEnvironmentVariable('LC_ALL');
  if v = '' then v := GetEnvironmentVariable('LC_CTYPE');
  if v = '' then v := GetEnvironmentVariable('LANG');
  v := LowerCase(v);
  Result := ((Pos('utf-8', v) > 0) or (Pos('utf8', v) > 0)) and
    (GetEnvironmentVariable('TERM') <> 'linux');
end;

procedure TermColor(toOut: Boolean; color: TTermColor);
const
  Codes: array[TTermColor] of string = (#27'[0m', #27'[32m', #27'[36m');
begin
  if toOut then Write(Output, Codes[color]) else Write(StdErr, Codes[color]);
end;

procedure TermUp(lines: Integer);
begin
  Write(StdErr, #13);
  if lines > 0 then Write(StdErr, #27'[', lines, 'A');
end;

procedure TermClearEOL;
begin
  Write(StdErr, #27'[K');
end;

procedure TermClearBelow;
begin
  Write(StdErr, #27'[J');
end;

function PeakMemoryBytes: QWord;
{$ifdef linux}
var
  f: Text;
  line, digits: string;
  i: Integer;
  kib: QWord;
{$endif}
begin
  Result := 0;
  {$ifdef linux}
  AssignFile(f, '/proc/self/status');
  {$push}{$I-}
  Reset(f);
  {$pop}
  if IOResult <> 0 then Exit;
  while not Eof(f) do
  begin
    ReadLn(f, line);
    if Copy(line, 1, 6) <> 'VmHWM:' then Continue;
    digits := '';
    for i := 7 to Length(line) do
      if line[i] in ['0'..'9'] then digits := digits + line[i];
    if TryStrToQWord(digits, kib) then Result := kib * 1024;
    Break;
  end;
  CloseFile(f);
  {$endif}
end;
{$endif}

{$ifdef WINDOWS}
var
  GTermAttr: array[Boolean] of Word;
  GTermAttrKnown: array[Boolean] of Boolean;

function StreamHandle(toOut: Boolean): THandle;
begin
  if toOut then
    Result := GetStdHandle(STD_OUTPUT_HANDLE)
  else
    Result := GetStdHandle(STD_ERROR_HANDLE);
end;

function ScreenInfo(toOut: Boolean; out info: TConsoleScreenBufferInfo): Boolean;
begin
  FillChar(info, SizeOf(info), 0);
  Result := GetConsoleScreenBufferInfo(StreamHandle(toOut), info);
end;

function StreamIsTTY(toOut: Boolean): Boolean;
var
  mode: DWORD;
begin
  Result := GetConsoleMode(StreamHandle(toOut), @mode);
end;

function StreamColumns(toOut: Boolean): Integer;
var
  info: TConsoleScreenBufferInfo;
begin
  Result := 0;
  if not ScreenInfo(toOut, info) then Exit;
  Result := info.srWindow.Right - info.srWindow.Left + 1;
  if (info.dwSize.X > 0) and (info.dwSize.X < Result) then
    Result := info.dwSize.X;
end;

function StdErrRows: Integer;
var
  info: TConsoleScreenBufferInfo;
begin
  Result := 0;
  if ScreenInfo(False, info) then
    Result := info.srWindow.Bottom - info.srWindow.Top + 1;
end;

function TermUnicode: Boolean;
begin
  Result := EnvStr('WT_SESSION') <> '';
end;

procedure TermColor(toOut: Boolean; color: TTermColor);
var
  info: TConsoleScreenBufferInfo;
  attr: Word;
begin
  if toOut then Flush(Output) else Flush(StdErr);
  if not GTermAttrKnown[toOut] then
  begin
    if not ScreenInfo(toOut, info) then Exit;
    GTermAttr[toOut] := info.wAttributes;
    GTermAttrKnown[toOut] := True;
  end;
  attr := GTermAttr[toOut];
  case color of
    tcGreen: attr := (attr and $FFF0) or FOREGROUND_GREEN or FOREGROUND_INTENSITY;
    tcCyan: attr := (attr and $FFF0) or FOREGROUND_GREEN or FOREGROUND_BLUE or
      FOREGROUND_INTENSITY;
  end;
  SetConsoleTextAttribute(StreamHandle(toOut), attr);
end;

procedure TermUp(lines: Integer);
var
  info: TConsoleScreenBufferInfo;
  pos: TCoord;
begin
  Flush(StdErr);
  if not ScreenInfo(False, info) then Exit;
  pos.X := 0;
  pos.Y := info.dwCursorPosition.Y - lines;
  if pos.Y < 0 then pos.Y := 0;
  SetConsoleCursorPosition(StreamHandle(False), pos);
end;

procedure BlankFromCursor(wholeScreen: Boolean);
var
  info: TConsoleScreenBufferInfo;
  n, done: DWORD;
begin
  Flush(StdErr);
  if not ScreenInfo(False, info) then Exit;
  n := info.dwSize.X - info.dwCursorPosition.X;
  if wholeScreen and (info.srWindow.Bottom > info.dwCursorPosition.Y) then
    Inc(n, DWORD(info.srWindow.Bottom - info.dwCursorPosition.Y) *
      DWORD(info.dwSize.X));
  done := 0;
  FillConsoleOutputCharacter(StreamHandle(False), ' ', n,
    info.dwCursorPosition, done);
end;

procedure TermClearEOL;
begin
  BlankFromCursor(False);
end;

procedure TermClearBelow;
begin
  BlankFromCursor(True);
end;

type
  TMemCounters = record
    cb, PageFaultCount: DWORD;
    PeakWorkingSetSize, WorkingSetSize, QuotaPeakPagedPoolUsage,
    QuotaPagedPoolUsage, QuotaPeakNonPagedPoolUsage, QuotaNonPagedPoolUsage,
    PagefileUsage, PeakPagefileUsage: PtrUInt;
  end;
  TGetMemInfo = function(process: THandle; var counters: TMemCounters;
    cb: DWORD): LongBool; stdcall;

function PeakMemoryBytes: QWord;
var
  lib: HMODULE;
  get: TGetMemInfo;
  c: TMemCounters;
begin
  Result := 0;
  lib := LoadLibraryA('psapi.dll');
  if lib = 0 then Exit;
  Pointer(get) := GetProcAddress(lib, 'GetProcessMemoryInfo');
  FillChar(c, SizeOf(c), 0);
  c.cb := SizeOf(c);
  if Assigned(get) and get(GetCurrentProcess, c, SizeOf(c)) then
    Result := c.PeakWorkingSetSize;
  FreeLibrary(lib);
end;
{$endif}


type
  TTextFunc = procedure(var t: TextRec);

var
  GOutWrite, GOutFlush, GErrWrite, GErrFlush: CodePointer;
  GOutFailed: Boolean = False;
  GErrFailed: Boolean = False;

{ Runs the RTL's own write and, if it failed, drops the text and remembers
  it: InOutRes must not stay set, or the statement would raise. }
procedure Guarded(func: CodePointer; var t: TextRec; var failed: Boolean);
begin
  {$push}{$I-}
  TTextFunc(func)(t);
  if IOResult <> 0 then
  begin
    failed := True;
    t.BufPos := 0;
  end;
  {$pop}
end;

procedure OutWriteGuard(var t: TextRec);
begin
  Guarded(GOutWrite, t, GOutFailed);
end;

procedure OutFlushGuard(var t: TextRec);
begin
  Guarded(GOutFlush, t, GOutFailed);
end;

procedure ErrWriteGuard(var t: TextRec);
begin
  Guarded(GErrWrite, t, GErrFailed);
end;

procedure ErrFlushGuard(var t: TextRec);
begin
  Guarded(GErrFlush, t, GErrFailed);
end;

procedure ReportStdStreams;
begin
  { a redirected stream may still hold its text }
  if TextRec(Output).BufPos > 0 then
    TTextFunc(TextRec(Output).InOutFunc)(TextRec(Output));
  if GOutFailed then
  begin
    WriteLn(StdErr, 'ERROR: cannot write to standard output');
    Flush(StdErr);
  end;
  if (GOutFailed or GErrFailed) and (ExitCode = 0) then
    ExitCode := EXIT_FILE_ERROR;
end;

procedure GuardStdStreams;
{$ifdef UNIX}
var
  fd: cint;
{$endif}
begin
  {$ifdef UNIX}
  { open takes the lowest free number, which is the missing one; the wrong
    access mode makes every later use fail as it would have }
  for fd := 0 to 2 do
    if fpFcntl(fd, F_GETFD) < 0 then
      if fd = 0 then
        fpOpen('/dev/null', O_WRONLY)
      else
        fpOpen('/dev/null', O_RDONLY);
  {$endif}
  GOutWrite := TextRec(Output).InOutFunc;
  GOutFlush := TextRec(Output).FlushFunc;
  GErrWrite := TextRec(StdErr).InOutFunc;
  GErrFlush := TextRec(StdErr).FlushFunc;
  if GOutWrite <> nil then TextRec(Output).InOutFunc := @OutWriteGuard;
  if GOutFlush <> nil then TextRec(Output).FlushFunc := @OutFlushGuard;
  if GErrWrite <> nil then TextRec(StdErr).InOutFunc := @ErrWriteGuard;
  if GErrFlush <> nil then TextRec(StdErr).FlushFunc := @ErrFlushGuard;
  AddExitProc(@ReportStdStreams);
end;

finalization
  CleanupAllTemps;

end.
