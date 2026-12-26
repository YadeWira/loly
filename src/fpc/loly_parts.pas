{
  loly_parts -- split-volume helper: part naming/parsing, contiguous part
  discovery and a multi-part seekable/sequential reader.

  Part files are named BASE.001, BASE.002, ... (zero-padded to at least three
  digits; 1000 follows 999, so lexicographic and numeric order agree).  A set
  is contiguous from .001; reading requires every matching part to be a
  regular file (no symlinks), rejects ambiguous numeric suffixes such as
  .0002 alongside .002, and reports the first missing part in a gap.
}
unit loly_parts;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, ctypes, loly_defs, loly_util, loly_sys;

type
  TPartPathArray = array of string;
  TPartSizeArray = array of QWord;

  TPartSuffixInfo = record
    IsNumeric: Boolean;
    Canonical: Boolean;
    Suffix: string;
    Value: QWord;
    BasePath: string;
  end;

  TPartCandidate = record
    Path: string;
    Suffix: string;
    Value: QWord;
    Canonical: Boolean;
    IsRegular: Boolean;
    IsSymlink: Boolean;
    IsDirectory: Boolean;
  end;
  TPartCandidates = array of TPartCandidate;

  TPartReader = class
  private
    FPaths: TPartPathArray;
    FSizes: TPartSizeArray;
    FPrefix: array of QWord;
    FCount: Integer;
    FTotal: QWord;
    FBasePath: string;
    FIsSplit: Boolean;
    FOpenFd: cint;
    FOpenIdx: Integer;
    FSeqFd: cint;
    FSeqOpenIdx: Integer;
    FSeqIdx: Integer;
    FSeqPos: QWord;
    procedure CloseOpenPart;
    procedure CloseSeqPart;
    function EnsureOpenPart(idx: Integer; out errMsg: string): Boolean;
    function FindPart(offset: QWord): Integer;
  public
    constructor Create;
    destructor Destroy; override;
    function InitExplicit(const basePath: string; const paths: TPartPathArray;
      const sizes: TPartSizeArray): Boolean;
    function ReadAt(offset, len: QWord; out data: string;
      out errMsg: string): Boolean;
    function ReadSeq(dst: PByte; cap: csize_t; out got: csize_t;
      out errMsg: string): Boolean;
    function PathOf(index: Integer): string;
    function PartSize(index: Integer): QWord;
    property Count: Integer read FCount;
    property TotalSize: QWord read FTotal;
    property BasePath: string read FBasePath;
    property IsSplit: Boolean read FIsSplit;
  end;

function FormatPartSuffix(index: QWord): string;
function SplitPartPath(const basePath: string; index: QWord): string;
function ParsePartSuffixPath(const path: string; out info: TPartSuffixInfo): Boolean;
function ScanPartCandidates(const basePath: string; out cands: TPartCandidates;
  out errMsg: string): Boolean;
function SplitPartCount(total, splitSize: QWord; out count: Integer;
  out errMsg: string): Boolean;

{ If path ends in a numeric part suffix it is handled as a split input:
  .001 is the entry point (discovered and validated across the directory),
  .002+ is rejected pointing at .001, noncanonical numeric suffixes are
  rejected.  A non-numeric path returns True with isSplit=False. }
function OpenInputParts(const path: string; out reader: TPartReader;
  out totalSize: QWord; out isSplit: Boolean; out errMsg: string): Boolean;

{ Reader over an explicit list of existing regular files (used to verify
  staged split output before publication). }
function NewExplicitPartReader(const basePath: string;
  const paths: TPartPathArray; const sizes: TPartSizeArray): TPartReader;

{ cdecl callback for the C codec streaming input API (src/c/loly_dec.h). }
function PartStreamReadCb(user_data: Pointer; data: PByte;
  len: csize_t): Int64; cdecl;

implementation

function ParseCanonicalSuffix(const suffix: string; out value: QWord): Boolean;
var
  i: Integer;
begin
  Result := False;
  value := 0;
  if suffix = '' then Exit;
  for i := 1 to Length(suffix) do
    if not (suffix[i] in ['0'..'9']) then Exit;
  if not TryStrToQWord(suffix, value) then Exit;
  if value = 0 then Exit;
  if Length(suffix) < 3 then Exit;
  if (Length(suffix) > 3) and (suffix[1] = '0') then Exit;
  Result := True;
end;

function FormatPartSuffix(index: QWord): string;
var
  s: string;
begin
  if index < 1000 then
  begin
    s := IntToStr(index);
    while Length(s) < 3 do
      s := '0' + s;
    Result := s;
  end
  else
    Result := IntToStr(index);
end;

function SplitPartPath(const basePath: string; index: QWord): string;
begin
  Result := basePath + '.' + FormatPartSuffix(index);
end;

function ParsePartSuffixPath(const path: string; out info: TPartSuffixInfo): Boolean;
var
  bn, suffix: string;
  i, dot: Integer;
  allDigits: Boolean;
begin
  FillChar(info, SizeOf(info), 0);
  info.IsNumeric := False;
  info.Canonical := False;
  info.Suffix := '';
  info.Value := 0;
  info.BasePath := '';
  Result := False;
  if (path = '') or (Pos(#0, path) > 0) then Exit;
  if EndsWithSeparator(path) then Exit;
  bn := BaseNameOf(path);
  if bn = '' then Exit;
  dot := 0;
  for i := Length(bn) downto 1 do
    if bn[i] = '.' then
    begin
      dot := i;
      Break;
    end;
  if (dot <= 1) or (dot >= Length(bn)) then Exit;
  suffix := Copy(bn, dot + 1, MaxInt);
  allDigits := suffix <> '';
  for i := 1 to Length(suffix) do
    if not (suffix[i] in ['0'..'9']) then
    begin
      allDigits := False;
      Break;
    end;
  if not allDigits then Exit;
  info.IsNumeric := True;
  info.Suffix := suffix;
  info.BasePath := Copy(path, 1, Length(path) - Length(suffix) - 1);
  info.Canonical := ParseCanonicalSuffix(suffix, info.Value);
  Result := True;
end;

function ScanPartCandidates(const basePath: string; out cands: TPartCandidates;
  out errMsg: string): Boolean;
var
  dir, baseName, prefix, listErr, name, rest: string;
  entries: TDirEntries;
  i, k: Integer;
  e: TPartCandidate;
  allDigits: Boolean;
  cand: TPartCandidate;
begin
  Result := False;
  errMsg := '';
  cands := nil;
  baseName := BaseNameOf(basePath);
  if baseName = '' then
  begin
    errMsg := 'empty split base name';
    Exit;
  end;
  dir := ExtractFileDir(basePath);
  if dir = '' then dir := '.';
  if not ListDirectory(dir, entries, listErr) then
  begin
    errMsg := listErr;
    Exit;
  end;
  prefix := baseName + '.';
  for i := 0 to Length(entries) - 1 do
  begin
    name := entries[i].Name;
    if (Length(name) <= Length(prefix)) or
       (Copy(name, 1, Length(prefix)) <> prefix) then
      Continue;
    rest := Copy(name, Length(prefix) + 1, MaxInt);
    allDigits := rest <> '';
    for k := 1 to Length(rest) do
      if not (rest[k] in ['0'..'9']) then
      begin
        allDigits := False;
        Break;
      end;
    if not allDigits then Continue;
    cand.Path := JoinPath(dir, name);
    cand.Suffix := rest;
    cand.Value := 0;
    cand.Canonical := ParseCanonicalSuffix(rest, cand.Value);
    cand.IsRegular := entries[i].IsRegular;
    cand.IsSymlink := entries[i].IsSymlink;
    cand.IsDirectory := entries[i].IsDir;
    SetLength(cands, Length(cands) + 1);
    e := cand;
    cands[Length(cands) - 1] := e;
  end;
  { Deterministic order: canonical parts by numeric value, then other numeric
    names lexicographically. }
  for i := 1 to Length(cands) - 1 do
  begin
    e := cands[i];
    k := i - 1;
    while k >= 0 do
    begin
      if cands[k].Canonical <> e.Canonical then
      begin
        if cands[k].Canonical then Break;
      end
      else if e.Canonical then
      begin
        if cands[k].Value <= e.Value then Break;
      end
      else if CompareStr(cands[k].Suffix, e.Suffix) <= 0 then
        Break;
      cands[k + 1] := cands[k];
      Dec(k);
    end;
    cands[k + 1] := e;
  end;
  Result := True;
end;

function SplitPartCount(total, splitSize: QWord; out count: Integer;
  out errMsg: string): Boolean;
var
  n: QWord;
begin
  Result := False;
  errMsg := '';
  count := 0;
  if splitSize = 0 then
  begin
    errMsg := 'invalid split size';
    Exit;
  end;
  if total = 0 then
    n := 1
  else
    n := ((total - 1) div splitSize) + 1;
  if n > QWord(SPLIT_MAX_PARTS) then
  begin
    errMsg := 'split output would need ' + IntToStr(n) +
      ' parts (maximum is ' + IntToStr(SPLIT_MAX_PARTS) + ')';
    Exit;
  end;
  count := Integer(n);
  Result := True;
end;

constructor TPartReader.Create;
begin
  inherited Create;
  FCount := 0;
  FTotal := 0;
  FBasePath := '';
  FIsSplit := False;
  FOpenFd := -1;
  FOpenIdx := -1;
  FSeqFd := -1;
  FSeqOpenIdx := -1;
  FSeqIdx := 0;
  FSeqPos := 0;
end;

destructor TPartReader.Destroy;
begin
  CloseOpenPart;
  CloseSeqPart;
  inherited Destroy;
end;

procedure TPartReader.CloseOpenPart;
begin
  if FOpenFd >= 0 then
  begin
    CloseFd(FOpenFd);
    FOpenFd := -1;
  end;
  FOpenIdx := -1;
end;

procedure TPartReader.CloseSeqPart;
begin
  if FSeqFd >= 0 then
  begin
    CloseFd(FSeqFd);
    FSeqFd := -1;
  end;
  FSeqOpenIdx := -1;
end;

function TPartReader.InitExplicit(const basePath: string;
  const paths: TPartPathArray; const sizes: TPartSizeArray): Boolean;
var
  i: Integer;
  total, sz: QWord;
begin
  Result := False;
  FCount := 0;
  FTotal := 0;
  CloseOpenPart;
  CloseSeqPart;
  FSeqIdx := 0;
  FSeqPos := 0;
  if (Length(paths) = 0) or (Length(paths) <> Length(sizes)) then Exit;
  if Length(paths) > SPLIT_MAX_PARTS then Exit;
  SetLength(FPaths, Length(paths));
  SetLength(FSizes, Length(sizes));
  SetLength(FPrefix, Length(paths) + 1);
  total := 0;
  FPrefix[0] := 0;
  for i := 0 to Length(paths) - 1 do
  begin
    sz := sizes[i];
    if sz > High(QWord) - total then Exit;
    total := total + sz;
    FPaths[i] := paths[i];
    FSizes[i] := sz;
    FPrefix[i + 1] := total;
  end;
  FCount := Length(paths);
  FTotal := total;
  FBasePath := basePath;
  FIsSplit := True;
  Result := True;
end;

function TPartReader.PathOf(index: Integer): string;
begin
  if (index >= 0) and (index < FCount) then
    Result := FPaths[index]
  else
    Result := '';
end;

function TPartReader.PartSize(index: Integer): QWord;
begin
  if (index >= 0) and (index < FCount) then
    Result := FSizes[index]
  else
    Result := 0;
end;

function TPartReader.FindPart(offset: QWord): Integer;
var
  lo, hi, mid: Integer;
begin
  Result := -1;
  lo := 0;
  hi := FCount - 1;
  while lo <= hi do
  begin
    mid := lo + (hi - lo) div 2;
    if offset < FPrefix[mid + 1] then
    begin
      if offset >= FPrefix[mid] then
      begin
        Result := mid;
        Exit;
      end;
      hi := mid - 1;
    end
    else
      lo := mid + 1;
  end;
end;

function TPartReader.EnsureOpenPart(idx: Integer; out errMsg: string): Boolean;
var
  fd: cint;
  sz: QWord;
begin
  Result := False;
  errMsg := '';
  if (idx < 0) or (idx >= FCount) then
  begin
    errMsg := 'split part index out of range';
    Exit;
  end;
  if (FOpenIdx = idx) and (FOpenFd >= 0) then
  begin
    Result := True;
    Exit;
  end;
  CloseOpenPart;
  if not OpenInputFile(FPaths[idx], fd, sz, errMsg) then
  begin
    errMsg := 'cannot open split part "' + FPaths[idx] + '": ' + errMsg;
    Exit;
  end;
  if sz <> FSizes[idx] then
  begin
    CloseFd(fd);
    errMsg := 'split part changed size while reading: ' + FPaths[idx];
    Exit;
  end;
  FOpenFd := fd;
  FOpenIdx := idx;
  Result := True;
end;

function TPartReader.ReadAt(offset, len: QWord; out data: string;
  out errMsg: string): Boolean;
var
  buf: array[0..8191] of Byte;
  pos, done, avail, chunk: QWord;
  idx: Integer;
  got: csize_t;
  inPart: QWord;
  soft: SizeInt;
begin
  Result := False;
  errMsg := '';
  data := '';
  if len > QWord(High(SizeInt)) then
  begin
    errMsg := 'container data is too large for this build';
    Exit;
  end;
  if len = 0 then
  begin
    if offset > FTotal then
    begin
      errMsg := 'unexpected end of file (truncated container)';
      Exit;
    end;
    Result := True;
    Exit;
  end;
  if (offset > FTotal) or (len > FTotal - offset) then
  begin
    errMsg := 'unexpected end of file (truncated container)';
    Exit;
  end;
  SetLength(data, SizeInt(len));
  pos := offset;
  done := 0;
  while done < len do
  begin
    idx := FindPart(pos);
    if idx < 0 then
    begin
      data := '';
      errMsg := 'unexpected end of file (truncated container)';
      Exit;
    end;
    if not EnsureOpenPart(idx, errMsg) then
    begin
      data := '';
      Exit;
    end;
    inPart := pos - FPrefix[idx];
    if not SeekFd(FOpenFd, inPart, errMsg) then
    begin
      data := '';
      Exit;
    end;
    avail := FPrefix[idx + 1] - pos;
    chunk := len - done;
    if chunk > avail then chunk := avail;
    if chunk > QWord(SizeOf(buf)) then chunk := QWord(SizeOf(buf));
    if not ReadFd(FOpenFd, buf[0], csize_t(chunk), got, errMsg) then
    begin
      data := '';
      Exit;
    end;
    if got = 0 then
    begin
      data := '';
      errMsg := 'unexpected end of file (truncated container)';
      Exit;
    end;
    soft := SizeInt(done) + 1;
    Move(buf[0], data[soft], SizeInt(got));
    Inc(done, QWord(got));
    Inc(pos, QWord(got));
  end;
  Result := True;
end;

function TPartReader.ReadSeq(dst: PByte; cap: csize_t; out got: csize_t;
  out errMsg: string): Boolean;
var
  buf: array[0..65535] of Byte;
  want, n: csize_t;
  inPart, avail: QWord;
  sz: QWord;
  fd: cint;
begin
  Result := False;
  errMsg := '';
  got := 0;
  if cap = 0 then
  begin
    Result := True;
    Exit;
  end;
  while got < cap do
  begin
    if FSeqPos >= FTotal then Break;
    while (FSeqIdx < FCount) and (FSeqPos >= FPrefix[FSeqIdx + 1]) do
      Inc(FSeqIdx);
    if FSeqIdx >= FCount then Break;
    if (FSeqFd < 0) or (FSeqOpenIdx <> FSeqIdx) then
    begin
      CloseSeqPart;
      if not OpenInputFile(FPaths[FSeqIdx], fd, sz, errMsg) then
      begin
        errMsg := 'cannot open split part "' + FPaths[FSeqIdx] + '": ' + errMsg;
        Exit;
      end;
      if sz <> FSizes[FSeqIdx] then
      begin
        CloseFd(fd);
        errMsg := 'split part changed size while reading: ' + FPaths[FSeqIdx];
        Exit;
      end;
      FSeqFd := fd;
      FSeqOpenIdx := FSeqIdx;
    end;
    inPart := FSeqPos - FPrefix[FSeqIdx];
    if not SeekFd(FSeqFd, inPart, errMsg) then Exit;
    avail := FPrefix[FSeqIdx + 1] - FSeqPos;
    want := cap - got;
    if QWord(want) > avail then want := csize_t(avail);
    if want > csize_t(SizeOf(buf)) then want := csize_t(SizeOf(buf));
    if not ReadFd(FSeqFd, buf[0], want, n, errMsg) then Exit;
    if n = 0 then
    begin
      errMsg := 'split part changed while reading: ' + FPaths[FSeqIdx];
      Exit;
    end;
    Move(buf[0], dst[got], SizeInt(n));
    Inc(got, n);
    Inc(FSeqPos, QWord(n));
  end;
  Result := True;
end;

function OpenInputParts(const path: string; out reader: TPartReader;
  out totalSize: QWord; out isSplit: Boolean; out errMsg: string): Boolean;
var
  info: TPartSuffixInfo;
  cands: TPartCandidates;
  paths: TPartPathArray;
  sizes: TPartSizeArray;
  i, idx, maxVal: Integer;
  maxValQ: QWord;
  fd: cint;
  err2: string;
  r: TPartReader;
begin
  Result := False;
  reader := nil;
  totalSize := 0;
  isSplit := False;
  errMsg := '';
  if not ParsePartSuffixPath(path, info) then
  begin
    Result := True;
    Exit;
  end;
  if not info.Canonical then
  begin
    errMsg := 'invalid or ambiguous split part name "' + BaseNameOf(path) + '"';
    Exit;
  end;
  if info.Value > 1 then
  begin
    errMsg := 'part ' + IntToStr(info.Value) +
      ' of a split set; give the first part "' + info.BasePath + '.001" instead';
    Exit;
  end;
  isSplit := True;
  if EntryIsSymlinkNoFollow(path) then
  begin
    errMsg := 'split part is not a regular file: ' + path;
    Exit;
  end;
  if not EntryExists(path) then
  begin
    errMsg := 'file not found';
    Exit;
  end;
  if not EntryIsRegularNoFollow(path) then
  begin
    errMsg := 'split part is not a regular file: ' + path;
    Exit;
  end;
  if not ScanPartCandidates(info.BasePath, cands, err2) then
  begin
    errMsg := err2;
    Exit;
  end;
  maxValQ := 0;
  for i := 0 to Length(cands) - 1 do
  begin
    if not cands[i].Canonical then
    begin
      errMsg := 'ambiguous or invalid split part name: ' + cands[i].Path;
      Exit;
    end;
    if not cands[i].IsRegular then
    begin
      errMsg := 'split part is not a regular file: ' + cands[i].Path;
      Exit;
    end;
    if cands[i].Value > QWord(SPLIT_MAX_PARTS) then
    begin
      errMsg := 'split part number is too large: ' + cands[i].Path;
      Exit;
    end;
    if cands[i].Value > maxValQ then maxValQ := cands[i].Value;
  end;
  if maxValQ = 0 then
  begin
    errMsg := 'missing split part "' + info.BasePath + '.001"';
    Exit;
  end;
  maxVal := Integer(maxValQ);
  SetLength(paths, maxVal);
  SetLength(sizes, maxVal);
  for i := 0 to maxVal - 1 do
    paths[i] := '';
  for i := 0 to Length(cands) - 1 do
  begin
    idx := Integer(cands[i].Value) - 1;
    if (idx < 0) or (idx >= maxVal) then
    begin
      errMsg := 'split part number is out of range: ' + cands[i].Path;
      Exit;
    end;
    paths[idx] := cands[i].Path;
  end;
  for i := 0 to maxVal - 1 do
    if paths[i] = '' then
    begin
      errMsg := 'missing split part "' + SplitPartPath(info.BasePath, QWord(i + 1)) +
        '" (split set is not contiguous)';
      Exit;
    end;
  for i := 0 to maxVal - 1 do
  begin
    if not OpenInputFile(paths[i], fd, sizes[i], err2) then
    begin
      errMsg := 'cannot open split part "' + paths[i] + '": ' + err2;
      Exit;
    end;
    CloseFd(fd);
  end;
  r := TPartReader.Create;
  if not r.InitExplicit(info.BasePath, paths, sizes) then
  begin
    r.Free;
    errMsg := 'split set is too large or has too many parts';
    Exit;
  end;
  reader := r;
  totalSize := r.TotalSize;
  Result := True;
end;

function NewExplicitPartReader(const basePath: string;
  const paths: TPartPathArray; const sizes: TPartSizeArray): TPartReader;
var
  r: TPartReader;
begin
  r := TPartReader.Create;
  if not r.InitExplicit(basePath, paths, sizes) then
  begin
    r.Free;
    Result := nil;
    Exit;
  end;
  Result := r;
end;

function PartStreamReadCb(user_data: Pointer; data: PByte;
  len: csize_t): Int64; cdecl;
var
  ps: TPartReader;
  got: csize_t;
  errMsg: string;
begin
  Result := 0;
  if (user_data = nil) or (len = 0) then Exit;
  ps := TPartReader(user_data);
  try
    if not ps.ReadSeq(data, len, got, errMsg) then
    begin
      Result := -1;
      Exit;
    end;
    Result := Int64(got);
  except
    { C frames above: the exception stops here }
    Result := -1;
  end;
end;

end.
