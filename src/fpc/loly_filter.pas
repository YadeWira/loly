{
  loly_filter -- optional dedup filter layer for .llyc containers (WP40).

  OSREP (MIT, OSREP 0.0.23) is embedded in-process using the vendored
  contrib/osrep units (osrep_m6, format v7 / -m6, memory to memory).
  SREP (proprietary) is an optional external driver (srep64/srep/.exe) run
  through temporary files in a private temp directory; no SREP code or
  binary is bundled.  Raw .lly/.loly/.lolz streams never use this unit.
  See docs/SREP.md.
}
unit loly_filter;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, loly_defs, osrep_m6;

const
  SREP_DEFAULT_PARAMS = '-m3';

type
  { Optional filter progress callback: PassIndex 1..PassCount and Done/Total
    bytes within that pass.  PassCount=0 means indeterminate (external SREP). }
  TFilterProgressProc = procedure(User: Pointer; PassIndex, PassCount: LongWord;
    Done, Total: QWord);

function FilterName(kind: LongWord): string;
function OsrepVersionString: string;

procedure DefaultOsrepParams(out Params: TOsrepM6Params; out Canonical: string);
function FormatOsrepParams(const P: TOsrepM6Params): string;
function ParseOsrepParams(const spec: string; out Params: TOsrepM6Params;
  out Canonical: string; out errMsg: string): Boolean;
function ParseSrepParams(const spec: string; out Canonical: string;
  out errMsg: string): Boolean;
function MakeOsrepFilter(const spec: string; hasSpec: Boolean;
  out filter: TFilterInfo; out errMsg: string): Boolean;
function MakeSrepFilter(const spec: string; hasSpec: Boolean;
  out filter: TFilterInfo; out errMsg: string): Boolean;

function ResolveSrepDriver(explicitPath: string; out resolvedPath: string;
  out errMsg: string): Boolean;
function EnsureSrepReady(explicitPath: string; out resolvedPath: string;
  out versionText: string; out errMsg: string): Boolean;

function ApplyFilterForward(const filter: TFilterInfo; const input: string;
  srepPath: string; out output: string; out errMsg: string): Boolean;
function ApplyFilterInverse(const filter: TFilterInfo; const input: string;
  srepPath: string; expectedSize: QWord; out output: string;
  out errMsg: string): Boolean;

function ApplyFilterForwardEx(const filter: TFilterInfo; const input: string;
  srepPath: string; Progress: TFilterProgressProc; User: Pointer;
  out output: string; out errMsg: string): Boolean;
function ApplyFilterInverseEx(const filter: TFilterInfo; const input: string;
  srepPath: string; expectedSize: QWord; Progress: TFilterProgressProc;
  User: Pointer; out output: string; out errMsg: string): Boolean;
function FilterDecodeCap(const filter: TFilterInfo; origSize: QWord;
  out cap: QWord; out errMsg: string): Boolean;

implementation

uses
  Classes, ctypes, loly_util, loly_sys, osrep_format
  {$ifdef UNIX}, BaseUnix {$endif}
  {$ifdef WINDOWS}, Windows {$endif};

const
  SREP_ERR_READ_CAP = 65536;
  SREP_ERR_TAIL_CAP = 512;
  SREP_SAFE_OVERHEAD_MIN = QWord(1024) * 1024;

var
  GSrepProbePath: string = '';
  GSrepProbeVersion: string = '';
  GSrepProbeValid: Boolean = False;
  GSrepWarnedPath: string = '';
  GTempSeq: QWord = 0;

function FilterName(kind: LongWord): string;
begin
  case kind of
    FILTER_NONE: Result := 'none';
    FILTER_OSREP: Result := 'osrep';
    FILTER_SREP: Result := 'srep';
  else
    Result := 'unknown';
  end;
end;

function OsrepVersionString: string;
begin
  Result := 'OSREP ' + OsrepProductVersion;
end;

function FormatOsrepParams(const P: TOsrepM6Params): string;
var
  d: string;
begin
  if P.Digest then d := 'on' else d := 'off';
  Result := 'minlen=' + IntToStr(P.MinLen) +
    ',align=' + IntToStr(P.Align) +
    ',block=' + IntToStr(P.BlockSize) +
    ',digest=' + d;
end;

procedure DefaultOsrepParams(out Params: TOsrepM6Params; out Canonical: string);
begin
  OsrepM6ParamsDefault(Params);
  Canonical := FormatOsrepParams(Params);
end;

function ParseStrictUInt(const s: string; out v: QWord): Boolean;
var
  i: Integer;
  d: QWord;
begin
  Result := False;
  v := 0;
  if s = '' then Exit;
  for i := 1 to Length(s) do
  begin
    if not (s[i] in ['0'..'9']) then Exit;
    d := QWord(Ord(s[i]) - Ord('0'));
    if v > (High(QWord) - d) div 10 then Exit;
    v := v * 10 + d;
  end;
  Result := True;
end;

function ParseOsrepParams(const spec: string; out Params: TOsrepM6Params;
  out Canonical: string; out errMsg: string): Boolean;
var
  rest, item, key, val, low: string;
  p, start, eqPos: Integer;
  u: QWord;
  b: Boolean;
begin
  Result := False;
  errMsg := '';
  Canonical := '';
  OsrepM6ParamsDefault(Params);
  if Trim(spec) = '' then
  begin
    errMsg := 'empty parameter list';
    Exit;
  end;
  start := 1;
  rest := spec;
  while start <= Length(rest) + 1 do
  begin
    p := start;
    while (p <= Length(rest)) and (rest[p] <> ',') do Inc(p);
    item := Trim(Copy(rest, start, p - start));
    start := p + 1;
    if item = '' then
    begin
      errMsg := 'empty parameter';
      Exit;
    end;
    eqPos := Pos('=', item);
    if eqPos <= 1 then
    begin
      errMsg := 'expected key=value, got "' + item + '"';
      Exit;
    end;
    key := LowerCase(Trim(Copy(item, 1, eqPos - 1)));
    val := Trim(Copy(item, eqPos + 1, MaxInt));
    if val = '' then
    begin
      errMsg := 'missing value for "' + key + '"';
      Exit;
    end;
    if (key = 'minlen') or (key = 'l') then
    begin
      if (not ParseStrictUInt(val, u)) or (u < OSREP_M6_MINLEN_MIN) or
         (u > OSREP_M6_MINLEN_MAX) then
      begin
        errMsg := 'minlen must be ' + IntToStr(OSREP_M6_MINLEN_MIN) + '..' +
          IntToStr(OSREP_M6_MINLEN_MAX) + ', not "' + val + '"';
        Exit;
      end;
      Params.MinLen := LongWord(u);
    end
    else if (key = 'align') or (key = 'a') then
    begin
      if (not ParseStrictUInt(val, u)) or (u < 1) or
         (u > OSREP_M6_ALIGN_MAX) then
      begin
        errMsg := 'align must be 1..' + IntToStr(OSREP_M6_ALIGN_MAX) +
          ', not "' + val + '"';
        Exit;
      end;
      Params.Align := LongWord(u);
    end
    else if (key = 'block') or (key = 'blocksize') or (key = 'b') then
    begin
      if (not ParseSize(val, u)) or (u < OSREP_M6_BLOCK_MIN) or
         (u > OSREP_M6_BLOCK_MAX) then
      begin
        errMsg := 'block must be ' + FormatSize(OSREP_M6_BLOCK_MIN) + '..' +
          FormatSize(OSREP_M6_BLOCK_MAX) + ', not "' + val + '"';
        Exit;
      end;
      Params.BlockSize := LongWord(u);
    end
    else if (key = 'digest') or (key = 'hash') then
    begin
      low := LowerCase(val);
      if (low = 'on') or (low = '1') or (low = 'true') or (low = 'yes') then
        b := True
      else if (low = 'off') or (low = '0') or (low = 'false') or
              (low = 'no') then
        b := False
      else
      begin
        errMsg := 'digest must be on or off, not "' + val + '"';
        Exit;
      end;
      Params.Digest := b;
    end
    else
    begin
      errMsg := 'unknown OSREP parameter "' + key + '"';
      Exit;
    end;
    if p > Length(rest) then Break;
  end;
  if OsrepM6Check(Params) <> OSREP_M6_OK then
  begin
    errMsg := 'invalid OSREP parameters: ' + OsrepM6ErrorText(
      OsrepM6Check(Params));
    Exit;
  end;
  Canonical := FormatOsrepParams(Params);
  Result := True;
end;

function IsSafeTokenChar(c: Char): Boolean; inline;
begin
  Result := c in ['0'..'9', 'a'..'z', 'A'..'Z', '%', '.', '/', '+', '-', '_'];
end;

function ValidSrepToken(const t: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  if (t = '') or (t[1] <> '-') or (t = '-') or (t = '--') then Exit;
  if (t = '-v') or (t = '-f') or (t = '-mmap') or (t = '-nommap') or
     (t = '-ia-') or (t = '-ia+') or (t = '-slp') or (t = '-slp-') or
     (t = '-slp+') or (t = '-hash-') or (t = '-nomd5') then
  begin
    Result := True;
    Exit;
  end;
  if Copy(t, 1, 6) = '-hash=' then
  begin
    if Length(t) <= 6 then Exit;
    for i := 7 to Length(t) do
      if not IsSafeTokenChar(t[i]) then Exit;
    Result := True;
    Exit;
  end;
  if Copy(t, 1, 4) = '-mem' then
  begin
    if Length(t) <= 4 then Exit;
    for i := 5 to Length(t) do
      if not IsSafeTokenChar(t[i]) then Exit;
    Result := True;
    Exit;
  end;
  if Copy(t, 1, 2) = '-m' then
  begin
    if (Length(t) < 3) or not (t[3] in ['0'..'5', 'x']) then Exit;
    if Length(t) = 3 then
    begin
      Result := True;
      Exit;
    end;
    if (Length(t) = 4) and (t[4] in ['f', 'o']) then
    begin
      Result := True;
      Exit;
    end;
    Exit;
  end;
  if t[2] in ['l', 'c', 'a', 'b', 't', 's'] then
  begin
    if Length(t) < 3 then Exit;
    for i := 3 to Length(t) do
      if not IsSafeTokenChar(t[i]) then Exit;
    Result := True;
    Exit;
  end;
end;

type
  TSrepTokens = array of string;

function SplitSrepTokens(const s: string): TSrepTokens;
var
  p, start, n: Integer;
  tok: string;
begin
  Result := nil;
  n := 0;
  p := 1;
  while p <= Length(s) do
  begin
    while (p <= Length(s)) and (s[p] in [' ', #9, #10, #13]) do Inc(p);
    if p > Length(s) then Break;
    start := p;
    while (p <= Length(s)) and not (s[p] in [' ', #9, #10, #13]) do Inc(p);
    tok := Copy(s, start, p - start);
    if n >= Length(Result) then SetLength(Result, n + 8);
    Result[n] := tok;
    Inc(n);
  end;
  SetLength(Result, n);
end;

function ParseSrepParams(const spec: string; out Canonical: string;
  out errMsg: string): Boolean;
var
  toks: TSrepTokens;
  i: Integer;
  c: string;
begin
  Result := False;
  errMsg := '';
  Canonical := '';
  toks := SplitSrepTokens(spec);
  if Length(toks) = 0 then
  begin
    errMsg := 'empty parameter list';
    Exit;
  end;
  c := '';
  for i := 0 to Length(toks) - 1 do
  begin
    if not ValidSrepToken(toks[i]) then
    begin
      errMsg := 'invalid SREP parameter "' + toks[i] +
        '" (only compression switches such as -m3 -l64 -c64 are allowed)';
      Exit;
    end;
    if c <> '' then c := c + ' ';
    c := c + toks[i];
  end;
  Canonical := c;
  Result := True;
end;

function IsExecutableFile(const path: string): Boolean;
begin
  Result := False;
  if path = '' then Exit;
  if not EntryIsRegularFollowing(path) then Exit;
  {$ifdef UNIX}
  if fpAccess(PChar(path), X_OK) <> 0 then Exit;
  {$endif}
  Result := True;
end;

function FindInPath(const name: string; out found: string): Boolean;
var
  pathEnv, dir, cand, sep: string;
  p: Integer;
begin
  Result := False;
  found := '';
  pathEnv := SysUtils.GetEnvironmentVariable('PATH');
  {$ifdef WINDOWS} sep := ';'; {$else} sep := ':'; {$endif}
  p := 1;
  while p <= Length(pathEnv) + 1 do
  begin
    dir := '';
    while (p <= Length(pathEnv)) and (pathEnv[p] <> sep[1]) do
    begin
      dir := dir + pathEnv[p];
      Inc(p);
    end;
    Inc(p);
    if dir = '' then Continue;
    cand := JoinPath(dir, name);
    if IsExecutableFile(cand) then
    begin
      found := ExpandFileName(cand);
      Result := True;
      Exit;
    end;
  end;
end;

function ResolveSrepDriver(explicitPath: string; out resolvedPath: string;
  out errMsg: string): Boolean;
var
  exeDir: string;
  names: array of string;
  i: Integer;
  cand: string;
begin
  Result := False;
  resolvedPath := '';
  errMsg := '';
  if explicitPath <> '' then
  begin
    if (Pos('/', explicitPath) = 0) and (Pos('\', explicitPath) = 0) then
    begin
      if FindInPath(explicitPath, resolvedPath) then
      begin
        Result := True;
        Exit;
      end;
    end
    else if IsExecutableFile(explicitPath) then
    begin
      resolvedPath := ExpandFileName(explicitPath);
      Result := True;
      Exit;
    end;
    errMsg := 'SREP driver not found or not executable: ' + explicitPath;
    Exit;
  end;
  {$ifdef WINDOWS}
  names := ['srep64.exe', 'srep.exe', 'srep64', 'srep'];
  {$else}
  names := ['srep64', 'srep', 'srep64.exe', 'srep.exe'];
  {$endif}
  exeDir := ExtractFileDir(ExpandFileName(ParamStr(0)));
  if exeDir <> '' then
  begin
    for i := 0 to Length(names) - 1 do
    begin
      cand := JoinPath(exeDir, names[i]);
      if IsExecutableFile(cand) then
      begin
        resolvedPath := cand;
        Result := True;
        Exit;
      end;
    end;
  end;
  for i := 0 to Length(names) - 1 do
    if FindInPath(names[i], resolvedPath) then
    begin
      Result := True;
      Exit;
    end;
  errMsg := 'SREP driver not found: install SREP 3.94 or newer as ' +
    'srep64/srep(.exe) next to loly or in PATH, or pass --srep-path=PATH';
end;

function TailText(const s: string): string;
var
  i: Integer;
  c: Char;
  t: string;
begin
  t := '';
  for i := 1 to Length(s) do
  begin
    c := s[i];
    if c = #0 then Continue;
    if (Ord(c) < 32) or (Ord(c) = 127) then
      t := t + ' '
    else
      t := t + c;
  end;
  t := Trim(t);
  if Length(t) > SREP_ERR_TAIL_CAP then
    Result := '...' + Copy(t, Length(t) - SREP_ERR_TAIL_CAP + 1, SREP_ERR_TAIL_CAP)
  else
    Result := t;
end;

function ExtractSrepVersionToken(const text: string): string;
var
  p, i, start: Integer;
  tok: string;
begin
  Result := '';
  p := Pos('SREP ', text);
  if p <= 0 then Exit;
  start := p + 5;
  i := start;
  while (i <= Length(text)) and not (text[i] in [' ', #9, #10, #13, #0]) do
    Inc(i);
  tok := Copy(text, start, i - start);
  if tok = '' then Exit;
  if not (tok[1] in ['0'..'9']) then Exit;
  Result := tok;
end;

function SrepVersionAtLeast(const versionText: string; wantMajor,
  wantMinor: QWord): Boolean;
var
  s: string;
  i: Integer;
  maj, min: QWord;
  d: QWord;
begin
  Result := False;
  s := versionText;
  if Copy(s, 1, 5) = 'SREP ' then s := Copy(s, 6, MaxInt);
  if s = '' then Exit;
  i := 1;
  maj := 0;
  while (i <= Length(s)) and (s[i] in ['0'..'9']) do
  begin
    d := QWord(Ord(s[i]) - Ord('0'));
    if maj > (High(QWord) - d) div 10 then Exit;
    maj := maj * 10 + d;
    Inc(i);
  end;
  if (i > Length(s)) or (s[i] <> '.') then Exit;
  Inc(i);
  min := 0;
  if (i > Length(s)) or not (s[i] in ['0'..'9']) then Exit;
  while (i <= Length(s)) and (s[i] in ['0'..'9']) do
  begin
    d := QWord(Ord(s[i]) - Ord('0'));
    if min > (High(QWord) - d) div 10 then Exit;
    min := min * 10 + d;
    Inc(i);
  end;
  if maj > wantMajor then Result := True
  else if (maj = wantMajor) and (min >= wantMinor) then Result := True;
end;

function SrepFilteredCap(origSize: QWord; out cap: QWord): Boolean;
var
  extra: QWord;
begin
  Result := False;
  cap := 0;
  extra := origSize div 8;
  if extra < SREP_SAFE_OVERHEAD_MIN then extra := SREP_SAFE_OVERHEAD_MIN;
  if origSize > High(QWord) - extra then Exit;
  cap := origSize + extra;
  if cap = 0 then cap := 1;
  Result := True;
end;

function SystemTempBase: string;
var
  t: string;
begin
  {$ifdef WINDOWS}
  t := SysUtils.GetEnvironmentVariable('TEMP');
  if (t <> '') and EntryIsDirectory(t) then Exit(t);
  t := SysUtils.GetEnvironmentVariable('TMP');
  if (t <> '') and EntryIsDirectory(t) then Exit(t);
  Result := '.';
  {$else}
  t := SysUtils.GetEnvironmentVariable('TMPDIR');
  if (t <> '') and EntryIsDirectory(t) then Exit(t);
  if EntryIsDirectory('/tmp') then Exit('/tmp');
  Result := '.';
  {$endif}
end;

function MakeTempDir(out dir: string; out errMsg: string): Boolean;
var
  base, name, full: string;
  seq: Integer;
  already: Boolean;
begin
  Result := False;
  dir := '';
  errMsg := '';
  base := SystemTempBase;
  for seq := 0 to 9999 do
  begin
    Inc(GTempSeq);
    name := '.loly-srep-' + IntToStr(CurrentPid) + '-' +
      IntToStr(GTempSeq);
    full := ExpandFileName(JoinPath(base, name));
    if TryMkdirDefault(full, already) then
    begin
      RegisterTempDir(full);
      dir := full;
      Result := True;
      Exit;
    end;
    if not already then
    begin
      errMsg := 'cannot create temporary directory in ' + base;
      Exit;
    end;
  end;
  errMsg := 'cannot allocate a temporary directory in ' + base;
end;

procedure DropTempDir(const dir: string);
begin
  if dir = '' then Exit;
  RemoveTreeQuiet(dir);
  UnregisterTempDir(dir);
end;

function WriteTempFile(const path, data: string; out errMsg: string): Boolean;
var
  a: TAtomicOut;
begin
  Result := False;
  errMsg := '';
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  if not AtomicBegin(a, path, errMsg) then Exit;
  try
    if Length(data) > 0 then
      if not AtomicWrite(a, data[1], csize_t(Length(data)), errMsg) then
      begin
        AtomicAbort(a);
        Exit;
      end;
    if not AtomicCommit(a, False, True, errMsg) then Exit;
    Result := True;
  finally
    if a.Active then AtomicAbort(a);
  end;
end;

function ReadFileCapped(const path: string; maxBytes: QWord; out data: string;
  out errMsg: string): Boolean;
var
  fd: cint;
  size, total: QWord;
  got: csize_t;
  chunk: QWord;
  buf: array[0..65535] of Byte;
  soft: SizeInt;
begin
  Result := False;
  errMsg := '';
  data := '';
  fd := -1;
  if not OpenInputFile(path, fd, size, errMsg) then Exit;
  try
    if (maxBytes <> 0) and (size > maxBytes) then
    begin
      errMsg := 'output is larger than expected (' + IntToStr(size) +
        ' B, limit ' + IntToStr(maxBytes) + ' B)';
      Exit;
    end;
    if size > QWord(High(SizeInt)) then
    begin
      errMsg := 'output is too large for this build';
      Exit;
    end;
    SetLength(data, SizeInt(size));
    total := 0;
    while total < size do
    begin
      chunk := size - total;
      if chunk > QWord(SizeOf(buf)) then chunk := QWord(SizeOf(buf));
      if not ReadFd(fd, buf[0], csize_t(chunk), got, errMsg) then
      begin
        errMsg := 'read failed: ' + errMsg;
        Exit;
      end;
      if got = 0 then
      begin
        errMsg := 'unexpected end of file';
        Exit;
      end;
      soft := SizeInt(total) + 1;
      Move(buf[0], data[soft], SizeInt(got));
      Inc(total, QWord(got));
    end;
    Result := True;
  finally
    if fd >= 0 then CloseFd(fd);
  end;
end;

function ReadErrText(const path: string; maxBytes: QWord; out text: string;
  out errMsg: string): Boolean;
begin
  Result := False;
  text := '';
  errMsg := '';
  if not EntryIsRegularFollowing(path) then
  begin
    Result := True;
    Exit;
  end;
  if not ReadFileCapped(path, maxBytes, text, errMsg) then
  begin
    text := '';
    Result := True; { error capture is best-effort }
    Exit;
  end;
  Result := True;
end;

{$ifdef UNIX}
function SpawnCapture(const exe: string; const args: array of string;
  const workDir, errPath: string; out exitCode: cint;
  out errMsg: string): Boolean;
var
  argStrs: array of AnsiString;
  argv: array of PChar;
  i, n: Integer;
  exeZ, workZ, errZ: PChar;
  pid: TPid;
  status, r, efd, nfd, err: cint;
  waited, killTries: Integer;
  signalled: Boolean;
begin
  Result := False;
  exitCode := -1;
  errMsg := '';
  n := Length(args) + 1;
  SetLength(argStrs, n);
  SetLength(argv, n + 1);
  argStrs[0] := exe;
  for i := 0 to Length(args) - 1 do
    argStrs[i + 1] := args[i];
  for i := 0 to n - 1 do
    argv[i] := PChar(argStrs[i]);
  argv[n] := nil;
  exeZ := PChar(exe);
  workZ := PChar(workDir);
  errZ := PChar(errPath);
  pid := fpFork;
  if pid < 0 then
  begin
    errMsg := 'cannot start SREP driver: fork failed';
    Exit;
  end;
  if pid = 0 then
  begin
    fpChdir(workZ);
    nfd := fpOpen('/dev/null', O_RDWR);
    if nfd >= 0 then
    begin
      fpDup2(nfd, 0);
      fpDup2(nfd, 1);
      if nfd > 2 then fpClose(nfd);
    end;
    efd := fpOpen(errZ, O_WRONLY or O_CREAT or O_TRUNC, &666);
    if efd >= 0 then
    begin
      fpDup2(efd, 2);
      if efd > 2 then fpClose(efd);
    end;
    fpExecv(exeZ, @argv[0]);
    fpExit(127);
  end;
  status := 0;
  waited := 0;
  while True do
  begin
    r := fpWaitPid(pid, status, WNOHANG);
    if r = pid then
    begin
      if (status and $7F) = 0 then
        exitCode := cint((status shr 8) and $FF)
      else
        exitCode := cint(128 + (status and $7F));
      Result := True;
      Exit;
    end;
    if r < 0 then
    begin
      err := fpgeterrno;
      if err = ESysEINTR then Continue;
      errMsg := 'wait for SREP driver failed';
      Exit;
    end;
    if StopRequested then
    begin
      fpKill(pid, 15);
      signalled := False;
      for killTries := 1 to 50 do
      begin
        Sleep(20);
        r := fpWaitPid(pid, status, WNOHANG);
        if r = pid then
        begin
          signalled := True;
          Break;
        end;
      end;
      if not signalled then
      begin
        fpKill(pid, 9);
        repeat
          r := fpWaitPid(pid, status, 0);
        until (r = pid) or ((r < 0) and (fpgeterrno <> ESysEINTR));
      end;
      errMsg := 'interrupted';
      exitCode := -1;
      Exit;
    end;
    Inc(waited);
    Sleep(20);
  end;
end;
{$endif}

{$ifdef WINDOWS}
function Utf8ToWide(const s: string): UnicodeString;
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

function WinPathW(const s: string): UnicodeString;
var
  i: Integer;
begin
  Result := Utf8ToWide(s);
  for i := 1 to Length(Result) do
    if Result[i] = '/' then Result[i] := '\';
end;

function WinQuoteArg(const s: string): UnicodeString;
var
  w: UnicodeString;
  i, bs, j: Integer;
  need: Boolean;
  ch: WideChar;
begin
  w := Utf8ToWide(s);
  need := w = '';
  for i := 1 to Length(w) do
    if (w[i] = ' ') or (w[i] = #9) or (w[i] = '"') then
    begin
      need := True;
      Break;
    end;
  if not need then
  begin
    Result := w;
    Exit;
  end;
  Result := '"';
  bs := 0;
  for i := 1 to Length(w) do
  begin
    ch := w[i];
    if ch = '\' then
      Inc(bs)
    else if ch = '"' then
    begin
      for j := 1 to bs * 2 + 1 do Result := Result + '\';
      Result := Result + '"';
      bs := 0;
    end
    else
    begin
      for j := 1 to bs do Result := Result + '\';
      bs := 0;
      Result := Result + ch;
    end;
  end;
  for j := 1 to bs * 2 do Result := Result + '\';
  Result := Result + '"';
end;

function SpawnCapture(const exe: string; const args: array of string;
  const workDir, errPath: string; out exitCode: cint;
  out errMsg: string): Boolean;
var
  cmdW, workW, errW, nulW: UnicodeString;
  i: Integer;
  sa: TSecurityAttributes;
  si: TStartupInfoW;
  pi: TProcessInformation;
  errH, nulH: THandle;
  code, werr: DWORD;
  wr: DWORD;
begin
  Result := False;
  exitCode := -1;
  errMsg := '';
  cmdW := WinQuoteArg(exe);
  for i := 0 to Length(args) - 1 do
    cmdW := cmdW + ' ' + WinQuoteArg(args[i]);
  if Length(cmdW) > 32700 then
  begin
    errMsg := 'SREP command line is too long';
    Exit;
  end;
  workW := WinPathW(workDir);
  errW := WinPathW(errPath);
  FillChar(sa, SizeOf(sa), 0);
  sa.nLength := SizeOf(sa);
  sa.bInheritHandle := True;
  errH := CreateFileW(PWideChar(errW), GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, @sa, CREATE_ALWAYS,
    FILE_ATTRIBUTE_NORMAL, 0);
  if errH = INVALID_HANDLE_VALUE then
  begin
    code := GetLastError;
    errMsg := 'cannot create SREP stderr capture: ' +
      SysErrorMessage(code);
    Exit;
  end;
  nulW := 'NUL';
  nulH := CreateFileW(PWideChar(nulW), GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, @sa, OPEN_EXISTING, 0, 0);
  if nulH = INVALID_HANDLE_VALUE then
  begin
    code := GetLastError;
    CloseHandle(errH);
    errMsg := 'cannot open NUL device for SREP driver: ' +
      SysErrorMessage(code);
    Exit;
  end;
  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  si.dwFlags := STARTF_USESTDHANDLES;
  si.hStdInput := nulH;
  si.hStdOutput := nulH;
  si.hStdError := errH;
  si.wShowWindow := 0;
  FillChar(pi, SizeOf(pi), 0);
  UniqueString(cmdW);
  if not CreateProcessW(nil, PWideChar(cmdW), nil, nil, True,
    CREATE_NO_WINDOW, nil, PWideChar(workW), si, pi) then
  begin
    code := GetLastError;
    CloseHandle(nulH);
    CloseHandle(errH);
    errMsg := 'cannot start SREP driver: ' + SysErrorMessage(code);
    Exit;
  end;
  CloseHandle(nulH);
  CloseHandle(errH);
  while True do
  begin
    wr := WaitForSingleObject(pi.hProcess, 50);
    if wr = WAIT_OBJECT_0 then Break;
    if wr <> WAIT_TIMEOUT then
    begin
      werr := GetLastError;
      CloseHandle(pi.hThread);
      CloseHandle(pi.hProcess);
      errMsg := 'wait for SREP driver failed: ' + SysErrorMessage(werr);
      Exit;
    end;
    if StopRequested then
    begin
      TerminateProcess(pi.hProcess, 1);
      WaitForSingleObject(pi.hProcess, 5000);
      CloseHandle(pi.hThread);
      CloseHandle(pi.hProcess);
      errMsg := 'interrupted';
      exitCode := -1;
      Exit;
    end;
  end;
  code := 0;
  if not GetExitCodeProcess(pi.hProcess, code) then
  begin
    werr := GetLastError;
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    errMsg := 'cannot read SREP exit code: ' + SysErrorMessage(werr);
    Exit;
  end;
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  exitCode := cint(code);
  Result := True;
end;
{$endif}

function EnsureSrepReady(explicitPath: string; out resolvedPath: string;
  out versionText: string; out errMsg: string): Boolean;
var
  workDir, inPath, outPath, errPath, errText, tok: string;
  exitCode: cint;
  old: Boolean;
begin
  Result := False;
  resolvedPath := '';
  versionText := '';
  errMsg := '';
  if not ResolveSrepDriver(explicitPath, resolvedPath, errMsg) then Exit;
  if GSrepProbeValid and (GSrepProbePath = resolvedPath) then
    versionText := GSrepProbeVersion
  else
  begin
    if not MakeTempDir(workDir, errMsg) then Exit;
    try
      inPath := JoinPath(workDir, 'probe-in.bin');
      outPath := JoinPath(workDir, 'probe-out.srep');
      errPath := JoinPath(workDir, 'probe-err.txt');
      if not WriteTempFile(inPath, '', errMsg) then Exit;
      if not SpawnCapture(resolvedPath, [inPath, outPath], workDir, errPath,
        exitCode, errMsg) then Exit;
      ReadErrText(errPath, 8192, errText, errMsg);
      errMsg := '';
      tok := ExtractSrepVersionToken(errText);
      if tok <> '' then
        versionText := 'SREP ' + tok
      else if exitCode = 0 then
        versionText := 'SREP unknown'
      else
      begin
        errMsg := 'SREP driver probe failed (exit ' + IntToStr(exitCode) +
          '): ' + TailText(errText);
        Exit;
      end;
      GSrepProbePath := resolvedPath;
      GSrepProbeVersion := versionText;
      GSrepProbeValid := True;
    finally
      DropTempDir(workDir);
    end;
  end;
  if GSrepWarnedPath <> resolvedPath then
  begin
    GSrepWarnedPath := resolvedPath;
    if versionText = 'SREP unknown' then
      WarnLine('could not determine SREP driver version; SREP 3.94 or newer is recommended')
    else
    begin
      old := not SrepVersionAtLeast(versionText, 3, 94);
      if old then
        WarnLine(versionText + ' is older than 3.94; SREP 3.93a can emit archives that 3.94+ cannot decode (use SREP 3.94 or newer)');
    end;
  end;
  Result := True;
end;

function SrepTransform(exe, workDir, params, input: string; decode: Boolean;
  expectedSize: QWord; out output, errMsg: string): Boolean;
var
  inPath, outPath, errPath, errText, tok: string;
  args: array of string;
  toks: TSrepTokens;
  i: Integer;
  exitCode: cint;
  cap: QWord;
  canon: string;
begin
  Result := False;
  output := '';
  errMsg := '';
  inPath := JoinPath(workDir, 'in.dat');
  outPath := JoinPath(workDir, 'out.dat');
  errPath := JoinPath(workDir, 'err.txt');
  if not WriteTempFile(inPath, input, errMsg) then Exit;
  if decode then
  begin
    SetLength(args, 4);
    args[0] := '-d';
    args[1] := '-v0';
    args[2] := inPath;
    args[3] := outPath;
  end
  else
  begin
    if not ParseSrepParams(params, canon, errMsg) then Exit;
    toks := SplitSrepTokens(canon);
    SetLength(args, Length(toks) + 2);
    for i := 0 to Length(toks) - 1 do args[i] := toks[i];
    args[Length(toks)] := inPath;
    args[Length(toks) + 1] := outPath;
  end;
  if not SpawnCapture(exe, args, workDir, errPath, exitCode, errMsg) then
    Exit;
  ReadErrText(errPath, SREP_ERR_READ_CAP, errText, errMsg);
  errMsg := '';
  if exitCode <> 0 then
  begin
    tok := TailText(errText);
    if tok <> '' then
      errMsg := 'SREP driver failed (exit ' + IntToStr(exitCode) + '): ' + tok
    else
      errMsg := 'SREP driver failed (exit ' + IntToStr(exitCode) + ')';
    Exit;
  end;
  if decode then
  begin
    if expectedSize < High(QWord) then
      cap := expectedSize + 1
    else
      cap := 0;
  end
  else
  begin
    if not SrepFilteredCap(QWord(Length(input)), cap) then
    begin
      errMsg := 'input is too large for SREP filter';
      Exit;
    end;
  end;
  if not ReadFileCapped(outPath, cap, output, errMsg) then
  begin
    if errMsg <> '' then errMsg := 'SREP result: ' + errMsg
    else errMsg := 'SREP produced no usable result';
    Exit;
  end;
  if decode and (QWord(Length(output)) <> expectedSize) then
  begin
    errMsg := 'SREP decoded size mismatch (expected ' +
      IntToStr(expectedSize) + ' B, got ' + IntToStr(Length(output)) + ' B)';
    output := '';
    Exit;
  end;
  Result := True;
end;

type
  TFilterHookCtx = record
    Progress: TFilterProgressProc;
    User: Pointer;
  end;
  PFilterHookCtx = ^TFilterHookCtx;

procedure OsrepProgressBridge(User: Pointer; PassIndex, PassCount: LongWord;
  Done, Total: QWord);
var ctx: PFilterHookCtx;
begin
  ctx := PFilterHookCtx(User);
  if Assigned(ctx^.Progress) then
    ctx^.Progress(ctx^.User, PassIndex, PassCount, Done, Total);
end;

function OsrepCancelBridge(User: Pointer): LongInt;
begin
  if StopRequested then Result := 1 else Result := 0;
end;

procedure OsrepHooksInstall(var ctx: TFilterHookCtx; Progress: TFilterProgressProc;
  User: Pointer);
begin
  ctx.Progress := Progress;
  ctx.User := User;
  OsrepSetHooks(@OsrepProgressBridge, @OsrepCancelBridge, @ctx);
end;

function OsrepEncodeBytes(const input: string; const P: TOsrepM6Params;
  out output: string; out errMsg: string): Boolean;
var
  srcLen, cap, dstLen: QWord;
  r: LongInt;
  srcPtr, dstPtr: PByte;
begin
  Result := False;
  output := '';
  errMsg := '';
  srcLen := QWord(Length(input));
  if srcLen > QWord(High(PtrInt)) then
  begin
    errMsg := 'OSREP input is too large for this build';
    Exit;
  end;
  cap := OsrepM6Bound(srcLen, P);
  if (cap = 0) or (cap > QWord(High(SizeInt))) then
  begin
    errMsg := 'OSREP output bound is too large for this build';
    Exit;
  end;
  SetLength(output, SizeInt(cap));
  if srcLen > 0 then srcPtr := PByte(PAnsiChar(input)) else srcPtr := nil;
  dstPtr := PByte(PAnsiChar(output));
  r := OsrepM6Encode(srcPtr, srcLen, dstPtr, cap, dstLen, P);
  if r <> OSREP_M6_OK then
  begin
    errMsg := 'OSREP encode failed: ' + OsrepM6ErrorText(r);
    if OsrepM6LastError <> '' then
      errMsg := errMsg + ' (' + OsrepM6LastError + ')';
    output := '';
    Exit;
  end;
  if dstLen > cap then
  begin
    errMsg := 'OSREP encode returned an oversized stream';
    output := '';
    Exit;
  end;
  SetLength(output, SizeInt(dstLen));
  Result := True;
end;

function OsrepDecodeBytes(const input: string; expectedSize: QWord;
  out output: string; out errMsg: string): Boolean;
var
  srcLen, orig: QWord;
  r: LongInt;
  srcPtr, dstPtr: PByte;
begin
  Result := False;
  output := '';
  errMsg := '';
  srcLen := QWord(Length(input));
  if srcLen > QWord(High(PtrInt)) then
  begin
    errMsg := 'OSREP stream is too large for this build';
    Exit;
  end;
  if srcLen > 0 then srcPtr := PByte(PAnsiChar(input)) else srcPtr := nil;
  r := OsrepM6OrigSize(srcPtr, srcLen, orig);
  if r <> OSREP_M6_OK then
  begin
    errMsg := 'OSREP stream is invalid: ' + OsrepM6ErrorText(r);
    if OsrepM6LastError <> '' then
      errMsg := errMsg + ' (' + OsrepM6LastError + ')';
    Exit;
  end;
  if orig <> expectedSize then
  begin
    errMsg := 'OSREP original size mismatch (expected ' +
      IntToStr(expectedSize) + ' B, stream declares ' + IntToStr(orig) + ' B)';
    Exit;
  end;
  if orig > QWord(High(SizeInt)) then
  begin
    errMsg := 'OSREP output is too large for this build';
    Exit;
  end;
  SetLength(output, SizeInt(orig));
  if orig > 0 then dstPtr := PByte(PAnsiChar(output)) else dstPtr := nil;
  r := OsrepM6Decode(srcPtr, srcLen, dstPtr, orig);
  if r <> OSREP_M6_OK then
  begin
    errMsg := 'OSREP decode failed: ' + OsrepM6ErrorText(r);
    if OsrepM6LastError <> '' then
      errMsg := errMsg + ' (' + OsrepM6LastError + ')';
    output := '';
    Exit;
  end;
  Result := True;
end;

function MakeOsrepFilter(const spec: string; hasSpec: Boolean;
  out filter: TFilterInfo; out errMsg: string): Boolean;
var
  P: TOsrepM6Params;
  canon: string;
begin
  Result := False;
  errMsg := '';
  filter.Kind := FILTER_OSREP;
  filter.Params := '';
  filter.Version := '';
  if hasSpec then
    Result := ParseOsrepParams(spec, P, canon, errMsg)
  else
  begin
    DefaultOsrepParams(P, canon);
    Result := True;
  end;
  if Result then filter.Params := canon;
end;

function MakeSrepFilter(const spec: string; hasSpec: Boolean;
  out filter: TFilterInfo; out errMsg: string): Boolean;
var
  canon: string;
begin
  Result := False;
  errMsg := '';
  filter.Kind := FILTER_SREP;
  filter.Params := '';
  filter.Version := '';
  if hasSpec then
    Result := ParseSrepParams(spec, canon, errMsg)
  else
    Result := ParseSrepParams(SREP_DEFAULT_PARAMS, canon, errMsg);
  if Result then filter.Params := canon;
end;

function ApplyFilterForwardEx(const filter: TFilterInfo; const input: string;
  srepPath: string; Progress: TFilterProgressProc; User: Pointer;
  out output: string; out errMsg: string): Boolean;
var
  P: TOsrepM6Params;
  canon, resolved, ver, workDir: string;
  ctx: TFilterHookCtx;
  inLen: QWord;
begin
  Result := False;
  output := '';
  errMsg := '';
  inLen := QWord(Length(input));
  case filter.Kind of
    FILTER_NONE:
      begin
        output := input;
        Result := True;
      end;
    FILTER_OSREP:
      begin
        if not ParseOsrepParams(filter.Params, P, canon, errMsg) then
        begin
          errMsg := 'invalid OSREP parameters: ' + errMsg;
          Exit;
        end;
        if Assigned(Progress) then Progress(User, 1, 3, 0, inLen);
        OsrepHooksInstall(ctx, Progress, User);
        try
          Result := OsrepEncodeBytes(input, P, output, errMsg);
        finally
          OsrepClearHooks;
        end;
      end;
    FILTER_SREP:
      begin
        if Assigned(Progress) then Progress(User, 0, 0, 0, 0);
        if not EnsureSrepReady(srepPath, resolved, ver, errMsg) then Exit;
        if not MakeTempDir(workDir, errMsg) then Exit;
        try
          Result := SrepTransform(resolved, workDir, filter.Params, input,
            False, 0, output, errMsg);
        finally
          DropTempDir(workDir);
        end;
      end;
  else
    errMsg := 'unsupported filter';
  end;
end;

function ApplyFilterForward(const filter: TFilterInfo; const input: string;
  srepPath: string; out output: string; out errMsg: string): Boolean;
begin
  Result := ApplyFilterForwardEx(filter, input, srepPath, nil, nil, output, errMsg);
end;

function ApplyFilterInverseEx(const filter: TFilterInfo; const input: string;
  srepPath: string; expectedSize: QWord; Progress: TFilterProgressProc;
  User: Pointer; out output: string; out errMsg: string): Boolean;
var
  P: TOsrepM6Params;
  canon, resolved, ver, workDir: string;
  ctx: TFilterHookCtx;
begin
  Result := False;
  output := '';
  errMsg := '';
  case filter.Kind of
    FILTER_NONE:
      begin
        if QWord(Length(input)) <> expectedSize then
        begin
          errMsg := 'decoded size mismatch (expected ' + IntToStr(expectedSize) +
            ' B, got ' + IntToStr(Length(input)) + ' B)';
          Exit;
        end;
        output := input;
        Result := True;
      end;
    FILTER_OSREP:
      begin
        if not ParseOsrepParams(filter.Params, P, canon, errMsg) then
        begin
          errMsg := 'invalid OSREP parameters: ' + errMsg;
          Exit;
        end;
        if Assigned(Progress) then Progress(User, 1, 1, 0, expectedSize);
        OsrepHooksInstall(ctx, Progress, User);
        try
          Result := OsrepDecodeBytes(input, expectedSize, output, errMsg);
        finally
          OsrepClearHooks;
        end;
      end;
    FILTER_SREP:
      begin
        if Assigned(Progress) then Progress(User, 0, 0, 0, 0);
        if not ParseSrepParams(filter.Params, canon, errMsg) then
        begin
          errMsg := 'invalid SREP parameters: ' + errMsg;
          Exit;
        end;
        if not EnsureSrepReady(srepPath, resolved, ver, errMsg) then Exit;
        if not MakeTempDir(workDir, errMsg) then Exit;
        try
          Result := SrepTransform(resolved, workDir, filter.Params, input,
            True, expectedSize, output, errMsg);
        finally
          DropTempDir(workDir);
        end;
      end;
  else
    errMsg := 'unsupported filter';
  end;
end;

function ApplyFilterInverse(const filter: TFilterInfo; const input: string;
  srepPath: string; expectedSize: QWord; out output: string;
  out errMsg: string): Boolean;
begin
  Result := ApplyFilterInverseEx(filter, input, srepPath, expectedSize, nil, nil,
    output, errMsg);
end;

function FilterDecodeCap(const filter: TFilterInfo; origSize: QWord;
  out cap: QWord; out errMsg: string): Boolean;
var
  P: TOsrepM6Params;
  canon: string;
begin
  Result := False;
  cap := 0;
  errMsg := '';
  case filter.Kind of
    FILTER_NONE:
      begin
        if origSize < High(QWord) then cap := origSize + 1 else cap := 0;
        Result := True;
      end;
    FILTER_OSREP:
      begin
        if not ParseOsrepParams(filter.Params, P, canon, errMsg) then
        begin
          errMsg := 'invalid OSREP parameters: ' + errMsg;
          Exit;
        end;
        if origSize > QWord(High(SizeInt)) -
           QWord(OSREP_M6_BLOCK_MAX) - 4096 then
        begin
          errMsg := 'container entry is too large for the OSREP filter';
          Exit;
        end;
        cap := OsrepM6Bound(origSize, P);
        if cap = 0 then cap := 1;
        Result := True;
      end;
    FILTER_SREP:
      begin
        if not ParseSrepParams(filter.Params, canon, errMsg) then
        begin
          errMsg := 'invalid SREP parameters: ' + errMsg;
          Exit;
        end;
        if not SrepFilteredCap(origSize, cap) then
        begin
          errMsg := 'container entry is too large for the SREP filter';
          Exit;
        end;
        Result := True;
      end;
  else
    errMsg := 'unsupported filter';
  end;
end;

end.
