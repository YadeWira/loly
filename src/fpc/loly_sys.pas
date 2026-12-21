{
  loly_sys -- operating-system layer: signals, checked input open, atomic
  output (temp file in the destination directory, fsync, publish without
  clobbering unless --force), and safe cleanup of stale loly temporaries.

  Unix implementation (Linux x86_64 target).  FPC scalar range and overflow
  checks are mandatory (checked in loly.lpr / Makefile).
}
unit loly_sys;

{$mode objfpc}{$H+}

interface

uses
  BaseUnix, SysUtils, loly_defs, loly_util;

type
  TAtomicOut = record
    Active: Boolean;
    Fd: cint;
    TmpPath: string;
    DestPath: string;
  end;

{ Monotonic-ish wall clock in microseconds (for --stats). }
function MonoUs: QWord;

{ Signal handling: SIGINT, SIGTERM, SIGHUP set a flag; stop is checked between
  files, in the sink callback and via the codec progress callback.  On stop,
  temporaries are removed and the process exits 128 + signal. }
procedure InstallSignalHandlers;
function StopRequested: Boolean;
function StopSignal: cint;
procedure HaltIfStopped;
procedure CleanupAllTemps;

{ Checked input opening: must be an existing regular file (not a directory,
  FIFO, device or socket).  Caller closes fd. }
function OpenInputFile(const path: string; out fd: cint; out size: QWord;
  out errMsg: string): Boolean;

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

{ --clean-temps: delete stale loly temporaries in one directory.  Only names
  matching .loly-tmp-<pid>-<seq>, only regular files (lstat, no links), only
  owned by this euid, only older than one hour, and never a live process. }
function CleanOldTempsInDir(const dir: string; var removed: Integer): Boolean;
function ParseLolyTempName(const name: string; out pid, seq: QWord): Boolean;

{ Path checks. }
function PathKey(const path: string): string;
function SameFilePath(const a, b: string): Boolean;
function EntryExists(const path: string): Boolean;
function EntryIsDirectory(const path: string): Boolean;
function EntryIsRegularNoFollow(const path: string): Boolean;
function EntryIsSymlinkNoFollow(const path: string): Boolean;

implementation

uses
  Unix
  {$ifdef linux}, initc{$endif};

const
  {$ifdef linux}
  O_CLOEXEC_ = $80000;
  {$else}
  O_CLOEXEC_ = 0;
  {$endif}
  TEMP_MAX_AGE_SECONDS = 3600;

var
  GStopSignal: cint = 0;
  GActiveTemps: array of string;
  GActiveTempCount: Integer = 0;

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
end;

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
      fpUnlink(PChar(GActiveTemps[i]));
  GActiveTempCount := 0;
end;

procedure HaltIfStopped;
var
  sig: cint;
begin
  sig := GStopSignal;
  if sig = 0 then Exit;
  CleanupAllTemps;
  WriteLn(StdErr, 'ERROR: interrupted by signal ', sig);
  Flush(Output);
  Flush(StdErr);
  Halt(EXIT_SIGNAL_BASE + sig);
end;

function MonoUs: QWord;
var
  tv: TTimeVal;
begin
  {$ifdef UNIX}
  if fpgettimeofday(@tv, nil) = 0 then
    Result := QWord(tv.tv_sec) * 1000000 + QWord(tv.tv_usec)
  else
    Result := GetTickCount64 * 1000;
  {$else}
  Result := GetTickCount64 * 1000;
  {$endif}
end;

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

{$ifdef linux}
const
  AT_FDCWD = -100;
  RENAME_NOREPLACE = 1;
function renameat2(olddirfd: cint; oldpath: PChar; newdirfd: cint;
  newpath: PChar; flags: cuint): cint; cdecl; external 'c' name 'renameat2';
{$endif}

{ Move temp to dest without replacing an existing name: renameat2 with
  RENAME_NOREPLACE where available (Linux 3.15+), else link()+unlink(). }
function MoveNoReplace(const a, b: string; out code: cint): Boolean;
{$ifdef linux}
var
  e: cint;
{$endif}
begin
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
end;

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

procedure DiscardAtomic(var a: TAtomicOut);
begin
  if a.Fd >= 0 then
  begin
    fpClose(a.Fd);
    a.Fd := -1;
  end;
  if a.Active and (a.TmpPath <> '') then
  begin
    fpUnlink(PChar(a.TmpPath));
    UnregisterTemp(a.TmpPath);
  end;
  a.Active := False;
  a.TmpPath := '';
  a.DestPath := '';
end;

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
      fd := fpOpen(PChar(full), O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC_, &666);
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

procedure AtomicAbort(var a: TAtomicOut);
begin
  DiscardAtomic(a);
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
  alive: Boolean;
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
      if not fpS_ISREG(st.st_mode) then Continue;
      if st.st_uid <> fpGetEuid then Continue;
      nowSec := fpTime(nowT);
      if (nowSec >= st.st_mtime) and (nowSec - st.st_mtime < TEMP_MAX_AGE_SECONDS) then Continue;
      if nowSec < st.st_mtime then Continue; { future mtime: leave it alone }
      if (pid = 0) or (pid > QWord(High(LongInt))) then Continue;
      if pid = QWord(fpGetPid) then Continue;
      alive := PidAlive(Int64(pid));
      if alive then Continue;
      if fpUnlink(PChar(full)) = 0 then Inc(removed);
    until FindNext(sr) <> 0;
  finally
    FindClose(sr);
  end;
end;

function PathKey(const path: string): string;
begin
  Result := ExpandFileName(path);
  {$ifdef MSWINDOWS}
  Result := LowerCase(Result);
  {$endif}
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

finalization
  CleanupAllTemps;
end.
