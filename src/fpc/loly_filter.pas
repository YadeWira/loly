{
  loly_filter -- optional dedup filter layer for .llyc containers (WP40).

  OSREP (MIT, OSREP 0.1.3) is embedded in-process using the vendored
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
  Classes, SysUtils, loly_defs, loly_sys, loly_sha256, osrep_m6;

const
  SREP_DEFAULT_PARAMS = '-m3';

type
  { Optional filter progress callback: PassIndex 1..PassCount and Done/Total
    bytes within that pass.  PassCount=0 means indeterminate (external SREP). }
  TFilterProgressProc = procedure(User: Pointer; PassIndex, PassCount: LongWord;
    Done, Total: QWord);

  { Parsed OSREP filter parameters. Mode 6 is the embedded -m6/v7 method
    (also the default and the meaning of old containers without a mode key);
    modes 0..5 are the v6 methods (-m0..-m5/-mx). }
  TOsrepParams = record
    Mode: Integer;
    MinLen: LongWord;
    Align: LongWord;       { m6 only }
    BlockSize: LongWord;
    Digest: Boolean;
    Stride: LongWord;      { v6 only }
    ChainDepth: LongWord;  { v6 only }
    Threads: LongInt;      { v6 only }
    Seed: QWord;           { v6 only }
    Dup: Boolean;          { v6 only: -dup pre-pass (implicit for m1/m2) }
  end;

type
  { A sequential output that can be read back: over a temporary being written
    (Atomic <> nil) or nowhere.  Writes go at the end only. }
  TFilterStream = class(TStream)
  private
    FAtomic: ^TAtomicOut;
    FPos, FSize: Int64;
    FHash: Boolean;
    FCtx: TSha256Ctx;
  protected
    procedure Fail(const msg: string);
    { where appended bytes go }
    procedure Put(const Buffer; Count: LongInt); virtual;
  public
    WriteError: string;   { why a read or write failed }
    WriteUs: QWord;
    constructor Create(atomic: Pointer; hash: Boolean);
    { an already written temporary of `size` bytes, to read }
    constructor CreateReader(atomic: Pointer; len: QWord);
    function Read(var Buffer; Count: LongInt): LongInt; override;
    function Write(const Buffer; Count: LongInt): LongInt; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
    procedure Digest(out d: TSha256Digest);
  end;

  { A string read in place, without a copy. }
  TStringReadStream = class(TCustomMemoryStream)
  public
    constructor CreateFromString(const s: string);
    function Write(const Buffer; Count: LongInt): LongInt; override;
  end;

var
  { RAM kept for match sources before they are read back from the output. }
  OsrepWindowBudget: QWord = {$ifdef CPU64} 256 {$else} 96 {$endif} * 1024 * 1024;

{ Undo the OSREP filter from a seekable stream to a sequential one, in bounded
  memory.  With readBack, outS must be readable (TFilterStream over a file).
  Without it nothing is read back: when that cannot be done in the budget,
  the result is False with needReadBack set and nothing written. }
function OsrepInverseStream(const filter: TFilterInfo; inS, outS: TStream;
  expectedSize: QWord; readBack: Boolean; const workDir: string;
  Progress: TFilterProgressProc; User: Pointer; out needReadBack: Boolean;
  out errMsg: string): Boolean;

function FilterName(kind: LongWord): string;
function OsrepVersionString: string;

procedure DefaultOsrepParams(out Params: TOsrepM6Params; out Canonical: string);
function FormatOsrepParams(const P: TOsrepM6Params): string;
function ParseOsrepParams(const spec: string; out Params: TOsrepM6Params;
  out Canonical: string; out errMsg: string): Boolean;
procedure DefaultOsrepFilterParams(out P: TOsrepParams; Mode: Integer);
function FormatOsrepFilterParams(const P: TOsrepParams): string;
function ParseOsrepFilterParams(const spec: string; out P: TOsrepParams;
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

{ OsrepThreads: threads of the embedded OSREP encoder, 0 = one per CPU up to
  8 (OSREP's own rule), at most 64; the filtered stream is the same for any
  value.  A v6 "threads=N" parameter other than 0 takes precedence. }
function ApplyFilterForwardEx(const filter: TFilterInfo; const input: string;
  srepPath: string; OsrepThreads: LongInt; Progress: TFilterProgressProc;
  User: Pointer; out output: string; out errMsg: string): Boolean;
function ApplyFilterInverseEx(const filter: TFilterInfo; const input: string;
  srepPath: string; expectedSize: QWord; Progress: TFilterProgressProc;
  User: Pointer; out output: string; out errMsg: string): Boolean;
function FilterDecodeCap(const filter: TFilterInfo; origSize: QWord;
  out cap: QWord; out errMsg: string): Boolean;

implementation

uses
  ctypes, loly_util, osrep_format, osrep_encoder,
  osrep_decoder, osrep_dedup, dynlibs
  {$ifdef UNIX}, BaseUnix {$endif}
  {$ifdef WINDOWS}, Windows {$endif};

const
  SREP_ERR_READ_CAP = 65536;
  SREP_ERR_TAIL_CAP = 512;
  SREP_SAFE_OVERHEAD_MIN = QWord(1024) * 1024;
  OSREP_V6_MINLEN_DEFAULT = 4;
  OSREP_V6_MINLEN_MIN = 4;
  OSREP_V6_BLOCK_MIN = 4096;

type
  TSrepRunFn = function(argc: LongInt; argv: PPAnsiChar; in_handle,
    out_handle, err_handle: PtrInt): LongInt; cdecl;
  TSrepVersionFn = function: PAnsiChar; cdecl;

var
  GSrepProbePath: string = '';
  GSrepProbeVersion: string = '';
  GSrepProbeValid: Boolean = False;
  GSrepWarnedPath: string = '';
  GTempSeq: QWord = 0;
  GSrepLibPath: string = '';
  GSrepLibHandle: TLibHandle = NilHandle;
  GSrepLibRun: TSrepRunFn = nil;
  GSrepLibVersionFn: TSrepVersionFn = nil;
  GSrepLibValid: Boolean = False;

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

function ParseOsrepBoolWord(const val: string; out b: Boolean): Boolean;
var
  low: string;
begin
  low := LowerCase(val);
  if (low = 'on') or (low = '1') or (low = 'true') or (low = 'yes') then
  begin
    b := True;
    Result := True;
  end
  else if (low = 'off') or (low = '0') or (low = 'false') or
          (low = 'no') then
  begin
    b := False;
    Result := True;
  end
  else
    Result := False;
end;

function ParseOsrepModeWord(const val: string; out mode: Integer): Boolean;
var
  low: string;
begin
  Result := False;
  mode := 0;
  low := LowerCase(Trim(val));
  if low = 'mx' then
  begin
    mode := 5;
    Result := True;
    Exit;
  end;
  if (Length(low) = 2) and (low[1] = 'm') and (low[2] in ['0'..'6']) then
  begin
    mode := Ord(low[2]) - Ord('0');
    Result := True;
    Exit;
  end;
  { srep spellings -m0f..-m5o name a container kind that OSREP's v6 has
    only one of; they map to the same method. }
  if (Length(low) = 3) and (low[1] = 'm') and (low[2] in ['0'..'5']) and
     (low[3] in ['f', 'o']) then
  begin
    mode := Ord(low[2]) - Ord('0');
    Result := True;
  end;
end;

type
  TOsrepParamItem = record
    Key, Val: string;
  end;
  TOsrepParamItems = array of TOsrepParamItem;

function SplitOsrepParamItems(const spec: string; out items: TOsrepParamItems;
  out errMsg: string): Boolean;
var
  rest, item, key, val: string;
  p, start, eqPos, n: Integer;
begin
  Result := False;
  items := nil;
  errMsg := '';
  if Trim(spec) = '' then
  begin
    errMsg := 'empty parameter list';
    Exit;
  end;
  rest := spec;
  start := 1;
  n := 0;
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
    if n >= Length(items) then SetLength(items, n + 8);
    items[n].Key := key;
    items[n].Val := val;
    Inc(n);
    if p > Length(rest) then Break;
  end;
  SetLength(items, n);
  Result := True;
end;

procedure DefaultOsrepFilterParams(out P: TOsrepParams; Mode: Integer);
begin
  P.Mode := Mode;
  P.Align := OSREP_M6_ALIGN_DEFAULT;
  P.BlockSize := OSREP_M6_BLOCK_DEFAULT;
  P.Stride := 1;
  P.ChainDepth := 16;
  P.Threads := 0;
  P.Seed := 0;
  if Mode = 6 then
  begin
    P.MinLen := OSREP_M6_MINLEN_DEFAULT;
    P.Digest := False;
    P.Dup := False;
  end
  else
  begin
    P.MinLen := OSREP_V6_MINLEN_DEFAULT;
    P.Digest := True;
    P.Dup := Mode in [1, 2];
  end;
end;

function FormatOsrepFilterParams(const P: TOsrepParams): string;
var
  d, dupText: string;
begin
  if P.Digest then d := 'on' else d := 'off';
  if P.Mode = 6 then
    Result := 'minlen=' + IntToStr(P.MinLen) +
      ',align=' + IntToStr(P.Align) +
      ',block=' + IntToStr(P.BlockSize) +
      ',digest=' + d
  else
  begin
    if P.Dup then dupText := 'on' else dupText := 'off';
    Result := 'mode=m' + IntToStr(P.Mode) +
      ',minlen=' + IntToStr(P.MinLen) +
      ',block=' + IntToStr(P.BlockSize) +
      ',digest=' + d +
      ',stride=' + IntToStr(P.Stride) +
      ',chain=' + IntToStr(P.ChainDepth) +
      ',threads=' + IntToStr(P.Threads) +
      ',seed=' + IntToStr(P.Seed) +
      ',dup=' + dupText;
  end;
end;

function ParseOsrepFilterParams(const spec: string; out P: TOsrepParams;
  out Canonical: string; out errMsg: string): Boolean;
var
  items: TOsrepParamItems;
  i, mode, newMode: Integer;
  key, val: string;
  u: QWord;
  b: Boolean;
  modeSeen: Boolean;
  M6: TOsrepM6Params;
  minBlockQ: QWord;
begin
  Result := False;
  errMsg := '';
  Canonical := '';
  FillChar(P, SizeOf(P), 0);
  if not SplitOsrepParamItems(spec, items, errMsg) then Exit;
  mode := 6;
  modeSeen := False;
  for i := 0 to High(items) do
  begin
    key := items[i].Key;
    if (key = 'mode') or (key = 'method') then
    begin
      if not ParseOsrepModeWord(items[i].Val, newMode) then
      begin
        errMsg := 'mode must be m0..m6 or mx, not "' + items[i].Val + '"';
        Exit;
      end;
      if modeSeen and (newMode <> mode) then
      begin
        errMsg := 'conflicting mode values';
        Exit;
      end;
      mode := newMode;
      modeSeen := True;
    end;
  end;
  DefaultOsrepFilterParams(P, mode);
  for i := 0 to High(items) do
  begin
    key := items[i].Key;
    val := items[i].Val;
    if (key = 'mode') or (key = 'method') then
      Continue
    else if (key = 'minlen') or (key = 'l') then
    begin
      if mode = 6 then
      begin
        if (not ParseStrictUInt(val, u)) or (u < OSREP_M6_MINLEN_MIN) or
           (u > OSREP_M6_MINLEN_MAX) then
        begin
          errMsg := 'minlen must be ' + IntToStr(OSREP_M6_MINLEN_MIN) + '..' +
            IntToStr(OSREP_M6_MINLEN_MAX) + ', not "' + val + '"';
          Exit;
        end;
      end
      else if (not ParseStrictUInt(val, u)) or (u < OSREP_V6_MINLEN_MIN) or
              (u > OSREP_M6_MINLEN_MAX) then
      begin
        errMsg := 'minlen must be ' + IntToStr(OSREP_V6_MINLEN_MIN) + '..' +
          IntToStr(OSREP_M6_MINLEN_MAX) + ', not "' + val + '"';
        Exit;
      end;
      P.MinLen := LongWord(u);
    end
    else if (key = 'align') or (key = 'a') then
    begin
      if mode <> 6 then
      begin
        errMsg := 'align is only supported for mode=m6';
        Exit;
      end;
      if (not ParseStrictUInt(val, u)) or (u < 1) or
         (u > OSREP_M6_ALIGN_MAX) then
      begin
        errMsg := 'align must be 1..' + IntToStr(OSREP_M6_ALIGN_MAX) +
          ', not "' + val + '"';
        Exit;
      end;
      P.Align := LongWord(u);
    end
    else if (key = 'block') or (key = 'blocksize') or (key = 'b') then
    begin
      if mode = 6 then minBlockQ := OSREP_M6_BLOCK_MIN
      else minBlockQ := OSREP_V6_BLOCK_MIN;
      if (not ParseSize(val, u)) or (u < minBlockQ) or
         (u > OSREP_M6_BLOCK_MAX) then
      begin
        errMsg := 'block must be ' + FormatSize(minBlockQ) + '..' +
          FormatSize(OSREP_M6_BLOCK_MAX) + ', not "' + val + '"';
        Exit;
      end;
      P.BlockSize := LongWord(u);
    end
    else if (key = 'digest') or (key = 'hash') then
    begin
      if not ParseOsrepBoolWord(val, b) then
      begin
        errMsg := 'digest must be on or off, not "' + val + '"';
        Exit;
      end;
      P.Digest := b;
    end
    else if key = 'stride' then
    begin
      if mode = 6 then
      begin
        errMsg := 'stride is only supported for mode=m0..m5';
        Exit;
      end;
      if (not ParseStrictUInt(val, u)) or (u < 1) or
         (u > QWord(High(LongWord))) then
      begin
        errMsg := 'stride must be 1..' + IntToStr(High(LongWord)) +
          ', not "' + val + '"';
        Exit;
      end;
      P.Stride := LongWord(u);
    end
    else if key = 'chain' then
    begin
      if mode = 6 then
      begin
        errMsg := 'chain is only supported for mode=m0..m5';
        Exit;
      end;
      if (not ParseStrictUInt(val, u)) or (u < 1) or
         (u > QWord(High(LongWord))) then
      begin
        errMsg := 'chain must be 1..' + IntToStr(High(LongWord)) +
          ', not "' + val + '"';
        Exit;
      end;
      P.ChainDepth := LongWord(u);
    end
    else if key = 'threads' then
    begin
      if mode = 6 then
      begin
        errMsg := 'threads is only supported for mode=m0..m5';
        Exit;
      end;
      if (not ParseStrictUInt(val, u)) or (u > 64) then
      begin
        errMsg := 'threads must be 0..64, not "' + val + '"';
        Exit;
      end;
      P.Threads := LongInt(u);
    end
    else if key = 'seed' then
    begin
      if mode = 6 then
      begin
        errMsg := 'seed is only supported for mode=m0..m5';
        Exit;
      end;
      if not ParseStrictUInt(val, u) then
      begin
        errMsg := 'seed must be an unsigned decimal number, not "' + val + '"';
        Exit;
      end;
      P.Seed := u;
    end
    else if key = 'dup' then
    begin
      if mode = 6 then
      begin
        errMsg := 'dup is only supported for mode=m0..m5';
        Exit;
      end;
      if not ParseOsrepBoolWord(val, b) then
      begin
        errMsg := 'dup must be on or off, not "' + val + '"';
        Exit;
      end;
      if (mode in [1, 2]) and (not b) then
      begin
        errMsg := 'dup=off is not valid for mode=m' + IntToStr(mode) +
          ' (dedup is implicit)';
        Exit;
      end;
      if mode in [1, 2] then b := True;
      P.Dup := b;
    end
    else
    begin
      errMsg := 'unknown OSREP parameter "' + key + '"';
      Exit;
    end;
  end;
  if mode = 6 then
  begin
    M6.MinLen := P.MinLen;
    M6.Align := P.Align;
    M6.BlockSize := P.BlockSize;
    M6.Threads := 1;
    M6.Digest := P.Digest;
    if OsrepM6Check(M6) <> OSREP_M6_OK then
    begin
      errMsg := 'invalid OSREP parameters: ' + OsrepM6ErrorText(
        OsrepM6Check(M6));
      Exit;
    end;
  end;
  Canonical := FormatOsrepFilterParams(P);
  Result := True;
end;

function ParseOsrepParams(const spec: string; out Params: TOsrepM6Params;
  out Canonical: string; out errMsg: string): Boolean;
var
  P: TOsrepParams;
  canon: string;
begin
  Result := False;
  errMsg := '';
  Canonical := '';
  if not ParseOsrepFilterParams(spec, P, canon, errMsg) then Exit;
  if P.Mode <> 6 then
  begin
    errMsg := 'mode=m' + IntToStr(P.Mode) + ' is not valid here';
    Exit;
  end;
  Params.MinLen := P.MinLen;
  Params.Align := P.Align;
  Params.BlockSize := P.BlockSize;
  Params.Threads := 1;
  Params.Digest := P.Digest;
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

function IsSrepLibraryPath(const path: string): Boolean;
var
  name: string;
begin
  Result := False;
  if path = '' then Exit;
  name := LowerCase(ExtractFileName(path));
  {$ifdef WINDOWS}
  if (Copy(name, Length(name) - 3, 4) = '.dll') or
     (Pos('.dll.', name) > 0) then
    Result := True;
  {$else}
  if (Copy(name, Length(name) - 2, 3) = '.so') or
     (Pos('.so.', name) > 0) or
     (Copy(name, Length(name) - 5, 6) = '.dylib') then
    Result := True;
  {$endif}
end;

function FindInPathKind(const name: string; needExec: Boolean;
  out found: string): Boolean;
var
  pathEnv, dir, cand, sep: string;
  p: Integer;
  ok: Boolean;
begin
  Result := False;
  found := '';
  pathEnv := EnvStr('PATH');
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
    if needExec then
      ok := IsExecutableFile(cand)
    else
      ok := EntryIsRegularFollowing(cand);
    if ok then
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
  libNames, exeNames: array of string;
  i: Integer;
  cand: string;
  wantExec, bare: Boolean;
begin
  Result := False;
  resolvedPath := '';
  errMsg := '';
  if explicitPath <> '' then
  begin
    bare := (Pos('/', explicitPath) = 0) and (Pos('\', explicitPath) = 0);
    wantExec := not IsSrepLibraryPath(explicitPath);
    if bare then
    begin
      if FindInPathKind(explicitPath, wantExec, resolvedPath) then
      begin
        Result := True;
        Exit;
      end;
    end
    else
    begin
      if wantExec then
      begin
        if IsExecutableFile(explicitPath) then
        begin
          resolvedPath := ExpandFileName(explicitPath);
          Result := True;
          Exit;
        end;
      end
      else if EntryIsRegularFollowing(explicitPath) then
      begin
        resolvedPath := ExpandFileName(explicitPath);
        Result := True;
        Exit;
      end;
    end;
    errMsg := 'SREP driver not found or not executable: ' + explicitPath;
    Exit;
  end;
  {$ifdef WINDOWS}
  libNames := ['srep.dll', 'srep64.dll', 'srep-x86.dll'];
  exeNames := ['srep64.exe', 'srep.exe', 'srep64', 'srep'];
  {$else}
  libNames := ['libsrep.so', 'libsrep64.so', 'libsrep32.so'];
  exeNames := ['srep64', 'srep', 'srep64.exe', 'srep.exe'];
  {$endif}
  exeDir := ExtractFileDir(ExpandFileName(SysArgStr(0)));
  if exeDir <> '' then
  begin
    for i := 0 to Length(libNames) - 1 do
    begin
      cand := JoinPath(exeDir, libNames[i]);
      if EntryIsRegularFollowing(cand) then
      begin
        resolvedPath := cand;
        Result := True;
        Exit;
      end;
    end;
    for i := 0 to Length(exeNames) - 1 do
    begin
      cand := JoinPath(exeDir, exeNames[i]);
      if IsExecutableFile(cand) then
      begin
        resolvedPath := cand;
        Result := True;
        Exit;
      end;
    end;
  end;
  for i := 0 to Length(libNames) - 1 do
    if FindInPathKind(libNames[i], False, resolvedPath) then
    begin
      Result := True;
      Exit;
    end;
  for i := 0 to Length(exeNames) - 1 do
    if FindInPathKind(exeNames[i], True, resolvedPath) then
    begin
      Result := True;
      Exit;
    end;
  errMsg := 'SREP driver not found: install SREP 3.94 or newer as ' +
    'srep64/srep(.exe) or libsrep.so/srep.dll next to loly or in PATH, ' +
    'or pass --srep-path=PATH';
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
  t := EnvStr('TEMP');
  if (t <> '') and EntryIsDirectory(t) then Exit(t);
  t := EnvStr('TMP');
  if (t <> '') and EntryIsDirectory(t) then Exit(t);
  Result := '.';
  {$else}
  t := EnvStr('TMPDIR');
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
  const workDir, errPath: string; Progress: TFilterProgressProc; User: Pointer;
  out exitCode: cint; out errMsg: string): Boolean;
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
    if Assigned(Progress) and ((waited mod 25) = 0) then
      Progress(User, 0, 0, 0, 0);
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
  const workDir, errPath: string; Progress: TFilterProgressProc; User: Pointer;
  out exitCode: cint; out errMsg: string): Boolean;
var
  cmdW, workW, errW, nulW: UnicodeString;
  i, waited: Integer;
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
  waited := 0;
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
    Inc(waited);
    if Assigned(Progress) and ((waited mod 10) = 0) then
      Progress(User, 0, 0, 0, 0);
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

function SrepLibVersionText(const raw: string): string;
var
  t, tok: string;
begin
  t := Trim(TailText(raw));
  tok := ExtractSrepVersionToken(t);
  if tok <> '' then
    Result := 'SREP ' + tok
  else if t <> '' then
    Result := Copy(t, 1, 200)
  else
    Result := 'SREP unknown';
end;

function LoadSrepLibrary(const path: string; out errMsg: string): Boolean;
var
  h: TLibHandle;
  pRun, pVer: Pointer;
begin
  Result := False;
  errMsg := '';
  if GSrepLibValid and (GSrepLibPath = path) then Exit(True);
  if (GSrepLibPath <> '') and (GSrepLibPath <> path) then
  begin
    if GSrepLibHandle <> NilHandle then
      dynlibs.UnloadLibrary(GSrepLibHandle);
    GSrepLibHandle := NilHandle;
    GSrepLibPath := '';
    GSrepLibRun := nil;
    GSrepLibVersionFn := nil;
    GSrepLibValid := False;
  end;
  {$ifdef WINDOWS}
  h := dynlibs.LoadLibrary(Utf8ToWide(path));
  {$else}
  h := dynlibs.LoadLibrary(RawByteString(path));
  {$endif}
  if h = NilHandle then
  begin
    errMsg := 'cannot load SREP library ' + path + ': ' +
      TailText(dynlibs.GetLoadErrorStr);
    Exit;
  end;
  pRun := dynlibs.GetProcedureAddress(h, 'srep_run');
  pVer := dynlibs.GetProcedureAddress(h, 'srep_version');
  if (pRun = nil) or (pVer = nil) then
  begin
    dynlibs.UnloadLibrary(h);
    errMsg := 'SREP library ' + path +
      ' does not export srep_run/srep_version';
    Exit;
  end;
  GSrepLibHandle := h;
  GSrepLibRun := TSrepRunFn(pRun);
  GSrepLibVersionFn := TSrepVersionFn(pVer);
  GSrepLibPath := path;
  GSrepLibValid := True;
  Result := True;
end;

function RunSrepLibrary(const args: array of string; const workDir,
  errPath: string; out exitCode: cint; out errMsg: string): Boolean;
var
  argStrs: array of AnsiString;
  argv: array of PAnsiChar;
  i, n: Integer;
  {$ifdef WINDOWS}
  inH, outH, errH: THandle;
  nulW, errW: UnicodeString;
  code: DWORD;
  {$else}
  inFd, outFd, errFd: cint;
  {$endif}
begin
  Result := False;
  exitCode := -1;
  errMsg := '';
  if (not GSrepLibValid) or (GSrepLibRun = nil) then
  begin
    errMsg := 'SREP library is not loaded';
    Exit;
  end;
  n := Length(args) + 1;
  SetLength(argStrs, n);
  SetLength(argv, n + 1);
  argStrs[0] := 'srep';
  for i := 0 to Length(args) - 1 do
    argStrs[i + 1] := args[i];
  for i := 0 to n - 1 do
    argv[i] := PAnsiChar(argStrs[i]);
  argv[n] := nil;
  {$ifdef WINDOWS}
  nulW := 'NUL';
  inH := CreateFileW(PWideChar(nulW), GENERIC_READ,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_EXISTING, 0, 0);
  if inH = INVALID_HANDLE_VALUE then
  begin
    errMsg := 'cannot open NUL for SREP library: ' +
      SysErrorMessage(GetLastError);
    Exit;
  end;
  outH := CreateFileW(PWideChar(nulW), GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_EXISTING, 0, 0);
  if outH = INVALID_HANDLE_VALUE then
  begin
    code := GetLastError;
    CloseHandle(inH);
    errMsg := 'cannot open NUL for SREP library: ' + SysErrorMessage(code);
    Exit;
  end;
  errW := WinPathW(errPath);
  errH := CreateFileW(PWideChar(errW), GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, CREATE_ALWAYS,
    FILE_ATTRIBUTE_NORMAL, 0);
  if errH = INVALID_HANDLE_VALUE then
  begin
    code := GetLastError;
    CloseHandle(inH);
    CloseHandle(outH);
    errMsg := 'cannot create SREP library stderr capture: ' +
      SysErrorMessage(code);
    Exit;
  end;
  exitCode := cint(GSrepLibRun(LongInt(n), @argv[0], PtrInt(inH),
    PtrInt(outH), PtrInt(errH)));
  {$else}
  inFd := fpOpen('/dev/null', O_RDONLY);
  outFd := fpOpen('/dev/null', O_WRONLY);
  errFd := fpOpen(PChar(errPath), O_WRONLY or O_CREAT or O_TRUNC, &666);
  if (inFd < 0) or (outFd < 0) or (errFd < 0) then
  begin
    if inFd >= 0 then fpClose(inFd);
    if outFd >= 0 then fpClose(outFd);
    if errFd >= 0 then fpClose(errFd);
    errMsg := 'cannot open SREP library handles';
    Exit;
  end;
  exitCode := cint(GSrepLibRun(LongInt(n), @argv[0], PtrInt(inFd),
    PtrInt(outFd), PtrInt(errFd)));
  {$endif}
  Result := True;
end;

function EnsureSrepReady(explicitPath: string; out resolvedPath: string;
  out versionText: string; out errMsg: string): Boolean;
var
  workDir, inPath, outPath, errPath, errText, tok, rawVer: string;
  exitCode: cint;
  old: Boolean;
  p: PAnsiChar;
begin
  Result := False;
  resolvedPath := '';
  versionText := '';
  errMsg := '';
  if not ResolveSrepDriver(explicitPath, resolvedPath, errMsg) then Exit;
  if IsSrepLibraryPath(resolvedPath) then
  begin
    if not LoadSrepLibrary(resolvedPath, errMsg) then Exit;
    if GSrepProbeValid and (GSrepProbePath = resolvedPath) then
      versionText := GSrepProbeVersion
    else
    begin
      rawVer := '';
      if Assigned(GSrepLibVersionFn) then
      begin
        p := GSrepLibVersionFn();
        if p <> nil then rawVer := string(AnsiString(p));
      end;
      versionText := SrepLibVersionText(rawVer);
      GSrepProbePath := resolvedPath;
      GSrepProbeVersion := versionText;
      GSrepProbeValid := True;
    end;
  end
  else if GSrepProbeValid and (GSrepProbePath = resolvedPath) then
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
        nil, nil, exitCode, errMsg) then Exit;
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
  expectedSize: QWord; Progress: TFilterProgressProc; User: Pointer;
  out output, errMsg: string): Boolean;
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
  if IsSrepLibraryPath(exe) then
  begin
    if not RunSrepLibrary(args, workDir, errPath, exitCode, errMsg) then Exit;
    if StopRequested then
    begin
      errMsg := 'interrupted';
      Exit;
    end;
  end
  else if not SpawnCapture(exe, args, workDir, errPath, Progress, User,
    exitCode, errMsg) then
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

function OsrepNewerText: string;
begin
  Result := 'the OSREP stream was written by a newer OSREP than the ' +
    'embedded ' + OsrepVersionString + ' (use a newer loly)';
end;

type
  TBytesReadStream = class(TCustomMemoryStream)
  public
    constructor CreateFromBytes(const b: TBytes);
    function Write(const Buffer; Count: LongInt): LongInt; override;
  end;

constructor TStringReadStream.CreateFromString(const s: string);
var
  p: Pointer;
begin
  inherited Create;
  p := nil;
  if Length(s) > 0 then p := PAnsiChar(s);
  SetPointer(p, Length(s));
end;

function TStringReadStream.Write(const Buffer; Count: LongInt): LongInt;
begin
  raise EStreamError.Create('read-only stream');
  Result := 0;
end;

constructor TBytesReadStream.CreateFromBytes(const b: TBytes);
var
  p: Pointer;
begin
  inherited Create;
  p := nil;
  if Length(b) > 0 then p := @b[0];
  SetPointer(p, Length(b));
end;

function TBytesReadStream.Write(const Buffer; Count: LongInt): LongInt;
begin
  raise EStreamError.Create('read-only stream');
  Result := 0;
end;

function ToOsrepM6Params(const P: TOsrepParams;
  Threads: LongInt): TOsrepM6Params;
begin
  Result.MinLen := P.MinLen;
  Result.Align := P.Align;
  Result.BlockSize := P.BlockSize;
  Result.Threads := Threads;
  Result.Digest := P.Digest;
end;

function OsrepVarLen64(v: QWord): QWord;
begin
  Result := 1;
  while v >= 128 do
  begin
    v := v shr 7;
    Inc(Result);
  end;
end;

function OsrepV6Bound(origSize: QWord; const P: TOsrepParams;
  out cap: QWord): Boolean;
var
  w, blocks, matches, perMatch, recBound, metaBound, overhead,
    digestPerBlock, metaEntries: QWord;
begin
  Result := False;
  cap := 0;
  if (P.MinLen < 1) or (P.BlockSize < 1) then Exit;
  w := OsrepVarLen64(origSize);
  perMatch := 3 * w + 2;
  if perMatch = 0 then Exit;
  matches := origSize div P.MinLen + 1;
  if matches > High(QWord) div perMatch then Exit;
  recBound := matches * perMatch;
  if origSize = 0 then
    blocks := 0
  else
  begin
    blocks := origSize div P.BlockSize;
    if (origSize mod P.BlockSize) <> 0 then Inc(blocks);
  end;
  if blocks > High(QWord) div 32 then Exit;
  if P.Digest then digestPerBlock := 16 else digestPerBlock := 0;
  overhead := 28 + 36 + blocks * (16 + digestPerBlock);
  if P.Digest then Inc(overhead, 32);
  metaEntries := origSize div 4096 + 2;
  if metaEntries > High(QWord) div 12 then Exit;
  metaBound := 32 + metaEntries * 12;
  cap := origSize;
  if cap > High(QWord) - recBound then Exit;
  Inc(cap, recBound);
  if cap > High(QWord) - metaBound then Exit;
  Inc(cap, metaBound);
  if cap > High(QWord) - overhead then Exit;
  Inc(cap, overhead);
  if cap = 0 then cap := 1;
  Result := True;
end;

function OsrepEncodeV6Bytes(const input: string; const P: TOsrepParams;
  out output, errMsg: string): Boolean;
var
  Opt: TEncoderOptions;
  InStream, OutStream: TStream;
  Data, Meta: TBytes;
  Dedup: TDedupResult;
  Chunker: TDedupChunker;
  useDup: Boolean;
  sz: QWord;
begin
  Result := False;
  output := '';
  errMsg := '';
  Opt := DefaultEncoderOptions;
  Opt.Method := P.Mode;
  Opt.MinMatch := P.MinLen;
  Opt.Align := P.Align;
  Opt.BlockSize := P.BlockSize;
  Opt.Stride := P.Stride;
  Opt.ChainDepth := P.ChainDepth;
  Opt.Threads := P.Threads;
  Opt.UseHash := P.Digest;
  if P.Digest then Opt.Seed := SeedFromNumber(P.Seed) else Opt.Seed := nil;
  Opt.Progress := nil;
  useDup := P.Dup or (P.Mode in [1, 2]);
  InStream := nil;
  OutStream := nil;
  try
    try
      if useDup then
      begin
        SetLength(Data, Length(input));
        if Length(input) > 0 then
          Move(PAnsiChar(input)^, Data[0], Length(input));
        if P.Mode = 1 then Chunker := dcFixedWindow else Chunker := dcOrder1;
        OsrepCheckCancel;
        if not BuildDedup(Data, Chunker, Dedup) then
        begin
          errMsg := 'OSREP encode failed: dedup failed';
          Exit;
        end;
        Meta := Dedup.Meta;
        Data := nil;
        InStream := TBytesReadStream.CreateFromBytes(Dedup.Body);
        OutStream := TMemoryStream.Create;
        EncodeToStream(InStream, OutStream, Opt, Meta);
        OsrepCheckCancel;
      end
      else
      begin
        InStream := TStringReadStream.CreateFromString(input);
        OutStream := TMemoryStream.Create;
        EncodeToStream(InStream, OutStream, Opt, nil);
      end;
      sz := QWord(OutStream.Size);
      if sz > QWord(High(SizeInt)) then
      begin
        errMsg := 'OSREP output is too large for this build';
        output := '';
        Exit;
      end;
      SetLength(output, SizeInt(sz));
      if sz > 0 then
        Move(TMemoryStream(OutStream).Memory^, PAnsiChar(output)^, SizeInt(sz));
      Result := True;
    except
      on E: Exception do
      begin
        errMsg := 'OSREP encode failed: ' + E.Message;
        output := '';
        Result := False;
      end;
    end;
  finally
    InStream.Free;
    OutStream.Free;
  end;
end;

constructor TFilterStream.Create(atomic: Pointer; hash: Boolean);
begin
  inherited Create;
  FAtomic := atomic;
  FHash := hash;
  if hash then Sha256Init(FCtx);
end;

constructor TFilterStream.CreateReader(atomic: Pointer; len: QWord);
begin
  Create(atomic, False);
  FSize := Int64(len);
end;

procedure TFilterStream.Fail(const msg: string);
begin
  if WriteError = '' then WriteError := msg;
  raise EStreamError.Create(msg);
end;

procedure TFilterStream.Put(const Buffer; Count: LongInt);
var
  err: string;
  t0: QWord;
begin
  if FAtomic = nil then Exit;
  t0 := MonoUs;
  if not AtomicWrite(FAtomic^, Buffer, Count, err) then Fail(err);
  Inc(WriteUs, MonoUs - t0);
end;

function TFilterStream.Read(var Buffer; Count: LongInt): LongInt;
var
  err: string;
begin
  if Count > FSize - FPos then Count := LongInt(FSize - FPos);
  if Count <= 0 then Exit(0);
  if FAtomic = nil then Fail('internal error: nothing to read back');
  if not AtomicReadAt(FAtomic^, QWord(FPos), Buffer, Count, err) then
    Fail(err);
  Inc(FPos, Count);
  Result := Count;
end;

function TFilterStream.Write(const Buffer; Count: LongInt): LongInt;
begin
  if Count <= 0 then Exit(0);
  if FPos <> FSize then Fail('internal error: write is not at the end');
  if StopRequested then Fail('interrupted');
  Put(Buffer, Count);
  if FHash then Sha256Update(FCtx, @Buffer, QWord(Count));
  Inc(FPos, Count);
  FSize := FPos;
  Result := Count;
end;

function TFilterStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  case Origin of
    soBeginning: FPos := Offset;
    soCurrent: Inc(FPos, Offset);
    soEnd: FPos := FSize + Offset;
  end;
  Result := FPos;
end;

procedure TFilterStream.Digest(out d: TSha256Digest);
begin
  Sha256Final(FCtx, d);
end;

{ A later .osr format: magic OSR8/OSR9, or a higher version byte. }
function IsNewerOsrepStream(const input: string): Boolean;
begin
  Result := (Length(input) >= 5) and (Copy(input, 1, 3) = 'OSR') and
    ((input[4] in ['8', '9']) or
     ((input[4] in ['6', '7']) and (Ord(input[5]) > Ord(input[4]) - Ord('0'))));
end;

function OsrepInverseStream(const filter: TFilterInfo; inS, outS: TStream;
  expectedSize: QWord; readBack: Boolean; const workDir: string;
  Progress: TFilterProgressProc; User: Pointer; out needReadBack: Boolean;
  out errMsg: string): Boolean;
var
  P: TOsrepParams;
  canon: string;
  ctx: TFilterHookCtx;
  R: TArchiveReader;
  Info: TArchiveInfo;
  magic: string;
  declared: QWord;
  m6, v7: Boolean;

  function Invalid(const code: LongInt; const detail: string): string;
  begin
    Result := OsrepM6ErrorText(code);
    if detail <> '' then Result := Result + ' (' + detail + ')';
  end;

  function ErrorCode(E: Exception): LongInt;
  begin
    if E is EOutOfMemory then Exit(OSREP_M6_E_MEM);
    if not (E is EOsrepError) then Exit(OSREP_M6_E_INTERNAL);
    if (E is EOsrepVersionError) or
       (Pos('unsupported version', E.Message) > 0) then
      Exit(OSREP_M6_E_VERSION);
    case EOsrepError(E).Code of
      2: Result := OSREP_M6_E_ARG;
      6: Result := OSREP_M6_E_DST;
      OsrepErrorCancelled: Result := OSREP_M6_E_CANCELLED;
    else
      Result := OSREP_M6_E_DATA;
    end;
  end;

  procedure HeaderFailed(E: Exception);
  begin
    if not m6 then
    begin
      if E is EOsrepVersionError then errMsg := OsrepNewerText
      else errMsg := 'OSREP decode failed: ' + E.Message;
    end
    else if (ErrorCode(E) = OSREP_M6_E_VERSION) and
            IsNewerOsrepStream(magic) then
      errMsg := OsrepNewerText
    else
      errMsg := 'OSREP stream is invalid: ' + Invalid(ErrorCode(E), E.Message);
  end;

begin
  Result := False;
  needReadBack := False;
  errMsg := '';
  if not ParseOsrepFilterParams(filter.Params, P, canon, errMsg) then
  begin
    errMsg := 'invalid OSREP parameters: ' + errMsg;
    Exit;
  end;
  m6 := P.Mode = 6;
  SetLength(magic, 5);
  inS.Position := 0;
  SetLength(magic, inS.Read(magic[1], 5));
  inS.Position := 0;
  v7 := Copy(magic, 1, 4) = 'OSR7';
  if (not m6) and v7 then
  begin
    errMsg := 'OSREP stream is v7 (-m6) but the filter metadata selects ' +
      'mode=m' + IntToStr(P.Mode);
    Exit;
  end;
  { only a v7 stream is refused before anything is written }
  if (not readBack) and (not v7) then
  begin
    needReadBack := True;
    Exit;
  end;
  OsrepHooksInstall(ctx, Progress, User);
  R := nil;
  try
    if Assigned(Progress) then Progress(User, 1, 1, 0, expectedSize);
    try
      R := TArchiveReader.CreateFromStream(inS, False);
      if m6 and (Copy(magic, 1, 4) = 'OSR6') then
      begin
        errMsg := 'OSREP stream is invalid: ' + Invalid(OSREP_M6_E_VERSION,
          'a v6 stream: this unit reads v7 (-m6) only');
        Exit;
      end;
      R.ReadInfo(Info);
      if m6 and (R.Header.Version <> OsrepVersionV7) then
      begin
        errMsg := 'OSREP stream is invalid: ' + Invalid(OSREP_M6_E_VERSION,
          'not a v7 stream');
        Exit;
      end;
    except
      on E: Exception do
      begin
        HeaderFailed(E);
        Exit;
      end;
    end;
    if (not m6) and ((Info.Flags and 1) <> 0) then
    begin
      declared := Info.OutputSize;
      if (declared = expectedSize) and (Info.OriginalSize > expectedSize) then
      begin
        errMsg := 'OSREP stream body is larger than the original size';
        Exit;
      end;
    end
    else
      declared := Info.OriginalSize;
    if declared <> expectedSize then
    begin
      errMsg := 'OSREP original size mismatch (expected ' +
        IntToStr(expectedSize) + ' B, stream declares ' +
        IntToStr(declared) + ' B)';
      Exit;
    end;
    try
      R.MaxOutput := expectedSize;
      R.MemLimit := OsrepWindowBudget;
      R.ReadBack := readBack;
      R.TempDir := workDir;
      R.DecodeToStream(outS);
      if QWord(outS.Position) <> expectedSize then
      begin
        errMsg := 'OSREP decoded size mismatch (expected ' +
          IntToStr(expectedSize) + ' B, got ' + IntToStr(outS.Position) + ' B)';
        Exit;
      end;
      Result := True;
      if (not m6) and Assigned(Progress) then
        Progress(User, 1, 1, expectedSize, expectedSize);
    except
      on E: EOsrepVersionError do
        errMsg := OsrepNewerText;
      on E: Exception do
      begin
        if (not readBack) and (E is EOsrepError) and
           (EOsrepError(E).Code = 3) and (outS.Position = 0) then
          needReadBack := True;
        if m6 then
          errMsg := 'OSREP decode failed: ' + Invalid(ErrorCode(E), E.Message)
        else
          errMsg := 'OSREP decode failed: ' + E.Message;
      end;
    end;
  finally
    R.Free;
    OsrepClearHooks;
  end;
end;

function MakeOsrepFilter(const spec: string; hasSpec: Boolean;
  out filter: TFilterInfo; out errMsg: string): Boolean;
var
  P: TOsrepParams;
  canon: string;
begin
  Result := False;
  errMsg := '';
  filter.Kind := FILTER_OSREP;
  filter.Params := '';
  filter.Version := '';
  if hasSpec then
    Result := ParseOsrepFilterParams(spec, P, canon, errMsg)
  else
  begin
    DefaultOsrepFilterParams(P, 6);
    canon := FormatOsrepFilterParams(P);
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
  srepPath: string; OsrepThreads: LongInt; Progress: TFilterProgressProc;
  User: Pointer; out output: string; out errMsg: string): Boolean;
var
  P: TOsrepParams;
  M6: TOsrepM6Params;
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
        if not ParseOsrepFilterParams(filter.Params, P, canon, errMsg) then
        begin
          errMsg := 'invalid OSREP parameters: ' + errMsg;
          Exit;
        end;
        if OsrepThreads < 0 then OsrepThreads := 0;
        if OsrepThreads > 64 then OsrepThreads := 64;
        OsrepHooksInstall(ctx, Progress, User);
        try
          if P.Mode = 6 then
          begin
            M6 := ToOsrepM6Params(P, OsrepThreads);
            if Assigned(Progress) then Progress(User, 1, 3, 0, inLen);
            Result := OsrepEncodeBytes(input, M6, output, errMsg);
          end
          else
          begin
            { the stored params keep "threads=0"; only this run changes }
            if P.Threads = 0 then P.Threads := OsrepThreads;
            if Assigned(Progress) then Progress(User, 1, 1, 0, inLen);
            Result := OsrepEncodeV6Bytes(input, P, output, errMsg);
            if Result and Assigned(Progress) then
              Progress(User, 1, 1, inLen, inLen);
          end;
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
            False, 0, Progress, User, output, errMsg);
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
  Result := ApplyFilterForwardEx(filter, input, srepPath, 0, nil, nil, output,
    errMsg);
end;

function ApplyFilterInverseEx(const filter: TFilterInfo; const input: string;
  srepPath: string; expectedSize: QWord; Progress: TFilterProgressProc;
  User: Pointer; out output: string; out errMsg: string): Boolean;
var
  canon, resolved, ver, workDir: string;
  inS: TStream;
  outS: TStringStream;
  needReadBack: Boolean;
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
        if expectedSize > QWord(High(SizeInt)) then
        begin
          errMsg := 'OSREP output is too large for this build';
          Exit;
        end;
        inS := TStringReadStream.CreateFromString(input);
        outS := TStringStream.Create('');
        try
          { a memory stream can be read back like a file }
          Result := OsrepInverseStream(filter, inS, outS, expectedSize, True,
            '', Progress, User, needReadBack, errMsg);
          if Result then output := outS.DataString;
        finally
          inS.Free;
          outS.Free;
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
            True, expectedSize, Progress, User, output, errMsg);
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
  P: TOsrepParams;
  M6: TOsrepM6Params;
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
        if not ParseOsrepFilterParams(filter.Params, P, canon, errMsg) then
        begin
          errMsg := 'invalid OSREP parameters: ' + errMsg;
          Exit;
        end;
        if P.Mode = 6 then
        begin
          if origSize > QWord(High(SizeInt)) -
             QWord(OSREP_M6_BLOCK_MAX) - 4096 then
          begin
            errMsg := 'container entry is too large for the OSREP filter';
            Exit;
          end;
          M6 := ToOsrepM6Params(P, 1);
          cap := OsrepM6Bound(origSize, M6);
          if cap = 0 then cap := 1;
        end
        else
        begin
          if origSize > QWord(High(SizeInt)) then
          begin
            errMsg := 'container entry is too large for the OSREP filter';
            Exit;
          end;
          if not OsrepV6Bound(origSize, P, cap) then
          begin
            errMsg := 'container entry is too large for the OSREP filter';
            Exit;
          end;
          if cap > QWord(High(SizeInt)) then
          begin
            errMsg := 'container entry is too large for the OSREP filter';
            Exit;
          end;
        end;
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
