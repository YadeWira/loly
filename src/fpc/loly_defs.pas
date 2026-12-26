{
  loly_defs -- shared constants and option types for the loly CLI.
  Part of loly, the open-source reconstruction of lolz v22c4b.
}
unit loly_defs;

{$mode objfpc}{$H+}

interface

uses
  SysUtils;

const
  LOLY_NAME = 'loly';
  LOLY_VERSION = '0.10.0';
  LOLY_FORMAT_NAME = 'lolz';
  LOLY_FORMAT_TAG = 'v22c4b';
  LOLY_FORMAT_NOTE = 'lolz v22c4b stream format';

  { Exit codes per the pack-algorithm family convention. }
  EXIT_OK = 0;
  EXIT_FILE_ERROR = 1;
  EXIT_USAGE_ERROR = 2;
  EXIT_INTERNAL_ERROR = 3;

  { Signal exits are 128 + signal number (130 SIGINT, 143 SIGTERM). }
  EXIT_SIGNAL_BASE = 128;

  { Without --max-output: x to a file or directory is limited by the free space
    of the destination; t and stdout output are unlimited.  This fixed cap is
    only the fallback of x when the free space cannot be queried. }
  DEFAULT_MAX_OUTPUT = QWord(256) * 1024 * 1024;

  { Encoder parameter ranges (mirrors docs/CLI.md and src/c/loly_dec.h). }
  MIN_DICT_SIZE = QWord(16) * 1024 * 1024;
  MAX_DICT_SIZE = QWord(2032) * 1024 * 1024;
  MIN_BLOCK_SIZE = QWord(2) * 1024 * 1024;
  MAX_BLOCK_SIZE = QWord(512) * 1024 * 1024;
  MAX_THREADS = 256;
  MAX_PARSER_PATHS = 256;
  MIN_OH = 8;
  MAX_OH = 14;
  DEFAULT_OH = 12;
  MIN_LDMF_MIN_LEN = 5;
  MAX_LDMF_MIN_LEN = 12;
  MIN_LDMF_MEMORY = 0;
  MAX_LDMF_MEMORY = 9;
  MIN_LDMF_PARSER = 0;
  MAX_LDMF_PARSER = 2;
  MAX_FBA = 4096;
  MAX_FBB = 4096;
  MIN_LEVEL = 1;
  MAX_LEVEL = 5;
  DEFAULT_LEVEL = 3;
  MAX_BENCH_RUNS = 1000;

  { Split streams (volumes, WP45, docs/CLI.md).  Part suffixes use at least
    three decimal digits (001..999, then 1000...) and contiguous numbering.
    --split accepts 1 KiB..1 TiB; a part set is capped at 100000 parts. }
  SPLIT_MIN_SIZE = QWord(1024);
  SPLIT_MAX_SIZE = QWord(1024) * 1024 * 1024 * 1024;
  SPLIT_MAX_PARTS = 100000;

  { Optional .llyc container dedup filters (WP40, docs/SREP.md). }
  FILTER_NONE = 0;
  FILTER_OSREP = 1;
  FILTER_SREP = 2;
  FILTER_MAX_PARAMS_LEN = 4096;
  FILTER_MAX_VERSION_LEN = 256;

  { Optional .llyc container metadata policy (WP44, docs/CONTAINER.md). }
  METADATA_NONE = 0;    { default: container version 2, no metadata }
  METADATA_BASIC = 1;   { version 3: mtime + permission bits }
  METADATA_FULL = 2;    { version 3: basic + owner/hardlinks/symlinks/xattrs }
  METADATA_FEATURE_MTIME = 1;
  METADATA_FEATURE_MODE = 2;
  METADATA_FEATURE_OWNER = 4;
  METADATA_FEATURE_HARDLINK = 8;
  METADATA_FEATURE_SYMLINK = 16;
  METADATA_FEATURE_XATTR = 32;
  METADATA_ALL_FEATURES = 63;
  METADATA_MAX_XATTR_NAME = 255;
  METADATA_MAX_XATTR_VALUE = 65536;
  METADATA_MAX_XATTR_COUNT = 64;
  METADATA_MAX_BLOB = 262144;
  METADATA_MAX_SYMLINK_TARGET = 4096;
  METADATA_MIN_MTIME_SEC = -62135596800;   { 0001-01-01 }
  METADATA_MAX_MTIME_SEC = 253402300799;   { 9999-12-31 }

  IO_CHUNK_SIZE = 65536;

type
  TCommand = (cmdNone, cmdAdd, cmdExtract, cmdTest, cmdInfo, cmdList,
              cmdBench, cmdSelftest);

  TProgressMode = (pmAuto, pmAlways, pmNever);

  TFilterInfo = record
    Kind: LongWord;       { FILTER_NONE, FILTER_OSREP or FILTER_SREP }
    Params: string;       { canonical filter parameters (empty for none) }
    Version: string;      { implementation/format version (empty for none) }
  end;

  TCodecOptions = record
    Level: Integer;        { -1 = preset default }
    DictSize: QWord;       { 0 = preset default }
    BlockSize: QWord;      { 0 = preset default }
    LMode: Integer;        { -1 = preset default; 0/1 }
    ParserPaths: Integer;  { -1 = preset default; 1..256 }
    LDMF: Integer;         { -1 = preset default; 0/1 }
    LDMFMinLen: Integer;   { -1 = preset default; 5..12 }
    LDMFMemory: Integer;   { -1 = preset default; 0..9 }
    LDMFParser: Integer;   { -1 = preset default; 0..2 }
    Detect: Integer;       { -1 = preset default; 0/1 }
    OH: Integer;           { -1 = preset default; 8..14 }
    OS_: Integer;          { -1 = preset default; 0..oh }
    FBA: Integer;          { -1 = preset default; 0..4096 }
    FBB: Integer;          { -1 = preset default; 0..4096 }
    Rolz: Boolean;         { --rolz: use match class 11 (header rt=1) }
    AnyGiven: Boolean;     { at least one codec option was given }
  end;

  TOptions = record
    Command: TCommand;
    Inputs: array of string;
    InputCount: Integer;

    Force: Boolean;
    DryRun: Boolean;
    Quiet: Boolean;
    Stats: Boolean;
    JsonOut: Boolean;
    Progress: TProgressMode;
    ProgressGiven: Boolean;
    NoVerify: Boolean;
    NoSync: Boolean;
    NoColor: Boolean;
    CleanTemps: Boolean;

    OutputArg: string;       { -o PATH }
    OutputGiven: Boolean;
    OutputDir: string;       { --output-dir=DIR }
    OutputDirGiven: Boolean;

    { a: --split=SIZE (0 = disabled) writes BASE.001, BASE.002, ... parts. }
    SplitSize: QWord;
    SplitGiven: Boolean;

    Threads: Integer;        { 0 = auto }
    ThreadsGiven: Boolean;
    MaxOutput: QWord;        { --max-output value; 0 = no limit / not given }
    MaxOutputGiven: Boolean;
    Runs: Integer;           { bench: default 3 }
    RunsGiven: Boolean;

    Codec: TCodecOptions;

    { .llyc container dedup filter selection (a: --osrep/--srep). }
    Filter: TFilterInfo;
    FilterSet: Boolean;     { --osrep or --srep was given explicitly }
    SrepPath: string;       { --srep-path=PATH (optional) }
    SrepPathGiven: Boolean;

    { Container entry selection (a: repeatable --include/--exclude globs). }
    Includes: array of string;
    IncludeCount: Integer;
    Excludes: array of string;
    ExcludeCount: Integer;

    { Container metadata policy (a: --metadata=none|basic|full; x: none). }
    MetadataMode: LongWord;
    MetadataGiven: Boolean;
    Solid: Boolean;          { a --solid: files share a stream per block }
    SolidBlock: QWord;       { most original bytes per block }
  end;

function CommandName(c: TCommand): string;
procedure InitOptions(out o: TOptions);
procedure AddInput(var o: TOptions; const s: string);
procedure AddInclude(var o: TOptions; const s: string);
procedure AddExclude(var o: TOptions; const s: string);

implementation

function CommandName(c: TCommand): string;
begin
  case c of
    cmdAdd: Result := 'a';
    cmdExtract: Result := 'x';
    cmdTest: Result := 't';
    cmdInfo: Result := 'info';
    cmdList: Result := 'list';
    cmdBench: Result := 'bench';
    cmdSelftest: Result := 'selftest';
  else
    Result := '';
  end;
end;

procedure InitOptions(out o: TOptions);
begin
  FillChar(o, SizeOf(o), 0);
  o.Command := cmdNone;
  o.Inputs := nil;
  o.InputCount := 0;
  o.Threads := 0;  { auto. Used by decoding only: for encoding, where more
                    streams cost ratio, ThreadsGiven decides }
  o.MaxOutput := 0;  { --max-output not given: see loly_commands }
  o.Runs := 3;
  o.Progress := pmAuto;
  o.ProgressGiven := False;
  o.Codec.Level := -1;
  o.Codec.DictSize := 0;
  o.Codec.BlockSize := 0;
  o.Codec.LMode := -1;
  o.Codec.ParserPaths := -1;
  o.Codec.LDMF := -1;
  o.Codec.LDMFMinLen := -1;
  o.Codec.LDMFMemory := -1;
  o.Codec.LDMFParser := -1;
  o.Codec.Detect := -1;
  o.Codec.OH := -1;
  o.Codec.OS_ := -1;
  o.Codec.FBA := -1;
  o.Codec.FBB := -1;
  o.Codec.Rolz := False;
  o.Codec.AnyGiven := False;
  o.Filter.Kind := FILTER_NONE;
  o.Filter.Params := '';
  o.Filter.Version := '';
  o.FilterSet := False;
  o.SrepPath := '';
  o.SrepPathGiven := False;
  o.Includes := nil;
  o.IncludeCount := 0;
  o.Excludes := nil;
  o.ExcludeCount := 0;
  o.MetadataMode := METADATA_NONE;
  o.MetadataGiven := False;
  o.Solid := False;
  o.SolidBlock := 0;
end;

procedure AddInput(var o: TOptions; const s: string);
var
  n: Integer;
begin
  n := o.InputCount;
  if n >= Length(o.Inputs) then
    SetLength(o.Inputs, n + 8);
  o.Inputs[n] := s;
  o.InputCount := n + 1;
end;

procedure AddInclude(var o: TOptions; const s: string);
var
  n: Integer;
begin
  n := o.IncludeCount;
  if n >= Length(o.Includes) then
    SetLength(o.Includes, n + 8);
  o.Includes[n] := s;
  o.IncludeCount := n + 1;
end;

procedure AddExclude(var o: TOptions; const s: string);
var
  n: Integer;
begin
  n := o.ExcludeCount;
  if n >= Length(o.Excludes) then
    SetLength(o.Excludes, n + 8);
  o.Excludes[n] := s;
  o.ExcludeCount := n + 1;
end;

end.
