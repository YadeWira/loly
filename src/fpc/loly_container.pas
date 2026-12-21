{
  loly_container -- loly multi-file container format (.llyc), version 2.

  Layout (all integers little-endian; see docs/CONTAINER.md):

    header (32 bytes at offset 0)
      magic[8] = "LOLYCTN" + 0x1A
      u32 version = 2, u32 flags = 0
      u64 header_size = 32, u64 reserved = 0
    payload: one independent lolz v22c4b stream per regular file entry,
      stored sequentially in manifest order (offset >= 32, < manifest_offset);
      the stream holds the filter output (or the original bytes for none)
    manifest (manifest_offset, manifest_size bytes)
      80-byte header (version, entry count, encoder options, filter metadata)
      filter params/version bytes, then entries: fixed 84-byte header + UTF-8
      relative name bytes + per-entry filter params/version bytes
    trailer (80 bytes at EOF)
      end magic "LLYCEOF2"
      u64 manifest_offset, manifest_size, total_size, entry_count
      u8 manifest_sha256[32], u64 reserved = 0

  Version 1 containers (64-byte manifest header, 72-byte entries, end magic
  "LLYCEOF1", no filter metadata) remain readable/extractable.

  This unit owns the binary layout, bounds checks and safe path validation;
  command orchestration lives in loly_commands.pas.
}
unit loly_container;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, ctypes, loly_defs, loly_util, loly_sys, loly_sha256,
  loly_parts;

const
  CONTAINER_MAGIC: array[0..7] of Char =
    ('L', 'O', 'L', 'Y', 'C', 'T', 'N', #$1A);
  CONTAINER_END_MAGIC_V1: array[0..7] of Char =
    ('L', 'L', 'Y', 'C', 'E', 'O', 'F', '1');
  CONTAINER_END_MAGIC_V2: array[0..7] of Char =
    ('L', 'L', 'Y', 'C', 'E', 'O', 'F', '2');
  CONTAINER_EXT = '.llyc';
  CONTAINER_VERSION = 2;
  CONTAINER_VERSION_V1 = 1;
  CONTAINER_HEADER_SIZE = 32;
  CONTAINER_TRAILER_SIZE = 80;
  CONTAINER_MANIFEST_HEADER_SIZE_V1 = 64;
  CONTAINER_MANIFEST_HEADER_SIZE_V2 = 80;
  CONTAINER_ENTRY_FIXED_SIZE_V1 = 72;
  CONTAINER_ENTRY_FIXED_SIZE_V2 = 84;
  CONTAINER_MAX_MANIFEST_SIZE = QWord(64) * 1024 * 1024;
  CONTAINER_MAX_ENTRIES = 1000000;
  CONTAINER_MAX_NAME_LEN = 4096;
  CONTAINER_MAX_COMPONENT_LEN = 255;
  CONTAINER_MAX_PATH_COMPONENTS = 256;

  CONTAINER_KIND_FILE = 0;
  CONTAINER_KIND_DIR = 1;
  CONTAINER_METHOD_NONE = 0;
  CONTAINER_METHOD_LOLZ = 1;

type
  TContainerEntry = record
    Kind: LongWord;
    Name: string;
    Size: QWord;
    StoredOffset: QWord;
    StoredSize: QWord;
    Method: LongWord;
    Flags: LongWord;
    Sha256: TSha256Digest;
    FilterKind: LongWord;
    FilterParams: string;
    FilterVersion: string;
  end;
  TContainerEntries = array of TContainerEntry;

  TContainerOptions = record
    Level: Integer;
    Threads: LongWord;
    LMode: Integer;
    ParserPaths: Integer;
    DictSize: QWord;
    BlockSize: QWord;
    LDMF: Integer;
    Detect: Integer;
    OH: Integer;
    OS_: Integer;
  end;

  TContainer = record
    Version: LongWord;
    Flags: LongWord;
    FileSize: QWord;
    ManifestOffset: QWord;
    ManifestSize: QWord;
    ManifestSha: TSha256Digest;
    EntryCount: LongWord;
    Entries: TContainerEntries;
    Opt: TContainerOptions;
    FilterKind: LongWord;
    FilterParams: string;
    FilterVersion: string;
  end;

  { Seekable container input: either a single descriptor or a virtual
    contiguous multi-part reader (split volumes). }
  TContainerSource = record
    Parts: TPartReader;  { non-nil for split parts; Fd unused then }
    Fd: cint;
    Size: QWord;
  end;

function IsContainerMagic(const header: string): Boolean;
function ValidateContainerPath(const name: string; out errMsg: string): Boolean;
{ Container entry-selection globs (--include/--exclude): case-sensitive,
  full normalized relative paths with '/' separators.  '*' matches any
  sequence of characters including '/', '?' matches one UTF-8 character,
  every other byte is literal.  ValidateGlobPattern rejects an empty pattern
  or one containing NUL. }
function ValidateGlobPattern(const pattern: string; out errMsg: string): Boolean;
function GlobMatch(const pattern, path: string): Boolean;
function ReadExactAtFd(fd: cint; offset, len: QWord; out data: string;
  out errMsg: string): Boolean;
function ReadExactAtParts(reader: TPartReader; offset, len: QWord;
  out data: string; out errMsg: string): Boolean;
function ContainerSourceFromFd(fd: cint; fileSize: QWord): TContainerSource;
function ContainerSourceFromParts(reader: TPartReader): TContainerSource;
function SourceReadExactAt(const src: TContainerSource; offset, len: QWord;
  out data: string; out errMsg: string): Boolean;
function ReadContainerAtSource(const src: TContainerSource;
  out cont: TContainer; out errMsg: string): Boolean;
function ReadContainerAtFd(fd: cint; fileSize: QWord; out cont: TContainer;
  out errMsg: string): Boolean;
function ReadContainerStreamSource(const src: TContainerSource;
  const e: TContainerEntry; out data: string; out errMsg: string): Boolean;
function ReadContainerStream(fd: cint; const e: TContainerEntry;
  out data: string; out errMsg: string): Boolean;
function BuildContainerHeader(out data: string): Boolean;
function SerializeManifest(const entries: TContainerEntries;
  const opt: TContainerOptions; const filter: TFilterInfo;
  out data: string; out errMsg: string): Boolean;
function BuildContainerTrailer(manifestOffset, manifestSize, totalSize,
  entryCount: QWord; const manifestSha: TSha256Digest;
  out data: string): Boolean;
function U32ToInt(v: LongWord): Integer;
function IntToU32(v: Integer): LongWord;

implementation

type
  TIntArray = array of Integer;

function Add32(a, b: LongWord): LongWord; inline;
begin
  Result := LongWord((QWord(a) + QWord(b)) and $FFFFFFFF);
end;

function U32ToInt(v: LongWord): Integer; inline;
begin
  if v <= $7FFFFFFF then
    Result := Integer(v)
  else
    Result := Integer(Int64(v) - Int64($100000000));
end;

function IntToU32(v: Integer): LongWord; inline;
begin
  Result := LongWord(QWord(PtrInt(v)) and $FFFFFFFF);
end;

function IsContainerMagic(const header: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  if Length(header) < 8 then Exit;
  for i := 0 to 7 do
    if header[i + 1] <> CONTAINER_MAGIC[i] then Exit;
  Result := True;
end;

function ValidateContainerPath(const name: string; out errMsg: string): Boolean;
var
  i, start, compLen, c, compCount: Integer;
  ch: Char;
  comp: string;
begin
  Result := False;
  errMsg := '';
  if name = '' then
  begin
    errMsg := 'empty entry name';
    Exit;
  end;
  if Length(name) > CONTAINER_MAX_NAME_LEN then
  begin
    errMsg := 'entry name is too long';
    Exit;
  end;
  for i := 1 to Length(name) do
  begin
    ch := name[i];
    c := Ord(ch);
    if c = 0 then
    begin
      errMsg := 'entry name contains NUL';
      Exit;
    end;
    if (c < 32) or (c = 127) then
    begin
      errMsg := 'entry name contains a control character';
      Exit;
    end;
    if ch = '\' then
    begin
      errMsg := 'entry name contains a backslash';
      Exit;
    end;
    if ch = ':' then
    begin
      errMsg := 'entry name contains a colon';
      Exit;
    end;
  end;
  if name[1] = '/' then
  begin
    errMsg := 'entry name is absolute';
    Exit;
  end;
  start := 1;
  compCount := 0;
  for i := 1 to Length(name) + 1 do
  begin
    if (i > Length(name)) or (name[i] = '/') then
    begin
      Inc(compCount);
      if compCount > CONTAINER_MAX_PATH_COMPONENTS then
      begin
        errMsg := 'entry path has too many components';
        Exit;
      end;
      compLen := i - start;
      if compLen = 0 then
      begin
        errMsg := 'entry name has an empty path component';
        Exit;
      end;
      comp := Copy(name, start, compLen);
      if (comp = '.') or (comp = '..') then
      begin
        errMsg := 'entry name contains a path traversal component';
        Exit;
      end;
      if compLen > CONTAINER_MAX_COMPONENT_LEN then
      begin
        errMsg := 'entry path component is too long';
        Exit;
      end;
      if comp[compLen] in [' ', '.'] then
      begin
        errMsg := 'entry path component ends with a space or dot';
        Exit;
      end;
      start := i + 1;
    end;
  end;
  Result := True;
end;

function ValidateGlobPattern(const pattern: string; out errMsg: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  errMsg := '';
  if pattern = '' then
  begin
    errMsg := 'empty glob pattern';
    Exit;
  end;
  for i := 1 to Length(pattern) do
    if pattern[i] = #0 then
    begin
      errMsg := 'glob pattern contains NUL';
      Exit;
    end;
  Result := True;
end;

function Utf8NextPos(const s: string; pos: SizeInt): SizeInt;
var
  b: Byte;
  n: SizeInt;
begin
  if (pos < 1) or (pos > Length(s)) then Exit(Length(s) + 1);
  b := Ord(s[pos]);
  if b < $80 then
    n := 1
  else if (b and $E0) = $C0 then
    n := 2
  else if (b and $F0) = $E0 then
    n := 3
  else if (b and $F8) = $F0 then
    n := 4
  else
    n := 1;
  Result := pos + n;
  if Result > Length(s) + 1 then Result := Length(s) + 1;
end;

function GlobMatch(const pattern, path: string): Boolean;
var
  pi, si, starP, starS: SizeInt;
begin
  pi := 1;
  si := 1;
  starP := 0;
  starS := 0;
  while si <= Length(path) do
  begin
    if (pi <= Length(pattern)) and (pattern[pi] = '?') then
    begin
      Inc(pi);
      si := Utf8NextPos(path, si);
    end
    else if (pi <= Length(pattern)) and (pattern[pi] <> '*') and
            (pattern[pi] = path[si]) then
    begin
      Inc(pi);
      Inc(si);
    end
    else if (pi <= Length(pattern)) and (pattern[pi] = '*') then
    begin
      starP := pi;
      Inc(pi);
      starS := si;
    end
    else if starP <> 0 then
    begin
      pi := starP + 1;
      starS := Utf8NextPos(path, starS);
      si := starS;
    end
    else
      Exit(False);
  end;
  while (pi <= Length(pattern)) and (pattern[pi] = '*') do Inc(pi);
  Result := pi > Length(pattern);
end;

function ReadExactAtFd(fd: cint; offset, len: QWord; out data: string;
  out errMsg: string): Boolean;
var
  buf: array[0..8191] of Byte;
  got: csize_t;
  total, chunk: QWord;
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
  if not SeekFd(fd, offset, errMsg) then Exit;
  SetLength(data, SizeInt(len));
  total := 0;
  while total < len do
  begin
    chunk := len - total;
    if chunk > QWord(SizeOf(buf)) then chunk := QWord(SizeOf(buf));
    if not ReadFd(fd, buf[0], csize_t(chunk), got, errMsg) then Exit;
    if got = 0 then
    begin
      errMsg := 'unexpected end of file (truncated container)';
      Exit;
    end;
    soft := SizeInt(total) + 1;
    Move(buf[0], data[soft], SizeInt(got));
    Inc(total, QWord(got));
  end;
  Result := True;
end;

function ReadExactAtParts(reader: TPartReader; offset, len: QWord;
  out data: string; out errMsg: string): Boolean;
begin
  Result := False;
  errMsg := '';
  data := '';
  if reader = nil then
  begin
    errMsg := 'split input reader is missing';
    Exit;
  end;
  if len > QWord(High(SizeInt)) then
  begin
    errMsg := 'container data is too large for this build';
    Exit;
  end;
  if not reader.ReadAt(offset, len, data, errMsg) then
  begin
    if errMsg = '' then
      errMsg := 'unexpected end of file (truncated container)';
    data := '';
    Exit;
  end;
  Result := True;
end;

function ContainerSourceFromFd(fd: cint; fileSize: QWord): TContainerSource;
begin
  Result.Parts := nil;
  Result.Fd := fd;
  Result.Size := fileSize;
end;

function ContainerSourceFromParts(reader: TPartReader): TContainerSource;
begin
  Result.Parts := reader;
  Result.Fd := -1;
  if reader <> nil then
    Result.Size := reader.TotalSize
  else
    Result.Size := 0;
end;

function SourceReadExactAt(const src: TContainerSource; offset, len: QWord;
  out data: string; out errMsg: string): Boolean;
begin
  if src.Parts <> nil then
    Result := ReadExactAtParts(src.Parts, offset, len, data, errMsg)
  else
    Result := ReadExactAtFd(src.Fd, offset, len, data, errMsg);
end;

function TakeU32(const data: string; var pos: SizeInt; out v: LongWord): Boolean;
begin
  Result := False;
  v := 0;
  if (pos < 0) or (pos + 4 > Length(data)) then Exit;
  v := LongWord(Ord(data[pos + 1])) or
       (LongWord(Ord(data[pos + 2])) shl 8) or
       (LongWord(Ord(data[pos + 3])) shl 16) or
       (LongWord(Ord(data[pos + 4])) shl 24);
  Inc(pos, 4);
  Result := True;
end;

function TakeU64(const data: string; var pos: SizeInt; out v: QWord): Boolean;
var
  lo, hi: LongWord;
  p2: SizeInt;
begin
  Result := False;
  v := 0;
  p2 := pos;
  if (pos < 0) or (pos + 8 > Length(data)) then Exit;
  if not TakeU32(data, pos, lo) then Exit;
  if not TakeU32(data, pos, hi) then Exit;
  v := QWord(lo) or (QWord(hi) shl 32);
  Result := True;
  if not Result then pos := p2;
end;

procedure PutU32(var data: string; var pos: SizeInt; v: LongWord);
begin
  data[pos + 1] := AnsiChar(v and $FF);
  data[pos + 2] := AnsiChar((v shr 8) and $FF);
  data[pos + 3] := AnsiChar((v shr 16) and $FF);
  data[pos + 4] := AnsiChar((v shr 24) and $FF);
  Inc(pos, 4);
end;

procedure PutU64(var data: string; var pos: SizeInt; v: QWord);
begin
  PutU32(data, pos, LongWord(v and $FFFFFFFF));
  PutU32(data, pos, LongWord((v shr 32) and $FFFFFFFF));
end;

procedure PutBytes(var data: string; var pos: SizeInt; const src: string;
  len: SizeInt);
begin
  if len > 0 then
  begin
    Move(PAnsiChar(src)^, data[pos + 1], len);
    Inc(pos, len);
  end;
end;

procedure PutDigest(var data: string; var pos: SizeInt;
  const digest: TSha256Digest);
begin
  Move(digest[0], data[pos + 1], 32);
  Inc(pos, 32);
end;

function DigestFromString(const s: string; out d: TSha256Digest): Boolean;
begin
  Result := Length(s) >= 32;
  if Result then Move(PAnsiChar(s)^, d[0], 32);
end;

function ValidateManifestPaths(const cont: TContainer; out errMsg: string): Boolean;
var
  sl: TStringList;
  i, idx, p, anc: Integer;
  lname, prefix: string;
  ok: Boolean;
begin
  Result := False;
  errMsg := '';
  sl := TStringList.Create;
  ok := True;
  try
    sl.Sorted := True;
    sl.CaseSensitive := True;
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      lname := LowerCase(cont.Entries[i].Name);
      if sl.Find(lname, idx) then
      begin
        errMsg := 'malformed container: duplicate or case-colliding path "' +
          cont.Entries[i].Name + '"';
        ok := False;
        Break;
      end;
      sl.AddObject(lname, TObject(PtrInt(i)));
    end;
    if ok then
    begin
      for i := 0 to Length(cont.Entries) - 1 do
      begin
        lname := LowerCase(cont.Entries[i].Name);
        p := 1;
        while p <= Length(lname) do
        begin
          if lname[p] = '/' then
          begin
            prefix := Copy(lname, 1, p - 1);
            if (prefix <> '') and sl.Find(prefix, idx) then
            begin
              anc := PtrInt(sl.Objects[idx]);
              if cont.Entries[anc].Kind <> CONTAINER_KIND_DIR then
              begin
                errMsg := 'malformed container: "' +
                  cont.Entries[anc].Name +
                  '" is used as a directory but is a file';
                ok := False;
                Break;
              end;
            end;
          end;
          Inc(p);
        end;
        if not ok then Break;
      end;
    end;
    Result := ok;
  finally
    sl.Free;
  end;
end;

function ValidateEntryListPaths(const entries: TContainerEntries;
  out errMsg: string): Boolean;
var
  sl: TStringList;
  i, idx, p, anc: Integer;
  lname, prefix: string;
  ok: Boolean;
begin
  Result := False;
  errMsg := '';
  sl := TStringList.Create;
  try
    sl.Sorted := True;
    sl.CaseSensitive := True;
    ok := True;
    for i := 0 to Length(entries) - 1 do
    begin
      if not ValidateContainerPath(entries[i].Name, errMsg) then
      begin
        errMsg := 'unsafe path "' + entries[i].Name + '": ' + errMsg;
        ok := False;
        Break;
      end;
      lname := LowerCase(entries[i].Name);
      if sl.Find(lname, idx) then
      begin
        errMsg := 'duplicate or case-colliding path "' + entries[i].Name + '"';
        ok := False;
        Break;
      end;
      sl.AddObject(lname, TObject(PtrInt(i)));
    end;
    if ok then
    begin
      for i := 0 to Length(entries) - 1 do
      begin
        lname := LowerCase(entries[i].Name);
        p := 1;
        while p <= Length(lname) do
        begin
          if lname[p] = '/' then
          begin
            prefix := Copy(lname, 1, p - 1);
            if (prefix <> '') and sl.Find(prefix, idx) then
            begin
              anc := PtrInt(sl.Objects[idx]);
              if entries[anc].Kind <> CONTAINER_KIND_DIR then
              begin
                errMsg := '"' + entries[anc].Name +
                  '" is used as a directory but is a file';
                ok := False;
                Break;
              end;
            end;
          end;
          Inc(p);
        end;
        if not ok then Break;
      end;
    end;
    Result := ok;
  finally
    sl.Free;
  end;
end;

procedure SortOffsets(var idxs: TIntArray; lo, hi: Integer;
  const entries: TContainerEntries);
var
  i, j, pivot, tmp: Integer;
  pv: QWord;
begin
  if lo >= hi then Exit;
  pivot := idxs[(lo + hi) div 2];
  pv := entries[pivot].StoredOffset;
  i := lo;
  j := hi;
  while i <= j do
  begin
    while entries[idxs[i]].StoredOffset < pv do Inc(i);
    while entries[idxs[j]].StoredOffset > pv do Dec(j);
    if i <= j then
    begin
      tmp := idxs[i];
      idxs[i] := idxs[j];
      idxs[j] := tmp;
      Inc(i);
      Dec(j);
    end;
  end;
  if lo < j then SortOffsets(idxs, lo, j, entries);
  if i < hi then SortOffsets(idxs, i, hi, entries);
end;

function ValidFilterMetaString(const s: string; maxLen: Integer;
  allowEmpty: Boolean; out errMsg: string): Boolean;
var
  i, c: Integer;
begin
  Result := False;
  errMsg := '';
  if Length(s) > maxLen then
  begin
    errMsg := 'filter metadata is too long';
    Exit;
  end;
  if (Length(s) = 0) and (not allowEmpty) then
  begin
    errMsg := 'filter metadata is missing';
    Exit;
  end;
  for i := 1 to Length(s) do
  begin
    c := Ord(s[i]);
    if (c = 0) or (c < 32) or (c = 127) then
    begin
      errMsg := 'filter metadata contains a control character';
      Exit;
    end;
  end;
  Result := True;
end;

function ParseManifest(const data: string; containerVersion: LongWord;
  const trailerCount: QWord; var cont: TContainer; out errMsg: string): Boolean;
var
  pos: SizeInt;
  v32: LongWord;
  i, nameLen, offsetCount, headerSize, fixedSize: Integer;
  e: TContainerEntry;
  name, params, ver: string;
  manVersion, entryCount: LongWord;
  filterId, gParamsLen, gVerLen, eFilterId, eParamsLen, eVerLen: LongWord;
  idxs: TIntArray;
  prevEnd, off, sz: QWord;
begin
  Result := False;
  errMsg := '';
  if containerVersion = CONTAINER_VERSION_V1 then
  begin
    headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V1;
    fixedSize := CONTAINER_ENTRY_FIXED_SIZE_V1;
    manVersion := 1;
  end
  else
  begin
    headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V2;
    fixedSize := CONTAINER_ENTRY_FIXED_SIZE_V2;
    manVersion := 2;
  end;
  if Length(data) < headerSize then
  begin
    errMsg := 'malformed container: manifest is too short';
    Exit;
  end;
  pos := 0;
  if not TakeU32(data, pos, v32) then
  begin
    errMsg := 'malformed container: truncated manifest header';
    Exit;
  end;
  if v32 <> manVersion then
  begin
    errMsg := 'unsupported manifest version ' + IntToStr(v32);
    Exit;
  end;
  if not TakeU32(data, pos, entryCount) then
  begin
    errMsg := 'malformed container: truncated manifest header';
    Exit;
  end;
  if QWord(entryCount) <> trailerCount then
  begin
    errMsg := 'malformed container: entry count mismatch';
    Exit;
  end;
  if entryCount > CONTAINER_MAX_ENTRIES then
  begin
    errMsg := 'malformed container: too many entries';
    Exit;
  end;
  if QWord(entryCount) * QWord(fixedSize + 1) >
     QWord(Length(data) - headerSize) then
  begin
    errMsg := 'malformed container: manifest too small for entry count';
    Exit;
  end;

  if not TakeU32(data, pos, v32) then Exit;
  cont.Opt.Level := U32ToInt(v32);
  if not TakeU32(data, pos, cont.Opt.Threads) then Exit;
  if not TakeU32(data, pos, v32) then Exit;
  cont.Opt.LMode := U32ToInt(v32);
  if not TakeU32(data, pos, v32) then Exit;
  cont.Opt.ParserPaths := U32ToInt(v32);
  if not TakeU64(data, pos, cont.Opt.DictSize) then Exit;
  if not TakeU64(data, pos, cont.Opt.BlockSize) then Exit;
  if not TakeU32(data, pos, v32) then Exit;
  cont.Opt.LDMF := U32ToInt(v32);
  if not TakeU32(data, pos, v32) then Exit;
  cont.Opt.Detect := U32ToInt(v32);
  if not TakeU32(data, pos, v32) then Exit;
  cont.Opt.OH := U32ToInt(v32);
  if not TakeU32(data, pos, v32) then Exit;
  cont.Opt.OS_ := U32ToInt(v32);
  if not TakeU32(data, pos, v32) then Exit;
  if v32 <> 0 then
  begin
    errMsg := 'malformed container: unsupported manifest flags';
    Exit;
  end;
  if not TakeU32(data, pos, v32) then Exit;
  if v32 <> 0 then
  begin
    errMsg := 'malformed container: nonzero manifest reserved field';
    Exit;
  end;
  cont.FilterKind := FILTER_NONE;
  cont.FilterParams := '';
  cont.FilterVersion := '';
  if containerVersion <> CONTAINER_VERSION_V1 then
  begin
    if not TakeU32(data, pos, filterId) or
       not TakeU32(data, pos, gParamsLen) or
       not TakeU32(data, pos, gVerLen) or
       not TakeU32(data, pos, v32) then
    begin
      errMsg := 'malformed container: truncated manifest header';
      Exit;
    end;
    if v32 <> 0 then
    begin
      errMsg := 'malformed container: nonzero manifest reserved field';
      Exit;
    end;
    if filterId > FILTER_SREP then
    begin
      errMsg := 'malformed container: unsupported filter ' +
        IntToStr(filterId);
      Exit;
    end;
    if gParamsLen > LongWord(FILTER_MAX_PARAMS_LEN) then
    begin
      errMsg := 'malformed container: filter parameters are too long';
      Exit;
    end;
    if gVerLen > LongWord(FILTER_MAX_VERSION_LEN) then
    begin
      errMsg := 'malformed container: filter version is too long';
      Exit;
    end;
    if pos <> headerSize then
    begin
      errMsg := 'malformed container: manifest header size mismatch';
      Exit;
    end;
    if QWord(pos) + QWord(gParamsLen) + QWord(gVerLen) >
       QWord(Length(data)) then
    begin
      errMsg := 'malformed container: truncated filter metadata';
      Exit;
    end;
    params := Copy(data, pos + 1, SizeInt(gParamsLen));
    Inc(pos, SizeInt(gParamsLen));
    ver := Copy(data, pos + 1, SizeInt(gVerLen));
    Inc(pos, SizeInt(gVerLen));
    if filterId = FILTER_NONE then
    begin
      if (gParamsLen <> 0) or (gVerLen <> 0) then
      begin
        errMsg := 'malformed container: filter metadata for filter none';
        Exit;
      end;
    end
    else
    begin
      if (gParamsLen = 0) or (gVerLen = 0) then
      begin
        errMsg := 'malformed container: missing filter metadata';
        Exit;
      end;
    end;
    if not ValidFilterMetaString(params, FILTER_MAX_PARAMS_LEN,
      filterId = FILTER_NONE, errMsg) then
    begin
      errMsg := 'malformed container: ' + errMsg;
      Exit;
    end;
    if not ValidFilterMetaString(ver, FILTER_MAX_VERSION_LEN,
      filterId = FILTER_NONE, errMsg) then
    begin
      errMsg := 'malformed container: ' + errMsg;
      Exit;
    end;
    cont.FilterKind := filterId;
    cont.FilterParams := params;
    cont.FilterVersion := ver;
  end;
  if (containerVersion = CONTAINER_VERSION_V1) and (pos <> headerSize) then
  begin
    errMsg := 'malformed container: manifest header size mismatch';
    Exit;
  end;

  SetLength(cont.Entries, entryCount);
  for i := 0 to entryCount - 1 do
  begin
    if pos + fixedSize > Length(data) then
    begin
      errMsg := 'malformed container: truncated entry header';
      Exit;
    end;
    FillChar(e, SizeOf(e), 0);
    e.FilterKind := FILTER_NONE;
    e.FilterParams := '';
    e.FilterVersion := '';
    if not TakeU32(data, pos, e.Kind) then
    begin
      errMsg := 'malformed container: truncated entry header';
      Exit;
    end;
    if not TakeU32(data, pos, v32) then
    begin
      errMsg := 'malformed container: truncated entry header';
      Exit;
    end;
    if (v32 < 1) or (v32 > CONTAINER_MAX_NAME_LEN) then
    begin
      errMsg := 'malformed container: invalid entry name length';
      Exit;
    end;
    nameLen := Integer(v32);
    if not TakeU64(data, pos, e.Size) or
       not TakeU64(data, pos, e.StoredOffset) or
       not TakeU64(data, pos, e.StoredSize) then
    begin
      errMsg := 'malformed container: truncated entry header';
      Exit;
    end;
    if not TakeU32(data, pos, e.Method) then
    begin
      errMsg := 'malformed container: truncated entry header';
      Exit;
    end;
    if not TakeU32(data, pos, e.Flags) then
    begin
      errMsg := 'malformed container: truncated entry header';
      Exit;
    end;
    if pos + 32 > Length(data) then
    begin
      errMsg := 'malformed container: truncated entry hash';
      Exit;
    end;
    Move(data[pos + 1], e.Sha256[0], 32);
    Inc(pos, 32);
    eFilterId := FILTER_NONE;
    eParamsLen := 0;
    eVerLen := 0;
    if containerVersion <> CONTAINER_VERSION_V1 then
    begin
      if not TakeU32(data, pos, eFilterId) or
         not TakeU32(data, pos, eParamsLen) or
         not TakeU32(data, pos, eVerLen) then
      begin
        errMsg := 'malformed container: truncated entry header';
        Exit;
      end;
      if eFilterId > FILTER_SREP then
      begin
        errMsg := 'malformed container: unsupported entry filter ' +
          IntToStr(eFilterId);
        Exit;
      end;
      if eParamsLen > LongWord(FILTER_MAX_PARAMS_LEN) then
      begin
        errMsg := 'malformed container: entry filter parameters are too long';
        Exit;
      end;
      if eVerLen > LongWord(FILTER_MAX_VERSION_LEN) then
      begin
        errMsg := 'malformed container: entry filter version is too long';
        Exit;
      end;
    end;
    if pos + nameLen > Length(data) then
    begin
      errMsg := 'malformed container: truncated entry name';
      Exit;
    end;
    name := Copy(data, pos + 1, nameLen);
    Inc(pos, nameLen);
    params := '';
    ver := '';
    if containerVersion <> CONTAINER_VERSION_V1 then
    begin
      if QWord(pos) + QWord(eParamsLen) + QWord(eVerLen) >
         QWord(Length(data)) then
      begin
        errMsg := 'malformed container: truncated entry filter metadata';
        Exit;
      end;
      params := Copy(data, pos + 1, SizeInt(eParamsLen));
      Inc(pos, SizeInt(eParamsLen));
      ver := Copy(data, pos + 1, SizeInt(eVerLen));
      Inc(pos, SizeInt(eVerLen));
      if not ValidFilterMetaString(params, FILTER_MAX_PARAMS_LEN,
        eFilterId = FILTER_NONE, errMsg) then
      begin
        errMsg := 'malformed container: ' + errMsg;
        Exit;
      end;
      if not ValidFilterMetaString(ver, FILTER_MAX_VERSION_LEN,
        eFilterId = FILTER_NONE, errMsg) then
      begin
        errMsg := 'malformed container: ' + errMsg;
        Exit;
      end;
    end;
    e.Name := name;
    e.FilterKind := eFilterId;
    e.FilterParams := params;
    e.FilterVersion := ver;

    if not ValidateContainerPath(e.Name, errMsg) then
    begin
      errMsg := 'malformed container: unsafe path "' + e.Name + '": ' + errMsg;
      Exit;
    end;
    if e.Flags <> 0 then
    begin
      errMsg := 'malformed container: unsupported entry flags';
      Exit;
    end;
    if e.Kind = CONTAINER_KIND_DIR then
    begin
      if (e.Size <> 0) or (e.StoredOffset <> 0) or (e.StoredSize <> 0) or
         (e.Method <> CONTAINER_METHOD_NONE) then
      begin
        errMsg := 'malformed container: invalid directory entry';
        Exit;
      end;
      if (containerVersion <> CONTAINER_VERSION_V1) and
         ((eFilterId <> FILTER_NONE) or (eParamsLen <> 0) or (eVerLen <> 0)) then
      begin
        errMsg := 'malformed container: directory entry with filter metadata';
        Exit;
      end;
    end
    else if e.Kind = CONTAINER_KIND_FILE then
    begin
      if e.Method <> CONTAINER_METHOD_LOLZ then
      begin
        errMsg := 'malformed container: unsupported entry method ' +
          IntToStr(e.Method);
        Exit;
      end;
      if (e.StoredOffset < CONTAINER_HEADER_SIZE) or
         (e.StoredOffset > cont.ManifestOffset) or
         (e.StoredSize = 0) or
         (e.StoredSize > cont.ManifestOffset - e.StoredOffset) then
      begin
        errMsg := 'malformed container: entry stream out of bounds';
        Exit;
      end;
      if containerVersion <> CONTAINER_VERSION_V1 then
      begin
        if eFilterId <> cont.FilterKind then
        begin
          errMsg := 'malformed container: entry filter mismatch';
          Exit;
        end;
        if (params <> cont.FilterParams) or (ver <> cont.FilterVersion) then
        begin
          errMsg := 'malformed container: entry filter metadata mismatch';
          Exit;
        end;
      end;
    end
    else
    begin
      errMsg := 'malformed container: unknown entry kind ' + IntToStr(e.Kind);
      Exit;
    end;
    cont.Entries[i] := e;
  end;
  if pos <> Length(data) then
  begin
    errMsg := 'malformed container: trailing manifest bytes';
    Exit;
  end;
  if not ValidateManifestPaths(cont, errMsg) then Exit;

  offsetCount := 0;
  idxs := nil;
  for i := 0 to Length(cont.Entries) - 1 do
    if cont.Entries[i].Kind = CONTAINER_KIND_FILE then
    begin
      if offsetCount >= Length(idxs) then
        SetLength(idxs, offsetCount + 16);
      idxs[offsetCount] := i;
      Inc(offsetCount);
    end;
  if offsetCount > 1 then
  begin
    SortOffsets(idxs, 0, offsetCount - 1, cont.Entries);
    for i := 1 to offsetCount - 1 do
    begin
      off := cont.Entries[idxs[i - 1]].StoredOffset;
      sz := cont.Entries[idxs[i - 1]].StoredSize;
      prevEnd := off + sz;
      if cont.Entries[idxs[i]].StoredOffset < prevEnd then
      begin
        errMsg := 'malformed container: overlapping entry streams';
        Exit;
      end;
    end;
  end;
  cont.EntryCount := entryCount;
  Result := True;
end;

function ReadContainerAtSource(const src: TContainerSource;
  out cont: TContainer; out errMsg: string): Boolean;
var
  hdr, trl, manifestData: string;
  pos: SizeInt;
  v32: LongWord;
  v64: QWord;
  fileSize: QWord;
  version, flags, headerSize, reserved: QWord;
  manOff, manSize, totalSize, entryCount: QWord;
  manSha, digest: TSha256Digest;
  i, minManSize: Integer;
begin
  Result := False;
  errMsg := '';
  fileSize := src.Size;
  cont.Version := 0;
  cont.Flags := 0;
  cont.FileSize := 0;
  cont.ManifestOffset := 0;
  cont.ManifestSize := 0;
  FillChar(cont.ManifestSha, SizeOf(cont.ManifestSha), 0);
  cont.EntryCount := 0;
  cont.Entries := nil;
  FillChar(cont.Opt, SizeOf(cont.Opt), 0);
  cont.FilterKind := FILTER_NONE;
  cont.FilterParams := '';
  cont.FilterVersion := '';
  if fileSize < CONTAINER_HEADER_SIZE then
  begin
    errMsg := 'truncated container';
    Exit;
  end;
  if not SourceReadExactAt(src, 0, CONTAINER_HEADER_SIZE, hdr, errMsg) then Exit;
  if not IsContainerMagic(hdr) then
  begin
    errMsg := 'not a loly container';
    Exit;
  end;

  pos := 8;
  if not TakeU32(hdr, pos, v32) then
  begin
    errMsg := 'malformed container: bad header';
    Exit;
  end;
  version := v32;
  if (version <> CONTAINER_VERSION_V1) and (version <> CONTAINER_VERSION) then
  begin
    errMsg := 'unsupported container version ' + IntToStr(version);
    Exit;
  end;
  if version = CONTAINER_VERSION_V1 then
    minManSize := CONTAINER_MANIFEST_HEADER_SIZE_V1
  else
    minManSize := CONTAINER_MANIFEST_HEADER_SIZE_V2;
  if fileSize < CONTAINER_HEADER_SIZE + QWord(minManSize) +
                 CONTAINER_TRAILER_SIZE then
  begin
    errMsg := 'truncated container';
    Exit;
  end;
  if not TakeU32(hdr, pos, v32) then
  begin
    errMsg := 'malformed container: bad header';
    Exit;
  end;
  flags := v32;
  if flags <> 0 then
  begin
    errMsg := 'unsupported container flags ' + IntToStr(flags);
    Exit;
  end;
  if not TakeU64(hdr, pos, headerSize) or
     not TakeU64(hdr, pos, reserved) then
  begin
    errMsg := 'malformed container: bad header';
    Exit;
  end;
  if (headerSize <> CONTAINER_HEADER_SIZE) or (reserved <> 0) then
  begin
    errMsg := 'malformed container: bad header size or reserved field';
    Exit;
  end;

  if not SourceReadExactAt(src, fileSize - CONTAINER_TRAILER_SIZE,
                       CONTAINER_TRAILER_SIZE, trl, errMsg) then Exit;
  for i := 0 to 7 do
  begin
    if version = CONTAINER_VERSION_V1 then
    begin
      if trl[i + 1] <> CONTAINER_END_MAGIC_V1[i] then
      begin
        errMsg := 'malformed or truncated container: bad trailer magic';
        Exit;
      end;
    end
    else
    begin
      if trl[i + 1] <> CONTAINER_END_MAGIC_V2[i] then
      begin
        errMsg := 'malformed or truncated container: bad trailer magic';
        Exit;
      end;
    end;
  end;
  pos := 8;
  if not TakeU64(trl, pos, manOff) or
     not TakeU64(trl, pos, manSize) or
     not TakeU64(trl, pos, totalSize) or
     not TakeU64(trl, pos, entryCount) then
  begin
    errMsg := 'malformed container: truncated trailer';
    Exit;
  end;
  if pos + 32 + 8 > Length(trl) then
  begin
    errMsg := 'malformed container: truncated trailer';
    Exit;
  end;
  Move(trl[pos + 1], manSha[0], 32);
  Inc(pos, 32);
  if not TakeU64(trl, pos, v64) or (v64 <> 0) then
  begin
    errMsg := 'malformed container: bad trailer';
    Exit;
  end;

  if totalSize <> fileSize then
  begin
    errMsg := 'malformed container: size mismatch (truncated?)';
    Exit;
  end;
  if manOff < CONTAINER_HEADER_SIZE then
  begin
    errMsg := 'malformed container: manifest offset out of range';
    Exit;
  end;
  if (manSize < QWord(minManSize)) or
     (manSize > CONTAINER_MAX_MANIFEST_SIZE) then
  begin
    errMsg := 'malformed container: manifest size out of range';
    Exit;
  end;
  if manOff > fileSize - CONTAINER_TRAILER_SIZE then
  begin
    errMsg := 'malformed container: manifest offset out of range';
    Exit;
  end;
  if manSize <> fileSize - CONTAINER_TRAILER_SIZE - manOff then
  begin
    errMsg := 'malformed container: manifest does not end at trailer';
    Exit;
  end;

  if not SourceReadExactAt(src, manOff, manSize, manifestData, errMsg) then Exit;
  digest := Sha256OfString(manifestData);
  if not DigestsEqual(digest, manSha) then
  begin
    errMsg := 'malformed container: manifest checksum mismatch';
    Exit;
  end;

  cont.Version := LongWord(version);
  cont.Flags := LongWord(flags);
  cont.FileSize := fileSize;
  cont.ManifestOffset := manOff;
  cont.ManifestSize := manSize;
  cont.ManifestSha := manSha;

  if not ParseManifest(manifestData, LongWord(version), entryCount, cont,
    errMsg) then
  begin
    cont.Entries := nil;
    Exit;
  end;
  Result := True;
end;

function ReadContainerAtFd(fd: cint; fileSize: QWord; out cont: TContainer;
  out errMsg: string): Boolean;
begin
  Result := ReadContainerAtSource(ContainerSourceFromFd(fd, fileSize), cont, errMsg);
end;

function ReadContainerStreamSource(const src: TContainerSource;
  const e: TContainerEntry; out data: string; out errMsg: string): Boolean;
begin
  Result := False;
  errMsg := '';
  data := '';
  if e.Kind <> CONTAINER_KIND_FILE then
  begin
    errMsg := 'entry is not a regular file: ' + e.Name;
    Exit;
  end;
  if e.StoredSize = 0 then
  begin
    errMsg := 'malformed container: empty stored stream for ' + e.Name;
    Exit;
  end;
  if not SourceReadExactAt(src, e.StoredOffset, e.StoredSize, data, errMsg) then
  begin
    if errMsg = '' then
      errMsg := 'cannot read entry stream';
    Exit;
  end;
  Result := True;
end;

function ReadContainerStream(fd: cint; const e: TContainerEntry;
  out data: string; out errMsg: string): Boolean;
begin
  Result := ReadContainerStreamSource(ContainerSourceFromFd(fd, 0), e, data, errMsg);
end;

function BuildContainerHeader(out data: string): Boolean;
var
  pos: SizeInt;
  i: Integer;
begin
  Result := True;
  data := '';
  SetLength(data, CONTAINER_HEADER_SIZE);
  FillChar(data[1], CONTAINER_HEADER_SIZE, 0);
  for i := 0 to 7 do
    data[i + 1] := CONTAINER_MAGIC[i];
  pos := 8;
  PutU32(data, pos, CONTAINER_VERSION);
  PutU32(data, pos, 0);
  PutU64(data, pos, CONTAINER_HEADER_SIZE);
  PutU64(data, pos, 0);
end;

function SerializeManifest(const entries: TContainerEntries;
  const opt: TContainerOptions; const filter: TFilterInfo;
  out data: string; out errMsg: string): Boolean;
var
  total, need: QWord;
  i, nameLen, paramsLen, verLen: Integer;
  pos: SizeInt;
  e: TContainerEntry;
  metaErr: string;
begin
  Result := False;
  errMsg := '';
  data := '';
  if QWord(Length(entries)) > CONTAINER_MAX_ENTRIES then
  begin
    errMsg := 'too many entries for container';
    Exit;
  end;
  if filter.Kind > FILTER_SREP then
  begin
    errMsg := 'unsupported filter';
    Exit;
  end;
  if not ValidFilterMetaString(filter.Params, FILTER_MAX_PARAMS_LEN,
    filter.Kind = FILTER_NONE, metaErr) then
  begin
    errMsg := 'invalid filter parameters: ' + metaErr;
    Exit;
  end;
  if not ValidFilterMetaString(filter.Version, FILTER_MAX_VERSION_LEN,
    filter.Kind = FILTER_NONE, metaErr) then
  begin
    errMsg := 'invalid filter version: ' + metaErr;
    Exit;
  end;
  if (filter.Kind = FILTER_NONE) and
     ((filter.Params <> '') or (filter.Version <> '')) then
  begin
    errMsg := 'filter none must not carry metadata';
    Exit;
  end;
  if (filter.Kind <> FILTER_NONE) and
     ((filter.Params = '') or (filter.Version = '')) then
  begin
    errMsg := 'filter metadata is missing';
    Exit;
  end;
  if not ValidateEntryListPaths(entries, errMsg) then Exit;
  for i := 0 to Length(entries) - 1 do
  begin
    e := entries[i];
    if e.Kind = CONTAINER_KIND_DIR then
    begin
      if (e.FilterKind <> FILTER_NONE) or (e.FilterParams <> '') or
         (e.FilterVersion <> '') then
      begin
        errMsg := 'internal error: directory entry with filter metadata';
        Exit;
      end;
    end
    else if e.Kind = CONTAINER_KIND_FILE then
    begin
      if (e.FilterKind <> filter.Kind) or
         (e.FilterParams <> filter.Params) or
         (e.FilterVersion <> filter.Version) then
      begin
        errMsg := 'internal error: entry filter metadata mismatch';
        Exit;
      end;
    end
    else
    begin
      errMsg := 'internal error: unknown entry kind';
      Exit;
    end;
  end;
  total := CONTAINER_MANIFEST_HEADER_SIZE_V2;
  need := QWord(Length(filter.Params)) + QWord(Length(filter.Version));
  if total > High(QWord) - need then
  begin
    errMsg := 'manifest too large';
    Exit;
  end;
  Inc(total, need);
  for i := 0 to Length(entries) - 1 do
  begin
    e := entries[i];
    nameLen := Length(e.Name);
    if (nameLen < 1) or (nameLen > CONTAINER_MAX_NAME_LEN) then
    begin
      errMsg := 'invalid entry name length';
      Exit;
    end;
    paramsLen := Length(e.FilterParams);
    verLen := Length(e.FilterVersion);
    if (paramsLen > FILTER_MAX_PARAMS_LEN) or
       (verLen > FILTER_MAX_VERSION_LEN) then
    begin
      errMsg := 'entry filter metadata is too long';
      Exit;
    end;
    need := QWord(CONTAINER_ENTRY_FIXED_SIZE_V2) + QWord(nameLen) +
      QWord(paramsLen) + QWord(verLen);
    if total > High(QWord) - need then
    begin
      errMsg := 'manifest too large';
      Exit;
    end;
    Inc(total, need);
  end;
  if total > CONTAINER_MAX_MANIFEST_SIZE then
  begin
    errMsg := 'manifest too large';
    Exit;
  end;
  if total > QWord(High(SizeInt)) then
  begin
    errMsg := 'manifest too large for this build';
    Exit;
  end;

  SetLength(data, SizeInt(total));
  pos := 0;
  PutU32(data, pos, 2); { manifest version }
  PutU32(data, pos, LongWord(Length(entries)));
  PutU32(data, pos, IntToU32(opt.Level));
  PutU32(data, pos, opt.Threads);
  PutU32(data, pos, IntToU32(opt.LMode));
  PutU32(data, pos, IntToU32(opt.ParserPaths));
  PutU64(data, pos, opt.DictSize);
  PutU64(data, pos, opt.BlockSize);
  PutU32(data, pos, IntToU32(opt.LDMF));
  PutU32(data, pos, IntToU32(opt.Detect));
  PutU32(data, pos, IntToU32(opt.OH));
  PutU32(data, pos, IntToU32(opt.OS_));
  PutU32(data, pos, 0); { flags }
  PutU32(data, pos, 0); { reserved }
  PutU32(data, pos, filter.Kind);
  PutU32(data, pos, LongWord(Length(filter.Params)));
  PutU32(data, pos, LongWord(Length(filter.Version)));
  PutU32(data, pos, 0); { reserved2 }
  if pos <> CONTAINER_MANIFEST_HEADER_SIZE_V2 then
  begin
    errMsg := 'internal error: manifest header size';
    Exit;
  end;
  PutBytes(data, pos, filter.Params, Length(filter.Params));
  PutBytes(data, pos, filter.Version, Length(filter.Version));

  for i := 0 to Length(entries) - 1 do
  begin
    e := entries[i];
    nameLen := Length(e.Name);
    paramsLen := Length(e.FilterParams);
    verLen := Length(e.FilterVersion);
    PutU32(data, pos, e.Kind);
    PutU32(data, pos, LongWord(nameLen));
    PutU64(data, pos, e.Size);
    PutU64(data, pos, e.StoredOffset);
    PutU64(data, pos, e.StoredSize);
    PutU32(data, pos, e.Method);
    PutU32(data, pos, e.Flags);
    PutDigest(data, pos, e.Sha256);
    PutU32(data, pos, e.FilterKind);
    PutU32(data, pos, LongWord(paramsLen));
    PutU32(data, pos, LongWord(verLen));
    PutBytes(data, pos, e.Name, nameLen);
    PutBytes(data, pos, e.FilterParams, paramsLen);
    PutBytes(data, pos, e.FilterVersion, verLen);
  end;
  if SizeInt(pos) <> Length(data) then
  begin
    errMsg := 'internal error: manifest size mismatch';
    Exit;
  end;
  Result := True;
end;

function BuildContainerTrailer(manifestOffset, manifestSize, totalSize,
  entryCount: QWord; const manifestSha: TSha256Digest;
  out data: string): Boolean;
var
  pos: SizeInt;
  i: Integer;
begin
  Result := True;
  data := '';
  SetLength(data, CONTAINER_TRAILER_SIZE);
  FillChar(data[1], CONTAINER_TRAILER_SIZE, 0);
  for i := 0 to 7 do
    data[i + 1] := CONTAINER_END_MAGIC_V2[i];
  pos := 8;
  PutU64(data, pos, manifestOffset);
  PutU64(data, pos, manifestSize);
  PutU64(data, pos, totalSize);
  PutU64(data, pos, entryCount);
  PutDigest(data, pos, manifestSha);
  PutU64(data, pos, 0);
end;

end.
