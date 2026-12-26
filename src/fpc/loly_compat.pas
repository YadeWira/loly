{
  loly_compat -- native legacy compatibility layer for loly (lolz v22c4b).

  Implements the original lolz_x64.exe packer grammar and the
  cls-lolz_x64.exe / cls-lolz_x86.exe decoder grammar directly on top of the
  C codec ABI (loly_encode / loly_decode) and the FreePascal safety layer
  (checked input, atomic temp + publish, signals), without spawning a
  subprocess.  It also reads CLS.ini and accepts attached -Key=value
  overrides.

  Entry points:
    * `loly compat pack ...` / `loly compat unpack ...`
    * argv[0] aliases named lolz_x64.exe, cls-lolz_x64.exe, cls-lolz_x86.exe
      (or loly-compat).

  CLS transfer mode (named Win32 events/mappings) is recognised and rejected
  cleanly on non-Windows; see docs/compat.md.
}
unit loly_compat;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, loly_defs;

{ Raw argv[0] as invoked (symlink/copy name preserved; ParamStr(0) resolves
  /proc/self/exe on Linux). }
function RawArgv0: string;

{ True when an argv[0] basename asks for legacy compatibility dispatch. }
function IsCompatAlias(const argv0: string): Boolean;

{ Runs the compat layer.  viaSubcommand=True strips the leading "compat"
  argument (loly compat ...); otherwise all arguments are legacy arguments.
  Returns the process exit code (0, 1, 2 or 3; signals halt inside). }
function RunCompatEntry(const argv0: string; const viaSubcommand: Boolean): Integer;

implementation

uses
  {$ifdef UNIX}BaseUnix, {$endif}ctypes, loly_util, loly_capi, loly_sys;

const
  MIB = QWord(1024) * 1024;
  CLS_DEFAULT_BUFSIZE = '1024k';
  CLS_DEFAULT_READ_BUFSIZE = '512k';
  CLS_DEFAULT_WRITE_BUFSIZE = '1024k';
  CLS_DEFAULT_MAX_THREADS = '75%';
  CLS_DEFAULT_MAX_MEMORY = '75%';
  CLS_DEFAULT_LDMF_MAX_MEMORY = '75%';
  CLS_DEFAULT_DELETE_TMP = '1';

  CLS_FLOOR_BUFSIZE = QWord($80000);
  CLS_CAP_BUFSIZE = QWord($10000000);
  CLS_FLOOR_TRANSFER = QWord($10000);
  CLS_FLOOR_MEMORY = QWord($2000000);

  CLS_KEYS: array[0..7] of string = (
    'Bufsize',
    'transfer_ReadBufsize',
    'transfer_WriteBufsize',
    'MaxThreadsUsage',
    'MaxMemoryUsage',
    'ldmfTempPath',
    'ldmfMaxMemoryUsage',
    'ldmfDeleteTmp'
  );
  { Indices of CLS_KEYS sorted by descending key length. }
  CLS_KEY_ORDER: array[0..7] of Integer = (2, 1, 6, 3, 4, 7, 5, 0);

  MAX_SAFE_INT64 = Int64(1000000000000000000);

type
  ECompatUsage = class(Exception);
  ECompatFile = class(Exception);

  TStrArray = array of string;

  TStrMap = record
    Keys: TStrArray;
    Vals: TStrArray;
    Count: Integer;
  end;

  TClsConfig = record
    Raw: TStrMap;
    SourcePresent: Boolean;
    Source: string;
    Bufsize: QWord;
    ReadBufsize: QWord;
    WriteBufsize: QWord;
    MaxThreadsUsage: Integer;
    MaxMemoryUsage: QWord;
    LdmfTempPath: string;
    LdmfMaxMemoryUsage: QWord;
    LdmfDeleteTmp: Boolean;
  end;

  TPackConfig = record
    dict_mb, threads, lmode, block_mb, parser_paths: Int64;
    oh, os, fba, fbb: Int64;
    os_raw: Int64;
    ldl, lde, ldc, ldmf: Int64;
    dt, dtw, dtp, dtb, dto, dta, dtm, dtf, dtd: Int64;
    cm, pc, dmx, dmy, gm, al, slow_x, ac: Int64;
    mc, bc, bm, blo, blr, bll, lm, rt, rd_mb, rmc: Int64;
    fba_last: string;
    dt_given, dt_sub_given: Boolean;
    dictGiven, blockGiven, lmodeGiven, threadsGiven, ttGiven: Boolean;
    ldmfGiven, ldlGiven, ldcGiven, ldeGiven: Boolean;
    ohGiven, osGiven: Boolean;
    ignored: TStrArray;
    warnings: TStrArray;
  end;

  TUnpackParse = record
    Positionals: TStrArray;
    Overrides: TStrMap;
    Ignored: TStrArray;
    ClsMode: Boolean;
    Suffix: string;
    Direction: string;
    DirectionPresent: Boolean;
    Placeholders: Integer;
  end;

  TCompatOptions = record
    Mode: string;
    LolyBin: string;
    ClsIni: string;
    Section: string;
    ExePath: string;
    Verbose: Boolean;
    Quiet: Boolean;
    PrintCommand: Boolean;
    PrintJson: Boolean;
    NoOverwrite: Boolean;
    NoVerify: Boolean;
    NoSync: Boolean;
    Help: Boolean;
    Version: Boolean;
    MaxOutput: string;
    Threads: string;
    ThreadsPresent: Boolean;
    Level: string;
    LevelPresent: Boolean;
  end;

  TCompatSinkMode = (smDiscard, smAtomic, smCompare);
  TAtomicOutPtr = ^TAtomicOut;
  PCompatSinkState = ^TCompatSinkState;
  TCompatSinkState = record
    Mode: TCompatSinkMode;
    AtomicPtr: TAtomicOutPtr;
    CompareFd: cint;
    CompareOffset: QWord;
    OutCount: QWord;
    ErrMsg: string;
  end;

{ ------------------------------------------------------------------------- }
{ Small helpers                                                             }
{ ------------------------------------------------------------------------- }

function EndsWith(const s, suffix: string): Boolean;
begin
  Result := (Length(s) >= Length(suffix)) and
    (Copy(s, Length(s) - Length(suffix) + 1, Length(suffix)) = suffix);
end;

procedure PushStr(var arr: TStrArray; const s: string);
begin
  SetLength(arr, Length(arr) + 1);
  arr[Length(arr) - 1] := s;
end;

function HasStr(const arr: TStrArray; const s: string): Boolean;
var
  i: Integer;
begin
  for i := 0 to Length(arr) - 1 do
    if arr[i] = s then
    begin
      Result := True;
      Exit;
    end;
  Result := False;
end;

procedure DropFirst(var arr: TStrArray);
var
  i: Integer;
begin
  for i := 0 to Length(arr) - 2 do
    arr[i] := arr[i + 1];
  if Length(arr) > 0 then
    SetLength(arr, Length(arr) - 1);
end;

function ClampI(v, lo, hi: Int64): Int64;
begin
  if v < lo then
    Result := lo
  else if v > hi then
    Result := hi
  else
    Result := v;
end;

function CAtoi(const s: string): Int64;
var
  i, n: Integer;
  neg, anyDigit: Boolean;
  val, digit: Int64;
begin
  val := 0;
  anyDigit := False;
  neg := False;
  i := 1;
  n := Length(s);
  while (i <= n) and (s[i] in [' ', #9, #10, #11, #12, #13]) do
    Inc(i);
  if i <= n then
  begin
    if s[i] = '+' then
      Inc(i)
    else if s[i] = '-' then
    begin
      neg := True;
      Inc(i);
    end;
  end;
  while (i <= n) and (s[i] in ['0'..'9']) do
  begin
    anyDigit := True;
    digit := Ord(s[i]) - Ord('0');
    if val <= (MAX_SAFE_INT64 - digit) div 10 then
      val := val * 10 + digit
    else
      val := MAX_SAFE_INT64;
    Inc(i);
  end;
  if not anyDigit then
    Exit(0);
  if neg then
    Result := -val
  else
    Result := val;
end;

function StrArrayJson(const arr: TStrArray): string;
var
  i: Integer;
begin
  Result := '[';
  for i := 0 to Length(arr) - 1 do
  begin
    if i > 0 then
      Result := Result + ',';
    Result := Result + '"' + JsonEscape(arr[i]) + '"';
  end;
  Result := Result + ']';
end;

function ShellQuote(const s: string): string;
const
  SafeChars = ['A'..'Z', 'a'..'z', '0'..'9', '_', '@', '%', '+', '=', ':',
               ',', '.', '/', '-'];
var
  i: Integer;
  safe: Boolean;
begin
  if s = '' then
    Exit('''''');
  safe := True;
  for i := 1 to Length(s) do
    if not (s[i] in SafeChars) then
    begin
      safe := False;
      Break;
    end;
  if safe then
    Exit(s);
  Result := '''';
  for i := 1 to Length(s) do
  begin
    if s[i] = '''' then
      Result := Result + '''"''"'''
    else
      Result := Result + s[i];
  end;
  Result := Result + '''';
end;

function ShellJoin(const arr: TStrArray): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to Length(arr) - 1 do
  begin
    if i > 0 then
      Result := Result + ' ';
    Result := Result + ShellQuote(arr[i]);
  end;
end;

procedure MapInit(var m: TStrMap);
begin
  m.Keys := nil;
  m.Vals := nil;
  m.Count := 0;
end;

function MapFind(const m: TStrMap; const k: string): Integer;
var
  i: Integer;
begin
  for i := 0 to m.Count - 1 do
    if m.Keys[i] = k then
    begin
      Result := i;
      Exit;
    end;
  Result := -1;
end;

procedure MapSet(var m: TStrMap; const k, v: string);
var
  idx: Integer;
begin
  idx := MapFind(m, k);
  if idx >= 0 then
  begin
    m.Vals[idx] := v;
    Exit;
  end;
  SetLength(m.Keys, m.Count + 1);
  SetLength(m.Vals, m.Count + 1);
  m.Keys[m.Count] := k;
  m.Vals[m.Count] := v;
  Inc(m.Count);
end;

function MapGet(const m: TStrMap; const k: string; out v: string): Boolean;
var
  idx: Integer;
begin
  idx := MapFind(m, k);
  if idx >= 0 then
  begin
    v := m.Vals[idx];
    Result := True;
  end
  else
  begin
    v := '';
    Result := False;
  end;
end;

function MapJson(const m: TStrMap): string;
var
  o: TJsonObj;
  i: Integer;
begin
  JsonInit(o);
  for i := 0 to m.Count - 1 do
    JsonAddStr(o, m.Keys[i], m.Vals[i]);
  Result := JsonLine(o);
end;

{ ------------------------------------------------------------------------- }
{ CLS.ini configuration                                                     }
{ ------------------------------------------------------------------------- }

function IsRegularFollowing(const path: string): Boolean;
begin
  Result := EntryIsRegularFollowing(path);
end;

function ReadWholeFile(const path: string; out text: string): Boolean;
var
  fd: cint;
  size: QWord;
  buf: array[0..8191] of Byte;
  n: csize_t;
  errMsg, piece: string;
begin
  Result := False;
  text := '';
  if path = '' then
    Exit;
  if not OpenInputFile(path, fd, size, errMsg) then
    Exit;
  try
    repeat
      if not ReadFd(fd, buf, SizeOf(buf), n, errMsg) then
        Exit;
      if n > 0 then
      begin
        SetLength(piece, Integer(n));
        Move(buf[0], piece[1], n);
        text := text + piece;
      end;
    until n = 0;
    Result := True;
  finally
    CloseFd(fd);
  end;
end;

function ResolveExePath(const exePath: string): string;
var
  envPath, dir, candPath: string;
  i, segStart: Integer;
begin
  if exePath = '' then
    Exit(GetCurrentDir);
  if (Pos('/', exePath) > 0) or (Pos('\', exePath) > 0) then
    Exit(ExpandFileName(exePath));
  {$ifdef WINDOWS}
  if (Length(exePath) >= 2) and (exePath[2] = ':') then
    Exit(ExpandFileName(exePath));
  {$endif}
  envPath := EnvStr('PATH');
  i := 1;
  while i <= Length(envPath) + 1 do
  begin
    segStart := i;
    {$ifdef WINDOWS}
    while (i <= Length(envPath)) and (envPath[i] <> ';') do
      Inc(i);
    {$else}
    while (i <= Length(envPath)) and (envPath[i] <> ':') do
      Inc(i);
    {$endif}
    dir := Copy(envPath, segStart, i - segStart);
    {$ifdef WINDOWS}
    if (Length(dir) >= 2) and (dir[1] = '"') and (dir[Length(dir)] = '"') then
      dir := Copy(dir, 2, Length(dir) - 2);
    {$endif}
    if dir = '' then
      dir := GetCurrentDir;
    candPath := JoinPath(dir, exePath);
    if IsRegularFollowing(candPath) then
      Exit(ExpandFileName(candPath));
    {$ifdef WINDOWS}
    if IsRegularFollowing(candPath + '.exe') then
      Exit(ExpandFileName(candPath + '.exe'));
    {$endif}
    Inc(i);
  end;
  Result := ExpandFileName(exePath);
end;

function AbsExeDir(const exePath: string): string;
var
  resolved: string;
begin
  resolved := ResolveExePath(exePath);
  Result := ExtractFileDir(resolved);
  if Result = '' then
    Result := GetCurrentDir;
end;

procedure DeriveExeNames(const exePath: string; out base, section: string);
var
  name, stem: string;
  p: Integer;
begin
  base := 'cls-lolz';
  section := 'lolz';
  if exePath = '' then
    Exit;
  name := BaseNameOf(exePath);
  p := Length(name);
  while (p >= 1) and (name[p] <> '.') do
    Dec(p);
  if p > 1 then
    stem := Copy(name, 1, p - 1)
  else
    stem := name;
  if (Copy(LowerCase(stem), 1, 4) = 'cls-') and (Length(stem) > 8) then
  begin
    base := Copy(stem, 1, Length(stem) - 4);
    section := Copy(stem, 5, Length(stem) - 8);
    if (base = '') or (section = '') then
    begin
      base := 'cls-lolz';
      section := 'lolz';
    end;
  end;
end;

function TryParseEnvMem(const s: string; out val: QWord): Boolean;
var
  t: string;
  i, len, digit: Integer;
  neg, anyDigit: Boolean;
  v: QWord;
begin
  Result := False;
  val := 0;
  t := Trim(s);
  if t = '' then
    Exit;
  i := 1;
  len := Length(t);
  neg := False;
  if (t[1] = '+') or (t[1] = '-') then
  begin
    neg := t[1] = '-';
    Inc(i);
  end;
  if i > len then
    Exit;
  v := 0;
  anyDigit := False;
  while i <= len do
  begin
    if not (t[i] in ['0'..'9']) then
      Exit;
    anyDigit := True;
    digit := Ord(t[i]) - Ord('0');
    if v > (High(QWord) - QWord(digit)) div 10 then
      v := High(QWord)
    else
      v := v * 10 + QWord(digit);
    Inc(i);
  end;
  if not anyDigit then
    Exit;
  if neg then
    v := 0;
  val := v;
  Result := True;
end;

{$ifdef linux}
function libc_sysconf(name: cint): clong; cdecl; external 'c' name 'sysconf';
{$endif}

function AvailableMemoryBytes: QWord;
const
  SC_PAGESIZE = 30;
  SC_AVPHYS_PAGES = 86;
var
  env: string;
  v: QWord;
  {$ifdef linux}
  pages, psize: clong;
  {$endif}
  text, line: string;
  i, startPos, len, sp: Integer;
  p: QWord;
begin
  env := EnvStr('LOLY_COMPAT_MEM_AVAIL');
  if (env <> '') and TryParseEnvMem(env, v) then
    Exit(v);
  {$ifdef linux}
  pages := libc_sysconf(SC_AVPHYS_PAGES);
  psize := libc_sysconf(SC_PAGESIZE);
  if (pages > 0) and (psize > 0) then
  begin
    if QWord(pages) > High(QWord) div QWord(psize) then
      Exit(High(QWord));
    Exit(QWord(pages) * QWord(psize));
  end;
  {$endif}
  if ReadWholeFile('/proc/meminfo', text) then
  begin
    i := 1;
    len := Length(text);
    while i <= len do
    begin
      startPos := i;
      while (i <= len) and not (text[i] in [#10, #13]) do
        Inc(i);
      line := Copy(text, startPos, i - startPos);
      while (i <= len) and (text[i] in [#10, #13]) do
        Inc(i);
      if Copy(line, 1, 13) = 'MemAvailable:' then
      begin
        line := Trim(Copy(line, 14, MaxInt));
        sp := Pos(' ', line);
        if sp > 0 then
          line := Copy(line, 1, sp - 1);
        if (line <> '') and TryParseEnvMem(line, p) then
        begin
          if p > High(QWord) div 1024 then
            Exit(High(QWord));
          Exit(p * 1024);
        end;
      end;
    end;
  end;
  Result := QWord(4) * 1024 * 1024 * 1024;
end;

function AvailableCpuCount: Integer;
const
  SC_NPROCESSORS_ONLN = 84;
var
  {$ifdef linux}
  r: clong;
  {$endif}
  text, line: string;
  i, startPos, len, count: Integer;
begin
  {$ifdef linux}
  r := libc_sysconf(SC_NPROCESSORS_ONLN);
  if r > 0 then
  begin
    if r > High(Integer) then
      Exit(High(Integer));
    Exit(Integer(r));
  end;
  {$endif}
  count := 0;
  if ReadWholeFile('/proc/cpuinfo', text) then
  begin
    i := 1;
    len := Length(text);
    while i <= len do
    begin
      startPos := i;
      while (i <= len) and not (text[i] in [#10, #13]) do
        Inc(i);
      line := Trim(Copy(text, startPos, i - startPos));
      while (i <= len) and (text[i] in [#10, #13]) do
        Inc(i);
      if (Length(line) >= 9) and (Copy(line, 1, 9) = 'processor') then
        Inc(count);
    end;
  end;
  if count < 1 then
    count := 1;
  Result := count;
end;

function ParseClsNum(const value: string; out n: Int64; out suffix: Char): Boolean;
var
  i, len, digitVal: Integer;
  neg, anyDigit: Boolean;
  v: Int64;
begin
  n := 0;
  suffix := #0;
  i := 1;
  len := Length(value);
  while (i <= len) and (value[i] in [' ', #9, #10, #11, #12, #13]) do
    Inc(i);
  neg := False;
  if i <= len then
  begin
    if value[i] = '+' then
      Inc(i)
    else if value[i] = '-' then
    begin
      neg := True;
      Inc(i);
    end;
  end;
  anyDigit := False;
  v := 0;
  while (i <= len) and (value[i] in ['0'..'9']) do
  begin
    anyDigit := True;
    digitVal := Ord(value[i]) - Ord('0');
    if v <= (MAX_SAFE_INT64 - digitVal) div 10 then
      v := v * 10 + digitVal
    else
      v := MAX_SAFE_INT64;
    Inc(i);
  end;
  if not anyDigit then
    Exit(False);
  while (i <= len) and (value[i] in [' ', #9, #10, #11, #12, #13]) do
    Inc(i);
  if i <= len then
  begin
    case value[i] of
      'k', 'K': suffix := 'k';
      'm', 'M': suffix := 'm';
      'g', 'G': suffix := 'g';
      '%', 'p', 'P': suffix := '%';
    else
      suffix := #0;
    end;
  end;
  if neg then
    v := -v;
  n := v;
  Result := True;
end;

function ParseClsSize(const value: string; base, floor: QWord): QWord;
var
  n: Int64;
  suffix: Char;
  mult: QWord;
  pct: Int64;
  res: QWord;
begin
  if not ParseClsNum(value, n, suffix) then
  begin
    n := 0;
    suffix := #0;
  end;
  if suffix = '%' then
  begin
    pct := ClampI(n, 0, 100);
    res := (base div 100) * QWord(pct) +
      ((base mod 100) * QWord(pct)) div 100;
  end
  else
  begin
    if n < 0 then
      n := 0;
    case suffix of
      'k': mult := 1024;
      'm': mult := MIB;
      'g': mult := QWord(1024) * MIB;
    else
      mult := 1;
    end;
    if (mult > 1) and (QWord(n) > High(QWord) div mult) then
      res := High(QWord)
    else
      res := QWord(n) * mult;
  end;
  if res < floor then
    res := floor;
  Result := res;
end;

function ParseClsThreadsUsage(const value: string; cpu, floor: Integer): Integer;
var
  n: Int64;
  suffix: Char;
  pct: Int64;
  maxCpu: Integer;
begin
  if not ParseClsNum(value, n, suffix) then
  begin
    n := 0;
    suffix := #0;
  end;
  if suffix = '%' then
  begin
    pct := ClampI(n, 0, 100);
    n := (Int64(cpu) * pct) div 100;
  end;
  if n < floor then
    n := floor;
  if cpu < 1 then
    maxCpu := 1
  else
    maxCpu := cpu;
  if n < 1 then
    n := 1
  else if n > maxCpu then
    n := maxCpu;
  Result := Integer(n);
end;

function NormalizeLdmfPath(const value: string): string;
begin
  if value = '' then
    Exit('');
  if value[Length(value)] in ['\', '/'] then
    Result := value
  else
    Result := value + '\';
end;

function CanonicalClsKey(const body: string; out rest, key: string): Boolean;
var
  low, kl: string;
  idx, k, j, n: Integer;
begin
  low := LowerCase(body);
  for idx := 0 to 7 do
  begin
    k := CLS_KEY_ORDER[idx];
    kl := LowerCase(CLS_KEYS[k]);
    n := Length(kl);
    if (Length(low) >= n) and (Copy(low, 1, n) = kl) then
    begin
      rest := Copy(body, n + 1, MaxInt);
      j := 1;
      while (j <= Length(rest)) and (rest[j] = '=') do
        Inc(j);
      rest := Copy(rest, j, MaxInt);
      key := CLS_KEYS[k];
      Exit(True);
    end;
  end;
  rest := '';
  key := '';
  Result := False;
end;

function IsClsOverrideToken(const tok: string): Boolean;
var
  rest, key: string;
begin
  if (tok = '-') or (Copy(tok, 1, 1) <> '-') or (Copy(tok, 1, 2) = '--') then
    Exit(False);
  Result := CanonicalClsKey(Copy(tok, 2, MaxInt), rest, key);
end;

function ParseClsIniOverrides(const tokens: TStrArray): TStrMap;
var
  i: Integer;
  tok, body, rest, key: string;
begin
  Result.Keys := nil;
  Result.Vals := nil;
  Result.Count := 0;
  for i := 0 to Length(tokens) - 1 do
  begin
    tok := tokens[i];
    if (tok = '-') or (Copy(tok, 1, 1) <> '-') or (Copy(tok, 1, 2) = '--') then
      Continue;
    body := Copy(tok, 2, MaxInt);
    if CanonicalClsKey(body, rest, key) then
      MapSet(Result, key, rest);
  end;
end;

function FindClsIniPath(const exePath, explicitIni: string): string;
var
  env, candPath: string;
begin
  if explicitIni <> '' then
    Exit(explicitIni);
  env := EnvStr('LOLY_COMPAT_CLS_INI');
  if env <> '' then
    Exit(env);
  if exePath <> '' then
  begin
    candPath := JoinPath(AbsExeDir(exePath), 'CLS.ini');
    if IsRegularFollowing(candPath) then
      Exit(candPath);
  end;
  candPath := JoinPath(GetCurrentDir, 'CLS.ini');
  if IsRegularFollowing(candPath) then
    Exit(candPath);
  Result := '';
end;

procedure InitClsRaw(var raw: TStrMap);
begin
  MapInit(raw);
  MapSet(raw, 'Bufsize', CLS_DEFAULT_BUFSIZE);
  MapSet(raw, 'transfer_ReadBufsize', CLS_DEFAULT_READ_BUFSIZE);
  MapSet(raw, 'transfer_WriteBufsize', CLS_DEFAULT_WRITE_BUFSIZE);
  MapSet(raw, 'MaxThreadsUsage', CLS_DEFAULT_MAX_THREADS);
  MapSet(raw, 'MaxMemoryUsage', CLS_DEFAULT_MAX_MEMORY);
  MapSet(raw, 'ldmfTempPath', '');
  MapSet(raw, 'ldmfMaxMemoryUsage', CLS_DEFAULT_LDMF_MAX_MEMORY);
  MapSet(raw, 'ldmfDeleteTmp', CLS_DEFAULT_DELETE_TMP);
end;

procedure ParseIniSection(const text, wanted: string; var secMap: TStrMap);
var
  i, len, startPos, p, eq: Integer;
  line, section, k, v: string;
begin
  MapInit(secMap);
  section := '';
  i := 1;
  len := Length(text);
  while i <= len do
  begin
    startPos := i;
    while (i <= len) and not (text[i] in [#10, #13]) do
      Inc(i);
    line := Copy(text, startPos, i - startPos);
    while (i <= len) and (text[i] in [#10, #13]) do
      Inc(i);
    line := Trim(line);
    if (line = '') or (line[1] = ';') or (line[1] = '#') then
      Continue;
    if (line[1] = '[') and (Pos(']', line) > 0) then
    begin
      p := Pos(']', line);
      section := LowerCase(Trim(Copy(line, 2, p - 2)));
      Continue;
    end;
    if section <> wanted then
      Continue;
    eq := Pos('=', line);
    if eq = 0 then
      Continue;
    k := LowerCase(Trim(Copy(line, 1, eq - 1)));
    v := Trim(Copy(line, eq + 1, MaxInt));
    MapSet(secMap, k, v);
  end;
end;

procedure LoadClsConfig(const exePath, explicitIni, section: string;
  const overrides: TStrMap; out cfg: TClsConfig);
var
  iniPath, text, val: string;
  secMap: TStrMap;
  i, k, cpu: Integer;
  avail: QWord;
  textOk: Boolean;
begin
  iniPath := FindClsIniPath(exePath, explicitIni);
  InitClsRaw(cfg.Raw);
  cfg.SourcePresent := False;
  cfg.Source := '';
  textOk := False;
  if iniPath <> '' then
  begin
    textOk := ReadWholeFile(iniPath, text);
    if textOk and (text <> '') then
    begin
      cfg.SourcePresent := True;
      cfg.Source := iniPath;
      ParseIniSection(text, LowerCase(section), secMap);
      for i := 0 to 7 do
      begin
        k := i;
        if MapGet(secMap, LowerCase(CLS_KEYS[k]), val) then
          MapSet(cfg.Raw, CLS_KEYS[k], val);
      end;
    end;
  end;
  for i := 0 to overrides.Count - 1 do
    MapSet(cfg.Raw, overrides.Keys[i], overrides.Vals[i]);

  cpu := AvailableCpuCount;
  if cpu < 1 then
    cpu := 1;
  avail := AvailableMemoryBytes;

  MapGet(cfg.Raw, 'Bufsize', val);
  cfg.Bufsize := ParseClsSize(val, avail, CLS_FLOOR_BUFSIZE);
  if cfg.Bufsize > CLS_CAP_BUFSIZE then
    cfg.Bufsize := CLS_CAP_BUFSIZE;

  MapGet(cfg.Raw, 'transfer_ReadBufsize', val);
  cfg.ReadBufsize := ParseClsSize(val, avail, CLS_FLOOR_TRANSFER);

  MapGet(cfg.Raw, 'transfer_WriteBufsize', val);
  cfg.WriteBufsize := ParseClsSize(val, avail, CLS_FLOOR_TRANSFER);

  MapGet(cfg.Raw, 'MaxThreadsUsage', val);
  cfg.MaxThreadsUsage := ParseClsThreadsUsage(val, cpu, 0);

  MapGet(cfg.Raw, 'MaxMemoryUsage', val);
  cfg.MaxMemoryUsage := ParseClsSize(val, avail, CLS_FLOOR_MEMORY);

  MapGet(cfg.Raw, 'ldmfTempPath', val);
  cfg.LdmfTempPath := NormalizeLdmfPath(val);

  MapGet(cfg.Raw, 'ldmfMaxMemoryUsage', val);
  cfg.LdmfMaxMemoryUsage := ParseClsSize(val, avail, CLS_FLOOR_MEMORY);

  MapGet(cfg.Raw, 'ldmfDeleteTmp', val);
  cfg.LdmfDeleteTmp := CAtoi(val) <> 0;
end;

function ClsRawJson(const cfg: TClsConfig): string;
var
  o: TJsonObj;
  i: Integer;
  val: string;
begin
  JsonInit(o);
  for i := 0 to 7 do
  begin
    MapGet(cfg.Raw, CLS_KEYS[i], val);
    JsonAddStr(o, CLS_KEYS[i], val);
  end;
  Result := JsonLine(o);
end;

function ClsValuesJson(const cfg: TClsConfig): string;
var
  o: TJsonObj;
begin
  JsonInit(o);
  JsonAddQWord(o, 'Bufsize', cfg.Bufsize);
  JsonAddQWord(o, 'transfer_ReadBufsize', cfg.ReadBufsize);
  JsonAddQWord(o, 'transfer_WriteBufsize', cfg.WriteBufsize);
  JsonAddInt(o, 'MaxThreadsUsage', cfg.MaxThreadsUsage);
  JsonAddQWord(o, 'MaxMemoryUsage', cfg.MaxMemoryUsage);
  JsonAddStr(o, 'ldmfTempPath', cfg.LdmfTempPath);
  JsonAddQWord(o, 'ldmfMaxMemoryUsage', cfg.LdmfMaxMemoryUsage);
  JsonAddBool(o, 'ldmfDeleteTmp', cfg.LdmfDeleteTmp);
  Result := JsonLine(o);
end;

function ClsJson(const cfg: TClsConfig): string;
var
  o: TJsonObj;
begin
  JsonInit(o);
  if cfg.SourcePresent then
    JsonAddStr(o, 'source', cfg.Source)
  else
    JsonAddRaw(o, 'source', 'null');
  JsonAddRaw(o, 'raw', ClsRawJson(cfg));
  JsonAddRaw(o, 'values', ClsValuesJson(cfg));
  Result := JsonLine(o);
end;

{ ------------------------------------------------------------------------- }
{ Legacy packer option parsing                                              }
{ ------------------------------------------------------------------------- }

procedure InitPackConfig(out cfg: TPackConfig);
begin
  FillChar(cfg, SizeOf(cfg), 0);
  cfg.dict_mb := 64;
  cfg.threads := 1;
  cfg.lmode := 0;
  cfg.block_mb := 32;
  cfg.parser_paths := 4;
  cfg.oh := 12;
  cfg.os := 8;
  cfg.os_raw := 8;
  cfg.fba := 256;
  cfg.fbb := 0;
  cfg.ldl := 8;
  cfg.lde := 0;
  cfg.ldc := 1;
  cfg.ldmf := 1;
  cfg.dt := 1;
  cfg.dtw := 1;
  cfg.dtp := 1;
  cfg.dtb := 0;
  cfg.dto := 1;
  cfg.dta := 0;
  cfg.dtm := 1;
  cfg.dtf := 0;
  cfg.dtd := 1;
  cfg.cm := 1;
  cfg.pc := 2;
  cfg.dmx := 3;
  cfg.dmy := 4;
  cfg.gm := 0;
  cfg.al := 1;
  cfg.slow_x := 0;
  cfg.ac := 0;
  cfg.mc := 128;
  cfg.bc := 4;
  cfg.bm := 4;
  cfg.blo := 8;
  cfg.blr := 4;
  cfg.bll := 8;
  cfg.lm := 0;
  cfg.rt := 0;
  cfg.rd_mb := 64;
  cfg.rmc := 256;
end;

procedure NoteIgnored(var cfg: TPackConfig; const tok: string);
begin
  if not HasStr(cfg.ignored, tok) then
    PushStr(cfg.ignored, tok);
end;

procedure AddPackWarning(var cfg: TPackConfig; const msg: string);
begin
  PushStr(cfg.warnings, msg);
end;

function EffectiveDetect(const cfg: TPackConfig): Int64;
var
  alive: Boolean;
begin
  alive := (cfg.dto <> 0) or (cfg.dta <> 0) or (cfg.dtm <> 0) or
    (cfg.dtf <> 0) or (cfg.dtd <> 0);
  if (cfg.dt > 0) and alive then
    Result := 1
  else
    Result := 0;
end;

function EffectiveLdmf(const cfg: TPackConfig): Int64;
begin
  if cfg.lmode = 1 then
    Result := 0
  else if cfg.ldmf > 0 then
    Result := 1
  else
    Result := 0;
end;


procedure ParseDTCfg(var cfg: TPackConfig; const tok: string);
var
  rest, tail: string;
  n: Int64;
  val: Int64;
  ch: Char;
begin
  rest := Copy(tok, 4, MaxInt);
  if (rest <> '') and (rest[1] in ['w', 'p', 'b', 'o', 'a', 'm', 'f', 'd']) then
  begin
    tail := Copy(rest, 2, MaxInt);
    n := CAtoi(tail);
    if n > 0 then
      val := 1
    else
      val := 0;
    case rest[1] of
      'w': cfg.dtw := val;
      'p': cfg.dtp := val;
      'b': cfg.dtb := val;
      'o': cfg.dto := val;
      'a': cfg.dta := val;
      'm': cfg.dtm := val;
      'f': cfg.dtf := val;
      'd': cfg.dtd := val;
    end;
    cfg.dt_sub_given := True;
    Exit;
  end;
  ch := #0;
  if rest <> '' then
    ch := rest[1];
  if ch = '0' then
    cfg.dt := 0
  else
    cfg.dt := 1;
  cfg.dt_given := True;
end;

function LowByteMod256(v: Int64): Int64;
begin
  Result := v mod 256;
  if Result < 0 then
    Result := Result + 256;
end;

procedure ParsePackOption(var cfg: TPackConfig; const tok: string);
var
  ch: Char;
  n, x, y, v, code, stored: Int64;
begin
  if Length(tok) < 3 then
    raise ECompatUsage.Create('invalid option token "' + tok +
      '" (the original rejects options shorter than 3 characters)');
  if (Pos(':', tok) > 0) and (Copy(tok, 1, 2) <> '--') then
    AddPackWarning(cfg, 'option token "' + tok +
      '" contains ":" FreeArc normally splits method options on ":"; ' +
      'the original packer truncates at atoi() and ignores the rest');
  ch := tok[2];
  case ch of
    'a':
      begin
        if Copy(tok, 1, 3) = '-al' then
        begin
          n := CAtoi(Copy(tok, 4, MaxInt));
          if n > 0 then
            cfg.al := 1
          else
            cfg.al := 0;
        end
        else if Copy(tok, 1, 3) = '-ac' then
        begin
          n := CAtoi(Copy(tok, 4, MaxInt));
          if n > 0 then
            cfg.ac := 1
          else
            cfg.ac := 0;
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'b':
      begin
        if Copy(tok, 1, 4) = '-bll' then
        begin
          cfg.bll := ClampI(CAtoi(Copy(tok, 5, MaxInt)), 0, 8);
        end
        else if Copy(tok, 1, 4) = '-blo' then
        begin
          cfg.blo := ClampI(CAtoi(Copy(tok, 5, MaxInt)), 0, 8);
        end
        else if Copy(tok, 1, 4) = '-blr' then
        begin
          cfg.blr := ClampI(CAtoi(Copy(tok, 5, MaxInt)), 0, 8);
        end
        else if Copy(tok, 1, 3) = '-bc' then
        begin
          cfg.bc := ClampI(CAtoi(Copy(tok, 4, MaxInt)), 0, 6);
        end
        else if Copy(tok, 1, 3) = '-bm' then
        begin
          cfg.bm := ClampI(CAtoi(Copy(tok, 4, MaxInt)), 0, 15);
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'c':
      begin
        if Copy(tok, 1, 3) = '-cm' then
        begin
          n := CAtoi(Copy(tok, 4, MaxInt));
          if n > 0 then
            cfg.cm := 1
          else
            cfg.cm := 0;
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'd':
      begin
        if (Copy(tok, 1, 3) = '-dm') and (Length(tok) >= 4) and
           (tok[4] in ['0'..'9']) then
        begin
          x := Ord(tok[4]) - Ord('0');
          if (Length(tok) >= 5) and (tok[5] in ['0'..'9']) then
            y := Ord(tok[5]) - Ord('0')
          else
            y := 0;
          if x > 3 then
            cfg.dmx := 3
          else
            cfg.dmx := x;
          if y > 4 then
            cfg.dmy := 4
          else
            cfg.dmy := y;
        end
        else if Copy(tok, 1, 3) = '-dt' then
          ParseDTCfg(cfg, tok)
        else
        begin
          n := CAtoi(Copy(tok, 3, MaxInt));
          if n < 0 then
            code := 1
          else
            code := n div 16;
          code := ClampI(code, 1, 127);
          cfg.dict_mb := code * 16;
          cfg.dictGiven := True;
        end;
      end;
    'e', 'h', 'i', 'j', 'k', 'n', 'q', 's', 'u', 'v', 'w':
      NoteIgnored(cfg, tok);
    'f':
      begin
        if Copy(tok, 1, 4) = '-fba' then
        begin
          n := ClampI(CAtoi(Copy(tok, 5, MaxInt)), 0, 4096);
          cfg.fba := n;
          cfg.fbb := 0;
          cfg.fba_last := 'fba';
        end
        else if Copy(tok, 1, 4) = '-fbb' then
        begin
          n := ClampI(CAtoi(Copy(tok, 5, MaxInt)), 0, 4096);
          cfg.fbb := n;
          cfg.fba := 0;
          cfg.fba_last := 'fbb';
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'g':
      begin
        if (Copy(tok, 1, 3) = '-gm') and (Length(tok) >= 4) and
           (tok[4] in ['0'..'9']) then
        begin
          x := Ord(tok[4]) - Ord('0');
          if (Length(tok) >= 5) and (tok[5] in ['0'..'9']) then
            y := Ord(tok[5]) - Ord('0')
          else
            y := 0;
          v := 2 * x + y;
          if v > 7 then
            v := 7;
          cfg.gm := v;
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'l':
      begin
        if Copy(tok, 1, 5) = '-ldmf' then
        begin
          n := CAtoi(Copy(tok, 6, MaxInt));
          if n > 0 then
            cfg.ldmf := 1
          else
            cfg.ldmf := 0;
          cfg.ldmfGiven := True;
        end
        else if Copy(tok, 1, 4) = '-ldl' then
        begin
          n := CAtoi(Copy(tok, 5, MaxInt));
          if (n >= 5) and (n <= 12) then
            cfg.ldl := n
          else
            cfg.ldl := 12;
          cfg.ldlGiven := True;
        end
        else if Copy(tok, 1, 4) = '-lde' then
        begin
          n := CAtoi(Copy(tok, 5, MaxInt));
          if n < 0 then
            cfg.lde := 0
          else if n > 2 then
            cfg.lde := 2
          else
            cfg.lde := n;
          cfg.ldeGiven := True;
        end
        else if Copy(tok, 1, 4) = '-ldc' then
        begin
          n := CAtoi(Copy(tok, 5, MaxInt));
          if n < 0 then
            cfg.ldc := 9
          else if n > 9 then
            cfg.ldc := 9
          else
            cfg.ldc := n;
          cfg.ldcGiven := True;
        end
        else if Copy(tok, 1, 3) = '-lm' then
        begin
          cfg.lm := ClampI(CAtoi(Copy(tok, 4, MaxInt)), 0, 4);
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'm':
      begin
        if Copy(tok, 1, 4) = '-mtt' then
        begin
          n := CAtoi(Copy(tok, 5, MaxInt));
          if n > 0 then
            cfg.lmode := 1
          else
            cfg.lmode := 0;
          cfg.lmodeGiven := True;
        end
        else if Copy(tok, 1, 4) = '-mtb' then
        begin
          n := CAtoi(Copy(tok, 5, MaxInt));
          if n < 2 then
            code := 0
          else
            code := ClampI((n div 2) - 1, 0, 255);
          cfg.block_mb := 2 * code + 2;
          cfg.blockGiven := True;
        end
        else if Copy(tok, 1, 3) = '-mt' then
        begin
          n := CAtoi(Copy(tok, 4, MaxInt));
          stored := LowByteMod256(n - 1);
          cfg.threads := ClampI(stored, 0, 15) + 1;
          cfg.threadsGiven := True;
        end
        else if Copy(tok, 1, 3) = '-mc' then
        begin
          n := CAtoi(Copy(tok, 4, MaxInt));
          if n < 0 then
            cfg.mc := 1023
          else
            cfg.mc := ClampI(n, 2, 1023);
        end
        else if Copy(tok, 1, 3) = '-m=' then
        begin
          AddPackWarning(cfg, '"' + tok +
            '" is FreeArc method syntax (-m=method:...), handled by arc.exe, ' +
            'not the packer; ignored');
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'o':
      begin
        if Copy(tok, 1, 3) = '-oh' then
        begin
          cfg.oh := ClampI(CAtoi(Copy(tok, 4, MaxInt)), 8, 14);
          cfg.ohGiven := True;
        end
        else if Copy(tok, 1, 3) = '-os' then
        begin
          cfg.os_raw := CAtoi(Copy(tok, 4, MaxInt));
          cfg.osGiven := True;
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'p':
      begin
        if Copy(tok, 1, 3) = '-pc' then
        begin
          cfg.pc := ClampI(CAtoi(Copy(tok, 4, MaxInt)), 0, 4);
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'r':
      begin
        if Copy(tok, 1, 4) = '-rmc' then
        begin
          cfg.rmc := ClampI(CAtoi(Copy(tok, 5, MaxInt)), 2, 1023);
        end
        else if Copy(tok, 1, 3) = '-rd' then
        begin
          n := CAtoi(Copy(tok, 4, MaxInt));
          v := 2 * (n div 2);
          if v < 2 then
            v := 2;
          cfg.rd_mb := v;
        end
        else if Copy(tok, 1, 3) = '-rt' then
        begin
          cfg.rt := ClampI(CAtoi(Copy(tok, 4, MaxInt)), 0, 2);
        end
        else
          NoteIgnored(cfg, tok);
      end;
    't':
      begin
        if Copy(tok, 1, 3) = '-tt' then
        begin
          cfg.parser_paths := ClampI(CAtoi(Copy(tok, 4, MaxInt)), 1, 256);
          cfg.ttGiven := True;
        end
        else
          NoteIgnored(cfg, tok);
      end;
    'x':
      begin
        n := CAtoi(Copy(tok, 3, MaxInt));
        if n >= 2 then
          cfg.slow_x := 2
        else if n < 0 then
          cfg.slow_x := 0
        else
          cfg.slow_x := n;
      end;
  else
    NoteIgnored(cfg, tok);
  end;
end;

procedure ParseLegacyPackArgs(const tokens: TStrArray; out cfg: TPackConfig;
  out positionals: TStrArray);
var
  i: Integer;
  tok: string;
  endopts: Boolean;
begin
  InitPackConfig(cfg);
  positionals := nil;
  endopts := False;
  for i := 0 to Length(tokens) - 1 do
  begin
    tok := tokens[i];
    if endopts then
    begin
      PushStr(positionals, tok);
      Continue;
    end;
    if tok = '--' then
    begin
      endopts := True;
      Continue;
    end;
    if (tok = '') or (tok = '-') or (tok[1] <> '-') then
    begin
      PushStr(positionals, tok);
      Continue;
    end;
    if Copy(tok, 1, 2) = '--' then
    begin
      NoteIgnored(cfg, tok);
      Continue;
    end;
    ParsePackOption(cfg, tok);
  end;
  if cfg.osGiven then
  begin
    if cfg.os_raw < 0 then
      cfg.os := cfg.oh
    else
      cfg.os := ClampI(cfg.os_raw, 0, cfg.oh);
  end;
end;

function PackModernArgs(const cfg: TPackConfig): TStrArray;
  procedure Add(const s: string);
  begin
    PushStr(Result, s);
  end;
begin
  Result := nil;
  if cfg.dictGiven then
    Add('--dict=' + IntToStr(cfg.dict_mb) + 'M');
  if cfg.blockGiven then
    Add('--block-size=' + IntToStr(cfg.block_mb) + 'M');
  if cfg.lmodeGiven then
    Add('--lmode=' + IntToStr(cfg.lmode));
  if cfg.threadsGiven then
    Add('--threads=' + IntToStr(cfg.threads));
  if cfg.ttGiven then
    Add('--parser-paths=' + IntToStr(cfg.parser_paths));
  if cfg.ldmfGiven or (cfg.lmode = 1) then
  begin
    if EffectiveLdmf(cfg) <> 0 then
      Add('--ldmf=on')
    else
      Add('--ldmf=off');
  end;
  if cfg.ldlGiven then
    Add('--ldmf-min-len=' + IntToStr(cfg.ldl));
  if cfg.ldcGiven then
    Add('--ldmf-memory=' + IntToStr(cfg.ldc));
  if cfg.ldeGiven then
    Add('--ldmf-parser=' + IntToStr(cfg.lde));
  if cfg.dt_given or cfg.dt_sub_given then
  begin
    if EffectiveDetect(cfg) <> 0 then
      Add('--detect=on')
    else
      Add('--detect=off');
  end;
  if cfg.ohGiven then
    Add('--oh=' + IntToStr(cfg.oh));
  if cfg.osGiven then
    Add('--os=' + IntToStr(cfg.os));
  if cfg.fba_last = 'fba' then
    Add('--fba=' + IntToStr(cfg.fba))
  else if cfg.fba_last = 'fbb' then
    Add('--fbb=' + IntToStr(cfg.fbb));
end;

procedure ParseLegacyUnpackArgs(const tokens: TStrArray; out res: TUnpackParse);
var
  i: Integer;
  tok, firstSuffix: string;
  hasIdx, hasPlaceholder, hasDE: Boolean;
  ordinary: TStrArray;
  endopts: Boolean;
begin
  res.Positionals := nil;
  res.Ignored := nil;
  res.ClsMode := False;
  res.Suffix := '';
  res.Direction := '';
  res.DirectionPresent := False;
  res.Placeholders := 0;

  hasIdx := False;
  firstSuffix := '';
  hasPlaceholder := False;
  hasDE := False;
  for i := 0 to Length(tokens) - 1 do
  begin
    tok := tokens[i];
    if (not hasIdx) and (Copy(tok, 1, 5) = '-idx=') then
    begin
      hasIdx := True;
      firstSuffix := Copy(tok, 6, 2);
    end;
    if tok = '-' then
      hasPlaceholder := True;
    if (tok = 'd') or (tok = 'e') then
      hasDE := True;
  end;
  if hasIdx and hasPlaceholder then
  begin
    res.ClsMode := True;
    res.Suffix := firstSuffix;
  end
  else if hasPlaceholder and hasDE then
  begin
    res.ClsMode := True;
    res.Suffix := '';
  end;

  res.Overrides := ParseClsIniOverrides(tokens);

  ordinary := nil;
  endopts := False;
  for i := 0 to Length(tokens) - 1 do
  begin
    tok := tokens[i];
    if endopts then
    begin
      PushStr(ordinary, tok);
      Continue;
    end;
    if tok = '--' then
    begin
      endopts := True;
      Continue;
    end;
    if tok = '-' then
    begin
      Inc(res.Placeholders);
      Continue;
    end;
    if Copy(tok, 1, 1) = '-' then
    begin
      if Copy(tok, 1, 5) = '-idx=' then
        Continue;
      if Copy(tok, 1, 2) = '--' then
      begin
        PushStr(res.Ignored, tok);
        Continue;
      end;
      if IsClsOverrideToken(tok) then
        Continue;
      PushStr(res.Ignored, tok);
      Continue;
    end;
    PushStr(ordinary, tok);
  end;

  if res.ClsMode then
  begin
    for i := 0 to Length(ordinary) - 1 do
    begin
      tok := ordinary[i];
      if (not res.DirectionPresent) and ((tok = 'd') or (tok = 'e')) then
      begin
        res.Direction := tok;
        res.DirectionPresent := True;
      end
      else
        PushStr(res.Positionals, tok);
    end;
  end
  else
  begin
    res.Positionals := ordinary;
  end;
end;

procedure InitCompatOptions(out opts: TCompatOptions);
begin
  FillChar(opts, SizeOf(opts), 0);
  opts.MaxOutput := '0';
end;

procedure ExtractCompatOptions(const args: TStrArray; out opts: TCompatOptions;
  out rest: TStrArray);
var
  i, k: Integer;
  tok, name, val, rawMode: string;
  endCompat, matched, eq: Boolean;
  names: array[0..7] of string;
begin
  InitCompatOptions(opts);
  rest := nil;
  names[0] := '--mode';
  names[1] := '--loly';
  names[2] := '--cls-ini';
  names[3] := '--section';
  names[4] := '--exe-path';
  names[5] := '--max-output';
  names[6] := '--threads';
  names[7] := '--level';
  { Subcommand form at argv start (loly compat pack|unpack|cls ...); an
    explicit --mode still overrides it. }
  i := 0;
  if (Length(args) > 0) and ((args[0] = 'pack') or (args[0] = 'unpack') or
     (args[0] = 'cls') or (args[0] = 'cls-transfer')) then
  begin
    opts.Mode := args[0];
    i := 1;
  end;
  endCompat := False;
  while i < Length(args) do
  begin
    tok := args[i];
    if endCompat then
    begin
      PushStr(rest, tok);
      Inc(i);
      Continue;
    end;
    if tok = '--' then
    begin
      PushStr(rest, tok);
      endCompat := True;
      Inc(i);
      Continue;
    end;
    matched := False;
    for k := 0 to 7 do
    begin
      name := names[k];
      if (tok = name) or (Copy(tok, 1, Length(name) + 1) = name + '=') then
      begin
        eq := Copy(tok, 1, Length(name) + 1) = name + '=';
        if eq then
          val := Copy(tok, Length(name) + 2, MaxInt)
        else
        begin
          if i + 1 >= Length(args) then
            raise ECompatUsage.Create(name + ' needs a value');
          Inc(i);
          val := args[i];
        end;
        case k of
          0: opts.Mode := val;
          1: opts.LolyBin := val;
          2: opts.ClsIni := val;
          3: opts.Section := val;
          4: opts.ExePath := val;
          5: opts.MaxOutput := val;
          6:
            begin
              opts.Threads := val;
              opts.ThreadsPresent := True;
            end;
          7:
            begin
              opts.Level := val;
              opts.LevelPresent := True;
            end;
        end;
        matched := True;
        Break;
      end;
    end;
    if matched then
    begin
      Inc(i);
      Continue;
    end;
    if tok = '--verbose' then
      opts.Verbose := True
    else if tok = '--quiet' then
      opts.Quiet := True
    else if tok = '--print-command' then
      opts.PrintCommand := True
    else if tok = '--print-json' then
      opts.PrintJson := True
    else if tok = '--no-overwrite' then
      opts.NoOverwrite := True
    else if tok = '--no-verify' then
      opts.NoVerify := True
    else if tok = '--no-sync' then
      opts.NoSync := True
    else if tok = '--help' then
      opts.Help := True
    else if (tok = '-h') and (Length(rest) = 0) then
      opts.Help := True
    else if tok = '--version' then
      opts.Version := True
    else
      PushStr(rest, tok);
    Inc(i);
  end;

  if (opts.Mode = '') and (Length(rest) > 0) then
  begin
    tok := rest[0];
    if (tok = 'pack') or (tok = 'unpack') or (tok = 'cls') or
       (tok = 'cls-transfer') then
    begin
      opts.Mode := tok;
      DropFirst(rest);
    end;
  end;
  rawMode := opts.Mode;
  if opts.Mode = 'cls' then
    opts.Mode := 'cls-transfer';
  if (opts.Mode <> '') and (opts.Mode <> 'pack') and (opts.Mode <> 'unpack') and
     (opts.Mode <> 'cls-transfer') then
    raise ECompatUsage.Create('unknown --mode "' + rawMode +
      '": pack, unpack or cls');
end;

procedure PrintPackBanner;
begin
  WriteLn('loly-compat ', LOLY_VERSION, ' -- lolz ',
    LOLY_FORMAT_TAG, ' legacy CLI (pack mode)');
  WriteLn('lolz ', LOLY_FORMAT_TAG,
    ' settings: -d64m -mtb32m -mt1 -mtt0 -tt4 -oh12 -os8 -ldmf1 -ldl8 -ldc1 -lde0 -dt1');
  WriteLn('usage: lolz_x64.exe [options] input output   (native: loly compat pack [options] input output)');
  Flush(System.Output);
end;

procedure PrintUnpackBanner;
begin
  WriteLn('loly-compat ', LOLY_VERSION, ' -- lolz ',
    LOLY_FORMAT_TAG, ' legacy CLI (unpack mode)');
  WriteLn('usage: cls-lolz_x64.exe [CLS.ini overrides] input output   (native: loly compat unpack input output)');
  WriteLn('CLS mapping mode: cls-lolz_x64.exe d|e - - -idx=NN (see docs/compat.md)');
  Flush(System.Output);
end;

procedure PrintCompatVersion;
begin
  WriteLn('loly-compat ', LOLY_VERSION, ' (lolz ', LOLY_FORMAT_TAG,
    ' legacy CLI native; modern loly ', LOLY_VERSION, ')');
  {$ifdef LOLY_DECODER_ONLY}
  WriteLn('build: decoder-only (capabilities: decode, inspect; encoder unavailable)');
  {$endif}
  Flush(System.Output);
end;

procedure PrintCompatHelp;
begin
  WriteLn('loly legacy compatibility layer (native, built into loly)');
  {$ifdef LOLY_DECODER_ONLY}
  WriteLn('build: decoder-only (compat unpack works; compat pack is unavailable)');
  {$endif}
  WriteLn('usage:');
  WriteLn('  loly compat pack [legacy options...] INPUT OUTPUT');
  WriteLn('  loly compat unpack [CLS.ini overrides...] INPUT OUTPUT');
  WriteLn('  loly compat cls [d|e - - -idx=NN]        CLS transfer mode (Windows only)');
  WriteLn('  loly compat --help | --version');
  WriteLn('  argv[0] aliases: lolz_x64.exe, cls-lolz_x64.exe, cls-lolz_x86.exe');
  WriteLn('                   (symlink or copy the loly binary to these names)');
  WriteLn;
  WriteLn('compat options (extensions; legacy tokens stay single-dash):');
  WriteLn('  --mode=pack|unpack|cls  select mode (default from argv[0] / subcommand)');
  WriteLn('  --cls-ini=PATH          CLS.ini path (default: next to exe, then cwd)');
  WriteLn('  --section=NAME          CLS.ini section (default derived: lolz)');
  WriteLn('  --exe-path=PATH         invoked executable path (section/dir derivation)');
  WriteLn('  --no-overwrite          refuse an existing output (default: overwrite)');
  WriteLn('  --no-verify             a: skip decoding the encoded temp stream');
  WriteLn('  --no-sync               a, x: skip fsync before publishing');
  WriteLn('  --quiet                 suppress non-error stdout');
  WriteLn('  --max-output=SIZE       unpack decoded-output cap (default 0 = no limit)');
  WriteLn('  --threads=N             worker thread hint, 1..', MAX_THREADS);
  WriteLn('  --level=N               encoder level preset 1..5 (pack only)');
  WriteLn('  --print-command         print the equivalent modern loly command and exit');
  WriteLn('  --print-json            print a JSON config/translation record and exit');
  WriteLn('  --verbose               print parsed config and ignored tokens to stderr');
  WriteLn('  --help, --version');
  WriteLn;
  WriteLn('legacy packer options mapped to codec fields:');
  WriteLn('  -d<MB> -> dict ; -mtb<MB> -> block-size ; -mtt<0|1> -> lmode');
  WriteLn('  -mt<N> -> threads ; -tt<N> -> parser-paths ; -oh/-os/-fba/-fbb');
  WriteLn('  -ldmf/-ldl/-ldc/-lde ; -dt/-dt*/-> detect');
  WriteLn('other recognised packer options (-pc/-cm/-dmXY/-gmXY/-al/-x/-ac/-mc/');
  WriteLn('-bc/-bm/-bl*/-lm/-rt/-rd/-rmc) and unknown tokens are accepted/ignored');
  WriteLn('like the original (the modern encoder has no switch for those fields).');
  WriteLn;
  WriteLn('decoder file mode: cls-lolz_x64.exe [CLS.ini overrides] INPUT OUTPUT');
  WriteLn('CLS.ini keys: Bufsize, transfer_ReadBufsize, transfer_WriteBufsize,');
  WriteLn('MaxThreadsUsage, MaxMemoryUsage, ldmfTempPath, ldmfMaxMemoryUsage,');
  WriteLn('ldmfDeleteTmp; attached CLI overrides such as -Bufsize=1m;');
  WriteLn('the original overwrite-on-create semantics are kept with atomic writes.');
  WriteLn('CLS transfer mode (named Win32 events/mappings) is refused cleanly on Linux.');
  Flush(System.Output);
end;

function InferMode(const mode, exePath: string): string;
var
  name: string;
begin
  if mode <> '' then
    Exit(mode);
  name := LowerCase(BaseNameOf(exePath));
  if (Pos('unpack', name) > 0) or (Copy(name, 1, 4) = 'cls-') then
    Exit('unpack');
  if (Pos('pack', name) > 0) or (Pos('lolz_x64', name) > 0) or
     (Copy(name, 1, 4) = 'lolz') then
    Exit('pack');
  Result := 'pack';
end;

function SelfExePath(const argv0: string): string;
{$ifdef linux}
var
  s: RawByteString;
{$endif}
begin
  {$ifdef linux}
  s := fpReadLink('/proc/self/exe');
  if s <> '' then
    Exit(string(s));
  {$endif}
  {$ifdef WINDOWS}
  if SysArgStr(0) <> '' then
    Exit(ExpandFileName(SysArgStr(0)));
  {$endif}
  Result := ExpandFileName(argv0);
end;

function LolyBinForPrint(const opts: TCompatOptions; const argv0: string): string;
var
  env: string;
begin
  if opts.LolyBin <> '' then
    Exit(opts.LolyBin);
  env := EnvStr('LOLY_COMPAT_BIN');
  if env = '' then
    env := EnvStr('LOLY_BIN');
  if env <> '' then
    Exit(env);
  Result := SelfExePath(argv0);
end;

function PackUnmappedJson(const cfg: TPackConfig): string;
var
  o: TJsonObj;
begin
  JsonInit(o);
  JsonAddRaw(o, 'cm', IntToStr(cfg.cm));
  JsonAddRaw(o, 'pc', IntToStr(cfg.pc));
  JsonAddRaw(o, 'dmx', IntToStr(cfg.dmx));
  JsonAddRaw(o, 'dmy', IntToStr(cfg.dmy));
  JsonAddRaw(o, 'gm', IntToStr(cfg.gm));
  JsonAddRaw(o, 'al', IntToStr(cfg.al));
  JsonAddRaw(o, 'slow_x', IntToStr(cfg.slow_x));
  JsonAddRaw(o, 'ac', IntToStr(cfg.ac));
  JsonAddRaw(o, 'mc', IntToStr(cfg.mc));
  JsonAddRaw(o, 'bc', IntToStr(cfg.bc));
  JsonAddRaw(o, 'bm', IntToStr(cfg.bm));
  JsonAddRaw(o, 'blo', IntToStr(cfg.blo));
  JsonAddRaw(o, 'blr', IntToStr(cfg.blr));
  JsonAddRaw(o, 'bll', IntToStr(cfg.bll));
  JsonAddRaw(o, 'lm', IntToStr(cfg.lm));
  JsonAddRaw(o, 'rt', IntToStr(cfg.rt));
  JsonAddRaw(o, 'rmc', IntToStr(cfg.rmc));
  Result := JsonLine(o);
end;

function PackConfigJson(const cfg: TPackConfig): string;
var
  o: TJsonObj;
begin
  JsonInit(o);
  JsonAddRaw(o, 'dict_mb', IntToStr(cfg.dict_mb));
  JsonAddRaw(o, 'block_mb', IntToStr(cfg.block_mb));
  JsonAddRaw(o, 'threads', IntToStr(cfg.threads));
  JsonAddRaw(o, 'lmode', IntToStr(cfg.lmode));
  JsonAddRaw(o, 'parser_paths', IntToStr(cfg.parser_paths));
  JsonAddRaw(o, 'oh', IntToStr(cfg.oh));
  JsonAddRaw(o, 'os', IntToStr(cfg.os));
  JsonAddRaw(o, 'fba', IntToStr(cfg.fba));
  JsonAddRaw(o, 'fbb', IntToStr(cfg.fbb));
  JsonAddRaw(o, 'ldmf', IntToStr(EffectiveLdmf(cfg)));
  JsonAddRaw(o, 'ldl', IntToStr(cfg.ldl));
  JsonAddRaw(o, 'lde', IntToStr(cfg.lde));
  JsonAddRaw(o, 'ldc', IntToStr(cfg.ldc));
  JsonAddRaw(o, 'detect', IntToStr(EffectiveDetect(cfg)));
  JsonAddRaw(o, 'unmapped', PackUnmappedJson(cfg));
  Result := JsonLine(o);
end;

function PackMappedJson(const cfg: TPackConfig): string;
var
  o: TJsonObj;
begin
  JsonInit(o);
  JsonAddRaw(o, 'dict_mb', IntToStr(cfg.dict_mb));
  JsonAddRaw(o, 'block_mb', IntToStr(cfg.block_mb));
  JsonAddRaw(o, 'threads', IntToStr(cfg.threads));
  JsonAddRaw(o, 'lmode', IntToStr(cfg.lmode));
  JsonAddRaw(o, 'parser_paths', IntToStr(cfg.parser_paths));
  JsonAddRaw(o, 'oh', IntToStr(cfg.oh));
  JsonAddRaw(o, 'os', IntToStr(cfg.os));
  JsonAddRaw(o, 'fba', IntToStr(cfg.fba));
  JsonAddRaw(o, 'fbb', IntToStr(cfg.fbb));
  JsonAddRaw(o, 'ldmf', IntToStr(EffectiveLdmf(cfg)));
  JsonAddRaw(o, 'ldl', IntToStr(cfg.ldl));
  JsonAddRaw(o, 'lde', IntToStr(cfg.lde));
  JsonAddRaw(o, 'ldc', IntToStr(cfg.ldc));
  JsonAddRaw(o, 'detect', IntToStr(EffectiveDetect(cfg)));
  Result := JsonLine(o);
end;

function ParseCompatIntRange(const val, optName: string; lo, hi: Integer): Integer;
var
  i, x: Integer;
  msg: string;
begin
  msg := optName + ': a number from ' + IntToStr(lo) + ' to ' + IntToStr(hi) +
    ', not "' + val + '"';
  if val = '' then
    raise ECompatUsage.Create(msg);
  for i := 1 to Length(val) do
    if not (val[i] in ['0'..'9']) then
      raise ECompatUsage.Create(msg);
  if not TryStrToInt(val, x) then
    raise ECompatUsage.Create(msg);
  if (x < lo) or (x > hi) then
    raise ECompatUsage.Create(msg);
  Result := x;
end;

procedure ValidateLegacyOutput(const outputPath: string);
begin
  if outputPath = '' then
    raise ECompatUsage.Create('output path must not be empty');
  if EndsWithSeparator(outputPath) then
    raise ECompatFile.Create('output path "' + outputPath + '" names a directory');
  if EntryIsDirectory(outputPath) then
    raise ECompatFile.Create('output path "' + outputPath + '" is a directory');
end;

function CompatClaimOutput(const input, dest: string; force: Boolean;
  out errMsg: string): Boolean;
begin
  Result := False;
  errMsg := '';
  if dest = '' then
  begin
    errMsg := 'empty output path';
    Exit;
  end;
  if Pos(#0, dest) > 0 then
  begin
    errMsg := 'output path contains NUL';
    Exit;
  end;
  if SameFilePath(dest, input) then
  begin
    errMsg := 'output would overwrite input ' + input + ': ' + dest;
    Exit;
  end;
  if EntryIsDirectory(dest) then
  begin
    errMsg := 'output is a directory: ' + dest;
    Exit;
  end;
  if EntryExists(dest) then
  begin
    if not force then
    begin
      errMsg := 'output already exists (use -f to replace): ' + dest;
      Exit;
    end;
    if (not EntryIsRegularNoFollow(dest)) and (not EntryIsSymlinkNoFollow(dest)) then
    begin
      errMsg := 'output exists and is not a regular file: ' + dest;
      Exit;
    end;
  end;
  Result := True;
end;

procedure ValidatePositionals(const pos: TStrArray; out input, output: string);
var
  n: Integer;
begin
  n := Length(pos);
  if n = 0 then
    raise ECompatUsage.Create('missing input and output files');
  if n = 1 then
    raise ECompatUsage.Create('missing output file (expected: [options] input output)');
  if n > 2 then
    raise ECompatUsage.Create('too many file arguments (' + IntToStr(n) +
      '): only input and output are allowed');
  input := pos[0];
  output := pos[1];
end;

procedure BuildPackCommand(const lolyBin: string; const cfg: TPackConfig;
  const opts: TCompatOptions; const input, output: string; out cmd: TStrArray);
var
  a: TStrArray;
  i: Integer;
begin
  ValidateLegacyOutput(output);
  if input = '' then
    raise ECompatUsage.Create('input path must not be empty');
  cmd := nil;
  PushStr(cmd, lolyBin);
  PushStr(cmd, 'a');
  if opts.Quiet then
    PushStr(cmd, '-q');
  if not opts.NoOverwrite then
    PushStr(cmd, '-f');
  if opts.NoVerify then
    PushStr(cmd, '--no-verify');
  if opts.NoSync then
    PushStr(cmd, '--no-sync');
  if opts.LevelPresent then
    PushStr(cmd, '--level=' + opts.Level);
  a := PackModernArgs(cfg);
  for i := 0 to Length(a) - 1 do
    PushStr(cmd, a[i]);
  if opts.ThreadsPresent then
    PushStr(cmd, '--threads=' + opts.Threads);
  PushStr(cmd, '--output');
  PushStr(cmd, output);
  PushStr(cmd, '--');
  PushStr(cmd, input);
end;

procedure BuildUnpackCommand(const lolyBin: string; const opts: TCompatOptions;
  const input, output: string; out cmd: TStrArray);
begin
  ValidateLegacyOutput(output);
  if input = '' then
    raise ECompatUsage.Create('input path must not be empty');
  cmd := nil;
  PushStr(cmd, lolyBin);
  PushStr(cmd, 'x');
  if opts.Quiet then
    PushStr(cmd, '-q');
  if not opts.NoOverwrite then
    PushStr(cmd, '-f');
  if opts.NoSync then
    PushStr(cmd, '--no-sync');
  PushStr(cmd, '--max-output=' + opts.MaxOutput);
  if opts.ThreadsPresent then
    PushStr(cmd, '--threads=' + opts.Threads);
  PushStr(cmd, '--output');
  PushStr(cmd, output);
  PushStr(cmd, '--');
  PushStr(cmd, input);
end;

procedure EmitPackJson(const lolyBin: string; const cfg: TPackConfig;
  const opts: TCompatOptions; const rest: TStrArray; const input, output: string;
  const cmd: TStrArray);
var
  o: TJsonObj;
begin
  JsonInit(o);
  JsonAddStr(o, 'mode', 'pack');
  JsonAddStr(o, 'loly', lolyBin);
  JsonAddRaw(o, 'argv', StrArrayJson(cmd));
  JsonAddRaw(o, 'legacy_argv', StrArrayJson(rest));
  JsonAddStr(o, 'input', input);
  JsonAddStr(o, 'output', output);
  JsonAddRaw(o, 'pack_config', PackConfigJson(cfg));
  JsonAddRaw(o, 'ignored', StrArrayJson(cfg.ignored));
  JsonAddRaw(o, 'warnings', StrArrayJson(cfg.warnings));
  WriteLn(JsonLine(o));
  Flush(System.Output);
end;

procedure EmitUnpackJson(const lolyBin: string; const clsCfg: TClsConfig;
  const res: TUnpackParse; const rest: TStrArray; const input, output: string;
  const cmd: TStrArray);
var
  o: TJsonObj;
begin
  JsonInit(o);
  JsonAddStr(o, 'mode', 'unpack');
  JsonAddStr(o, 'loly', lolyBin);
  JsonAddRaw(o, 'argv', StrArrayJson(cmd));
  JsonAddRaw(o, 'legacy_argv', StrArrayJson(rest));
  JsonAddStr(o, 'input', input);
  JsonAddStr(o, 'output', output);
  JsonAddRaw(o, 'cls_ini', ClsJson(clsCfg));
  JsonAddRaw(o, 'overrides', MapJson(res.Overrides));
  JsonAddRaw(o, 'ignored', StrArrayJson(res.Ignored));
  WriteLn(JsonLine(o));
  Flush(System.Output);
end;

procedure EmitClsJson(const lolyBin: string; const clsCfg: TClsConfig;
  const res: TUnpackParse; const rest: TStrArray; const base, section: string);
var
  o: TJsonObj;
begin
  JsonInit(o);
  JsonAddStr(o, 'mode', 'cls-transfer');
  JsonAddStr(o, 'loly', lolyBin);
  JsonAddRaw(o, 'legacy_argv', StrArrayJson(rest));
  JsonAddStr(o, 'base', base);
  JsonAddStr(o, 'section', section);
  JsonAddStr(o, 'suffix', res.Suffix);
  if res.DirectionPresent then
    JsonAddStr(o, 'direction', res.Direction)
  else
    JsonAddRaw(o, 'direction', 'null');
  JsonAddInt(o, 'placeholders', res.Placeholders);
  JsonAddRaw(o, 'positionals', StrArrayJson(res.Positionals));
  JsonAddRaw(o, 'overrides', MapJson(res.Overrides));
  JsonAddRaw(o, 'cls_ini', ClsJson(clsCfg));
  JsonAddRaw(o, 'ignored', StrArrayJson(res.Ignored));
  JsonAddStr(o, 'note', 'Win32 named events/mappings required; see docs/compat.md');
  WriteLn(JsonLine(o));
  Flush(System.Output);
end;

procedure VerbosePack(const cfg: TPackConfig; const opts: TCompatOptions);
var
  i: Integer;
begin
  if not opts.Verbose then
    Exit;
  WriteLn(StdErr, 'legacy-cli: mapped config: ', PackMappedJson(cfg));
  for i := 0 to Length(cfg.warnings) - 1 do
    WriteLn(StdErr, 'legacy-cli: note: ', cfg.warnings[i]);
  if Length(cfg.ignored) > 0 then
    WriteLn(StdErr, 'legacy-cli: ignored/recognised-unmapped tokens: ',
      StrArrayJson(cfg.ignored));
  Flush(StdErr);
end;

procedure VerboseUnpack(const clsCfg: TClsConfig; const res: TUnpackParse;
  const opts: TCompatOptions);
var
  src: string;
begin
  if not opts.Verbose then
    Exit;
  if clsCfg.SourcePresent then
    src := '''' + clsCfg.Source + ''''
  else
    src := 'None';
  WriteLn(StdErr, 'legacy-cli: CLS.ini source=', src,
    ' values=', ClsValuesJson(clsCfg));
  if Length(res.Ignored) > 0 then
    WriteLn(StdErr, 'legacy-cli: ignored/recognised-unmapped tokens: ',
      StrArrayJson(res.Ignored));
  Flush(StdErr);
end;

function CompatProgressCb(user_data: Pointer; progress: PlolyProgress): cint; cdecl;
begin
  Result := 0;
  if StopRequested then
    Result := 1;
end;

function CompatWriteToSink(st: PCompatSinkState; data: PByte;
  len: csize_t): cint;
var
  tmpBuf: array[0..4095] of Byte;
  done, chunk, got: csize_t;
  k: Integer;
  off: SizeInt;
  readErr: string;
begin
  if StopRequested then
  begin
    st^.ErrMsg := 'interrupted';
    Exit(cint(LOLY_ERR_CANCELLED));
  end;
  if len = 0 then
    Exit(cint(LOLY_OK));
  case st^.Mode of
    smDiscard:
      begin
        Inc(st^.OutCount, QWord(len));
        Result := cint(LOLY_OK);
      end;
    smAtomic:
      begin
        if st^.AtomicPtr = nil then
        begin
          st^.ErrMsg := 'internal error: atomic sink without file';
          Exit(cint(LOLY_ERR_INTERNAL));
        end;
        if not AtomicWrite(st^.AtomicPtr^, data^, len, st^.ErrMsg) then
          Exit(cint(LOLY_ERR_FILE));
        Inc(st^.OutCount, QWord(len));
        Result := cint(LOLY_OK);
      end;
    smCompare:
      begin
        done := 0;
        while done < len do
        begin
          chunk := len - done;
          if chunk > csize_t(SizeOf(tmpBuf)) then
            chunk := csize_t(SizeOf(tmpBuf));
          if not ReadFd(st^.CompareFd, tmpBuf, chunk, got, readErr) then
          begin
            st^.ErrMsg := 'verification read failed: ' + readErr;
            Exit(cint(LOLY_ERR_FILE));
          end;
          if got = 0 then
          begin
            st^.ErrMsg := 'verification failed: decoded output is longer than the input';
            Exit(cint(LOLY_ERR_FILE));
          end;
          off := SizeInt(done);
          for k := 0 to Integer(got) - 1 do
            if tmpBuf[k] <> data[off + k] then
            begin
              st^.ErrMsg := 'verification failed: decoded bytes differ from the input at offset ' +
                IntToStr(st^.CompareOffset + QWord(done) + QWord(k));
              Exit(cint(LOLY_ERR_FILE));
            end;
          Inc(done, got);
          Inc(st^.CompareOffset, QWord(got));
          Inc(st^.OutCount, QWord(got));
        end;
        Result := cint(LOLY_OK);
      end;
  else
    Result := cint(LOLY_ERR_INTERNAL);
  end;
end;

{ Called from C frames: no exception may leave it. }
function CompatSinkWriteCb(user_data: Pointer; data: PByte;
  len: csize_t): cint; cdecl;
var
  st: PCompatSinkState;
begin
  st := PCompatSinkState(user_data);
  try
    Result := CompatWriteToSink(st, data, len);
  except
    on E: EOutOfMemory do
    begin
      st^.ErrMsg := 'out of memory';
      Result := cint(LOLY_ERR_FILE);
    end;
    on E: Exception do
    begin
      st^.ErrMsg := 'internal error: ' + E.ClassName + ': ' + E.Message;
      Result := cint(LOLY_ERR_INTERNAL);
    end;
  end;
end;

procedure SetupCompatSink(var sink: TlolySink; var st: TCompatSinkState;
  mode: TCompatSinkMode; atomicPtr: TAtomicOutPtr);
begin
  FillChar(st, SizeOf(st), 0);
  st.Mode := mode;
  st.AtomicPtr := atomicPtr;
  st.CompareFd := -1;
  InitSink(sink);
  sink.write := @CompatSinkWriteCb;
  sink.user_data := @st;
end;

function CompatCErrorText(const err: TlolyError; st: cint;
  const sinkErr: string): string;
begin
  if sinkErr <> '' then
    Result := sinkErr
  else
  begin
    Result := ErrorMessageOf(err);
    if Result = '' then
      Result := StatusText(st);
  end;
end;

procedure FillCompatDecOptions(maxOut: QWord; threadsVal: Integer;
  var d: TlolyDecOptions);
begin
  InitDecOptions(d);
  d.flags := LOLY_DEC_F_NONE;
  d.max_output := maxOut;
  d.threads := cuint(threadsVal);
  d.progress := @CompatProgressCb;
  d.progress_user := nil;
end;

procedure FillCompatEncOptions(const cfg: TPackConfig; levelVal: Integer;
  levelGiven, threadsGiven: Boolean; threadsVal: Integer;
  var e: TlolyEncOptions);
begin
  InitEncOptions(e);
  e.progress := @CompatProgressCb;
  e.progress_user := nil;
  if levelGiven then
    e.level := levelVal;
  if cfg.dictGiven then
    e.dict_size := QWord(cfg.dict_mb) * MIB;
  if cfg.blockGiven then
    e.block_size := QWord(cfg.block_mb) * MIB;
  if cfg.lmodeGiven then
    e.lmode := Integer(cfg.lmode);
  if threadsGiven then
    e.threads := threadsVal
  else
    e.threads := 1;  { as the original (-mt1) and `loly a` }
  if cfg.ttGiven then
    e.parser_paths := Integer(cfg.parser_paths);
  if cfg.ldmfGiven or (cfg.lmode = 1) then
    e.ldmf := Integer(EffectiveLdmf(cfg));
  if cfg.ldlGiven then
    e.ldmf_min_len := Integer(cfg.ldl);
  if cfg.ldcGiven then
    e.ldmf_memory := Integer(cfg.ldc);
  if cfg.ldeGiven then
    e.ldmf_parser := Integer(cfg.lde);
  if cfg.dt_given or cfg.dt_sub_given then
    e.detect := Integer(EffectiveDetect(cfg));
  if cfg.ohGiven then
    e.oh := Integer(cfg.oh);
  if cfg.osGiven then
    e.os := Integer(cfg.os);
  if cfg.fba_last = 'fba' then
  begin
    e.fba := Integer(cfg.fba);
    e.fbb := -1;
  end
  else if cfg.fba_last = 'fbb' then
  begin
    e.fbb := Integer(cfg.fbb);
    e.fba := -1;
  end;
end;

function VerifyCompatEncoded(const tmpPath, origPath: string;
  expectedSize: QWord; threadsVal: Integer; out errMsg: string): Boolean;
var
  tmpFd, origFd: cint;
  tmpSize, origSize, maxCap: QWord;
  sink: TlolySink;
  st: TCompatSinkState;
  inp: TlolyInput;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  res: cint;
  one: Byte;
  got: csize_t;
  readErr: string;
begin
  Result := False;
  errMsg := '';
  tmpFd := -1;
  origFd := -1;
  if not OpenInputFile(tmpPath, tmpFd, tmpSize, errMsg) then
    Exit;
  if not OpenInputFile(origPath, origFd, origSize, errMsg) then
  begin
    CloseFd(tmpFd);
    Exit;
  end;
  try
    if origSize <> expectedSize then
    begin
      errMsg := 'input file size changed during encoding';
      Exit;
    end;
    SetupCompatSink(sink, st, smCompare, nil);
    st.CompareFd := origFd;
    InitInput(inp);
    inp.kind := LOLY_IN_FD;
    inp.fd := tmpFd;
    inp.size := SizeHint(tmpSize);
    if expectedSize < High(QWord) then
      maxCap := expectedSize + 1
    else
      maxCap := 0;
    FillCompatDecOptions(maxCap, threadsVal, decOpts);
    InitStats(stats);
    InitError(cerr);
    res := loly_decode(@inp, @sink, @decOpts, @stats, @cerr);
    if res <> LOLY_OK then
    begin
      errMsg := CompatCErrorText(cerr, res, st.ErrMsg);
      Exit;
    end;
    if st.OutCount <> expectedSize then
    begin
      errMsg := 'decoded size ' + IntToStr(st.OutCount) + ' B differs from input size ' +
        IntToStr(expectedSize) + ' B';
      Exit;
    end;
    if stats.output_bytes <> expectedSize then
    begin
      errMsg := 'codec reported decoded size ' + IntToStr(stats.output_bytes) +
        ' B, input size is ' + IntToStr(expectedSize) + ' B';
      Exit;
    end;
    if not ReadFd(origFd, one, 1, got, readErr) then
    begin
      errMsg := 'verification read failed: ' + readErr;
      Exit;
    end;
    if got > 0 then
    begin
      errMsg := 'decoded output is shorter than the input';
      Exit;
    end;
    Result := True;
  finally
    if tmpFd >= 0 then
      CloseFd(tmpFd);
    if origFd >= 0 then
      CloseFd(origFd);
  end;
end;

procedure EmitCompatSummary(ok, quiet: Boolean);
begin
  if quiet then
    Exit;
  if ok then
    WriteLn('1 file(s)  1 ok  0 error(s)  0 warning(s)')
  else
    WriteLn('1 file(s)  0 ok  1 error(s)  0 warning(s)');
  Flush(System.Output);
end;

function FailCompatFile(const fileName, msg: string; quiet, bug: Boolean): Integer;
begin
  ErrorFile(fileName, msg);
  EmitCompatSummary(False, quiet);
  if bug then
    Result := EXIT_INTERNAL_ERROR
  else
    Result := EXIT_FILE_ERROR;
end;

function RunPackFile(const cfg: TPackConfig; const opts: TCompatOptions;
  const input, output: string): Integer;
var
  inFd: cint;
  inSize: QWord;
  errMsg: string;
  a: TAtomicOut;
  sink: TlolySink;
  sinkState: TCompatSinkState;
  inp: TlolyInput;
  encOpts: TlolyEncOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  st: cint;
  levelVal, threadsVal, verifyThreads: Integer;
  levelGiven, threadsGiven, force, internal: Boolean;
begin
  ValidateLegacyOutput(output);
  if input = '' then
    raise ECompatUsage.Create('input path must not be empty');

  levelVal := 0;
  levelGiven := False;
  if opts.LevelPresent then
  begin
    levelVal := ParseCompatIntRange(opts.Level, '--level', MIN_LEVEL, MAX_LEVEL);
    levelGiven := True;
  end;
  threadsGiven := False;
  threadsVal := 0;
  if opts.ThreadsPresent then
  begin
    threadsVal := ParseCompatIntRange(opts.Threads, '--threads', 1, MAX_THREADS);
    threadsGiven := True;
  end
  else if cfg.threadsGiven then
  begin
    threadsVal := Integer(cfg.threads);
    threadsGiven := True;
  end;
  if threadsGiven then
    verifyThreads := threadsVal
  else
    verifyThreads := 0;
  force := not opts.NoOverwrite;

  inFd := -1;
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  if not OpenInputFile(input, inFd, inSize, errMsg) then
    Exit(FailCompatFile(input, errMsg, opts.Quiet, False));
  try
    if not CompatClaimOutput(input, output, force, errMsg) then
      Exit(FailCompatFile(input, errMsg, opts.Quiet, False));
    if not AtomicBegin(a, output, errMsg) then
      Exit(FailCompatFile(input, errMsg, opts.Quiet, False));
    SetupCompatSink(sink, sinkState, smAtomic, @a);
    InitInput(inp);
    inp.kind := LOLY_IN_FD;
    inp.fd := inFd;
    inp.size := SizeHint(inSize);
    FillCompatEncOptions(cfg, levelVal, levelGiven, threadsGiven, threadsVal, encOpts);
    InitStats(stats);
    InitError(cerr);
    st := loly_encode(@inp, @sink, @encOpts, @stats, @cerr);
    if st <> LOLY_OK then
    begin
      errMsg := CompatCErrorText(cerr, st, sinkState.ErrMsg);
      internal := (st = LOLY_ERR_INTERNAL) and not IsOutOfMemory(errMsg);
      if internal then
        errMsg := 'internal error: ' + errMsg;
      AtomicAbort(a);
      if StopRequested then
        HaltIfStopped;
      Exit(FailCompatFile(input, errMsg, opts.Quiet, internal));
    end;
    if StopRequested then
    begin
      AtomicAbort(a);
      HaltIfStopped;
    end;
    if not opts.NoVerify then
    begin
      if not VerifyCompatEncoded(a.TmpPath, input, inSize, verifyThreads, errMsg) then
      begin
        AtomicAbort(a);
        if StopRequested then
          HaltIfStopped;
        Exit(FailCompatFile(input, 'verification failed: ' + errMsg,
          opts.Quiet, False));
      end;
    end;
    if StopRequested then
    begin
      AtomicAbort(a);
      HaltIfStopped;
    end;
    if not AtomicCommit(a, force, opts.NoSync, errMsg) then
    begin
      if StopRequested then
        HaltIfStopped;
      Exit(FailCompatFile(input, errMsg, opts.Quiet, False));
    end;
    if StopRequested then
      HaltIfStopped;
    if not opts.Quiet then
    begin
      WriteLn(input, ' -> ', output, ': OK');
      EmitCompatSummary(True, opts.Quiet);
    end;
    Result := EXIT_OK;
  finally
    if a.Active then
      AtomicAbort(a);
    if inFd >= 0 then
      CloseFd(inFd);
  end;
end;

function RunUnpackFile(const opts: TCompatOptions; const input,
  output: string): Integer;
var
  inFd: cint;
  inSize, maxOut: QWord;
  errMsg: string;
  a: TAtomicOut;
  sink: TlolySink;
  sinkState: TCompatSinkState;
  inp: TlolyInput;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  st: cint;
  threadsVal: Integer;
  force, internal: Boolean;
begin
  ValidateLegacyOutput(output);
  if input = '' then
    raise ECompatUsage.Create('input path must not be empty');
  if not ParseSize(opts.MaxOutput, maxOut) then
    raise ECompatUsage.Create('--max-output: a size like 256M, 1G or 0, not "' +
      opts.MaxOutput + '"');
  threadsVal := 0;
  if opts.ThreadsPresent then
    threadsVal := ParseCompatIntRange(opts.Threads, '--threads', 1, MAX_THREADS);
  force := not opts.NoOverwrite;

  inFd := -1;
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  if not OpenInputFile(input, inFd, inSize, errMsg) then
    Exit(FailCompatFile(input, errMsg, opts.Quiet, False));
  try
    if not CompatClaimOutput(input, output, force, errMsg) then
      Exit(FailCompatFile(input, errMsg, opts.Quiet, False));
    if not AtomicBegin(a, output, errMsg) then
      Exit(FailCompatFile(input, errMsg, opts.Quiet, False));
    SetupCompatSink(sink, sinkState, smAtomic, @a);
    InitInput(inp);
    inp.kind := LOLY_IN_FD;
    inp.fd := inFd;
    inp.size := SizeHint(inSize);
    FillCompatDecOptions(maxOut, threadsVal, decOpts);
    InitStats(stats);
    InitError(cerr);
    st := loly_decode(@inp, @sink, @decOpts, @stats, @cerr);
    if st <> LOLY_OK then
    begin
      errMsg := CompatCErrorText(cerr, st, sinkState.ErrMsg);
      internal := (st = LOLY_ERR_INTERNAL) and not IsOutOfMemory(errMsg);
      if internal then
        errMsg := 'internal error: ' + errMsg;
      AtomicAbort(a);
      if StopRequested then
        HaltIfStopped;
      Exit(FailCompatFile(input, errMsg, opts.Quiet, internal));
    end;
    if StopRequested then
    begin
      AtomicAbort(a);
      HaltIfStopped;
    end;
    if not AtomicCommit(a, force, opts.NoSync, errMsg) then
    begin
      if StopRequested then
        HaltIfStopped;
      Exit(FailCompatFile(input, errMsg, opts.Quiet, False));
    end;
    if StopRequested then
      HaltIfStopped;
    if not opts.Quiet then
    begin
      WriteLn(input, ' -> ', output, ': OK');
      EmitCompatSummary(True, opts.Quiet);
    end;
    Result := EXIT_OK;
  finally
    if a.Active then
      AtomicAbort(a);
    if inFd >= 0 then
      CloseFd(inFd);
  end;
end;

function RunPackMode(const argv0: string; const opts: TCompatOptions;
  const rest: TStrArray): Integer;
var
  cfg: TPackConfig;
  positionals: TStrArray;
  input, output, lolyBin: string;
  cmd: TStrArray;
begin
  {$ifdef LOLY_DECODER_ONLY}
  raise ECompatFile.Create(
    'compat pack (compression) is not available in this decoder-only build');
  {$endif}
  ParseLegacyPackArgs(rest, cfg, positionals);
  if (Length(rest) = 0) and (not opts.PrintCommand) and (not opts.PrintJson) then
  begin
    PrintPackBanner;
    Exit(EXIT_OK);
  end;
  ValidatePositionals(positionals, input, output);
  lolyBin := LolyBinForPrint(opts, argv0);
  BuildPackCommand(lolyBin, cfg, opts, input, output, cmd);
  if opts.PrintJson then
  begin
    EmitPackJson(lolyBin, cfg, opts, rest, input, output, cmd);
    Exit(EXIT_OK);
  end;
  if opts.PrintCommand then
  begin
    WriteLn(ShellJoin(cmd));
    Flush(System.Output);
    Exit(EXIT_OK);
  end;
  VerbosePack(cfg, opts);
  Result := RunPackFile(cfg, opts, input, output);
end;

function RunUnpackMode(const argv0: string; const opts: TCompatOptions;
  const rest: TStrArray; const exePath, base, section: string): Integer;
var
  res: TUnpackParse;
  clsCfg: TClsConfig;
  input, output, lolyBin, dirText: string;
  cmd: TStrArray;
begin
  ParseLegacyUnpackArgs(rest, res);
  if opts.Mode = 'cls-transfer' then
    res.ClsMode := True;
  LoadClsConfig(exePath, opts.ClsIni, section, res.Overrides, clsCfg);
  lolyBin := LolyBinForPrint(opts, argv0);
  if res.ClsMode then
  begin
    if opts.PrintJson then
    begin
      EmitClsJson(lolyBin, clsCfg, res, rest, base, section);
      Exit(EXIT_OK);
    end;
    if opts.PrintCommand then
    begin
      if res.DirectionPresent then
        dirText := res.Direction
      else
        dirText := 'None';
      WriteLn('# CLS transfer mode requires Windows named events/mappings; ',
        'would run worker for base=', base, ' section=', section, ' idx=',
        res.Suffix, ' dir=', dirText);
      Flush(System.Output);
      Exit(EXIT_OK);
    end;
    raise ECompatFile.Create(
      'CLS transfer mapping mode (-idx=...) requires Win32 named events and file mappings; ' +
      'this Linux build implements file mode only (see docs/compat.md; ' +
      'tools/compat/cls_protocol_mock.py --test simulates the protocol)');
  end;
  if (Length(rest) = 0) and (not opts.PrintCommand) and (not opts.PrintJson) then
  begin
    PrintUnpackBanner;
    Exit(EXIT_OK);
  end;
  ValidatePositionals(res.Positionals, input, output);
  BuildUnpackCommand(lolyBin, opts, input, output, cmd);
  if opts.PrintJson then
  begin
    EmitUnpackJson(lolyBin, clsCfg, res, rest, input, output, cmd);
    Exit(EXIT_OK);
  end;
  if opts.PrintCommand then
  begin
    WriteLn(ShellJoin(cmd));
    Flush(System.Output);
    Exit(EXIT_OK);
  end;
  VerboseUnpack(clsCfg, res, opts);
  Result := RunUnpackFile(opts, input, output);
end;

function RawArgv0: string;
begin
  {$ifdef UNIX}
  if (argc > 0) and (argv <> nil) and (argv[0] <> nil) then
    Exit(string(AnsiString(argv[0])));
  {$endif}
  Result := SysArgStr(0);
end;

function IsCompatAlias(const argv0: string): Boolean;
var
  name: string;
begin
  name := LowerCase(BaseNameOf(argv0));
  Result := False;
  if (name = 'loly-compat') or (name = 'loly-compat.exe') then
    Exit(True);
  if Copy(name, 1, 5) = 'lolz_' then
    Exit(True);
  if Copy(name, 1, 4) = 'cls-' then
    if EndsWith(name, '_x64.exe') or EndsWith(name, '_x86.exe') or
       EndsWith(name, '_x64') or EndsWith(name, '_x86') then
      Exit(True);
end;

function RunCompatEntry(const argv0: string; const viaSubcommand: Boolean): Integer;
var
  rawArgs, rest: TStrArray;
  opts: TCompatOptions;
  exePath, base, section, mode: string;
  i: Integer;
begin
  rawArgs := nil;
  if viaSubcommand then
  begin
    if SysArgCount < 2 then
    begin
      PrintCompatHelp;
      Exit(EXIT_OK);
    end;
    for i := 2 to SysArgCount do
      PushStr(rawArgs, SysArgStr(i));
  end
  else
  begin
    for i := 1 to SysArgCount do
      PushStr(rawArgs, SysArgStr(i));
  end;
  try
    ExtractCompatOptions(rawArgs, opts, rest);
    if opts.Help then
    begin
      PrintCompatHelp;
      Exit(EXIT_OK);
    end;
    if opts.Version then
    begin
      PrintCompatVersion;
      Exit(EXIT_OK);
    end;
    exePath := opts.ExePath;
    if exePath = '' then
      exePath := argv0;
    DeriveExeNames(exePath, base, section);
    if opts.Section <> '' then
      section := opts.Section;
    mode := InferMode(opts.Mode, exePath);
    if mode = 'pack' then
      Result := RunPackMode(argv0, opts, rest)
    else
      Result := RunUnpackMode(argv0, opts, rest, exePath, base, section);
    CleanupAllTemps;
  except
    on E: ECompatUsage do
    begin
      CleanupAllTemps;
      ErrorLine(E.Message);
      Result := EXIT_USAGE_ERROR;
    end;
    on E: ECompatFile do
    begin
      CleanupAllTemps;
      ErrorLine(E.Message);
      Result := EXIT_FILE_ERROR;
    end;
    on E: Exception do
    begin
      CleanupAllTemps;
      ErrorLine('internal error: ' + E.ClassName + ': ' + E.Message);
      Result := EXIT_INTERNAL_ERROR;
    end;
  end;
end;

end.
