{
  loly_capi -- FreePascal declarations for the C codec ABI in src/c/loly_dec.h.
  Keep field order and packing in sync with the C header.
}
unit loly_capi;

{$mode objfpc}{$H+}
{$PACKRECORDS C}

interface

uses
  SysUtils, ctypes, loly_defs;

const
  LOLY_ABI_VERSION = 2;

  LOLY_OK = 0;
  LOLY_ERR_FILE = 1;
  LOLY_ERR_USAGE = 2;
  LOLY_ERR_INTERNAL = 3;
  LOLY_ERR_NOT_IMPLEMENTED = 4;
  LOLY_ERR_CANCELLED = 5;

  LOLY_IN_NONE = 0;
  LOLY_IN_BUFFER = 1;
  LOLY_IN_FD = 2;
  LOLY_IN_FILE = 3;
  LOLY_IN_PATH = 4;

  LOLY_STAGE_INPUT = 0;
  LOLY_STAGE_HEADER = 1;
  LOLY_STAGE_DECODE = 2;
  LOLY_STAGE_ENCODE = 3;
  LOLY_STAGE_VERIFY = 4;
  LOLY_STAGE_OUTPUT = 5;
  LOLY_STAGE_DONE = 6;

  LOLY_DEC_F_NONE = 0;
  LOLY_DEC_F_TEST_ONLY = 1;

  LOLY_ENC_F_NONE = 0;
  LOLY_ENC_F_ROLZ = 1;

  LOLY_CAP_DECODE = 1;
  LOLY_CAP_ENCODE = 2;
  LOLY_CAP_INSPECT = 4;

type
  TlolyError = record
    status: cuint;
    code: cuint;
    message: array[0..255] of AnsiChar;
  end;
  PlolyError = ^TlolyError;

  TlolyInput = record
    struct_size: cuint;
    kind: cuint;
    data: PByte;
    size: csize_t;
    offset: csize_t;
    fd: cint;
    fp: Pointer;
    path: PAnsiChar;
  end;
  PlolyInput = ^TlolyInput;

  TlolyWriteFn = function(user_data: Pointer; data: PByte; len: csize_t): cint; cdecl;

  TlolySink = record
    struct_size: cuint;
    reserved: cuint;
    write: TlolyWriteFn;
    user_data: Pointer;
  end;
  PlolySink = ^TlolySink;

  TlolyProgress = record
    input_bytes: QWord;
    output_bytes: QWord;
    total_output: QWord;
    stage: cuint;
    reserved: cuint;
    { Appended in ABI 2 (0.3.0 live progress): total input size, input bytes
      fully processed so far, current pass and total passes. Keep in sync
      with loly_codec_progress_t in src/c/loly_dec.h. }
    total_input: QWord;
    processed_input: QWord;
    pass: cuint;
    pass_count: cuint;
  end;
  PlolyProgress = ^TlolyProgress;

  TlolyProgressFn = function(user_data: Pointer; progress: PlolyProgress): cint; cdecl;

  { Sequential stream reader callback for split volumes (loly_decode_stream /
    loly_inspect_stream); returns bytes supplied, 0 at EOF, or -1 on error. }
  TlolyStreamReadFn = function(user_data: Pointer; data: PByte;
    len: csize_t): Int64; cdecl;

  TlolyCodecStats = record
    struct_size: cuint;
    reserved: cuint;
    input_bytes: QWord;
    output_bytes: QWord;
    blocks: QWord;
    elapsed_us: QWord;
    peak_memory_bytes: QWord;
  end;
  PlolyCodecStats = ^TlolyCodecStats;

  TlolyDecOptions = record
    struct_size: cuint;
    flags: cuint;
    max_output: QWord;
    block_size_hint: QWord;
    progress: TlolyProgressFn;
    progress_user: Pointer;
    threads: cuint;
    reserved: array[0..2] of cuint;
  end;
  PlolyDecOptions = ^TlolyDecOptions;

  TlolyStreamInfo = record
    struct_size: cuint;
    format_version: cuint;
    original_size: QWord;
    stored_bytes: QWord;
    block_size: QWord;
    dict_size: QWord;
    flags: cuint;
    ldmf: cuint;
    lmode: cuint;
    threads: cuint;
    preview: array[0..255] of AnsiChar;
  end;
  PlolyStreamInfo = ^TlolyStreamInfo;

  TlolyEncOptions = record
    struct_size: cuint;
    flags: cuint;
    dict_size: QWord;
    block_size: QWord;
    progress: TlolyProgressFn;
    progress_user: Pointer;
    level: Integer;
    threads: Integer;
    lmode: Integer;
    parser_paths: Integer;
    ldmf: Integer;
    ldmf_min_len: Integer;
    ldmf_memory: Integer;
    ldmf_parser: Integer;
    detect: Integer;
    oh: Integer;
    os: Integer;
    fba: Integer;
    fbb: Integer;
    reserved: array[0..7] of cuint;
  end;
  PlolyEncOptions = ^TlolyEncOptions;

{ Exported from the C codec core (src/c/loly_dec.c and encoder modules). }
function loly_codec_version: PAnsiChar; cdecl; external;
function loly_codec_capabilities: cuint; cdecl; external;
function loly_decode(input: PlolyInput; sink: PlolySink; options: PlolyDecOptions;
  stats: PlolyCodecStats; error: PlolyError): cint; cdecl; external;
function loly_decode_stream(read_fn: TlolyStreamReadFn; user_data: Pointer;
  total_size: QWord; sink: PlolySink; options: PlolyDecOptions;
  stats: PlolyCodecStats; error: PlolyError): cint; cdecl; external;
function loly_inspect(input: PlolyInput; info: PlolyStreamInfo;
  error: PlolyError): cint; cdecl; external;
function loly_inspect_stream(read_fn: TlolyStreamReadFn; user_data: Pointer;
  total_size: QWord; info: PlolyStreamInfo; error: PlolyError): cint; cdecl; external;
function loly_encode(input: PlolyInput; sink: PlolySink; options: PlolyEncOptions;
  stats: PlolyCodecStats; error: PlolyError): cint; cdecl; external;
{ Directory for the encoder temporaries (UTF-8; empty = the default).  Not
  part of the library ABI. }
procedure lolz_tmp_set_dir(dir: PAnsiChar); cdecl; external;

{ Helpers. }
procedure InitError(var e: TlolyError);
function ErrorMessageOf(const e: TlolyError): string;
function StatusText(st: cint): string;
function StatusExitCode(st: cint): Integer;

{ True when an error message reports a failed allocation: the machine (or a
  32-bit address space) is too small, which is not a bug. }
function IsOutOfMemory(const msg: string): Boolean;

{ The optional size hint of a file or descriptor input: 0 (unknown) when a
  32-bit size_t cannot hold the size. }
function SizeHint(size: QWord): csize_t;

procedure InitInput(var inp: TlolyInput);
procedure InitSink(var s: TlolySink);
procedure InitStats(var s: TlolyCodecStats);
procedure InitDecOptions(var o: TlolyDecOptions);
procedure InitEncOptions(var o: TlolyEncOptions);
procedure InitStreamInfo(var i: TlolyStreamInfo);
function StreamInfoPreview(const i: TlolyStreamInfo): string;

implementation

procedure InitError(var e: TlolyError);
begin
  FillChar(e, SizeOf(e), 0);
end;

function ErrorMessageOf(const e: TlolyError): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to 255 do
  begin
    if e.message[i] = #0 then Break;
    Result := Result + e.message[i];
  end;
end;

function StatusText(st: cint): string;
begin
  case st of
    LOLY_OK: Result := 'ok';
    LOLY_ERR_FILE: Result := 'file error';
    LOLY_ERR_USAGE: Result := 'usage error';
    LOLY_ERR_INTERNAL: Result := 'internal error';
    LOLY_ERR_NOT_IMPLEMENTED: Result := 'not implemented';
    LOLY_ERR_CANCELLED: Result := 'cancelled';
  else
    Result := 'unknown status ' + IntToStr(st);
  end;
end;

function SizeHint(size: QWord): csize_t;
begin
  if size > QWord(High(csize_t)) then
    Result := 0
  else
    Result := csize_t(size);
end;

function IsOutOfMemory(const msg: string): Boolean;
begin
  Result := Pos('out of memory', msg) > 0;
end;

function StatusExitCode(st: cint): Integer;
begin
  case st of
    LOLY_OK: Result := EXIT_OK;
    LOLY_ERR_FILE: Result := EXIT_FILE_ERROR;
    LOLY_ERR_USAGE: Result := EXIT_USAGE_ERROR;
    LOLY_ERR_INTERNAL: Result := EXIT_INTERNAL_ERROR;
    LOLY_ERR_NOT_IMPLEMENTED: Result := EXIT_FILE_ERROR;
    LOLY_ERR_CANCELLED: Result := EXIT_FILE_ERROR;
  else
    Result := EXIT_INTERNAL_ERROR;
  end;
end;

procedure InitInput(var inp: TlolyInput);
begin
  FillChar(inp, SizeOf(inp), 0);
  inp.struct_size := SizeOf(inp);
  inp.kind := LOLY_IN_NONE;
  inp.fd := -1;
end;

procedure InitSink(var s: TlolySink);
begin
  FillChar(s, SizeOf(s), 0);
  s.struct_size := SizeOf(s);
end;

procedure InitStats(var s: TlolyCodecStats);
begin
  FillChar(s, SizeOf(s), 0);
  s.struct_size := SizeOf(s);
end;

procedure InitDecOptions(var o: TlolyDecOptions);
begin
  FillChar(o, SizeOf(o), 0);
  o.struct_size := SizeOf(o);
  o.max_output := 0;
  o.threads := 0;
end;

procedure InitEncOptions(var o: TlolyEncOptions);
begin
  FillChar(o, SizeOf(o), 0);
  o.struct_size := SizeOf(o);
  o.level := -1;
  o.threads := 0;
  o.lmode := -1;
  o.parser_paths := -1;
  o.ldmf := -1;
  o.ldmf_min_len := -1;
  o.ldmf_memory := -1;
  o.ldmf_parser := -1;
  o.detect := -1;
  o.oh := -1;
  o.os := -1;
  o.fba := -1;
  o.fbb := -1;
end;

procedure InitStreamInfo(var i: TlolyStreamInfo);
begin
  FillChar(i, SizeOf(i), 0);
  i.struct_size := SizeOf(i);
  i.ldmf := 2;
  i.lmode := 2;
end;

function StreamInfoPreview(const i: TlolyStreamInfo): string;
var
  k: Integer;
begin
  Result := '';
  for k := 0 to 255 do
  begin
    if i.preview[k] = #0 then Break;
    Result := Result + i.preview[k];
  end;
end;

end.
