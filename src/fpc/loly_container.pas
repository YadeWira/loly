{
  loly_container -- loly multi-file container format (.llyc), versions 1-3.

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

  Version 4 is the opt-in solid layout: the payload is a contiguous run of
  blocks, each one v22c4b stream over the concatenated (and optionally
  filtered) bytes of several files.  A block table follows the filter
  metadata; file entries use method 2 and record (offset in block, block
  number) where versions 1-3 record (stream offset, stream size).  Its
  manifest is stored compressed (16-byte prefix + one v22c4b stream): names
  and metadata repeat a lot and solid containers are for many files.

  This unit owns the binary layout, bounds checks and safe path validation;
  command orchestration lives in loly_commands.pas.
}
unit loly_container;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, ctypes, loly_defs, loly_util, loly_sys, loly_sha256,
  loly_parts, loly_capi;

const
  CONTAINER_MAGIC: array[0..7] of Char =
    ('L', 'O', 'L', 'Y', 'C', 'T', 'N', #$1A);
  CONTAINER_END_MAGIC_V1: array[0..7] of Char =
    ('L', 'L', 'Y', 'C', 'E', 'O', 'F', '1');
  CONTAINER_END_MAGIC_V2: array[0..7] of Char =
    ('L', 'L', 'Y', 'C', 'E', 'O', 'F', '2');
  CONTAINER_END_MAGIC_V3: array[0..7] of Char =
    ('L', 'L', 'Y', 'C', 'E', 'O', 'F', '3');
  CONTAINER_END_MAGIC_V4: array[0..7] of Char =
    ('L', 'L', 'Y', 'C', 'E', 'O', 'F', '4');
  CONTAINER_EXT = '.llyc';
  CONTAINER_VERSION = 2;        { default writer version without metadata }
  CONTAINER_VERSION_V1 = 1;
  CONTAINER_VERSION_V3 = 3;
  CONTAINER_VERSION_SOLID = 4;  { --solid; optional metadata as in v3 }
  CONTAINER_HEADER_SIZE = 32;
  CONTAINER_TRAILER_SIZE = 80;
  CONTAINER_MANIFEST_HEADER_SIZE_V1 = 64;
  CONTAINER_MANIFEST_HEADER_SIZE_V2 = 80;
  CONTAINER_MANIFEST_HEADER_SIZE_V3 = 96;
  CONTAINER_MANIFEST_HEADER_SIZE_V4 = 104;
  CONTAINER_BLOCK_RECORD_SIZE = 24;
  { Version 4 stored manifest: magic, u32 0, u64 size before compression. }
  CONTAINER_PACKED_MANIFEST_MAGIC: array[0..3] of Char = ('L', 'M', 'Z', '1');
  CONTAINER_PACKED_MANIFEST_PREFIX = 16;
  { Solid block size: how many original bytes share one stream. }
  CONTAINER_SOLID_DEFAULT_BLOCK = QWord(64) * 1024 * 1024;
  CONTAINER_SOLID_MIN_BLOCK = QWord(64) * 1024;
  CONTAINER_SOLID_MAX_BLOCK = QWord(1024) * 1024 * 1024;
  CONTAINER_ENTRY_FIXED_SIZE_V1 = 72;
  CONTAINER_ENTRY_FIXED_SIZE_V2 = 84;
  CONTAINER_ENTRY_FIXED_SIZE_V3 = 124;
  CONTAINER_MAX_MANIFEST_SIZE = QWord(64) * 1024 * 1024;
  CONTAINER_MAX_ENTRIES = 1000000;
  CONTAINER_MAX_NAME_LEN = 4096;
  CONTAINER_MAX_COMPONENT_LEN = 255;
  CONTAINER_MAX_PATH_COMPONENTS = 256;

  CONTAINER_KIND_FILE = 0;
  CONTAINER_KIND_DIR = 1;
  CONTAINER_KIND_SYMLINK = 2;
  CONTAINER_KIND_HARDLINK = 3;
  CONTAINER_METHOD_NONE = 0;
  CONTAINER_METHOD_LOLZ = 1;
  CONTAINER_METHOD_SOLID = 2;   { slice of a version 4 solid block }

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
    { Version 3 metadata (zero/empty for v1/v2). }
    Mode: LongWord;
    Uid: LongWord;
    Gid: LongWord;
    MtimeSec: Int64;
    MtimeNsec: LongWord;
    LinkId: LongWord;
    XattrBlob: string;
    SymlinkTarget: string;
  end;
  TContainerEntries = array of TContainerEntry;

  { Where a symlink entry leads once the other symlinks on its way are followed.
    Ordered from harmless to worst.
      lvLoop      never resolves (cycle or too many links): harmless
      lvUnbacked  a ".." backs out of something that is no directory here, so a
                  later extraction into the tree could redirect it: not created
      lvEscape    leaves the root, or goes deeper than any path may
      lvDiskLink  goes through a symlink or reparse point already on disk }
  TLinkVerdict = (lvOk, lvLoop, lvUnbacked, lvEscape, lvDiskLink);
  TLinkVerdicts = array of TLinkVerdict;

  { One solid block: where its stream is stored and how many original bytes
    it holds.  A file entry with method 2 has StoredOffset = offset of its
    bytes inside the decoded block and StoredSize = block number. }
  TContainerBlock = record
    Offset: QWord;
    StoredSize: QWord;
    RawSize: QWord;
  end;
  TContainerBlocks = array of TContainerBlock;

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
    MetadataPolicy: LongWord;
    MetadataFeatures: LongWord;
    Blocks: TContainerBlocks;   { version 4 only }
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
function ValidateSymlinkTarget(const entryName, target: string;
  out errMsg: string): Boolean;
function ParseXattrBlob(const blob: string; out attrs: TXattrList;
  out errMsg: string): Boolean;
{ Judge every symlink entry against all the entries, under case-sensitive and
  case-insensitive name matching.  With root <> '' the names that no entry
  provides are also looked up below that directory; diskLink then names the
  first link found there.  extracted: root holds the entries as just written,
  so a link entry that is not on disk there (it could not be created) is a
  missing name.  Non-symlink entries get lvOk. }
procedure CheckSymlinkTree(const entries: TContainerEntries;
  const root: string; out verdicts: TLinkVerdicts; out diskLink: string;
  extracted: Boolean = False);
function MetadataPolicyName(policy: LongWord): string;
function MetadataFeaturesText(features: LongWord; const sep: string): string;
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
{ True when `e` names a stored stream that can be decoded. }
function CheckContainerStream(const e: TContainerEntry;
  out errMsg: string): Boolean;
function BuildContainerHeader(out data: string): Boolean;
function BuildContainerHeaderV(version: LongWord; out data: string): Boolean;
function SerializeManifest(const entries: TContainerEntries;
  const opt: TContainerOptions; const filter: TFilterInfo;
  out data: string; out errMsg: string): Boolean;
function SerializeManifestV(version, metadataPolicy, metadataFeatures: LongWord;
  const entries: TContainerEntries; const opt: TContainerOptions;
  const filter: TFilterInfo; out data: string; out errMsg: string): Boolean;
{ Version 4 manifest: as version 3 (policy `none` allowed) plus the block
  table.  `data` is the stored (compressed) form. }
function SerializeManifestSolid(metadataPolicy, metadataFeatures: LongWord;
  const entries: TContainerEntries; const blocks: TContainerBlocks;
  const opt: TContainerOptions; const filter: TFilterInfo;
  out data: string; out errMsg: string): Boolean;
function BuildContainerTrailer(manifestOffset, manifestSize, totalSize,
  entryCount: QWord; const manifestSha: TSha256Digest;
  out data: string): Boolean;
function BuildContainerTrailerV(version: LongWord; manifestOffset, manifestSize,
  totalSize, entryCount: QWord; const manifestSha: TSha256Digest;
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

function ValidateSymlinkTarget(const entryName, target: string;
  out errMsg: string): Boolean;
var
  i, start, compLen, depth, compCount, c: Integer;
  ch: Char;
  comp: string;
begin
  Result := False;
  errMsg := '';
  if target = '' then
  begin
    errMsg := 'empty symlink target';
    Exit;
  end;
  if Length(target) > METADATA_MAX_SYMLINK_TARGET then
  begin
    errMsg := 'symlink target is too long';
    Exit;
  end;
  if target[1] = '/' then
  begin
    errMsg := 'symlink target is absolute';
    Exit;
  end;
  for i := 1 to Length(target) do
  begin
    ch := target[i];
    c := Ord(ch);
    if c = 0 then
    begin
      errMsg := 'symlink target contains NUL';
      Exit;
    end;
    if (c < 32) or (c = 127) then
    begin
      errMsg := 'symlink target contains a control character';
      Exit;
    end;
    if ch = '\' then
    begin
      errMsg := 'symlink target contains a backslash';
      Exit;
    end;
    if ch = ':' then
    begin
      errMsg := 'symlink target contains a colon';
      Exit;
    end;
  end;
  depth := 0;
  for i := 1 to Length(entryName) do
    if entryName[i] = '/' then Inc(depth);
  compCount := 0;
  start := 1;
  for i := 1 to Length(target) + 1 do
  begin
    if (i > Length(target)) or (target[i] = '/') then
    begin
      compLen := i - start;
      if compLen = 0 then
      begin
        errMsg := 'symlink target has an empty path component';
        Exit;
      end;
      Inc(compCount);
      if compCount > CONTAINER_MAX_PATH_COMPONENTS then
      begin
        errMsg := 'symlink target has too many components';
        Exit;
      end;
      comp := Copy(target, start, compLen);
      if comp = '.' then
      begin
        { lexical no-op }
      end
      else if comp = '..' then
      begin
        if depth = 0 then
        begin
          errMsg := 'symlink target escapes container root';
          Exit;
        end;
        Dec(depth);
      end
      else
      begin
        if compLen > CONTAINER_MAX_COMPONENT_LEN then
        begin
          errMsg := 'symlink target component is too long';
          Exit;
        end;
        if comp[compLen] in [' ', '.'] then
        begin
          errMsg := 'symlink target component ends with a space or dot';
          Exit;
        end;
        Inc(depth);
        if depth > CONTAINER_MAX_PATH_COMPONENTS then
        begin
          errMsg := 'symlink target resolves too deep';
          Exit;
        end;
      end;
      start := i + 1;
    end;
  end;
  Result := True;
end;

function MetadataPolicyName(policy: LongWord): string;
begin
  case policy of
    METADATA_NONE: Result := 'none';
    METADATA_BASIC: Result := 'basic';
    METADATA_FULL: Result := 'full';
  else
    Result := 'unknown';
  end;
end;

function MetadataFeaturesText(features: LongWord; const sep: string): string;
  procedure Add(const name: string);
  begin
    if Result <> '' then Result := Result + sep;
    Result := Result + name;
  end;
begin
  Result := '';
  if (features and METADATA_FEATURE_MTIME) <> 0 then Add('mtime');
  if (features and METADATA_FEATURE_MODE) <> 0 then Add('mode');
  if (features and METADATA_FEATURE_OWNER) <> 0 then Add('owner');
  if (features and METADATA_FEATURE_HARDLINK) <> 0 then Add('hardlink');
  if (features and METADATA_FEATURE_SYMLINK) <> 0 then Add('symlink');
  if (features and METADATA_FEATURE_XATTR) <> 0 then Add('xattr');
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

function ParseXattrBlob(const blob: string; out attrs: TXattrList;
  out errMsg: string): Boolean;
var
  pos, i, j, c: Integer;
  nameLen, valLen: LongWord;
  name, value: string;
  dup: Boolean;
begin
  Result := False;
  attrs := nil;
  errMsg := '';
  if Length(blob) > METADATA_MAX_BLOB then
  begin
    errMsg := 'extended attribute metadata is too large';
    Exit;
  end;
  pos := 0;
  while pos < Length(blob) do
  begin
    if Length(attrs) >= METADATA_MAX_XATTR_COUNT then
    begin
      errMsg := 'too many extended attributes';
      Exit;
    end;
    if pos + 8 > Length(blob) then
    begin
      errMsg := 'truncated extended attribute metadata';
      Exit;
    end;
    nameLen := LongWord(Ord(blob[pos + 1])) or
      (LongWord(Ord(blob[pos + 2])) shl 8) or
      (LongWord(Ord(blob[pos + 3])) shl 16) or
      (LongWord(Ord(blob[pos + 4])) shl 24);
    valLen := LongWord(Ord(blob[pos + 5])) or
      (LongWord(Ord(blob[pos + 6])) shl 8) or
      (LongWord(Ord(blob[pos + 7])) shl 16) or
      (LongWord(Ord(blob[pos + 8])) shl 24);
    Inc(pos, 8);
    if (nameLen < 1) or (nameLen > METADATA_MAX_XATTR_NAME) then
    begin
      errMsg := 'invalid extended attribute name length';
      Exit;
    end;
    if valLen > METADATA_MAX_XATTR_VALUE then
    begin
      errMsg := 'invalid extended attribute value length';
      Exit;
    end;
    if QWord(pos) + QWord(nameLen) + QWord(valLen) > QWord(Length(blob)) then
    begin
      errMsg := 'truncated extended attribute metadata';
      Exit;
    end;
    name := Copy(blob, pos + 1, nameLen);
    Inc(pos, nameLen);
    value := Copy(blob, pos + 1, valLen);
    Inc(pos, valLen);
    if (Length(name) < 6) or (Copy(name, 1, 5) <> 'user.') then
    begin
      errMsg := 'unsupported extended attribute name (only user.* allowed)';
      Exit;
    end;
    for i := 1 to Length(name) do
    begin
      c := Ord(name[i]);
      if (c = 0) or (c < 32) or (c = 127) or (c = Ord('/')) then
      begin
        errMsg := 'invalid extended attribute name';
        Exit;
      end;
    end;
    dup := False;
    for i := 0 to Length(attrs) - 1 do
      if attrs[i].Name = name then
      begin
        dup := True;
        Break;
      end;
    if dup then
    begin
      errMsg := 'duplicate extended attribute name';
      Exit;
    end;
    j := Length(attrs);
    SetLength(attrs, j + 1);
    attrs[j].Name := name;
    attrs[j].Value := value;
  end;
  Result := True;
end;

function DigestFromString(const s: string; out d: TSha256Digest): Boolean;
begin
  Result := Length(s) >= 32;
  if Result then Move(PAnsiChar(s)^, d[0], 32);
end;

type
  TPathKeys = array of string;

{ Entry names as sort keys: '/' becomes #1 (no name holds control characters),
  so everything below a directory follows it directly in sorted order. }
function PathKey(const name: string; fold: Boolean): string;
var
  i: Integer;
begin
  if fold then
    Result := LowerCase(name)
  else
    Result := name;
  for i := 1 to Length(Result) do
    if Result[i] = '/' then Result[i] := #1;
end;

{ Indices of the keys in sorted order.  Merge sort: n log n whatever the input
  (inserting into a sorted list is quadratic). }
procedure SortPathKeys(const keys: TPathKeys; out order: TIntArray);
var
  tmp: TIntArray;

  procedure Sort(lo, hi: Integer);   { [lo, hi) }
  var
    mid, i, j, k: Integer;
  begin
    if hi - lo < 2 then Exit;
    mid := lo + (hi - lo) div 2;
    Sort(lo, mid);
    Sort(mid, hi);
    if CompareStr(keys[order[mid - 1]], keys[order[mid]]) <= 0 then Exit;
    for i := lo to mid - 1 do tmp[i] := order[i];
    i := lo;
    j := mid;
    k := lo;
    while (i < mid) and (j < hi) do
    begin
      if CompareStr(keys[tmp[i]], keys[order[j]]) <= 0 then
      begin
        order[k] := tmp[i];
        Inc(i);
      end
      else
      begin
        order[k] := order[j];
        Inc(j);
      end;
      Inc(k);
    end;
    while i < mid do
    begin
      order[k] := tmp[i];
      Inc(i);
      Inc(k);
    end;
  end;

var
  i: Integer;
begin
  order := nil;
  tmp := nil;
  SetLength(order, Length(keys));
  SetLength(tmp, Length(keys));
  for i := 0 to Length(keys) - 1 do order[i] := i;
  Sort(0, Length(keys));
end;

{ No two entries under one case-folded name, and nothing below a non-directory. }
function ValidateUniquePaths(const entries: TContainerEntries;
  out errMsg: string): Boolean;
var
  keys: TPathKeys;
  order: TIntArray;
  i, n, a, b, len: Integer;
begin
  Result := False;
  errMsg := '';
  keys := nil;
  SetLength(keys, Length(entries));
  for i := 0 to Length(entries) - 1 do
    keys[i] := PathKey(entries[i].Name, True);
  SortPathKeys(keys, order);
  for n := 0 to Length(entries) - 2 do
  begin
    a := order[n];
    b := order[n + 1];
    if keys[a] = keys[b] then
    begin
      if b < a then b := a;
      errMsg := 'duplicate or case-colliding path "' + entries[b].Name + '"';
      Exit;
    end;
    len := Length(keys[a]);
    if (entries[a].Kind <> CONTAINER_KIND_DIR) and (Length(keys[b]) > len) and
       (keys[b][len + 1] = #1) and (Copy(keys[b], 1, len) = keys[a]) then
    begin
      errMsg := '"' + entries[a].Name + '" is used as a directory but is a file';
      Exit;
    end;
  end;
  Result := True;
end;

function ValidateManifestPaths(const cont: TContainer; out errMsg: string): Boolean;
begin
  Result := ValidateUniquePaths(cont.Entries, errMsg);
  if not Result then errMsg := 'malformed container: ' + errMsg;
end;

function ValidateEntryListPaths(const entries: TContainerEntries;
  out errMsg: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  errMsg := '';
  for i := 0 to Length(entries) - 1 do
    if not ValidateContainerPath(entries[i].Name, errMsg) then
    begin
      errMsg := 'unsafe path "' + entries[i].Name + '": ' + errMsg;
      Exit;
    end;
  Result := ValidateUniquePaths(entries, errMsg);
end;

const
  { Linux follows at most 40 links in one lookup; beyond that it fails. }
  LINK_MAX_HOPS = 40;

type
  { One directory level while walking a target: the sorted keys [lo, hi) at or
    below it, and the length of its own key. }
  TLinkNode = record
    Lo, Hi, KeyLen: Integer;
    IsDir: Boolean;
    Name: string;   { as spelled, for the disk lookup }
  end;
  TLinkStack = record
    Nodes: array of TLinkNode;
    Count: Integer;
  end;
  TLinkMemo = record
    State: Byte;   { 0 new, 1 being resolved, 2 done }
    Verdict: TLinkVerdict;
    Looped: Boolean;
    Hops: Integer;
    Stack: TLinkStack;   { kept only for links that other links go through }
  end;

  TLinkWalker = class
  private
    FEntries: TContainerEntries;
    FKeys: TPathKeys;
    FOrder: TIntArray;
    FMemo: array of TLinkMemo;
    FFold: Boolean;
    FRoot: string;
    FExtracted: Boolean;
    function Present(e: Integer): Boolean;
    procedure Push(var stack: TLinkStack; const node: TLinkNode);
    function Child(const node: TLinkNode; const name: string): TLinkNode;
    function ExactEntry(const node: TLinkNode): Integer;
    function DiskPath(const stack: TLinkStack; const name: string): string;
    function Walk(idx, depth: Integer; var stack: TLinkStack; out hops: Integer;
      out looped, tooDeep: Boolean): TLinkVerdict;
  public
    DiskLink: string;
    constructor Create(const entries: TContainerEntries; const root: string;
      fold, extracted: Boolean);
    function Resolve(idx, depth: Integer;
      out looped, tooDeep: Boolean): TLinkVerdict;
  end;

constructor TLinkWalker.Create(const entries: TContainerEntries;
  const root: string; fold, extracted: Boolean);
var
  i: Integer;
begin
  inherited Create;
  FExtracted := extracted;
  FEntries := entries;
  FRoot := root;
  FFold := fold;
  SetLength(FKeys, Length(entries));
  for i := 0 to Length(entries) - 1 do
    FKeys[i] := PathKey(entries[i].Name, fold);
  SortPathKeys(FKeys, FOrder);
  SetLength(FMemo, Length(entries));
end;

{ Whether link entry e is there to be followed. }
function TLinkWalker.Present(e: Integer): Boolean;
begin
  Result := (not FExtracted) or
    EntryIsSymlinkNoFollow(JoinPath(FRoot, FEntries[e].Name));
end;

procedure TLinkWalker.Push(var stack: TLinkStack; const node: TLinkNode);
begin
  if stack.Count >= Length(stack.Nodes) then
    SetLength(stack.Nodes, 2 * stack.Count + 8);
  stack.Nodes[stack.Count] := node;
  Inc(stack.Count);
end;

function TLinkWalker.Child(const node: TLinkNode;
  const name: string): TLinkNode;
var
  want: string;
  start: Integer;

  { Order of the path component at "start" of a key relative to "want". }
  function Cmp(k: Integer): Integer;
  var
    p, i, n: Integer;
    key: string;
  begin
    key := FKeys[FOrder[k]];
    n := Length(key);
    p := start;
    for i := 1 to Length(want) do
    begin
      if (p > n) or (key[p] = #1) then Exit(-1);
      if key[p] <> want[i] then Exit(Ord(key[p]) - Ord(want[i]));
      Inc(p);
    end;
    if (p > n) or (key[p] = #1) then
      Result := 0
    else
      Result := 1;
  end;

  function Bound(lo, hi, limit: Integer): Integer;
  var
    mid: Integer;
  begin
    while lo < hi do
    begin
      mid := lo + (hi - lo) div 2;
      if Cmp(mid) < limit then
        lo := mid + 1
      else
        hi := mid;
    end;
    Result := lo;
  end;

begin
  want := PathKey(name, FFold);
  if node.KeyLen = 0 then
    start := 1
  else
    start := node.KeyLen + 2;
  Result.Lo := Bound(node.Lo, node.Hi, 0);
  Result.Hi := Bound(Result.Lo, node.Hi, 1);
  Result.KeyLen := start - 1 + Length(want);
  Result.IsDir := False;
  Result.Name := name;
end;

function TLinkWalker.ExactEntry(const node: TLinkNode): Integer;
begin
  Result := -1;
  if (node.Lo < node.Hi) and (Length(FKeys[FOrder[node.Lo]]) = node.KeyLen) then
    Result := FOrder[node.Lo];
end;

function TLinkWalker.DiskPath(const stack: TLinkStack;
  const name: string): string;
var
  i: Integer;
begin
  Result := FRoot;
  for i := 1 to stack.Count - 1 do   { node 0 is the root itself }
    Result := JoinPath(Result, stack.Nodes[i].Name);
  Result := JoinPath(Result, name);
end;

{ Follow the target of symlink entry idx, starting at its parent (the stack on
  entry) and leaving the stack where it leads. }
function TLinkWalker.Walk(idx, depth: Integer; var stack: TLinkStack;
  out hops: Integer; out looped, tooDeep: Boolean): TLinkVerdict;

  { The walk stops here for good.  Where the rest of the target would go is
    unknown, and one of the links on the way may not be created, so a ".."
    anywhere is not to be trusted. }
  function Loops(sofar: TLinkVerdict): TLinkVerdict;
  begin
    looped := True;
    if (sofar = lvUnbacked) or
       (Pos('/../', '/' + FEntries[idx].SymlinkTarget + '/') > 0) then
      Result := lvUnbacked
    else
      Result := lvLoop;
  end;

var
  target, comp, path: string;
  i, start, j, e: Integer;
  node: TLinkNode;
  r: TLinkVerdict;
  inDir: Boolean;
begin
  Result := lvOk;
  hops := 0;
  looped := False;
  tooDeep := False;
  target := FEntries[idx].SymlinkTarget;
  start := 1;
  for i := 1 to Length(target) + 1 do
  begin
    if (i <= Length(target)) and (target[i] <> '/') then Continue;
    comp := Copy(target, start, i - start);
    start := i + 1;
    if (comp = '') or (comp = '.') then Continue;
    if comp = '..' then
    begin
      if stack.Count <= 1 then Exit(lvEscape);
      if not stack.Nodes[stack.Count - 1].IsDir then Result := lvUnbacked;
      Dec(stack.Count);
      Continue;
    end;
    inDir := stack.Nodes[stack.Count - 1].IsDir;
    node := Child(stack.Nodes[stack.Count - 1], comp);
    e := ExactEntry(node);
    if (e >= 0) and (FEntries[e].Kind = CONTAINER_KIND_SYMLINK) and
       Present(e) then
    begin
      r := Resolve(e, depth + 1, looped, tooDeep);
      if r >= lvEscape then Exit(r);
      if looped or tooDeep then Exit(Loops(Result));
      Inc(hops, 1 + FMemo[e].Hops);
      if hops >= LINK_MAX_HOPS then Exit(Loops(Result));
      if r > Result then Result := r;
      stack.Count := 0;
      for j := 0 to FMemo[e].Stack.Count - 1 do
        Push(stack, FMemo[e].Stack.Nodes[j]);
      Continue;
    end;
    if e >= 0 then
      node.IsDir := FEntries[e].Kind = CONTAINER_KIND_DIR
    else if node.Lo < node.Hi then
      node.IsDir := True
    else if (FRoot <> '') and inDir then
    begin
      path := DiskPath(stack, comp);
      if EntryIsSymlinkNoFollow(path) then
      begin
        DiskLink := path;
        Exit(lvDiskLink);
      end;
      node.IsDir := EntryIsDirectory(path);
    end;
    { only reachable through links: the lexical check caps a target alone }
    if stack.Count > CONTAINER_MAX_PATH_COMPONENTS then Exit(lvEscape);
    Push(stack, node);
  end;
end;

{ Memoised verdict of one link.  depth > 0: another link goes through it, so
  where it leads is kept.  tooDeep: the chain that led here is longer than any
  lookup follows. }
function TLinkWalker.Resolve(idx, depth: Integer;
  out looped, tooDeep: Boolean): TLinkVerdict;
var
  stack: TLinkStack;
  node: TLinkNode;
  name: string;
  i, start, hops: Integer;
begin
  looped := False;
  tooDeep := False;
  if FMemo[idx].State = 1 then
  begin
    looped := True;
    Exit(lvLoop);
  end;
  if (FMemo[idx].State = 2) and ((depth = 0) or FMemo[idx].Looped or
     (FMemo[idx].Verdict >= lvEscape) or (FMemo[idx].Stack.Count > 0)) then
  begin
    looped := FMemo[idx].Looped;
    Exit(FMemo[idx].Verdict);
  end;
  if depth > LINK_MAX_HOPS then
  begin
    tooDeep := True;
    Exit(lvLoop);
  end;
  FMemo[idx].State := 1;
  stack.Nodes := nil;
  stack.Count := 0;
  node.Lo := 0;
  node.Hi := Length(FOrder);
  node.KeyLen := 0;
  node.IsDir := True;
  node.Name := '';
  Push(stack, node);
  name := FEntries[idx].Name;
  start := 1;
  for i := 1 to Length(name) do   { the directories above the link }
    if name[i] = '/' then
    begin
      node := Child(stack.Nodes[stack.Count - 1], Copy(name, start, i - start));
      node.IsDir := True;
      Push(stack, node);
      start := i + 1;
    end;
  Result := Walk(idx, depth, stack, hops, looped, tooDeep);
  if tooDeep and (depth > 0) then
  begin
    FMemo[idx].State := 0;   { judged again on its own later }
    Exit;
  end;
  tooDeep := False;
  FMemo[idx].State := 2;
  FMemo[idx].Verdict := Result;
  FMemo[idx].Looped := looped;
  FMemo[idx].Hops := hops;
  if depth > 0 then FMemo[idx].Stack := stack;
end;

procedure CheckSymlinkTree(const entries: TContainerEntries;
  const root: string; out verdicts: TLinkVerdicts; out diskLink: string;
  extracted: Boolean);
var
  walker: TLinkWalker;
  fold, looped, tooDeep, any: Boolean;
  i: Integer;
  r: TLinkVerdict;
begin
  diskLink := '';
  verdicts := nil;
  SetLength(verdicts, Length(entries));
  any := False;
  for i := 0 to Length(entries) - 1 do
  begin
    verdicts[i] := lvOk;
    if entries[i].Kind = CONTAINER_KIND_SYMLINK then any := True;
  end;
  if not any then Exit;
  for fold := False to True do
  begin
    walker := TLinkWalker.Create(entries, root, fold, extracted);
    try
      for i := 0 to Length(entries) - 1 do
        if entries[i].Kind = CONTAINER_KIND_SYMLINK then
        begin
          r := walker.Resolve(i, 0, looped, tooDeep);
          if r > verdicts[i] then verdicts[i] := r;
        end;
      if diskLink = '' then diskLink := walker.DiskLink;
    finally
      walker.Free;
    end;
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

function DecodeMTimeSec(raw: QWord; out sec: Int64): Boolean;
const
  MIN_ABS = QWord(62135596800);
  MAX_SEC = QWord(253402300799);
var
  mag: QWord;
begin
  Result := False;
  sec := 0;
  if raw >= QWord($8000000000000000) then
  begin
    mag := (not raw) + 1;
    if (mag = 0) or (mag > MIN_ABS) then Exit;
    sec := -Int64(mag);
  end
  else
  begin
    if raw > MAX_SEC then Exit;
    sec := Int64(raw);
  end;
  Result := True;
end;

function ValidateEntryMetadata(const e: TContainerEntry; metadataFeatures: LongWord;
  out errMsg: string): Boolean;
var
  attrs: TXattrList;
  blobErr: string;
begin
  Result := False;
  errMsg := '';
  if (e.MtimeNsec > 999999999) or
     (e.MtimeSec < METADATA_MIN_MTIME_SEC) or
     (e.MtimeSec > METADATA_MAX_MTIME_SEC) then
  begin
    errMsg := 'invalid metadata timestamp';
    Exit;
  end;
  case e.Kind of
    CONTAINER_KIND_DIR:
      if (e.Mode and not LongWord($3FF)) <> 0 then
      begin
        errMsg := 'invalid directory mode in metadata';
        Exit;
      end;
    CONTAINER_KIND_FILE, CONTAINER_KIND_HARDLINK:
      if (e.Mode and not LongWord($1FF)) <> 0 then
      begin
        errMsg := 'invalid file mode in metadata';
        Exit;
      end;
    CONTAINER_KIND_SYMLINK:
      if e.Mode <> 0 then
      begin
        errMsg := 'invalid symlink mode in metadata';
        Exit;
      end;
  else
    begin
      errMsg := 'invalid entry kind for metadata';
      Exit;
    end;
  end;
  if (metadataFeatures and METADATA_FEATURE_OWNER) = 0 then
  begin
    if (e.Uid <> 0) or (e.Gid <> 0) then
    begin
      errMsg := 'owner metadata without owner feature';
      Exit;
    end;
  end
  else if (e.Uid = $FFFFFFFF) or (e.Gid = $FFFFFFFF) then
  begin
    errMsg := 'invalid owner id in metadata';
    Exit;
  end;
  if (metadataFeatures and METADATA_FEATURE_XATTR) = 0 then
  begin
    if e.XattrBlob <> '' then
    begin
      errMsg := 'xattr metadata without xattr feature';
      Exit;
    end;
  end
  else
  begin
    if Length(e.XattrBlob) > METADATA_MAX_BLOB then
    begin
      errMsg := 'extended attribute metadata is too large';
      Exit;
    end;
    if e.XattrBlob <> '' then
      if not ParseXattrBlob(e.XattrBlob, attrs, blobErr) then
      begin
        errMsg := blobErr;
        Exit;
      end;
  end;
  if (metadataFeatures and METADATA_FEATURE_HARDLINK) = 0 then
  begin
    if e.LinkId <> 0 then
    begin
      errMsg := 'hardlink metadata without hardlink feature';
      Exit;
    end;
  end;
  if e.Kind = CONTAINER_KIND_HARDLINK then
  begin
    if e.LinkId = 0 then
    begin
      errMsg := 'hardlink entry without link group';
      Exit;
    end;
  end
  else if (e.Kind <> CONTAINER_KIND_FILE) and (e.LinkId <> 0) then
  begin
    errMsg := 'unexpected link group on non-file entry';
    Exit;
  end;
  if (e.Kind <> CONTAINER_KIND_SYMLINK) and (e.SymlinkTarget <> '') then
  begin
    errMsg := 'symlink target on non-symlink entry';
    Exit;
  end;
  Result := True;
end;

function ValidateHardlinkGroups(const entries: TContainerEntries;
  out errMsg: string): Boolean;
var
  sl: TStringList;
  counts: array of Integer;
  i, idx, canon: Integer;
  key: string;
  e, ce: TContainerEntry;
begin
  Result := False;
  errMsg := '';
  sl := TStringList.Create;
  counts := nil;
  try
    sl.Sorted := True;
    sl.CaseSensitive := True;
    SetLength(counts, Length(entries));
    for i := 0 to High(entries) do
      if (entries[i].Kind = CONTAINER_KIND_FILE) and (entries[i].LinkId <> 0) then
      begin
        key := IntToStr(entries[i].LinkId);
        if sl.Find(key, idx) then
        begin
          errMsg := 'duplicate hardlink group ' + key;
          Exit;
        end;
        sl.AddObject(key, TObject(PtrInt(i)));
      end;
    for i := 0 to High(entries) do
    begin
      e := entries[i];
      if e.Kind <> CONTAINER_KIND_HARDLINK then Continue;
      key := IntToStr(e.LinkId);
      if not sl.Find(key, idx) then
      begin
        errMsg := 'hardlink group ' + key + ' has no base file';
        Exit;
      end;
      canon := PtrInt(sl.Objects[idx]);
      ce := entries[canon];
      if (e.Size <> ce.Size) or (not DigestsEqual(e.Sha256, ce.Sha256)) then
      begin
        errMsg := 'hardlink size or hash mismatch';
        Exit;
      end;
      if (e.Mode <> ce.Mode) or (e.Uid <> ce.Uid) or (e.Gid <> ce.Gid) or
         (e.MtimeSec <> ce.MtimeSec) or (e.MtimeNsec <> ce.MtimeNsec) or
         (e.XattrBlob <> ce.XattrBlob) then
      begin
        errMsg := 'hardlink metadata mismatch';
        Exit;
      end;
      Inc(counts[canon]);
    end;
    for i := 0 to High(entries) do
      if (entries[i].Kind = CONTAINER_KIND_FILE) and
         (entries[i].LinkId <> 0) and (counts[i] < 1) then
      begin
        errMsg := 'hardlink group without links';
        Exit;
      end;
    Result := True;
  finally
    sl.Free;
  end;
end;

type
  TManifestBuffer = record
    Data: string;
    Len: SizeInt;
    Max: SizeInt;
  end;
  PManifestBuffer = ^TManifestBuffer;

function ManifestWriteCb(user_data: Pointer; data: PByte; len: csize_t): cint; cdecl;
var
  m: PManifestBuffer;
  need, cap: SizeInt;
begin
  m := PManifestBuffer(user_data);
  if len = 0 then Exit(cint(LOLY_OK));
  if (len > csize_t(m^.Max)) or (m^.Len > m^.Max - SizeInt(len)) then
    Exit(cint(LOLY_ERR_FILE));
  need := m^.Len + SizeInt(len);
  if need > Length(m^.Data) then
  begin
    cap := 2 * Length(m^.Data);
    if cap < need then cap := need;
    if cap > m^.Max then cap := m^.Max;
    try
      SetLength(m^.Data, cap);
    except
      { C frames above: the exception stops here }
      Exit(cint(LOLY_ERR_FILE));
    end;
  end;
  Move(data^, m^.Data[m^.Len + 1], len);
  m^.Len := need;
  Result := cint(LOLY_OK);
end;

function PackManifest(const raw: string; out stored: string;
  out errMsg: string): Boolean;
var
  inp: TlolyInput;
  sink: TlolySink;
  opts: TlolyEncOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  buf: TManifestBuffer;
  pos: SizeInt;
  i: Integer;
  prefix: string;
begin
  Result := False;
  stored := '';
  errMsg := '';
  buf.Data := '';
  buf.Len := 0;
  buf.Max := SizeInt(CONTAINER_MAX_MANIFEST_SIZE);
  InitInput(inp);
  inp.kind := LOLY_IN_BUFFER;
  inp.data := PByte(PAnsiChar(raw));
  inp.size := csize_t(Length(raw));
  InitSink(sink);
  sink.write := @ManifestWriteCb;
  sink.user_data := @buf;
  InitEncOptions(opts);
  opts.threads := 1;   { the same bytes on every machine }
  InitStats(stats);
  InitError(cerr);
  if loly_encode(@inp, @sink, @opts, @stats, @cerr) <> LOLY_OK then
  begin
    errMsg := 'cannot compress the manifest';
    Exit;
  end;
  SetLength(prefix, CONTAINER_PACKED_MANIFEST_PREFIX);
  for i := 0 to 3 do
    prefix[i + 1] := CONTAINER_PACKED_MANIFEST_MAGIC[i];
  pos := 4;
  PutU32(prefix, pos, 0);
  PutU64(prefix, pos, QWord(Length(raw)));
  stored := prefix + Copy(buf.Data, 1, buf.Len);
  if QWord(Length(stored)) > CONTAINER_MAX_MANIFEST_SIZE then
  begin
    errMsg := 'manifest too large';
    stored := '';
    Exit;
  end;
  Result := True;
end;

function UnpackManifest(const stored: string; out raw: string;
  out errMsg: string): Boolean;
var
  inp: TlolyInput;
  sink: TlolySink;
  opts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  buf: TManifestBuffer;
  pos: SizeInt;
  zero: LongWord;
  rawSize: QWord;
  i: Integer;
begin
  Result := False;
  raw := '';
  errMsg := 'malformed container: bad compressed manifest';
  if Length(stored) <= CONTAINER_PACKED_MANIFEST_PREFIX then Exit;
  for i := 0 to 3 do
    if stored[i + 1] <> CONTAINER_PACKED_MANIFEST_MAGIC[i] then Exit;
  pos := 4;
  if not TakeU32(stored, pos, zero) or not TakeU64(stored, pos, rawSize) then Exit;
  if (zero <> 0) or (rawSize < CONTAINER_MANIFEST_HEADER_SIZE_V4) or
     (rawSize > CONTAINER_MAX_MANIFEST_SIZE) then Exit;
  buf.Data := '';
  buf.Len := 0;
  buf.Max := SizeInt(rawSize);
  InitInput(inp);
  inp.kind := LOLY_IN_BUFFER;
  inp.data := PByte(PAnsiChar(stored)) + CONTAINER_PACKED_MANIFEST_PREFIX;
  inp.size := csize_t(Length(stored) - CONTAINER_PACKED_MANIFEST_PREFIX);
  InitSink(sink);
  sink.write := @ManifestWriteCb;
  sink.user_data := @buf;
  InitDecOptions(opts);
  opts.max_output := rawSize;
  opts.threads := 1;
  InitStats(stats);
  InitError(cerr);
  if loly_decode(@inp, @sink, @opts, @stats, @cerr) <> LOLY_OK then Exit;
  if QWord(buf.Len) <> rawSize then Exit;
  raw := Copy(buf.Data, 1, buf.Len);
  errMsg := '';
  Result := True;
end;

{ Every block must be exactly the concatenation of the slices that name it:
  no gap, no overlap, nothing outside. }
function ValidateSolidLayout(const cont: TContainer; out errMsg: string): Boolean;
var
  sl: TStringList;
  i, idx: Integer;
  b: QWord;
  e: TContainerEntry;
  next: array of QWord;
begin
  Result := False;
  errMsg := '';
  next := nil;
  SetLength(next, Length(cont.Blocks));
  sl := TStringList.Create;
  try
    { fixed-width "block offset" keys sort into data order }
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      e := cont.Entries[i];
      if (e.Kind <> CONTAINER_KIND_FILE) or (e.Size = 0) then Continue;
      b := e.StoredSize;
      if (b >= QWord(Length(cont.Blocks))) or
         (e.StoredOffset > cont.Blocks[b].RawSize) or
         (e.Size > cont.Blocks[b].RawSize - e.StoredOffset) then
      begin
        errMsg := 'malformed container: entry outside its solid block';
        Exit;
      end;
      sl.AddObject(HexStr(Int64(b), 8) + HexStr(Int64(e.StoredOffset), 16),
        TObject(PtrInt(i)));
    end;
    sl.CaseSensitive := True;
    sl.Sorted := False;
    sl.Sort;
    for idx := 0 to sl.Count - 1 do
    begin
      e := cont.Entries[PtrInt(sl.Objects[idx])];
      b := e.StoredSize;
      if e.StoredOffset <> next[b] then
      begin
        errMsg := 'malformed container: gap or overlap in a solid block';
        Exit;
      end;
      Inc(next[b], e.Size);
    end;
    for i := 0 to Length(cont.Blocks) - 1 do
      if next[i] <> cont.Blocks[i].RawSize then
      begin
        errMsg := 'malformed container: solid block size mismatch';
        Exit;
      end;
    Result := True;
  finally
    sl.Free;
  end;
end;

function ParseManifest(const data: string; containerVersion: LongWord;
  const trailerCount: QWord; var cont: TContainer; out errMsg: string): Boolean;
var
  verdicts: TLinkVerdicts;
  diskLink: string;
  pos: SizeInt;
  v32: LongWord;
  i, nameLen, offsetCount, headerSize, fixedSize: Integer;
  e: TContainerEntry;
  name, params, ver: string;
  manVersion, entryCount: LongWord;
  filterId, gParamsLen, gVerLen, eFilterId, eParamsLen, eVerLen: LongWord;
  metaPolicy, metaFeatures: LongWord;
  eMode, eUid, eGid, eLinkId, eMetaLen, eTargetLen, eMtimeNsec, metaRaw: LongWord;
  secRaw: QWord;
  eMtimeSec: Int64;
  eMetaBlob, eTarget, err2: string;
  isSolid, metaLayout: Boolean;
  blockCount: LongWord;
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
  else if containerVersion = CONTAINER_VERSION then
  begin
    headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V2;
    fixedSize := CONTAINER_ENTRY_FIXED_SIZE_V2;
    manVersion := 2;
  end
  else if containerVersion = CONTAINER_VERSION_V3 then
  begin
    headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V3;
    fixedSize := CONTAINER_ENTRY_FIXED_SIZE_V3;
    manVersion := 3;
  end
  else if containerVersion = CONTAINER_VERSION_SOLID then
  begin
    headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V4;
    fixedSize := CONTAINER_ENTRY_FIXED_SIZE_V3;
    manVersion := 4;
  end
  else
  begin
    errMsg := 'unsupported container version ' + IntToStr(containerVersion);
    Exit;
  end;
  isSolid := containerVersion = CONTAINER_VERSION_SOLID;
  metaLayout := isSolid or (containerVersion = CONTAINER_VERSION_V3);
  blockCount := 0;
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
  cont.MetadataPolicy := METADATA_NONE;
  cont.MetadataFeatures := 0;
  metaPolicy := METADATA_NONE;
  metaFeatures := 0;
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
    if metaLayout then
    begin
      if not TakeU32(data, pos, metaPolicy) or
         not TakeU32(data, pos, metaFeatures) or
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
      if not TakeU32(data, pos, metaRaw) or (metaRaw <> 0) then
      begin
        errMsg := 'malformed container: nonzero manifest reserved field';
        Exit;
      end;
      if (metaPolicy <> METADATA_BASIC) and (metaPolicy <> METADATA_FULL) and
         not (isSolid and (metaPolicy = METADATA_NONE) and (metaFeatures = 0)) then
      begin
        errMsg := 'malformed container: unsupported metadata policy ' +
          IntToStr(metaPolicy);
        Exit;
      end;
      if (metaFeatures and not LongWord(METADATA_ALL_FEATURES)) <> 0 then
      begin
        errMsg := 'malformed container: unsupported metadata features';
        Exit;
      end;
      if (metaPolicy <> METADATA_NONE) and
         ((metaFeatures and
           (METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE)) <>
          (METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE)) then
      begin
        errMsg := 'malformed container: incomplete metadata features';
        Exit;
      end;
      if (metaPolicy = METADATA_BASIC) and
         (metaFeatures <> (METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE)) then
      begin
        errMsg := 'malformed container: metadata policy basic with extra features';
        Exit;
      end;
      cont.MetadataPolicy := metaPolicy;
      cont.MetadataFeatures := metaFeatures;
    end;
    if isSolid then
    begin
      if not TakeU32(data, pos, blockCount) or
         not TakeU32(data, pos, v32) or (v32 <> 0) then
      begin
        errMsg := 'malformed container: bad solid block count';
        Exit;
      end;
      { every block holds at least one file }
      if blockCount > entryCount then
      begin
        errMsg := 'malformed container: too many solid blocks';
        Exit;
      end;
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

  if isSolid then
  begin
    { Blocks are contiguous and cover the whole payload. }
    if QWord(blockCount) * CONTAINER_BLOCK_RECORD_SIZE >
       QWord(Length(data) - pos) then
    begin
      errMsg := 'malformed container: truncated solid block table';
      Exit;
    end;
    SetLength(cont.Blocks, blockCount);
    prevEnd := CONTAINER_HEADER_SIZE;
    for i := 0 to Integer(blockCount) - 1 do
    begin
      if not TakeU64(data, pos, cont.Blocks[i].Offset) or
         not TakeU64(data, pos, cont.Blocks[i].StoredSize) or
         not TakeU64(data, pos, cont.Blocks[i].RawSize) then
      begin
        errMsg := 'malformed container: truncated solid block table';
        Exit;
      end;
      if (cont.Blocks[i].Offset <> prevEnd) or
         (cont.Blocks[i].StoredSize = 0) or (cont.Blocks[i].RawSize = 0) or
         (cont.Blocks[i].StoredSize > cont.ManifestOffset - prevEnd) then
      begin
        errMsg := 'malformed container: solid block out of bounds';
        Exit;
      end;
      Inc(prevEnd, cont.Blocks[i].StoredSize);
    end;
    if prevEnd <> cont.ManifestOffset then
    begin
      errMsg := 'malformed container: solid blocks do not fill the payload';
      Exit;
    end;
  end;

  SetLength(cont.Entries, entryCount);
  for i := 0 to Integer(entryCount) - 1 do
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
    e.XattrBlob := '';
    e.SymlinkTarget := '';
    eMode := 0;
    eUid := 0;
    eGid := 0;
    eMtimeSec := 0;
    eMtimeNsec := 0;
    eLinkId := 0;
    eMetaLen := 0;
    eTargetLen := 0;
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
    if metaLayout then
    begin
      if not TakeU32(data, pos, eMode) or
         not TakeU32(data, pos, eUid) or
         not TakeU32(data, pos, eGid) or
         not TakeU64(data, pos, secRaw) or
         not TakeU32(data, pos, eMtimeNsec) or
         not TakeU32(data, pos, eLinkId) or
         not TakeU32(data, pos, eMetaLen) or
         not TakeU32(data, pos, eTargetLen) or
         not TakeU32(data, pos, metaRaw) then
      begin
        errMsg := 'malformed container: truncated entry header';
        Exit;
      end;
      if metaRaw <> 0 then
      begin
        errMsg := 'malformed container: nonzero entry reserved field';
        Exit;
      end;
      if eMetaLen > LongWord(METADATA_MAX_BLOB) then
      begin
        errMsg := 'malformed container: extended attribute metadata is too large';
        Exit;
      end;
      if eTargetLen > LongWord(METADATA_MAX_SYMLINK_TARGET) then
      begin
        errMsg := 'malformed container: symlink target is too long';
        Exit;
      end;
      if not DecodeMTimeSec(secRaw, eMtimeSec) then
      begin
        errMsg := 'malformed container: invalid metadata timestamp';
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
    eMetaBlob := '';
    eTarget := '';
    if metaLayout then
    begin
      if QWord(pos) + QWord(eMetaLen) + QWord(eTargetLen) >
         QWord(Length(data)) then
      begin
        errMsg := 'malformed container: truncated entry metadata';
        Exit;
      end;
      if eMetaLen > 0 then
      begin
        eMetaBlob := Copy(data, pos + 1, SizeInt(eMetaLen));
        Inc(pos, SizeInt(eMetaLen));
      end;
      if eTargetLen > 0 then
      begin
        eTarget := Copy(data, pos + 1, SizeInt(eTargetLen));
        Inc(pos, SizeInt(eTargetLen));
      end;
    end;
    e.Name := name;
    e.FilterKind := eFilterId;
    e.FilterParams := params;
    e.FilterVersion := ver;
    e.Mode := eMode;
    e.Uid := eUid;
    e.Gid := eGid;
    e.MtimeSec := eMtimeSec;
    e.MtimeNsec := eMtimeNsec;
    e.LinkId := eLinkId;
    e.XattrBlob := eMetaBlob;
    e.SymlinkTarget := eTarget;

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
      if metaLayout and (eTargetLen <> 0) then
      begin
        errMsg := 'malformed container: directory entry with symlink target';
        Exit;
      end;
    end
    else if e.Kind = CONTAINER_KIND_FILE then
    begin
      if isSolid then
      begin
        if e.Method <> CONTAINER_METHOD_SOLID then
        begin
          errMsg := 'malformed container: unsupported entry method ' +
            IntToStr(e.Method);
          Exit;
        end;
        { slices are checked against the blocks once all are read; an empty
          file belongs to no block }
        if (e.Size = 0) and ((e.StoredOffset <> 0) or (e.StoredSize <> 0) or
           not DigestsEqual(e.Sha256, Sha256OfString(''))) then
        begin
          errMsg := 'malformed container: invalid empty file entry';
          Exit;
        end;
      end
      else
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
      if metaLayout and (eTargetLen <> 0) then
      begin
        errMsg := 'malformed container: file entry with symlink target';
        Exit;
      end;
    end
    else if (e.Kind = CONTAINER_KIND_SYMLINK) and metaLayout then
    begin
      if (cont.MetadataPolicy <> METADATA_FULL) or
         ((cont.MetadataFeatures and METADATA_FEATURE_SYMLINK) = 0) then
      begin
        errMsg := 'malformed container: symlink entry without symlink metadata feature';
        Exit;
      end;
      if (e.Size <> 0) or (e.StoredOffset <> 0) or (e.StoredSize <> 0) or
         (e.Method <> CONTAINER_METHOD_NONE) then
      begin
        errMsg := 'malformed container: invalid symlink entry';
        Exit;
      end;
      if (eFilterId <> FILTER_NONE) or (eParamsLen <> 0) or (eVerLen <> 0) then
      begin
        errMsg := 'malformed container: symlink entry with filter metadata';
        Exit;
      end;
      if (e.Mode <> 0) or (e.XattrBlob <> '') or (e.LinkId <> 0) then
      begin
        errMsg := 'malformed container: invalid symlink metadata';
        Exit;
      end;
      if eTargetLen < 1 then
      begin
        errMsg := 'malformed container: empty symlink target';
        Exit;
      end;
      if not ValidateSymlinkTarget(e.Name, eTarget, err2) then
      begin
        errMsg := 'malformed container: unsafe symlink target: ' + err2;
        Exit;
      end;
      if not DigestsEqual(Sha256OfString(eTarget), e.Sha256) then
      begin
        errMsg := 'malformed container: symlink target hash mismatch';
        Exit;
      end;
    end
    else if (e.Kind = CONTAINER_KIND_HARDLINK) and metaLayout then
    begin
      if (cont.MetadataPolicy <> METADATA_FULL) or
         ((cont.MetadataFeatures and METADATA_FEATURE_HARDLINK) = 0) then
      begin
        errMsg := 'malformed container: hardlink entry without hardlink metadata feature';
        Exit;
      end;
      if (e.StoredOffset <> 0) or (e.StoredSize <> 0) or
         (e.Method <> CONTAINER_METHOD_NONE) then
      begin
        errMsg := 'malformed container: invalid hardlink entry';
        Exit;
      end;
      if (eFilterId <> FILTER_NONE) or (eParamsLen <> 0) or (eVerLen <> 0) then
      begin
        errMsg := 'malformed container: hardlink entry with filter metadata';
        Exit;
      end;
      if eTargetLen <> 0 then
      begin
        errMsg := 'malformed container: hardlink entry with symlink target';
        Exit;
      end;
    end
    else
    begin
      errMsg := 'malformed container: unknown entry kind ' + IntToStr(e.Kind);
      Exit;
    end;
    if metaLayout then
    begin
      if not ValidateEntryMetadata(e, cont.MetadataFeatures, err2) then
      begin
        errMsg := 'malformed container: ' + err2;
        Exit;
      end;
      if (cont.MetadataPolicy = METADATA_NONE) and
         ((e.Mode <> 0) or (e.MtimeSec <> 0) or (e.MtimeNsec <> 0)) then
      begin
        errMsg := 'malformed container: metadata without a metadata policy';
        Exit;
      end;
    end;
    cont.Entries[i] := e;
  end;
  if pos <> Length(data) then
  begin
    errMsg := 'malformed container: trailing manifest bytes';
    Exit;
  end;
  if not ValidateManifestPaths(cont, errMsg) then Exit;
  CheckSymlinkTree(cont.Entries, '', verdicts, diskLink);
  for i := 0 to Length(verdicts) - 1 do
    if verdicts[i] = lvEscape then
    begin
      errMsg := 'malformed container: unsafe symlink target: "' +
        cont.Entries[i].Name +
        '" escapes container root (or nests too deep) through another symlink';
      Exit;
    end;
  if metaLayout then
    if not ValidateHardlinkGroups(cont.Entries, err2) then
    begin
      errMsg := 'malformed container: ' + err2;
      Exit;
    end;

  if isSolid and not ValidateSolidLayout(cont, errMsg) then Exit;

  offsetCount := 0;
  idxs := nil;
  for i := 0 to Length(cont.Entries) - 1 do
    if (not isSolid) and (cont.Entries[i].Kind = CONTAINER_KIND_FILE) then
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
  hdr, trl, manifestData, rawManifest: string;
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
  cont.MetadataPolicy := METADATA_NONE;
  cont.MetadataFeatures := 0;
  cont.Blocks := nil;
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
  if (version <> CONTAINER_VERSION_V1) and (version <> CONTAINER_VERSION) and
     (version <> CONTAINER_VERSION_V3) and
     (version <> CONTAINER_VERSION_SOLID) then
  begin
    errMsg := 'unsupported container version ' + IntToStr(version);
    Exit;
  end;
  if version = CONTAINER_VERSION_V1 then
    minManSize := CONTAINER_MANIFEST_HEADER_SIZE_V1
  else if version = CONTAINER_VERSION_V3 then
    minManSize := CONTAINER_MANIFEST_HEADER_SIZE_V3
  else if version = CONTAINER_VERSION_SOLID then
    minManSize := CONTAINER_PACKED_MANIFEST_PREFIX + 1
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
    else if version = CONTAINER_VERSION_SOLID then
    begin
      if trl[i + 1] <> CONTAINER_END_MAGIC_V4[i] then
      begin
        errMsg := 'malformed or truncated container: bad trailer magic';
        Exit;
      end;
    end
    else if version = CONTAINER_VERSION_V3 then
    begin
      if trl[i + 1] <> CONTAINER_END_MAGIC_V3[i] then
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

  if version = CONTAINER_VERSION_SOLID then
  begin
    if not UnpackManifest(manifestData, rawManifest, errMsg) then Exit;
    manifestData := rawManifest;
  end;
  if not ParseManifest(manifestData, LongWord(version), entryCount, cont,
    errMsg) then
  begin
    cont.Entries := nil;
    cont.Blocks := nil;
    Exit;
  end;
  Result := True;
end;

function ReadContainerAtFd(fd: cint; fileSize: QWord; out cont: TContainer;
  out errMsg: string): Boolean;
begin
  Result := ReadContainerAtSource(ContainerSourceFromFd(fd, fileSize), cont, errMsg);
end;

function CheckContainerStream(const e: TContainerEntry;
  out errMsg: string): Boolean;
begin
  Result := False;
  errMsg := '';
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
  Result := True;
end;

function BuildContainerHeaderV(version: LongWord; out data: string): Boolean;
var
  pos: SizeInt;
  i: Integer;
begin
  Result := False;
  data := '';
  if (version <> CONTAINER_VERSION_V1) and (version <> CONTAINER_VERSION) and
     (version <> CONTAINER_VERSION_V3) and
     (version <> CONTAINER_VERSION_SOLID) then Exit;
  Result := True;
  SetLength(data, CONTAINER_HEADER_SIZE);
  FillChar(data[1], CONTAINER_HEADER_SIZE, 0);
  for i := 0 to 7 do
    data[i + 1] := CONTAINER_MAGIC[i];
  pos := 8;
  PutU32(data, pos, version);
  PutU32(data, pos, 0);
  PutU64(data, pos, CONTAINER_HEADER_SIZE);
  PutU64(data, pos, 0);
end;

function BuildContainerHeader(out data: string): Boolean;
begin
  Result := BuildContainerHeaderV(CONTAINER_VERSION, data);
end;

function EncodeMTimeSec(sec: Int64): QWord;
begin
  if sec < 0 then
    Result := QWord(0) - QWord(-sec)
  else
    Result := QWord(sec);
end;

function SerializeManifestAny(version, metadataPolicy, metadataFeatures: LongWord;
  const entries: TContainerEntries; const blocks: TContainerBlocks;
  const opt: TContainerOptions; const filter: TFilterInfo;
  out data: string; out errMsg: string): Boolean;
var
  verdicts: TLinkVerdicts;
  diskLink: string;
  metaLayout: Boolean;
  total, need: QWord;
  i, nameLen, paramsLen, verLen, metaLen, targetLen: Integer;
  pos: SizeInt;
  e: TContainerEntry;
  metaErr: string;
  headerSize, fixedSize: Integer;
begin
  Result := False;
  errMsg := '';
  data := '';
  metaLayout := (version = CONTAINER_VERSION_V3) or
    (version = CONTAINER_VERSION_SOLID);
  if (version = CONTAINER_VERSION_SOLID) and (metadataPolicy = METADATA_NONE) and
     (metadataFeatures = 0) then
  begin
    headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V4;
    fixedSize := CONTAINER_ENTRY_FIXED_SIZE_V3;
  end
  else if metaLayout then
  begin
    if version = CONTAINER_VERSION_SOLID then
      headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V4
    else
      headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V3;
    fixedSize := CONTAINER_ENTRY_FIXED_SIZE_V3;
    if (metadataPolicy <> METADATA_BASIC) and (metadataPolicy <> METADATA_FULL) then
    begin
      errMsg := 'unsupported metadata policy';
      Exit;
    end;
    if (metadataFeatures and not LongWord(METADATA_ALL_FEATURES)) <> 0 then
    begin
      errMsg := 'unsupported metadata features';
      Exit;
    end;
    if (metadataFeatures and
        (METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE)) <>
        (METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE) then
    begin
      errMsg := 'incomplete metadata features';
      Exit;
    end;
    if (metadataPolicy = METADATA_BASIC) and
       (metadataFeatures <> (METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE)) then
    begin
      errMsg := 'metadata policy basic with extra features';
      Exit;
    end;
  end
  else if version = CONTAINER_VERSION then
  begin
    headerSize := CONTAINER_MANIFEST_HEADER_SIZE_V2;
    fixedSize := CONTAINER_ENTRY_FIXED_SIZE_V2;
    if (metadataPolicy <> METADATA_NONE) or (metadataFeatures <> 0) then
    begin
      errMsg := 'metadata requires container version 3';
      Exit;
    end;
  end
  else
  begin
    errMsg := 'unsupported container version';
    Exit;
  end;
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
  CheckSymlinkTree(entries, '', verdicts, diskLink);
  for i := 0 to Length(verdicts) - 1 do
    if verdicts[i] >= lvEscape then
    begin
      errMsg := 'internal error: unsafe symlink target: ' + entries[i].Name;
      Exit;
    end;
  for i := 0 to Length(entries) - 1 do
  begin
    e := entries[i];
    if e.Flags <> 0 then
    begin
      errMsg := 'internal error: unsupported entry flags';
      Exit;
    end;
    if metaLayout then
    begin
      if (e.MtimeNsec > 999999999) or
         (e.MtimeSec < METADATA_MIN_MTIME_SEC) or
         (e.MtimeSec > METADATA_MAX_MTIME_SEC) then
      begin
        errMsg := 'internal error: invalid metadata timestamp';
        Exit;
      end;
      if e.Kind = CONTAINER_KIND_DIR then
      begin
        if (e.FilterKind <> FILTER_NONE) or (e.FilterParams <> '') or
           (e.FilterVersion <> '') then
        begin
          errMsg := 'internal error: directory entry with filter metadata';
          Exit;
        end;
        if e.SymlinkTarget <> '' then
        begin
          errMsg := 'internal error: directory entry with symlink target';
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
        if e.SymlinkTarget <> '' then
        begin
          errMsg := 'internal error: file entry with symlink target';
          Exit;
        end;
      end
      else if e.Kind = CONTAINER_KIND_SYMLINK then
      begin
        if (metadataPolicy <> METADATA_FULL) or
           ((metadataFeatures and METADATA_FEATURE_SYMLINK) = 0) then
        begin
          errMsg := 'internal error: symlink entry without symlink feature';
          Exit;
        end;
        if (e.FilterKind <> FILTER_NONE) or (e.FilterParams <> '') or
           (e.FilterVersion <> '') then
        begin
          errMsg := 'internal error: symlink entry with filter metadata';
          Exit;
        end;
        if (e.Size <> 0) or (e.StoredOffset <> 0) or (e.StoredSize <> 0) or
           (e.Method <> CONTAINER_METHOD_NONE) or (e.Mode <> 0) or
           (e.XattrBlob <> '') or (e.LinkId <> 0) then
        begin
          errMsg := 'internal error: invalid symlink entry';
          Exit;
        end;
        if not ValidateSymlinkTarget(e.Name, e.SymlinkTarget, metaErr) then
        begin
          errMsg := 'internal error: unsafe symlink target: ' + metaErr;
          Exit;
        end;
        if not DigestsEqual(Sha256OfString(e.SymlinkTarget), e.Sha256) then
        begin
          errMsg := 'internal error: symlink target hash mismatch';
          Exit;
        end;
      end
      else if e.Kind = CONTAINER_KIND_HARDLINK then
      begin
        if (metadataPolicy <> METADATA_FULL) or
           ((metadataFeatures and METADATA_FEATURE_HARDLINK) = 0) then
        begin
          errMsg := 'internal error: hardlink entry without hardlink feature';
          Exit;
        end;
        if (e.FilterKind <> FILTER_NONE) or (e.FilterParams <> '') or
           (e.FilterVersion <> '') then
        begin
          errMsg := 'internal error: hardlink entry with filter metadata';
          Exit;
        end;
        if (e.StoredOffset <> 0) or (e.StoredSize <> 0) or
           (e.Method <> CONTAINER_METHOD_NONE) or (e.SymlinkTarget <> '') then
        begin
          errMsg := 'internal error: invalid hardlink entry';
          Exit;
        end;
      end
      else
      begin
        errMsg := 'internal error: unknown entry kind';
        Exit;
      end;
      if not ValidateEntryMetadata(e, metadataFeatures, metaErr) then
      begin
        errMsg := 'internal error: ' + metaErr;
        Exit;
      end;
    end
    else
    begin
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
  end;
  if metaLayout and not ValidateHardlinkGroups(entries, metaErr) then
  begin
    errMsg := 'internal error: ' + metaErr;
    Exit;
  end;
  total := headerSize;
  need := QWord(Length(filter.Params)) + QWord(Length(filter.Version));
  if total > High(QWord) - need then
  begin
    errMsg := 'manifest too large';
    Exit;
  end;
  Inc(total, need);
  Inc(total, QWord(Length(blocks)) * CONTAINER_BLOCK_RECORD_SIZE);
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
    metaLen := Length(e.XattrBlob);
    targetLen := Length(e.SymlinkTarget);
    if (paramsLen > FILTER_MAX_PARAMS_LEN) or
       (verLen > FILTER_MAX_VERSION_LEN) then
    begin
      errMsg := 'entry filter metadata is too long';
      Exit;
    end;
    if metaLayout then
    begin
      if metaLen > METADATA_MAX_BLOB then
      begin
        errMsg := 'entry extended attribute metadata is too large';
        Exit;
      end;
      if targetLen > METADATA_MAX_SYMLINK_TARGET then
      begin
        errMsg := 'entry symlink target is too long';
        Exit;
      end;
    end
    else
    begin
      metaLen := 0;
      targetLen := 0;
    end;
    need := QWord(fixedSize) + QWord(nameLen) + QWord(paramsLen) +
      QWord(verLen) + QWord(metaLen) + QWord(targetLen);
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
  PutU32(data, pos, version); { manifest version matches container version }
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
  if metaLayout then
  begin
    PutU32(data, pos, metadataPolicy);
    PutU32(data, pos, metadataFeatures);
    PutU32(data, pos, 0); { reserved3 }
    PutU32(data, pos, 0); { reserved4 }
  end;
  if version = CONTAINER_VERSION_SOLID then
  begin
    PutU32(data, pos, LongWord(Length(blocks)));
    PutU32(data, pos, 0); { reserved5 }
  end;
  if pos <> headerSize then
  begin
    errMsg := 'internal error: manifest header size';
    Exit;
  end;
  PutBytes(data, pos, filter.Params, Length(filter.Params));
  PutBytes(data, pos, filter.Version, Length(filter.Version));
  for i := 0 to Length(blocks) - 1 do
  begin
    PutU64(data, pos, blocks[i].Offset);
    PutU64(data, pos, blocks[i].StoredSize);
    PutU64(data, pos, blocks[i].RawSize);
  end;

  for i := 0 to Length(entries) - 1 do
  begin
    e := entries[i];
    nameLen := Length(e.Name);
    paramsLen := Length(e.FilterParams);
    verLen := Length(e.FilterVersion);
    metaLen := 0;
    targetLen := 0;
    if metaLayout then
    begin
      metaLen := Length(e.XattrBlob);
      targetLen := Length(e.SymlinkTarget);
    end;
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
    if metaLayout then
    begin
      PutU32(data, pos, e.Mode);
      PutU32(data, pos, e.Uid);
      PutU32(data, pos, e.Gid);
      PutU64(data, pos, EncodeMTimeSec(e.MtimeSec));
      PutU32(data, pos, e.MtimeNsec);
      PutU32(data, pos, e.LinkId);
      PutU32(data, pos, LongWord(metaLen));
      PutU32(data, pos, LongWord(targetLen));
      PutU32(data, pos, 0); { reserved }
    end;
    PutBytes(data, pos, e.Name, nameLen);
    PutBytes(data, pos, e.FilterParams, paramsLen);
    PutBytes(data, pos, e.FilterVersion, verLen);
    if metaLayout then
    begin
      PutBytes(data, pos, e.XattrBlob, metaLen);
      PutBytes(data, pos, e.SymlinkTarget, targetLen);
    end;
  end;
  if SizeInt(pos) <> Length(data) then
  begin
    errMsg := 'internal error: manifest size mismatch';
    Exit;
  end;
  Result := True;
end;

function SerializeManifestV(version, metadataPolicy, metadataFeatures: LongWord;
  const entries: TContainerEntries; const opt: TContainerOptions;
  const filter: TFilterInfo; out data: string; out errMsg: string): Boolean;
begin
  data := '';
  if version = CONTAINER_VERSION_SOLID then
  begin
    errMsg := 'unsupported container version';
    Exit(False);
  end;
  Result := SerializeManifestAny(version, metadataPolicy, metadataFeatures,
    entries, nil, opt, filter, data, errMsg);
end;

function SerializeManifestSolid(metadataPolicy, metadataFeatures: LongWord;
  const entries: TContainerEntries; const blocks: TContainerBlocks;
  const opt: TContainerOptions; const filter: TFilterInfo;
  out data: string; out errMsg: string): Boolean;
var
  raw: string;
begin
  data := '';
  Result := SerializeManifestAny(CONTAINER_VERSION_SOLID, metadataPolicy,
    metadataFeatures, entries, blocks, opt, filter, raw, errMsg) and
    PackManifest(raw, data, errMsg);
end;

function SerializeManifest(const entries: TContainerEntries;
  const opt: TContainerOptions; const filter: TFilterInfo;
  out data: string; out errMsg: string): Boolean;
begin
  Result := SerializeManifestV(CONTAINER_VERSION, METADATA_NONE, 0, entries,
    opt, filter, data, errMsg);
end;

function BuildContainerTrailerV(version: LongWord; manifestOffset, manifestSize,
  totalSize, entryCount: QWord; const manifestSha: TSha256Digest;
  out data: string): Boolean;
var
  pos: SizeInt;
  i: Integer;
begin
  Result := False;
  data := '';
  if (version <> CONTAINER_VERSION_V1) and (version <> CONTAINER_VERSION) and
     (version <> CONTAINER_VERSION_V3) and
     (version <> CONTAINER_VERSION_SOLID) then Exit;
  Result := True;
  SetLength(data, CONTAINER_TRAILER_SIZE);
  FillChar(data[1], CONTAINER_TRAILER_SIZE, 0);
  for i := 0 to 7 do
  begin
    if version = CONTAINER_VERSION_V1 then
      data[i + 1] := CONTAINER_END_MAGIC_V1[i]
    else if version = CONTAINER_VERSION_V3 then
      data[i + 1] := CONTAINER_END_MAGIC_V3[i]
    else if version = CONTAINER_VERSION_SOLID then
      data[i + 1] := CONTAINER_END_MAGIC_V4[i]
    else
      data[i + 1] := CONTAINER_END_MAGIC_V2[i];
  end;
  pos := 8;
  PutU64(data, pos, manifestOffset);
  PutU64(data, pos, manifestSize);
  PutU64(data, pos, totalSize);
  PutU64(data, pos, entryCount);
  PutDigest(data, pos, manifestSha);
  PutU64(data, pos, 0);
end;

function BuildContainerTrailer(manifestOffset, manifestSize, totalSize,
  entryCount: QWord; const manifestSha: TSha256Digest;
  out data: string): Boolean;
begin
  Result := BuildContainerTrailerV(CONTAINER_VERSION, manifestOffset,
    manifestSize, totalSize, entryCount, manifestSha, data);
end;

end.
