{
  loly_commands -- implementations of a, x, t, info/list, bench, selftest.

  Compression/decompression logic itself lives in the C codec core (src/c/);
  this unit only drives it through loly_capi and enforces the safety rules:
  regular-file inputs, output naming, no-clobber without --force, atomic temp
  + fsync + rename, optional encoder round-trip verification, --dry-run,
  --max-output, signals, --stats and --json.
}
unit loly_commands;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, loly_defs, loly_util, loly_capi, loly_progress, loly_sys, loly_container;

{ Runs the parsed command and returns the process exit code (0, 1, 2 or 3). }
function RunCommand(const opts: TOptions): Integer;

implementation

uses
  ctypes, Classes, {$ifdef UNIX}BaseUnix,{$endif} loly_sha256, loly_filter,
  loly_parts;

type
  TStrArray = array of string;
  TQWordArray = array of QWord;

  TCounts = record
    Files: Integer;
    Ok: Integer;
    Errors: Integer;
    Warnings: Integer;
    Bugs: Integer;
  end;

  TRunState = record
    Counts: TCounts;
    InputKeys: TStrArray;
    InputNames: TStrArray;
    OutputKeys: TStrArray;
    OutputSources: TStrArray;
    TempsRemoved: Integer;
    StartUs: QWord;
    TotalIn, TotalOut: QWord;   { sizes of the successful files }
    Fancy: Boolean;             { summary layout for a terminal }
  end;

  TFileResult = record
    Command: TCommand;
    FileName: string;
    OutputName: string;
    ErrorMsg: string;
    Ok: Boolean;
    Bug: Boolean;
    DryRun: Boolean;
    InfoValid: Boolean;
    Info: TlolyStreamInfo;
    StartUs: QWord;
    InBytes: QWord;
    OutBytes: QWord;
    OriginalSize: QWord;
    CodecUs: QWord;
    VerifyUs: QWord;
    WriteUs: QWord;
    TotalUs: QWord;
    FilterUs: QWord;   { the part of CodecUs spent in OSREP/SREP }
    FilterKind: LongWord;
    BenchRuns: Integer;
    BestEncUs: QWord;
    BestDecUs: QWord;
    { Container (.llyc) result details. }
    IsContainer: Boolean;
    OutputIsFolder: Boolean;
    HasCont: Boolean;
    Cont: TContainer;
    EntryCount: Integer;
    FileCount: Integer;
    DirCount: Integer;
    { Split volumes: output split size/part count and input part-set count. }
    SplitSize: QWord;
    SplitParts: Integer;
    InputParts: Integer;
    SymlinkCount: Integer;
    HardlinkCount: Integer;
  end;

  TSinkMode = (smDiscard, smAtomic, smCompare, smMemory, smStdout, smSplit,
    smSolid);

  TSplitWriter = class;

  { One file's bytes inside a solid block, in block order.  Entry is nil-like
    (Wanted false) for files that are not being extracted. }
  TSolidSlice = record
    Size: QWord;
    Wanted: Boolean;
    Name: string;
    Sha256: TSha256Digest;
  end;

  { Cuts the decoded bytes of one solid block back into its files, checking
    each SHA-256 and, when Staging is set, writing the wanted ones there. }
  TSolidSplit = class
  private
    FSlices: array of TSolidSlice;
    FCount: Integer;      { slices added }
    FCur: Integer;        { slice being received }
    FDone: QWord;         { bytes of it received }
    FLastWanted: Integer;
    FCtx: TSha256Ctx;
    FOut: TAtomicOut;
    FStaging: string;
    FNoSync: Boolean;
    function OpenSlice(out errMsg: string): Boolean;
    function CloseSlice(out errMsg: string): Boolean;
  public
    Finished: Boolean;    { every wanted slice is complete: decoding may stop }
    WriteUs: QWord;
    constructor Create(const staging: string; noSync: Boolean; count: Integer);
    destructor Destroy; override;
    procedure Add(const slice: TSolidSlice);
    function Feed(data: PByte; len: QWord; out errMsg: string): Boolean;
    function Complete: Boolean;
  end;

  PSinkState = ^TSinkState;
  TAtomicOutPtr = ^TAtomicOut;
  TSinkState = record
    Mode: TSinkMode;
    AtomicPtr: TAtomicOutPtr;
    SplitPtr: TSplitWriter;
    SolidPtr: TSolidSplit;
    CompareFd: cint;
    CompareOffset: QWord;
    OutCount: QWord;
    MemOut: string;
    MemCap: QWord;
    ErrMsg: string;
    HashEnabled: Boolean;
    HashCtx: TSha256Ctx;
  end;

  { Staged split-volume writer: writes contiguous BASE.NNN parts into a
    private .loly-tmp-<pid>-<seq> staging directory in the output directory,
    fsyncs/closes each part, verifies the staged set, publishes all parts
    (no-clobber unless --force) and removes stale higher-numbered regular
    parts on --force.  Abort removes the staging tree. }
  TSplitWriter = class
  private
    FBase: string;
    FSplitSize: QWord;
    FNoSync: Boolean;
    FStaging: string;
    FCur: TAtomicOut;
    FCurActive: Boolean;
    FCurIndex: Integer;
    FCurBytes: QWord;
    FPartCount: Integer;
    FPartPaths: TStrArray;
    FPartSizes: TQWordArray;
    FFinished: Boolean;
    procedure StorePart(idx: Integer; const path: string; sz: QWord);
  public
    constructor Create(const baseDest: string; splitSize: QWord; noSync: Boolean);
    destructor Destroy; override;
    function BeginWrite(out errMsg: string): Boolean;
    function Write(const data; len: csize_t; out errMsg: string): Boolean;
    function FinishStaging(out errMsg: string): Boolean;
    function StageReader(out errMsg: string): TPartReader;
    function Publish(force: Boolean; out errMsg: string): Boolean;
    procedure Abort;
    property PartCount: Integer read FPartCount;
    property BasePath: string read FBase;
  end;

{ ------------------------------------------------------------------------- }{ Codec callbacks (cdecl, called synchronously by the C core)               }
{ ------------------------------------------------------------------------- }
var
  { What the codec callback reports about. }
  GVerifying: Boolean = False;     { raw round-trip verification }
  GVerifyTotal: QWord = 0;
  GOutputSpeed: Boolean = False;   { raw x/t: speed counts decoded bytes }
  GBinaryStdout: Boolean = False;
  GStdinSpoolPath: string = '';
  GFilterUs: QWord = 0;            { OSREP/SREP time of the current file }
  GCodecWriteUs: QWord = 0;        { write time spent inside the codec calls }
  GFilterKind: LongWord = FILTER_NONE;
  GExternalFilter: Boolean = False; { some file of the run used SREP }

function OutputIsStdout(const opts: TOptions): Boolean;
begin
  Result := (opts.Command in [cmdAdd, cmdExtract]) and
            opts.OutputGiven and (opts.OutputArg = '-');
end;

function ActualInputPath(const input: string): string;
begin
  if (input = '-') and (GStdinSpoolPath <> '') then
    Result := GStdinSpoolPath
  else
    Result := input;
end;

procedure OutWriteLn(const s: string = '');
begin
  if GBinaryStdout then
    WriteLn(StdErr, s)
  else
    WriteLn(Output, s);
end;

procedure OutFlush;
begin
  if GBinaryStdout then
    Flush(StdErr)
  else
    Flush(Output);
end;

procedure InitProgressUI(const opts: TOptions; const input: string;
  fileIndex, totalFiles: Integer);
var
  tty, enabled: Boolean;
  name, verb: string;
begin
  tty := StdErrIsTTY;
  if opts.Quiet or (opts.Progress = pmNever) then
    enabled := False
  else
    enabled := (opts.Progress = pmAlways) or tty;
  case opts.Command of
    cmdAdd: verb := 'Compressing';
    cmdExtract: verb := 'Extracting';
    cmdTest: verb := 'Testing';
    cmdBench: verb := 'Benchmarking';
  else
    begin
      verb := 'Reading';
      enabled := False;
    end;
  end;
  if input = '-' then
    name := 'stdin'
  else
    name := BaseNameOf(TrimTrailingSeparators(input));
  GVerifying := False;
  GOutputSpeed := opts.Command in [cmdExtract, cmdTest];
  ProgressInit(enabled, tty, fileIndex, totalFiles, name, verb);
  ProgressSetFancy(tty and (not opts.JsonOut) and UiFancy(False));
end;

procedure StopNow;
begin
  ProgressFinish;
  HaltIfStopped;
end;

procedure UpdateProgress(const p: PlolyProgress);
const
  { the first of several encoder passes (greedy) is far quicker }
  FIRST_PASS_WEIGHT = 0.25;
var
  total, processed, speedBytes: QWord;
  frac, before, weight: Double;
  pc, ps: cuint;
begin
  speedBytes := 0;
  if GVerifying then
  begin
    total := GVerifyTotal;
    processed := p^.output_bytes;
  end
  else
  begin
    total := p^.total_input;
    if total = 0 then
      total := p^.input_bytes;
    processed := p^.processed_input;
    if GOutputSpeed then
      speedBytes := p^.output_bytes;
  end;
  if total > 0 then
  begin
    if processed > total then processed := total;
    frac := Double(processed) / Double(total);
  end
  else if p^.stage = LOLY_STAGE_DONE then
    frac := 1.0
  else
    frac := 0.0;

  pc := p^.pass_count;
  ps := p^.pass;
  { the first pass decides whether the others run at all (raw data) }
  ProgressHoldEstimate((pc > 1) and (ps <= 1));
  if (not GVerifying) and (pc > 1) then
  begin
    if ps < 1 then ps := 1;
    if ps > pc then ps := pc;
    if ps = 1 then
    begin
      before := 0.0;
      weight := FIRST_PASS_WEIGHT;
    end
    else
    begin
      before := FIRST_PASS_WEIGHT + Double(ps) - 2.0;
      weight := 1.0;
    end;
    frac := (before + frac * weight) / (FIRST_PASS_WEIGHT + Double(pc) - 1.0);
  end;
  ProgressSet(frac, speedBytes);
end;

procedure FilterProgressCb(User: Pointer; PassIndex, PassCount: LongWord;
  Done, Total: QWord);
var
  frac: Double;
begin
  if (not ProgressEnabled) or (PassCount = 0) then
    Exit;
  if PassIndex < 1 then PassIndex := 1;
  if PassIndex > PassCount then PassIndex := PassCount;
  if Total > 0 then
  begin
    if Done > Total then Done := Total;
    frac := Double(Done) / Double(Total);
  end
  else
    frac := 0.0;
  ProgressSet((Double(PassIndex) - 1.0 + frac) / Double(PassCount));
end;

function ProgressCb(user_data: Pointer; progress: PlolyProgress): cint; cdecl;
begin
  Result := 0;
  if StopRequested then
  begin
    Result := 1;
    Exit;
  end;
  if (progress <> nil) and ProgressEnabled then
    try
      UpdateProgress(progress);
    except
      { only the progress display is lost }
    end;
end;

function WriteToSink(st: PSinkState; data: PByte; len: csize_t): cint;
const
  MEM_SINK_FIRST = 1 shl 20;
var
  tmpBuf: array[0..4095] of Byte;
  done, chunk, got: csize_t;
  k: Integer;
  newLen, oldLen: SizeInt;
  errMsg: string;
  off: SizeInt;
begin
  if StopRequested then
  begin
    st^.ErrMsg := 'interrupted';
    Exit(cint(LOLY_ERR_CANCELLED));
  end;
  if len = 0 then Exit(cint(LOLY_OK));
  case st^.Mode of
    smDiscard:
      begin
        Inc(st^.OutCount, QWord(len));
        if st^.HashEnabled then
          Sha256Update(st^.HashCtx, data, QWord(len));
        Result := cint(LOLY_OK);
      end;
    smAtomic:
      begin
        if (st^.AtomicPtr = nil) then
        begin
          st^.ErrMsg := 'internal error: atomic sink without file';
          Exit(cint(LOLY_ERR_INTERNAL));
        end;
        if not AtomicWrite(st^.AtomicPtr^, data^, len, errMsg) then
        begin
          st^.ErrMsg := errMsg;
          Exit(cint(LOLY_ERR_FILE));
        end;
        Inc(st^.OutCount, QWord(len));
        if st^.HashEnabled then
          Sha256Update(st^.HashCtx, data, QWord(len));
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
          if not ReadFd(st^.CompareFd, tmpBuf, chunk, got, errMsg) then
          begin
            st^.ErrMsg := 'verification read failed: ' + errMsg;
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
                IntToStr(st^.CompareOffset + QWord(k));
              Exit(cint(LOLY_ERR_FILE));
            end;
          Inc(done, got);
          Inc(st^.CompareOffset, QWord(got));
          Inc(st^.OutCount, QWord(got));
        end;
        Result := cint(LOLY_OK);
      end;
    smSplit:
      begin
        if st^.SplitPtr = nil then
        begin
          st^.ErrMsg := 'internal error: split sink without writer';
          Exit(cint(LOLY_ERR_INTERNAL));
        end;
        if not st^.SplitPtr.Write(data^, len, errMsg) then
        begin
          st^.ErrMsg := errMsg;
          Exit(cint(LOLY_ERR_FILE));
        end;
        Inc(st^.OutCount, QWord(len));
        if st^.HashEnabled then
          Sha256Update(st^.HashCtx, data, QWord(len));
        Result := cint(LOLY_OK);
      end;
    smMemory:
      begin
        if (st^.MemCap <> 0) and
           ((QWord(len) > st^.MemCap) or
            (st^.OutCount > st^.MemCap - QWord(len))) then
        begin
          st^.ErrMsg := 'decoded output exceeds maximum size';
          Exit(cint(LOLY_ERR_FILE));
        end;
        if QWord(len) > QWord(High(SizeInt)) - st^.OutCount then
        begin
          st^.ErrMsg := 'decoded output is too large for this build';
          Exit(cint(LOLY_ERR_FILE));
        end;
        { MemOut is grown by doubling: the FPC heap moves a large block on
          every SetLength, so growing it write by write is quadratic.  The
          caller trims it to OutCount. }
        oldLen := SizeInt(st^.OutCount);
        if oldLen + SizeInt(len) > Length(st^.MemOut) then
        begin
          newLen := oldLen + SizeInt(len);
          if (Length(st^.MemOut) <= High(SizeInt) div 2) and
             (newLen < Length(st^.MemOut) * 2) then
            newLen := Length(st^.MemOut) * 2;
          if newLen < MEM_SINK_FIRST then newLen := MEM_SINK_FIRST;
          if (st^.MemCap <> 0) and (QWord(newLen) > st^.MemCap) then
            newLen := SizeInt(st^.MemCap);
          SetLength(st^.MemOut, newLen);
        end;
        if len > 0 then
          Move(data^, st^.MemOut[oldLen + 1], SizeInt(len));
        Inc(st^.OutCount, QWord(len));
        if st^.HashEnabled then
          Sha256Update(st^.HashCtx, data, QWord(len));
        Result := cint(LOLY_OK);
      end;
    smSolid:
      begin
        if not st^.SolidPtr.Feed(data, QWord(len), errMsg) then
        begin
          st^.ErrMsg := errMsg;
          Exit(cint(LOLY_ERR_FILE));
        end;
        Inc(st^.OutCount, QWord(len));
        if st^.SolidPtr.Finished then
          Exit(cint(LOLY_ERR_CANCELLED));  { stop early; not an error }
        Result := cint(LOLY_OK);
      end;
    smStdout:
      begin
        if not WriteStdoutAll(data^, len, errMsg) then
        begin
          st^.ErrMsg := errMsg;
          Exit(cint(LOLY_ERR_FILE));
        end;
        Inc(st^.OutCount, QWord(len));
        if st^.HashEnabled then
          Sha256Update(st^.HashCtx, data, QWord(len));
        Result := cint(LOLY_OK);
      end;
  else
    Result := cint(LOLY_ERR_INTERNAL);
  end;
end;

{ The codec calls this through C frames, possibly with worker threads running:
  an exception must not unwind through them. }
function SinkWriteCb(user_data: Pointer; data: PByte; len: csize_t): cint; cdecl;
var
  st: PSinkState;
begin
  st := PSinkState(user_data);
  try
    Result := WriteToSink(st, data, len);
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

constructor TSolidSplit.Create(const staging: string; noSync: Boolean;
  count: Integer);
begin
  inherited Create;
  FSlices := nil;
  SetLength(FSlices, count);
  FCount := 0;
  FCur := 0;
  FDone := 0;
  FLastWanted := -1;
  FStaging := staging;
  FNoSync := noSync;
  FillChar(FOut, SizeOf(FOut), 0);
  FOut.Fd := -1;
  Finished := False;
  WriteUs := 0;
end;

destructor TSolidSplit.Destroy;
begin
  if FOut.Active then AtomicAbort(FOut);
  inherited Destroy;
end;

procedure TSolidSplit.Add(const slice: TSolidSlice);
begin
  FSlices[FCount] := slice;
  if slice.Wanted then FLastWanted := FCount;
  Inc(FCount);
end;

function TSolidSplit.OpenSlice(out errMsg: string): Boolean;
var
  target, err2: string;
begin
  Result := True;
  errMsg := '';
  Sha256Init(FCtx);
  if (not FSlices[FCur].Wanted) or (FStaging = '') then Exit;
  target := JoinPath(FStaging, FSlices[FCur].Name);
  Result := False;
  if not EnsureDirPath(ExtractFileDir(target), err2) then
  begin
    errMsg := 'entry "' + FSlices[FCur].Name + '": ' + err2;
    Exit;
  end;
  FillChar(FOut, SizeOf(FOut), 0);
  FOut.Fd := -1;
  if not AtomicBegin(FOut, target, err2) then
  begin
    errMsg := 'entry "' + FSlices[FCur].Name + '": ' + err2;
    Exit;
  end;
  Result := True;
end;

function TSolidSplit.CloseSlice(out errMsg: string): Boolean;
var
  digest: TSha256Digest;
  err2: string;
  t0: QWord;
begin
  Result := False;
  errMsg := '';
  if FSlices[FCur].Wanted then
  begin
    Sha256Final(FCtx, digest);
    if not DigestsEqual(digest, FSlices[FCur].Sha256) then
    begin
      errMsg := 'entry "' + FSlices[FCur].Name + '": SHA-256 checksum mismatch';
      Exit;
    end;
    if FOut.Active then
    begin
      t0 := MonoUs;
      if not AtomicCommit(FOut, False, FNoSync, err2) then
      begin
        errMsg := 'entry "' + FSlices[FCur].Name + '": ' + err2;
        Exit;
      end;
      Inc(WriteUs, MonoUs - t0);
    end;
  end;
  if FCur = FLastWanted then
    { the rest of the block holds nothing that was asked for }
    Finished := FCur < High(FSlices);
  Inc(FCur);
  FDone := 0;
  Result := True;
end;

function TSolidSplit.Feed(data: PByte; len: QWord; out errMsg: string): Boolean;
var
  part: QWord;
  err2: string;
begin
  Result := False;
  errMsg := '';
  while (len > 0) and not Finished do
  begin
    if FCur > High(FSlices) then
    begin
      errMsg := 'solid block decodes to more bytes than its files';
      Exit;
    end;
    if (FDone = 0) and not OpenSlice(errMsg) then Exit;
    part := FSlices[FCur].Size - FDone;
    if part > len then part := len;
    if FSlices[FCur].Wanted then
    begin
      Sha256Update(FCtx, data, part);
      if FOut.Active then
        if not AtomicWrite(FOut, data^, csize_t(part), err2) then
        begin
          errMsg := 'entry "' + FSlices[FCur].Name + '": ' + err2;
          Exit;
        end;
    end;
    Inc(data, part);
    Dec(len, part);
    Inc(FDone, part);
    if FDone = FSlices[FCur].Size then
      if not CloseSlice(errMsg) then Exit;
  end;
  Result := True;
end;

function TSolidSplit.Complete: Boolean;
begin
  Result := Finished or (FCur = Length(FSlices));
end;

procedure SetupSink(var sink: TlolySink; var st: TSinkState; mode: TSinkMode;
  atomicPtr: TAtomicOutPtr; hashEnabled: Boolean = False;
  memCap: QWord = 0; splitPtr: TSplitWriter = nil);
begin
  st.Mode := mode;
  st.AtomicPtr := atomicPtr;
  st.SplitPtr := splitPtr;
  st.SolidPtr := nil;
  st.CompareFd := -1;
  st.CompareOffset := 0;
  st.OutCount := 0;
  st.MemOut := '';
  st.MemCap := memCap;
  st.ErrMsg := '';
  st.HashEnabled := hashEnabled;
  if hashEnabled then
    Sha256Init(st.HashCtx)
  else
    FillChar(st.HashCtx, SizeOf(st.HashCtx), 0);
  InitSink(sink);
  sink.write := @SinkWriteCb;
  sink.user_data := @st;
end;

procedure FillDecOptions(threads: Integer; testOnly: Boolean; maxOut: QWord;
  var d: TlolyDecOptions);
begin
  InitDecOptions(d);
  if testOnly then
    d.flags := LOLY_DEC_F_TEST_ONLY
  else
    d.flags := LOLY_DEC_F_NONE;
  d.max_output := maxOut;
  d.threads := cuint(threads);
  d.progress := @ProgressCb;
  d.progress_user := nil;
end;

procedure FillEncOptions(const opts: TOptions; var e: TlolyEncOptions);
begin
  InitEncOptions(e);
  e.dict_size := opts.Codec.DictSize;
  e.block_size := opts.Codec.BlockSize;
  e.progress := @ProgressCb;
  e.progress_user := nil;
  e.level := opts.Codec.Level;
  { Not given: LOLY_AUTO, the codec's default, which may encode its candidate
    passes on helper threads.  An explicit 1 stays strictly serial. }
  if opts.ThreadsGiven then
    e.threads := opts.Threads
  else
    e.threads := -1;
  e.lmode := opts.Codec.LMode;
  e.parser_paths := opts.Codec.ParserPaths;
  e.ldmf := opts.Codec.LDMF;
  e.ldmf_min_len := opts.Codec.LDMFMinLen;
  e.ldmf_memory := opts.Codec.LDMFMemory;
  e.ldmf_parser := opts.Codec.LDMFParser;
  e.detect := opts.Codec.Detect;
  e.oh := opts.Codec.OH;
  e.os := opts.Codec.OS_;
  e.fba := opts.Codec.FBA;
  e.fbb := opts.Codec.FBB;
  if opts.Codec.Rolz then
    e.flags := LOLY_ENC_F_ROLZ;
end;

function CErrorText(const err: TlolyError; st: cint; const sinkErr: string): string;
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

procedure SetCodecFailure(var res: TFileResult; st: cint; const msg: string);
begin
  if (st = LOLY_ERR_INTERNAL) and not IsOutOfMemory(msg) then
  begin
    res.Bug := True;
    res.ErrorMsg := 'internal error: ' + msg;
  end
  else
    res.ErrorMsg := msg;
end;

{ ------------------------------------------------------------------------- }{ Paths, claims and output checks                                            }
{ ------------------------------------------------------------------------- }
function KeyIndex(const Arr: TStrArray; const key: string): Integer;
var
  i: Integer;
begin
  for i := 0 to Length(Arr) - 1 do
    if Arr[i] = key then
    begin
      Result := i;
      Exit;
    end;
  Result := -1;
end;

function ResolveDest(const opts: TOptions; const input: string;
  const extractBase: string = ''): string;
var
  base, dir, nameInput: string;
begin
  if opts.Command = cmdAdd then
  begin
    if (opts.Filter.Kind <> FILTER_NONE) or
       (EntryIsDirectory(input) and not EntryIsSymlinkNoFollow(input)) then
      base := ContainerOutputName(input)
    else
      base := AOutputName(input);
  end
  else
  begin
    nameInput := input;
    if extractBase <> '' then
      nameInput := extractBase;
    base := XOutputName(nameInput);
  end;
  if opts.OutputDirGiven then
    Result := JoinPath(opts.OutputDir, base)
  else if opts.OutputGiven then
  begin
    if (opts.InputCount = 1) and
       not (EndsWithSeparator(opts.OutputArg) or EntryIsDirectory(opts.OutputArg)) then
      Result := opts.OutputArg
    else
      Result := JoinPath(opts.OutputArg, base);
  end
  else
  begin
    dir := ExtractFileDir(TrimTrailingSeparators(input));
    if dir = '' then
      Result := base
    else
      Result := JoinPath(dir, base);
  end;
end;

function ClaimOutput(var state: TRunState; const opts: TOptions;
  const input, dest: string; out errMsg: string): Boolean;
var
  i, k: Integer;
  key: string;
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
  for i := 0 to opts.InputCount - 1 do
  begin
    if opts.Inputs[i] = '-' then Continue;
    if SameFilePath(dest, opts.Inputs[i]) then
    begin
      errMsg := 'output would overwrite input ' + opts.Inputs[i] + ': ' + dest;
      Exit;
    end;
  end;
  key := PathKey(dest);
  k := KeyIndex(state.OutputKeys, key);
  if k >= 0 then
  begin
    errMsg := 'output ' + dest + ' is also produced by ' + state.OutputSources[k];
    Exit;
  end;
  if EntryIsDirectory(dest) then
  begin
    errMsg := 'output is a directory: ' + dest;
    Exit;
  end;
  if EntryExists(dest) then
  begin
    if not opts.Force then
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
  SetLength(state.OutputKeys, Length(state.OutputKeys) + 1);
  state.OutputKeys[Length(state.OutputKeys) - 1] := key;
  SetLength(state.OutputSources, Length(state.OutputSources) + 1);
  state.OutputSources[Length(state.OutputSources) - 1] := input;
  Result := True;
end;

function PathIsPartOfBase(const path, basePath: string): Boolean;
var
  info: TPartSuffixInfo;
begin
  Result := False;
  if not ParsePartSuffixPath(path, info) then Exit;
  if not info.IsNumeric then Exit;
  Result := PathKey(info.BasePath) = PathKey(basePath);
end;

function ClaimSplitOutput(var state: TRunState; const opts: TOptions;
  const input, base: string; out errMsg: string): Boolean;
var
  i, k, j: Integer;
  key, parent, scanErr, part1: string;
  cands: TPartCandidates;
begin
  Result := False;
  errMsg := '';
  if base = '' then
  begin
    errMsg := 'empty output path';
    Exit;
  end;
  if Pos(#0, base) > 0 then
  begin
    errMsg := 'output path contains NUL';
    Exit;
  end;
  part1 := SplitPartPath(base, 1);
  for i := 0 to opts.InputCount - 1 do
  begin
    if opts.Inputs[i] = '-' then Continue;
    if SameFilePath(base, opts.Inputs[i]) or
       SameFilePath(part1, opts.Inputs[i]) or
       PathIsPartOfBase(opts.Inputs[i], base) then
    begin
      errMsg := 'output would overwrite input ' + opts.Inputs[i] + ': ' + base;
      Exit;
    end;
  end;
  key := PathKey(base);
  k := KeyIndex(state.OutputKeys, key);
  if k >= 0 then
  begin
    errMsg := 'output ' + base + ' is also produced by ' + state.OutputSources[k];
    Exit;
  end;
  parent := ExtractFileDir(base);
  if parent = '' then parent := '.';
  if not EntryIsDirectory(parent) then
  begin
    errMsg := 'output directory does not exist: ' + parent;
    Exit;
  end;
  if not ScanPartCandidates(base, cands, scanErr) then
  begin
    errMsg := scanErr;
    Exit;
  end;
  for j := 0 to Length(cands) - 1 do
  begin
    if not cands[j].Canonical then
    begin
      errMsg := 'ambiguous or invalid split part name: ' + cands[j].Path;
      Exit;
    end;
    if not opts.Force then
    begin
      errMsg := 'output already exists (use -f to replace): ' + cands[j].Path;
      Exit;
    end;
    if (cands[j].Value = 1) and (not cands[j].IsRegular) and
       (not cands[j].IsSymlink) then
    begin
      errMsg := 'output exists and is not a regular file: ' + cands[j].Path;
      Exit;
    end;
  end;
  SetLength(state.OutputKeys, Length(state.OutputKeys) + 1);
  state.OutputKeys[Length(state.OutputKeys) - 1] := key;
  SetLength(state.OutputSources, Length(state.OutputSources) + 1);
  state.OutputSources[Length(state.OutputSources) - 1] := input;
  Result := True;
end;

function SystemTempDir: string;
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
  if (t <> '') and DirectoryExists(t) then Exit(t);
  if DirectoryExists('/tmp') then Exit('/tmp');
  Result := '.';
  {$endif}
end;

{ Where filter temporaries go when there is no output folder (t, -n): they
  can be large, so on Unix without TMPDIR prefer /var/tmp, which is on disk,
  to a /tmp that is often RAM. }
function ScratchDir: string;
begin
  {$ifdef UNIX}
  if (EnvStr('TMPDIR') = '') and DirectoryExists('/var/tmp') then
    Exit('/var/tmp');
  {$endif}
  Result := SystemTempDir;
end;

procedure PerformCleanTemps(const opts: TOptions; var state: TRunState);
var
  dirs: TStrArray;
  i, k, removed, total: Integer;

  procedure AddDir(const d: string);
  var
    dd: string;
  begin
    dd := d;
    if dd = '' then dd := '.';
    if KeyIndex(dirs, dd) >= 0 then Exit;
    SetLength(dirs, Length(dirs) + 1);
    dirs[Length(dirs) - 1] := dd;
  end;

  procedure AddDestDir(const dest: string);
  var
    dd: string;
  begin
    dd := ExtractFileDir(dest);
    if dd = '' then dd := '.';
    AddDir(dd);
  end;

var
  dest: string;
begin
  dirs := nil;
  if opts.OutputDirGiven then
  begin
    if EndsWithSeparator(opts.OutputDir) then
      AddDir(opts.OutputDir)
    else
      AddDir(opts.OutputDir);
  end
  else if opts.OutputGiven then
  begin
    if OutputIsStdout(opts) then
      AddDir(SystemTempDir)
    else if (opts.InputCount = 1) and
       not (EndsWithSeparator(opts.OutputArg) or EntryIsDirectory(opts.OutputArg)) then
      AddDestDir(opts.OutputArg)
    else
      AddDir(opts.OutputArg);
  end
  else
  begin
    for i := 0 to opts.InputCount - 1 do
    begin
      if opts.Inputs[i] = '-' then
        AddDir(SystemTempDir)
      else
      begin
        dest := ResolveDest(opts, opts.Inputs[i]);
        AddDestDir(dest);
      end;
    end;
  end;
  for i := 0 to opts.InputCount - 1 do
    if opts.Inputs[i] = '-' then
      AddDir(SystemTempDir);
  total := 0;
  for k := 0 to Length(dirs) - 1 do
  begin
    removed := 0;
    CleanOldTempsInDir(dirs[k], removed);
    Inc(total, removed);
    if (removed > 0) and (not opts.Quiet) and (not opts.JsonOut) then
      WriteLn(StdErr, 'loly: removed ', removed, ' stale temporary file(s) in ', dirs[k]);
  end;
  Inc(state.TempsRemoved, total);
end;

{ ------------------------------------------------------------------------- }{ Encoder round-trip verification                                            }
{ ------------------------------------------------------------------------- }
function VerifyEncoded(const tmpPath, origPath: string; expectedSize: QWord;
  threads: Integer; out errMsg: string): Boolean;
var
  tmpFd, origFd: cint;
  tmpSize, origSize: QWord;
  sink: TlolySink;
  st: TSinkState;
  inp: TlolyInput;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  res: cint;
  maxCap: QWord;
  one: Byte;
  got: csize_t;
  readErr: string;
begin
  Result := False;
  errMsg := '';
  tmpFd := -1;
  origFd := -1;
  if not OpenInputFile(tmpPath, tmpFd, tmpSize, errMsg) then Exit;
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
    SetupSink(sink, st, smCompare, nil);
    st.CompareFd := origFd;
    InitInput(inp);
    inp.kind := LOLY_IN_FD;
    inp.fd := tmpFd;
    inp.size := SizeHint(tmpSize);
    if expectedSize < High(QWord) then
      maxCap := expectedSize + 1
    else
      maxCap := 0;
    FillDecOptions(threads, False, maxCap, decOpts);
    InitStats(stats);
    InitError(cerr);
    ProgressDone;
    ProgressPhase('Verifying', expectedSize);
    GVerifying := True;
    GVerifyTotal := expectedSize;
    try
      res := loly_decode(@inp, @sink, @decOpts, @stats, @cerr);
      GVerifying := False;
      if res <> LOLY_OK then
      begin
        errMsg := CErrorText(cerr, res, st.ErrMsg);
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
        errMsg := 'codec reported decoded size ' + IntToStr(stats.output_bytes) + ' B, input size is ' +
          IntToStr(expectedSize) + ' B';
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
      GVerifying := False;
    end;
  finally
    if tmpFd >= 0 then CloseFd(tmpFd);
    if origFd >= 0 then CloseFd(origFd);
  end;
end;

function VerifyEncodedReader(reader: TPartReader; const origPath: string;
  expectedSize: QWord; threads: Integer; out errMsg: string): Boolean;
var
  origFd: cint;
  origSize: QWord;
  sink: TlolySink;
  st: TSinkState;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  res: cint;
  maxCap: QWord;
  one: Byte;
  got: csize_t;
  readErr: string;
begin
  Result := False;
  errMsg := '';
  origFd := -1;
  if reader = nil then
  begin
    errMsg := 'internal error: split verification reader is missing';
    Exit;
  end;
  if not OpenInputFile(origPath, origFd, origSize, errMsg) then Exit;
  try
    if origSize <> expectedSize then
    begin
      errMsg := 'input file size changed during encoding';
      Exit;
    end;
    SetupSink(sink, st, smCompare, nil);
    st.CompareFd := origFd;
    if expectedSize < High(QWord) then
      maxCap := expectedSize + 1
    else
      maxCap := 0;
    FillDecOptions(threads, False, maxCap, decOpts);
    InitStats(stats);
    InitError(cerr);
    ProgressDone;
    ProgressPhase('Verifying', expectedSize);
    GVerifying := True;
    GVerifyTotal := expectedSize;
    try
      res := loly_decode_stream(@PartStreamReadCb, reader, reader.TotalSize,
        @sink, @decOpts, @stats, @cerr);
      GVerifying := False;
      if res <> LOLY_OK then
      begin
        errMsg := CErrorText(cerr, res, st.ErrMsg);
        Exit;
      end;
      if st.OutCount <> expectedSize then
      begin
        errMsg := 'decoded size ' + IntToStr(st.OutCount) +
          ' B differs from input size ' + IntToStr(expectedSize) + ' B';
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
      GVerifying := False;
    end;
  finally
    if origFd >= 0 then CloseFd(origFd);
  end;
end;

{ ------------------------------------------------------------------------- }{ Container (.llyc) helpers                                                 }
{ ------------------------------------------------------------------------- }
function FileIsContainer(fd: cint; fileSize: QWord): Boolean;
var
  src: TContainerSource;
  hdr, err: string;
begin
  Result := False;
  if fileSize < 8 then Exit;
  src := ContainerSourceFromFd(fd, fileSize);
  if not SourceReadExactAt(src, 0, 8, hdr, err) then Exit;
  Result := IsContainerMagic(hdr);
  if not SeekFd(fd, 0, err) then
    Result := False;
end;

function FileIsContainerSource(const src: TContainerSource): Boolean;
var
  hdr, err: string;
begin
  Result := False;
  if src.Size < 8 then Exit;
  if not SourceReadExactAt(src, 0, 8, hdr, err) then Exit;
  Result := IsContainerMagic(hdr);
  if (src.Parts = nil) and (src.Fd >= 0) then
    if not SeekFd(src.Fd, 0, err) then
      Result := False;
end;

function OpenStreamInput(const input: string; out parts: TPartReader;
  out fd: cint; out size: QWord; out isSplit: Boolean;
  out errMsg: string): Boolean;
begin
  Result := False;
  parts := nil;
  fd := -1;
  size := 0;
  isSplit := False;
  errMsg := '';
  if not OpenInputParts(input, parts, size, isSplit, errMsg) then Exit;
  if isSplit then
  begin
    Result := True;
    Exit;
  end;
  if not OpenInputFile(input, fd, size, errMsg) then Exit;
  Result := True;
end;

procedure ResetSinkHash(var st: TSinkState; enabled: Boolean);
begin
  st.HashEnabled := enabled;
  if enabled then
    Sha256Init(st.HashCtx)
  else
    FillChar(st.HashCtx, SizeOf(st.HashCtx), 0);
end;

type
  { One stored stream of a container, read as the decoder asks for it. }
  TStoredStream = record
    Src: TContainerSource;
    Pos, Left: QWord;
    ErrMsg: string;       { why a read failed }
  end;
  PStoredStream = ^TStoredStream;

function StoredReadCb(user_data: Pointer; data: PByte;
  len: csize_t): Int64; cdecl;
const
  CHUNK = 1 shl 20;
var
  s: PStoredStream;
  want: QWord;
  chunkData: string;
begin
  s := PStoredStream(user_data);
  try
    want := len;
    if want > s^.Left then want := s^.Left;
    if want > CHUNK then want := CHUNK;
    if want = 0 then Exit(0);
    if not SourceReadExactAt(s^.Src, s^.Pos, want, chunkData, s^.ErrMsg) then
      Exit(-1);
    Move(chunkData[1], data^, SizeInt(want));
    Inc(s^.Pos, want);
    Dec(s^.Left, want);
    Result := Int64(want);
  except
    { C frames above: the exception stops here }
    Result := -1;
  end;
end;

{ loly_decode of `size` bytes at `offset` of a container, without loading them.
  When reading fails, readErr says why. }
function DecodeStored(const src: TContainerSource; offset, size: QWord;
  var sink: TlolySink; var decOpts: TlolyDecOptions;
  var stats: TlolyCodecStats; var cerr: TlolyError;
  out readErr: string): cint;
var
  s: TStoredStream;
begin
  s.Src := src;
  s.Pos := offset;
  s.Left := size;
  s.ErrMsg := '';
  Result := loly_decode_stream(@StoredReadCb, @s, size, @sink, @decOpts,
    @stats, @cerr);
  readErr := s.ErrMsg;
end;

function DecodeStreamData(const src: TContainerSource; offset, size: QWord;
  threads: Integer; maxOut: QWord;
  mode: TSinkMode; atomicPtr: TAtomicOutPtr; hashEnabled: Boolean;
  out outCount: QWord; out digest: TSha256Digest; out errMsg: string;
  out stats: TlolyCodecStats): cint;
var
  st: TSinkState;
  sink: TlolySink;
  decOpts: TlolyDecOptions;
  cerr: TlolyError;
  stC: cint;
  readErr: string;
begin
  SetupSink(sink, st, mode, atomicPtr, hashEnabled);
  FillDecOptions(threads, False, maxOut, decOpts);
  InitStats(stats);
  InitError(cerr);
  stC := DecodeStored(src, offset, size, sink, decOpts, stats, cerr, readErr);
  outCount := st.OutCount;
  if hashEnabled then
    Sha256Final(st.HashCtx, digest)
  else
    FillChar(digest, SizeOf(digest), 0);
  if stC = LOLY_OK then
  begin
    errMsg := '';
    if st.ErrMsg <> '' then errMsg := st.ErrMsg;
  end
  else if readErr <> '' then
    errMsg := readErr
  else
    errMsg := CErrorText(cerr, stC, st.ErrMsg);
  Result := stC;
end;

procedure StageProgress(done, total: QWord);
begin
  if total > 0 then
    ProgressSet(Double(done) / Double(total));
end;

function HashFdAndRewind(fd: cint; expectedSize: QWord;
  out digest: TSha256Digest; out errMsg: string): Boolean;
var
  ctx: TSha256Ctx;
  buf: array[0..65535] of Byte;
  got: csize_t;
  total: QWord;
begin
  Result := False;
  errMsg := '';
  Sha256Init(ctx);
  total := 0;
  StageProgress(0, expectedSize);
  repeat
    if StopRequested then HaltIfStopped;
    if not ReadFd(fd, buf[0], csize_t(SizeOf(buf)), got, errMsg) then
    begin
      errMsg := 'read failed: ' + errMsg;
      Exit;
    end;
    if got = 0 then Break;
    if StopRequested then HaltIfStopped;
    Sha256Update(ctx, @buf[0], QWord(got));
    Inc(total, QWord(got));
    StageProgress(total, expectedSize);
  until False;
  Sha256Final(ctx, digest);
  if total <> expectedSize then
  begin
    errMsg := 'file changed while reading (size ' + IntToStr(total) +
      ' B, expected ' + IntToStr(expectedSize) + ' B)';
    Exit;
  end;
  if not SeekFd(fd, 0, errMsg) then Exit;
  Result := True;
end;

function ReadFdWholeHashed(fd: cint; expectedSize: QWord;
  out data: string; out digest: TSha256Digest;
  out errMsg: string): Boolean;
var
  ctx: TSha256Ctx;
  total, chunk: QWord;
  got: csize_t;
  buf: array[0..65535] of Byte;
  soft: SizeInt;
begin
  Result := False;
  errMsg := '';
  data := '';
  FillChar(digest, SizeOf(digest), 0);
  if expectedSize > QWord(High(SizeInt)) then
  begin
    errMsg := 'file is too large for this build';
    Exit;
  end;
  SetLength(data, SizeInt(expectedSize));
  Sha256Init(ctx);
  total := 0;
  StageProgress(0, expectedSize);
  while total < expectedSize do
  begin
    if StopRequested then HaltIfStopped;
    chunk := expectedSize - total;
    if chunk > QWord(SizeOf(buf)) then chunk := QWord(SizeOf(buf));
    if not ReadFd(fd, buf[0], csize_t(chunk), got, errMsg) then
    begin
      errMsg := 'read failed: ' + errMsg;
      Exit;
    end;
    if got = 0 then
    begin
      errMsg := 'file changed while reading (shorter than expected)';
      Exit;
    end;
    if StopRequested then HaltIfStopped;
    soft := SizeInt(total) + 1;
    Move(buf[0], data[soft], SizeInt(got));
    Sha256Update(ctx, @buf[0], QWord(got));
    Inc(total, QWord(got));
    StageProgress(total, expectedSize);
  end;
  if StopRequested then HaltIfStopped;
  if not ReadFd(fd, buf[0], 1, got, errMsg) then
  begin
    errMsg := 'read failed: ' + errMsg;
    Exit;
  end;
  if got > 0 then
  begin
    errMsg := 'file changed while reading (larger than expected)';
    Exit;
  end;
  Sha256Final(ctx, digest);
  if StopRequested then HaltIfStopped;
  Result := True;
end;

function HashStringAndProgress(const data: string;
  out digest: TSha256Digest; out errMsg: string): Boolean;
var
  ctx: TSha256Ctx;
  total, len, chunk: QWord;
begin
  Result := False;
  errMsg := '';
  FillChar(digest, SizeOf(digest), 0);
  len := QWord(Length(data));
  Sha256Init(ctx);
  total := 0;
  StageProgress(0, len);
  while total < len do
  begin
    if StopRequested then HaltIfStopped;
    chunk := len - total;
    if chunk > 65536 then chunk := 65536;
    Sha256Update(ctx, @data[SizeInt(total) + 1], chunk);
    Inc(total, chunk);
    StageProgress(total, len);
  end;
  Sha256Final(ctx, digest);
  Result := True;
end;

function DecodeStreamToMemory(const src: TContainerSource; offset, size: QWord;
  threads: Integer; maxOut: QWord;
  out decoded: string; out outCount: QWord; out errMsg: string;
  out stats: TlolyCodecStats): cint;
var
  st: TSinkState;
  sink: TlolySink;
  decOpts: TlolyDecOptions;
  cerr: TlolyError;
  stC: cint;
  readErr: string;
begin
  SetupSink(sink, st, smMemory, nil, False, maxOut);
  FillDecOptions(threads, False, maxOut, decOpts);
  InitStats(stats);
  InitError(cerr);
  stC := DecodeStored(src, offset, size, sink, decOpts, stats, cerr, readErr);
  outCount := st.OutCount;
  if stC = LOLY_OK then
    SetLength(st.MemOut, SizeInt(outCount))
  else
    st.MemOut := '';
  decoded := st.MemOut;
  st.MemOut := '';
  if stC = LOLY_OK then
  begin
    errMsg := '';
    if st.ErrMsg <> '' then errMsg := st.ErrMsg;
  end
  else if readErr <> '' then
    errMsg := readErr
  else
    errMsg := CErrorText(cerr, stC, st.ErrMsg);
  Result := stC;
end;

{ ------------------------------------------------------------------------- }
{ Undoing OSREP, from a temporary file to a file, in bounded memory          }
{ ------------------------------------------------------------------------- }
type
  { The output of the filter cut back into the files of a solid block. }
  TSplitFeedStream = class(TFilterStream)
  private
    FSplit: TSolidSplit;
  protected
    procedure Put(const Buffer; Count: LongInt); override;
  public
    constructor Create(split: TSolidSplit; span: QWord);
  end;

  { The codec's output (what the filter reads): in a temporary file, or in
    memory for a small one with no output folder to put it in. }
  TFilteredData = class
  private
    FTmp: TAtomicOut;
    FData: string;
  public
    Stream: TStream;
    constructor Create;
    destructor Destroy; override;
    function Load(const src: TContainerSource; offset, size, cap: QWord;
      threads: Integer; const dir: string; inMemory: Boolean;
      out errMsg: string): Boolean;
  end;

constructor TSplitFeedStream.Create(split: TSolidSplit; span: QWord);
begin
  inherited CreateWindow(span);
  FSplit := split;
end;

procedure TSplitFeedStream.Put(const Buffer; Count: LongInt);
var
  err: string;
begin
  if not FSplit.Feed(PByte(@Buffer), QWord(Count), err) then Fail(err);
end;

{ A temporary next to the output; '' = no output, ScratchDir. }
function BeginFilterTemp(var a: TAtomicOut; const dir: string;
  out errMsg: string): Boolean;
var
  d: string;
begin
  d := dir;
  if d = '' then d := ScratchDir;
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  Result := AtomicBegin(a, JoinPath(d, 'filter'), errMsg);
  {$ifdef UNIX}
  { it holds archive data, and ScratchDir is shared with other users }
  if Result then FpChmod(a.TmpPath, &600);
  {$endif}
end;

constructor TFilteredData.Create;
begin
  inherited Create;
  FillChar(FTmp, SizeOf(FTmp), 0);
  FTmp.Fd := -1;
end;

destructor TFilteredData.Destroy;
begin
  Stream.Free;
  if FTmp.Active then AtomicAbort(FTmp);
  inherited Destroy;
end;

function TFilteredData.Load(const src: TContainerSource; offset, size,
  cap: QWord; threads: Integer; const dir: string; inMemory: Boolean;
  out errMsg: string): Boolean;
var
  outCount: QWord;
  digest: TSha256Digest;
  stats: TlolyCodecStats;
  stC: cint;
begin
  Result := False;
  if inMemory then
    stC := DecodeStreamToMemory(src, offset, size, threads, cap, FData,
      outCount, errMsg, stats)
  else
  begin
    if not BeginFilterTemp(FTmp, dir, errMsg) then Exit;
    stC := DecodeStreamData(src, offset, size, threads, cap, smAtomic, @FTmp,
      False, outCount, digest, errMsg, stats);
  end;
  if stC <> LOLY_OK then Exit;
  if stats.output_bytes <> outCount then
  begin
    errMsg := 'codec reported decoded size ' + IntToStr(stats.output_bytes) +
      ' B, sink got ' + IntToStr(outCount) + ' B';
    Exit;
  end;
  if inMemory then
    Stream := TStringReadStream.CreateFromString(FData)
  else
    Stream := TFilterStream.CreateReader(@FTmp, outCount);
  errMsg := '';
  Result := True;
end;

function RunOsrepInverse(const filter: TFilterInfo; data: TFilteredData;
  outS: TFilterStream; rawSize: QWord; out errMsg: string): Boolean;
begin
  Result := OsrepInverseStream(filter, data.Stream, outS, rawSize,
    @FilterProgressCb, nil, errMsg);
  if (not Result) and (outS.WriteError <> '') then errMsg := outS.WriteError;
end;

{ Undo OSREP for one stored entry: into target, or only checked when target
  is nil.  digest is that of the restored bytes. }
function OsrepEntry(const e: TContainerEntry; const filter: TFilterInfo;
  const src: TContainerSource; cap: QWord; threads: Integer;
  const workDir: string; target: TAtomicOutPtr; out digest: TSha256Digest;
  out errMsg: string; out codecUs, writeUs: QWord): Boolean;
var
  data: TFilteredData;
  outS: TFilterStream;
  back: TAtomicOut;
  span, t0, f0: QWord;
begin
  Result := False;
  codecUs := 0;
  writeUs := 0;
  FillChar(digest, SizeOf(digest), 0);
  FillChar(back, SizeOf(back), 0);
  back.Fd := -1;
  outS := nil;
  data := TFilteredData.Create;
  try
    t0 := MonoUs;
    if not data.Load(src, e.StoredOffset, e.StoredSize, cap, threads, workDir,
      (workDir = '') and (e.Size <= OsrepWindowBudget), errMsg) then Exit;
    ProgressRange(0.7, 0.9, UpperCase(FilterName(filter.Kind)));
    GFilterKind := filter.Kind;
    f0 := MonoUs;
    if target <> nil then
      outS := TFilterStream.Create(target, True)
    else if OsrepReadBackSpan(data.Stream, e.Size, span) then
      outS := TFilterStream.CreateWindow(span)
    else
    begin
      { checking only, and the matches reach too far back to keep in RAM }
      if not BeginFilterTemp(back, workDir, errMsg) then Exit;
      outS := TFilterStream.Create(@back, True);
    end;
    Result := RunOsrepInverse(filter, data, outS, e.Size, errMsg);
    writeUs := outS.WriteUs;
    codecUs := MonoUs - t0 - writeUs;
    Inc(GFilterUs, MonoUs - f0 - writeUs);
    if Result then
    begin
      outS.Digest(digest);
      ProgressRange(0.9, 1.0);
      ProgressSet(1.0);
    end;
  finally
    outS.Free;
    data.Free;
    if back.Active then AtomicAbort(back);
  end;
end;

{ A filtered entry: restored into target, or only checked when target is nil.
  workDir: where temporaries may go ('' = there is no output folder). }
function DecodeFilteredEntry(const e: TContainerEntry;
  const src: TContainerSource;
  threads: Integer; srepPath: string; const workDir: string;
  target: TAtomicOutPtr; out errMsg: string;
  out codecUs, writeUs: QWord): Boolean;
var
  filter: TFilterInfo;
  cap, outCount: QWord;
  filtered, output, derr, filterErr: string;
  stC: cint;
  stats: TlolyCodecStats;
  digest: TSha256Digest;
  t0: QWord;
begin
  Result := False;
  errMsg := '';
  codecUs := 0;
  writeUs := 0;
  filter.Kind := e.FilterKind;
  filter.Params := e.FilterParams;
  filter.Version := e.FilterVersion;
  ProgressRange(0.0, 0.7);
  if not FilterDecodeCap(filter, e.Size, cap, errMsg) then Exit;
  if filter.Kind = FILTER_OSREP then
  begin
    if not OsrepEntry(e, filter, src, cap, threads, workDir, target, digest,
      errMsg, codecUs, writeUs) then Exit;
    if not DigestsEqual(digest, e.Sha256) then
    begin
      errMsg := 'SHA-256 checksum mismatch';
      Exit;
    end;
    Exit(True);
  end;
  t0 := MonoUs;
  stC := DecodeStreamToMemory(src, e.StoredOffset, e.StoredSize, threads, cap,
    filtered, outCount, derr, stats);
  Inc(codecUs, MonoUs - t0);
  if stC <> LOLY_OK then
  begin
    errMsg := derr;
    Exit;
  end;
  if stats.output_bytes <> outCount then
  begin
    errMsg := 'codec reported decoded size ' + IntToStr(stats.output_bytes) +
      ' B, sink got ' + IntToStr(outCount) + ' B';
    Exit;
  end;
  ProgressRange(0.7, 0.9, UpperCase(FilterName(filter.Kind)));
  GFilterKind := filter.Kind;
  t0 := MonoUs;
  if not ApplyFilterInverseEx(filter, filtered, srepPath, e.Size,
    @FilterProgressCb, nil, output, filterErr) then
  begin
    Inc(codecUs, MonoUs - t0);
    errMsg := filterErr;
    Exit;
  end;
  Inc(codecUs, MonoUs - t0);
  Inc(GFilterUs, MonoUs - t0);
  if QWord(Length(output)) <> e.Size then
  begin
    errMsg := 'decoded size mismatch (expected ' + IntToStr(e.Size) +
      ' B, got ' + IntToStr(Length(output)) + ' B)';
    Exit;
  end;
  ProgressRange(0.9, 1.0);
  if not HashStringAndProgress(output, digest, errMsg) then Exit;
  if not DigestsEqual(digest, e.Sha256) then
  begin
    errMsg := 'SHA-256 checksum mismatch';
    Exit;
  end;
  if (target <> nil) and (Length(output) > 0) then
  begin
    t0 := MonoUs;
    if not AtomicWrite(target^, output[1], csize_t(Length(output)),
      errMsg) then Exit;
    writeUs := MonoUs - t0;
  end;
  Result := True;
end;

{ Undo OSREP for one solid block and feed the split.  Goes straight to the
  split while the match sources fit in RAM, else through a temporary file. }
function OsrepSolidBlock(const filter: TFilterInfo;
  const src: TContainerSource; offset, size, raw, cap: QWord;
  threads: Integer; const workDir: string; split: TSolidSplit;
  var codecUs: QWord; out errMsg: string): Boolean;
const
  CHUNK = 1 shl 20;
var
  data: TFilteredData;
  outS: TFilterStream;
  back: TAtomicOut;
  buf: array of Byte;
  span, done, n, t0, f0, w0: QWord;
begin
  Result := False;
  FillChar(back, SizeOf(back), 0);
  back.Fd := -1;
  outS := nil;
  data := TFilteredData.Create;
  try
    t0 := MonoUs;
    if not data.Load(src, offset, size, cap, threads, workDir,
      (workDir = '') and (raw <= OsrepWindowBudget), errMsg) then Exit;
    ProgressRange(0.7, 0.9, UpperCase(FilterName(filter.Kind)));
    GFilterKind := filter.Kind;
    f0 := MonoUs;
    w0 := split.WriteUs;
    if OsrepReadBackSpan(data.Stream, raw, span) then
    begin
      outS := TSplitFeedStream.Create(split, span);
      Result := RunOsrepInverse(filter, data, outS, raw, errMsg);
    end
    else
    begin
      if not BeginFilterTemp(back, workDir, errMsg) then Exit;
      outS := TFilterStream.Create(@back, False);
      if not RunOsrepInverse(filter, data, outS, raw, errMsg) then Exit;
      outS.Position := 0;
      SetLength(buf, CHUNK);
      done := 0;
      while done < raw do
      begin
        if StopRequested then
        begin
          errMsg := 'interrupted';
          Exit;
        end;
        n := raw - done;
        if n > CHUNK then n := CHUNK;
        if outS.Read(buf[0], LongInt(n)) <> LongInt(n) then
        begin
          errMsg := 'read back of temporary output failed';
          Exit;
        end;
        if not split.Feed(@buf[0], n, errMsg) then Exit;
        Inc(done, n);
      end;
      Result := True;
    end;
    Inc(codecUs, MonoUs - t0 - (split.WriteUs - w0));
    Inc(GFilterUs, MonoUs - f0 - (split.WriteUs - w0));
    if Result then
    begin
      ProgressRange(0.9, 1.0);
      ProgressSet(1.0);
    end;
  finally
    outS.Free;
    data.Free;
    if back.Active then AtomicAbort(back);
  end;
end;

{ --threads for the OSREP filter: without it, auto (0).  Unlike the codec's
  streams, OSREP threads do not change the output, so levels 4-5 and --solid
  use them too. }
function FilterThreads(const opts: TOptions): LongInt;
begin
  if opts.ThreadsGiven then
    Result := opts.Threads
  else
    Result := 0;
end;

procedure FillContainerOptions(const opts: TOptions;
  var opt: TContainerOptions);
begin
  opt.Level := opts.Codec.Level;
  if opts.ThreadsGiven then
    opt.Threads := LongWord(opts.Threads)
  else if opts.Codec.Level >= 4 then
    opt.Threads := 1
  else
    opt.Threads := 0;  { auto: the codec default at levels 1-3 }
  opt.LMode := opts.Codec.LMode;
  opt.ParserPaths := opts.Codec.ParserPaths;
  opt.DictSize := opts.Codec.DictSize;
  opt.BlockSize := opts.Codec.BlockSize;
  opt.LDMF := opts.Codec.LDMF;
  opt.Detect := opts.Codec.Detect;
  opt.OH := opts.Codec.OH;
  opt.OS_ := opts.Codec.OS_;
end;

procedure CountContainerEntries(const cont: TContainer; out files,
  dirs, symlinks, hardlinks: Integer);
var
  i: Integer;
begin
  files := 0;
  dirs := 0;
  symlinks := 0;
  hardlinks := 0;
  for i := 0 to Length(cont.Entries) - 1 do
    case cont.Entries[i].Kind of
      CONTAINER_KIND_DIR: Inc(dirs);
      CONTAINER_KIND_SYMLINK: Inc(symlinks);
      CONTAINER_KIND_HARDLINK: Inc(hardlinks);
    else
      Inc(files);
    end;
end;

function ContainerTotalSize(const cont: TContainer; out total: QWord;
  out errMsg: string): Boolean;
var
  i: Integer;
  sz: QWord;
begin
  Result := False;
  total := 0;
  errMsg := '';
  for i := 0 to Length(cont.Entries) - 1 do
  begin
    if (cont.Entries[i].Kind <> CONTAINER_KIND_FILE) and
       (cont.Entries[i].Kind <> CONTAINER_KIND_HARDLINK) then Continue;
    sz := cont.Entries[i].Size;
    if sz > High(QWord) - total then
    begin
      errMsg := 'malformed container: total size overflow';
      Exit;
    end;
    Inc(total, sz);
  end;
  Result := True;
end;

procedure SortSlices(var idxs: array of Integer; lo, hi: Integer;
  const entries: TContainerEntries);
var
  i, j, tmp: Integer;
  pv: QWord;
begin
  if lo >= hi then Exit;
  pv := entries[idxs[(lo + hi) div 2]].StoredOffset;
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
  if lo < j then SortSlices(idxs, lo, j, entries);
  if i < hi then SortSlices(idxs, i, hi, entries);
end;

{ Decode the solid blocks of `cont` that hold a file of `view` (the entries
  being tested or extracted), verifying each such file; with `staging` set the
  files are also written there.  Empty files belong to no block. }
function DecodeSolidBlocks(const src: TContainerSource;
  const cont, view: TContainer; const opts: TOptions;
  const staging, workDir: string;
  var codecUs, writeUs: QWord; out errMsg: string): Boolean;
var
  b, i, j, n, count: Integer;
  perBlock: array of array of Integer;   { entry indices of cont }
  used: array of Integer;
  wanted: TStringList;                   { "block offset" of view files }
  split: TSolidSplit;
  slice: TSolidSlice;
  e: TContainerEntry;
  filtered, output, err2: string;
  st: TSinkState;
  sink: TlolySink;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  stC: cint;
  filter: TFilterInfo;
  raw, cap, outCount, t0, w0, asked, f0: QWord;
  any: Boolean;

  function SliceKey(const x: TContainerEntry): string;
  begin
    Result := HexStr(Int64(x.StoredSize), 8) + HexStr(Int64(x.StoredOffset), 16);
  end;

begin
  Result := False;
  errMsg := '';
  perBlock := nil;
  used := nil;
  SetLength(perBlock, Length(cont.Blocks));
  SetLength(used, Length(cont.Blocks));
  for i := 0 to Length(cont.Entries) - 1 do
    if (cont.Entries[i].Kind = CONTAINER_KIND_FILE) and (cont.Entries[i].Size > 0) then
    begin
      b := Integer(cont.Entries[i].StoredSize);
      if used[b] >= Length(perBlock[b]) then
        SetLength(perBlock[b], used[b] * 2 + 8);
      perBlock[b][used[b]] := i;
      Inc(used[b]);
    end;
  wanted := TStringList.Create;
  split := nil;
  try
    wanted.Sorted := True;
    wanted.CaseSensitive := True;
    for i := 0 to Length(view.Entries) - 1 do
      if (view.Entries[i].Kind = CONTAINER_KIND_FILE) and (view.Entries[i].Size > 0) then
        wanted.AddObject(SliceKey(view.Entries[i]), TObject(PtrInt(i)));

    for b := 0 to Length(cont.Blocks) - 1 do
    begin
      if StopRequested then HaltIfStopped;
      count := used[b];
      SetLength(perBlock[b], count);
      SortSlices(perBlock[b], 0, count - 1, cont.Entries);
      any := False;
      asked := 0;    { bytes of this block that were asked for: progress }
      split := TSolidSplit.Create(staging, opts.NoSync, count);
      for j := 0 to count - 1 do
      begin
        e := cont.Entries[perBlock[b][j]];
        slice.Size := e.Size;
        slice.Wanted := wanted.Find(SliceKey(e), n);
        slice.Name := e.Name;
        slice.Sha256 := e.Sha256;
        if slice.Wanted then
        begin
          any := True;
          Inc(asked, e.Size);
          { a selected hardlink takes the place of an unselected base file }
          slice.Name := view.Entries[PtrInt(wanted.Objects[n])].Name;
        end;
        split.Add(slice);
      end;
      if not any then
      begin
        FreeAndNil(split);
        Continue;
      end;

      raw := cont.Blocks[b].RawSize;
      ProgressBeginUnit(asked);
      filter.Kind := cont.FilterKind;
      filter.Params := cont.FilterParams;
      filter.Version := cont.FilterVersion;
      w0 := split.WriteUs;
      if filter.Kind = FILTER_NONE then
      begin
        SetupSink(sink, st, smSolid, nil);
        st.SolidPtr := split;
        if raw < High(QWord) then cap := raw + 1 else cap := 0;
        FillDecOptions(opts.Threads, False, cap, decOpts);
        InitStats(stats);
        InitError(cerr);
        t0 := MonoUs;
        stC := DecodeStored(src, cont.Blocks[b].Offset,
          cont.Blocks[b].StoredSize, sink, decOpts, stats, cerr, err2);
        Inc(codecUs, MonoUs - t0);
        Inc(GCodecWriteUs, split.WriteUs - w0);
        if StopRequested then
        begin
          FreeAndNil(split);   { closes the file being written }
          HaltIfStopped;
        end;
        if (stC <> LOLY_OK) and not split.Finished then
        begin
          if err2 = '' then
            err2 := CErrorText(cerr, stC, st.ErrMsg);
          errMsg := 'solid block ' + IntToStr(b) + ': ' + err2;
          Exit;
        end;
        if (not split.Finished) and (st.OutCount <> raw) then
        begin
          errMsg := 'solid block ' + IntToStr(b) + ': decoded size mismatch (expected ' +
            IntToStr(raw) + ' B, got ' + IntToStr(st.OutCount) + ' B)';
          Exit;
        end;
      end
      else
      begin
        ProgressRange(0.0, 0.7);
        if not FilterDecodeCap(filter, raw, cap, err2) then
        begin
          errMsg := 'solid block ' + IntToStr(b) + ': ' + err2;
          Exit;
        end;
        if filter.Kind = FILTER_OSREP then
        begin
          if not OsrepSolidBlock(filter, src, cont.Blocks[b].Offset,
            cont.Blocks[b].StoredSize, raw, cap, opts.Threads, workDir, split,
            codecUs, err2) then
          begin
            if StopRequested then
            begin
              FreeAndNil(split);
              HaltIfStopped;
            end;
            errMsg := 'solid block ' + IntToStr(b) + ': ' + err2;
            Exit;
          end;
        end
        else
        begin
          t0 := MonoUs;
          stC := DecodeStreamToMemory(src, cont.Blocks[b].Offset,
            cont.Blocks[b].StoredSize, opts.Threads, cap, filtered, outCount,
            err2, stats);
          if stC <> LOLY_OK then
          begin
            errMsg := 'solid block ' + IntToStr(b) + ': ' + err2;
            Exit;
          end;
          ProgressRange(0.7, 0.9, UpperCase(FilterName(filter.Kind)));
          GFilterKind := filter.Kind;
          f0 := MonoUs;
          if not ApplyFilterInverseEx(filter, filtered, opts.SrepPath, raw,
            @FilterProgressCb, nil, output, err2) then
          begin
            if StopRequested then HaltIfStopped;
            errMsg := 'solid block ' + IntToStr(b) + ': ' + err2;
            Exit;
          end;
          Inc(codecUs, MonoUs - t0);
          Inc(GFilterUs, MonoUs - f0);
          filtered := '';
          if QWord(Length(output)) <> raw then
          begin
            errMsg := 'solid block ' + IntToStr(b) + ': decoded size mismatch (expected ' +
              IntToStr(raw) + ' B, got ' + IntToStr(Length(output)) + ' B)';
            Exit;
          end;
          ProgressRange(0.9, 1.0);
          if not split.Feed(PByte(PAnsiChar(output)), raw, err2) then
          begin
            errMsg := err2;
            Exit;
          end;
          output := '';
        end;
      end;
      if not split.Complete then
      begin
        errMsg := 'solid block ' + IntToStr(b) + ': data ends early';
        Exit;
      end;
      Inc(writeUs, split.WriteUs - w0);
      FreeAndNil(split);
      ProgressEndUnit;
    end;
    Result := True;
  finally
    split.Free;
    wanted.Free;
  end;
end;

{ Verify the files of `view`, a selection of the entries of `cont` (both the
  same for t and for verification). }
function CheckSolidEntries(const src: TContainerSource;
  const cont, view: TContainer; const opts: TOptions;
  const workDir: string; maxTotal: QWord;
  out totalOut, codecUs: QWord; out errMsg: string): Boolean;
var
  writeUs: QWord;
  i: Integer;
begin
  Result := False;
  codecUs := 0;
  writeUs := 0;
  if not ContainerTotalSize(view, totalOut, errMsg) then Exit;
  if (maxTotal <> 0) and (totalOut > maxTotal) then
  begin
    errMsg := '--max-output exceeded';
    Exit;
  end;
  Result := DecodeSolidBlocks(src, cont, view, opts, '', workDir, codecUs,
    writeUs, errMsg);
  if Result then
    for i := 0 to Length(view.Entries) - 1 do
      if view.Entries[i].Kind = CONTAINER_KIND_HARDLINK then
      begin
        ProgressBeginUnit(view.Entries[i].Size);
        ProgressEndUnit;
      end;
end;

function CheckContainerEntries(const src: TContainerSource; const cont: TContainer;
  const opts: TOptions; const workDir: string; maxTotal: QWord; out totalOut, codecUs: QWord;
  out errMsg: string): Boolean;
var
  i: Integer;
  e: TContainerEntry;
  derr: string;
  cap, outCount, entryUs, entryWriteUs: QWord;
  digest: TSha256Digest;
  stats: TlolyCodecStats;
  stC: cint;
  t0: QWord;
begin
  Result := False;
  totalOut := 0;
  codecUs := 0;
  errMsg := '';
  if cont.Version = CONTAINER_VERSION_SOLID then
    Exit(CheckSolidEntries(src, cont, cont, opts, workDir, maxTotal, totalOut,
      codecUs, errMsg));
  for i := 0 to Length(cont.Entries) - 1 do
  begin
    if StopRequested then
    begin
      errMsg := 'interrupted';
      Exit;
    end;
    e := cont.Entries[i];
    if e.Kind = CONTAINER_KIND_HARDLINK then
    begin
      if e.Size > High(QWord) - totalOut then
      begin
        errMsg := 'container total size overflow';
        Exit;
      end;
      Inc(totalOut, e.Size);
      if (maxTotal <> 0) and (totalOut > maxTotal) then
      begin
        errMsg := '--max-output exceeded';
        Exit;
      end;
      ProgressBeginUnit(e.Size);
      ProgressEndUnit;
      Continue;
    end;
    if e.Kind <> CONTAINER_KIND_FILE then Continue;
    ProgressBeginUnit(e.Size);
    if not CheckContainerStream(e, derr) then
    begin
      errMsg := 'entry "' + e.Name + '": ' + derr;
      Exit;
    end;
    if e.FilterKind <> FILTER_NONE then
    begin
      if not DecodeFilteredEntry(e, src, opts.Threads, opts.SrepPath,
        workDir, nil, derr, entryUs, entryWriteUs) then
      begin
        if StopRequested then HaltIfStopped;
        errMsg := 'entry "' + e.Name + '": ' + derr;
        Exit;
      end;
      Inc(codecUs, entryUs);
    end
    else
    begin
      if e.Size < High(QWord) then
        cap := e.Size + 1
      else
        cap := 0;
      t0 := MonoUs;
      stC := DecodeStreamData(src, e.StoredOffset, e.StoredSize, opts.Threads,
        cap, smDiscard, nil, True, outCount, digest, derr, stats);
      Inc(codecUs, MonoUs - t0);
      if stC <> LOLY_OK then
      begin
        errMsg := 'entry "' + e.Name + '": ' + derr;
        Exit;
      end;
      if (outCount <> e.Size) or (stats.output_bytes <> e.Size) then
      begin
        errMsg := 'entry "' + e.Name + '": decoded size mismatch (expected ' +
          IntToStr(e.Size) + ' B, got ' + IntToStr(outCount) + ' B)';
        Exit;
      end;
      if not DigestsEqual(digest, e.Sha256) then
      begin
        errMsg := 'entry "' + e.Name + '": SHA-256 checksum mismatch';
        Exit;
      end;
    end;
    if e.Size > High(QWord) - totalOut then
    begin
      errMsg := 'container total size overflow';
      Exit;
    end;
    Inc(totalOut, e.Size);
    if (maxTotal <> 0) and (totalOut > maxTotal) then
    begin
      errMsg := '--max-output exceeded';
      Exit;
    end;
    ProgressEndUnit;
  end;
  Result := True;
end;

function DirOrDot(const path: string): string;
begin
  Result := ExtractFileDir(path);
  if Result = '' then Result := '.';
end;

function VerifyContainerSource(const src: TContainerSource; const opts: TOptions;
  const workDir: string; out errMsg: string): Boolean;
var
  totalOut, codecUs: QWord;
  cont: TContainer;
  derr: string;
begin
  Result := False;
  errMsg := '';
  if not ReadContainerAtSource(src, cont, derr) then
  begin
    errMsg := derr;
    Exit;
  end;
  if not CheckContainerEntries(src, cont, opts, workDir, 0, totalOut, codecUs,
    derr) then
  begin
    errMsg := derr;
    Exit;
  end;
  Result := True;
end;

function VerifyContainerFile(const path: string; const opts: TOptions;
  out errMsg: string): Boolean;   { temporaries go next to path }
var
  fd: cint;
  size: QWord;
  src: TContainerSource;
begin
  Result := False;
  errMsg := '';
  fd := -1;
  if not OpenInputFile(path, fd, size, errMsg) then Exit;
  try
    src := ContainerSourceFromFd(fd, size);
    Result := VerifyContainerSource(src, opts, DirOrDot(path), errMsg);
  finally
    if fd >= 0 then CloseFd(fd);
  end;
end;

function ResolveContainerDest(const opts: TOptions; const input: string;
  const nameInput: string = ''): string;
var
  base, dir, disp: string;
begin
  disp := input;
  if nameInput <> '' then
    disp := nameInput;
  if disp = '-' then
    base := 'stdin'
  else
    base := XOutputName(disp);
  if opts.OutputDirGiven then
    Result := JoinPath(opts.OutputDir, base)
  else if opts.OutputGiven then
  begin
    if opts.InputCount = 1 then
      Result := opts.OutputArg
    else
      Result := JoinPath(opts.OutputArg, base);
  end
  else
  begin
    dir := ExtractFileDir(TrimTrailingSeparators(input));
    if dir = '' then
      Result := base
    else
      Result := JoinPath(dir, base);
  end;
  Result := TrimTrailingSeparators(Result);
end;

function ClaimContainerOutput(var state: TRunState; const opts: TOptions;
  const input, dest: string; asFile: Boolean; out errMsg: string): Boolean;
var
  i, k: Integer;
  key, parent: string;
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
  for i := 0 to opts.InputCount - 1 do
  begin
    if opts.Inputs[i] = '-' then Continue;
    if SameFilePath(dest, opts.Inputs[i]) then
    begin
      errMsg := 'output would overwrite input ' + opts.Inputs[i] + ': ' + dest;
      Exit;
    end;
  end;
  key := PathKey(dest);
  k := KeyIndex(state.OutputKeys, key);
  if k >= 0 then
  begin
    errMsg := 'output ' + dest + ' is also produced by ' + state.OutputSources[k];
    Exit;
  end;
  if EntryIsSymlinkNoFollow(dest) then
  begin
    if not opts.Force then
      errMsg := 'output already exists (use -f to replace): ' + dest
    else
      errMsg := 'output exists and is a symlink: ' + dest;
    Exit;
  end;
  if EntryIsDirectory(dest) then
  begin
    if asFile then
    begin
      errMsg := 'output is a folder, the file cannot replace it (use -D): ' + dest;
      Exit;
    end;
    if not opts.Force then
    begin
      errMsg := 'output already exists (use -f to replace): ' + dest;
      Exit;
    end;
  end
  else if EntryExists(dest) then
  begin
    if not asFile then
    begin
      { -f replaces files with files; it never turns a file into a folder }
      errMsg := 'output is a file, the folder cannot replace it (use -D or -o): ' + dest;
      Exit;
    end;
    if not opts.Force then
    begin
      errMsg := 'output already exists (use -f to replace): ' + dest;
      Exit;
    end;
    if not EntryIsRegularNoFollow(dest) then
    begin
      errMsg := 'output exists and is not a regular file: ' + dest;
      Exit;
    end;
  end;
  parent := ExtractFileDir(dest);
  if parent = '' then parent := '.';
  if not EntryIsDirectory(parent) then
  begin
    errMsg := 'output directory does not exist: ' + parent;
    Exit;
  end;
  SetLength(state.OutputKeys, Length(state.OutputKeys) + 1);
  state.OutputKeys[Length(state.OutputKeys) - 1] := key;
  SetLength(state.OutputSources, Length(state.OutputSources) + 1);
  state.OutputSources[Length(state.OutputSources) - 1] := input;
  Result := True;
end;

function BeginStagingDir(const parent: string; out staging: string;
  out errMsg: string): Boolean;
var
  seq: Integer;
  name, full: string;
  already: Boolean;
begin
  Result := False;
  staging := '';
  errMsg := '';
  if not EntryIsDirectory(parent) then
  begin
    errMsg := 'output directory does not exist: ' + parent;
    Exit;
  end;
  for seq := 0 to 9999 do
  begin
    name := '.loly-tmp-' + IntToStr(CurrentPid) + '-' + IntToStr(seq);
    full := JoinPath(parent, name);
    if TryMkdirDefault(full, already) then
    begin
      staging := full;
      RegisterTempDir(staging);
      Result := True;
      Exit;
    end;
    if not already then
    begin
      errMsg := 'cannot create temporary directory in ' + parent;
      Exit;
    end;
  end;
  errMsg := 'cannot allocate a temporary directory name in ' + parent;
end;

constructor TSplitWriter.Create(const baseDest: string; splitSize: QWord;
  noSync: Boolean);
begin
  inherited Create;
  FBase := baseDest;
  FSplitSize := splitSize;
  FNoSync := noSync;
  FStaging := '';
  FillChar(FCur, SizeOf(FCur), 0);
  FCur.Fd := -1;
  FCurActive := False;
  FCurIndex := 0;
  FCurBytes := 0;
  FPartCount := 0;
  FPartPaths := nil;
  FPartSizes := nil;
  FFinished := False;
end;

destructor TSplitWriter.Destroy;
begin
  Abort;
  inherited Destroy;
end;

procedure TSplitWriter.StorePart(idx: Integer; const path: string; sz: QWord);
begin
  if idx < 1 then Exit;
  if Length(FPartPaths) < idx then
  begin
    SetLength(FPartPaths, idx);
    SetLength(FPartSizes, idx);
  end;
  FPartPaths[idx - 1] := path;
  FPartSizes[idx - 1] := sz;
end;

function TSplitWriter.BeginWrite(out errMsg: string): Boolean;
var
  parent: string;
begin
  Result := False;
  errMsg := '';
  if FSplitSize < SPLIT_MIN_SIZE then
  begin
    errMsg := 'invalid split size';
    Exit;
  end;
  if FStaging <> '' then
  begin
    Result := True;
    Exit;
  end;
  parent := ExtractFileDir(FBase);
  if parent = '' then parent := '.';
  if not BeginStagingDir(parent, FStaging, errMsg) then Exit;
  FPartCount := 0;
  FCurActive := False;
  FCurIndex := 0;
  FCurBytes := 0;
  FPartPaths := nil;
  FPartSizes := nil;
  FFinished := False;
  Result := True;
end;

function TSplitWriter.Write(const data; len: csize_t; out errMsg: string): Boolean;
var
  p: PByte;
  off, take, space: QWord;
  chunkPtr: PByte;
  tpath: string;
begin
  Result := False;
  errMsg := '';
  if FStaging = '' then
  begin
    errMsg := 'internal error: split writer is not staged';
    Exit;
  end;
  if len = 0 then
  begin
    Result := True;
    Exit;
  end;
  p := @data;
  off := 0;
  while off < QWord(len) do
  begin
    if StopRequested then
    begin
      errMsg := 'interrupted';
      Exit;
    end;
    if not FCurActive then
    begin
      FCurIndex := FPartCount + 1;
      if FCurIndex > SPLIT_MAX_PARTS then
      begin
        errMsg := 'split output needs more than ' + IntToStr(SPLIT_MAX_PARTS) + ' parts';
        Exit;
      end;
      tpath := JoinPath(FStaging, FormatPartSuffix(QWord(FCurIndex)));
      FillChar(FCur, SizeOf(FCur), 0);
      FCur.Fd := -1;
      if not AtomicBegin(FCur, tpath, errMsg) then Exit;
      FCurActive := True;
      FCurBytes := 0;
    end;
    space := FSplitSize - FCurBytes;
    take := QWord(len) - off;
    if take > space then take := space;
    chunkPtr := p + off;
    if not AtomicWrite(FCur, chunkPtr^, csize_t(take), errMsg) then Exit;
    Inc(FCurBytes, take);
    Inc(off, take);
    if FCurBytes = FSplitSize then
    begin
      tpath := JoinPath(FStaging, FormatPartSuffix(QWord(FCurIndex)));
      if not AtomicCommit(FCur, True, FNoSync, errMsg) then
      begin
        FCurActive := False;
        Exit;
      end;
      FCurActive := False;
      FPartCount := FCurIndex;
      StorePart(FCurIndex, tpath, FCurBytes);
      FCurBytes := 0;
    end;
  end;
  Result := True;
end;

function TSplitWriter.FinishStaging(out errMsg: string): Boolean;
var
  tpath: string;
begin
  Result := False;
  errMsg := '';
  if FFinished then
  begin
    Result := True;
    Exit;
  end;
  if FStaging = '' then
  begin
    errMsg := 'internal error: split writer is not staged';
    Exit;
  end;
  if FCurActive then
  begin
    tpath := JoinPath(FStaging, FormatPartSuffix(QWord(FCurIndex)));
    if not AtomicCommit(FCur, True, FNoSync, errMsg) then
    begin
      FCurActive := False;
      Exit;
    end;
    FCurActive := False;
    FPartCount := FCurIndex;
    StorePart(FCurIndex, tpath, FCurBytes);
    FCurBytes := 0;
  end;
  if FPartCount = 0 then
  begin
    FCurIndex := 1;
    tpath := JoinPath(FStaging, FormatPartSuffix(1));
    FillChar(FCur, SizeOf(FCur), 0);
    FCur.Fd := -1;
    if not AtomicBegin(FCur, tpath, errMsg) then Exit;
    FCurActive := True;
    FCurBytes := 0;
    if not AtomicCommit(FCur, True, FNoSync, errMsg) then
    begin
      FCurActive := False;
      Exit;
    end;
    FCurActive := False;
    FPartCount := 1;
    StorePart(1, tpath, 0);
  end;
  FFinished := True;
  Result := True;
end;

function TSplitWriter.StageReader(out errMsg: string): TPartReader;
var
  paths: TPartPathArray;
  sizes: TPartSizeArray;
  i: Integer;
begin
  Result := nil;
  errMsg := '';
  if not FFinished then
  begin
    errMsg := 'internal error: split output is not finished';
    Exit;
  end;
  SetLength(paths, FPartCount);
  SetLength(sizes, FPartCount);
  for i := 0 to FPartCount - 1 do
  begin
    paths[i] := FPartPaths[i];
    sizes[i] := FPartSizes[i];
  end;
  Result := NewExplicitPartReader(FBase, paths, sizes);
  if Result = nil then
    errMsg := 'internal error: cannot build staged split reader';
end;

function TSplitWriter.Publish(force: Boolean; out errMsg: string): Boolean;
var
  i, j, published: Integer;
  src, dst, scanErr: string;
  cands: TPartCandidates;
begin
  Result := False;
  errMsg := '';
  if not FFinished then
  begin
    errMsg := 'internal error: split output is not finished';
    Exit;
  end;
  if StopRequested then
  begin
    errMsg := 'interrupted';
    Exit;
  end;
  { Preflight target part paths so a replace failure does not leave a partly
    published set (e.g. a directory or special file named like a target part). }
  for i := 1 to FPartCount do
  begin
    dst := SplitPartPath(FBase, QWord(i));
    if EntryExists(dst) and (not EntryIsRegularNoFollow(dst)) and
       (not EntryIsSymlinkNoFollow(dst)) then
    begin
      errMsg := 'output exists and is not a regular file: ' + dst;
      Exit;
    end;
  end;
  published := 0;
  for i := 1 to FPartCount do
  begin
    src := FPartPaths[i - 1];
    dst := SplitPartPath(FBase, QWord(i));
    if not PublishFile(src, dst, force, True, errMsg) then
    begin
      if not force then
      begin
        for j := 1 to published do
          RemoveFileQuiet(SplitPartPath(FBase, QWord(j)));
      end;
      Exit;
    end;
    Inc(published);
  end;
  if force then
  begin
    if not ScanPartCandidates(FBase, cands, scanErr) then
    begin
      errMsg := scanErr;
      Exit;
    end;
    for i := 0 to Length(cands) - 1 do
      if cands[i].Canonical and (cands[i].Value > QWord(FPartCount)) and
         cands[i].IsRegular then
      begin
        RemoveFileQuiet(cands[i].Path);
        if EntryExists(cands[i].Path) then
        begin
          errMsg := 'cannot remove stale split part: ' + cands[i].Path;
          Exit;
        end;
      end;
  end;
  if FStaging <> '' then
  begin
    RemoveTreeQuiet(FStaging);
    UnregisterTempDir(FStaging);
    FStaging := '';
  end;
  if not FNoSync then
    SyncParentOf(SplitPartPath(FBase, 1));
  FFinished := False;
  Result := True;
end;

procedure TSplitWriter.Abort;
begin
  if FCurActive then
  begin
    AtomicAbort(FCur);
    FCurActive := False;
  end;
  if FStaging <> '' then
  begin
    RemoveTreeQuiet(FStaging);
    UnregisterTempDir(FStaging);
    FStaging := '';
  end;
  FFinished := False;
end;

procedure SortDirEntries(var entries: TDirEntries; lo, hi: Integer);
var
  i, j: Integer;
  pivot: TDirEntry;
  tmp: TDirEntry;
begin
  if lo >= hi then Exit;
  pivot := entries[(lo + hi) div 2];
  i := lo;
  j := hi;
  while i <= j do
  begin
    while CompareStr(entries[i].Name, pivot.Name) < 0 do Inc(i);
    while CompareStr(entries[j].Name, pivot.Name) > 0 do Dec(j);
    if i <= j then
    begin
      tmp := entries[i];
      entries[i] := entries[j];
      entries[j] := tmp;
      Inc(i);
      Dec(j);
    end;
  end;
  if lo < j then SortDirEntries(entries, lo, j);
  if i < hi then SortDirEntries(entries, i, hi);
end;

function PreflightMergeEntry(const dest: string;
  const e: TContainerEntry; out errMsg: string): Boolean;
var
  cur, part: string;
  p, start: Integer;
  isLast: Boolean;
  name: string;
begin
  Result := False;
  errMsg := '';
  name := e.Name;
  cur := dest;
  start := 1;
  for p := 1 to Length(name) + 1 do
  begin
    if (p > Length(name)) or (name[p] = '/') then
    begin
      part := Copy(name, start, p - start);
      start := p + 1;
      isLast := p > Length(name);
      cur := JoinPath(cur, part);
      if EntryIsSymlinkNoFollow(cur) then
      begin
        errMsg := 'destination path contains a symlink: ' + cur;
        Exit;
      end;
      if EntryExists(cur) then
      begin
        if EntryIsDirectory(cur) then
        begin
          if isLast and (e.Kind <> CONTAINER_KIND_DIR) then
          begin
            errMsg := 'cannot replace directory with file: ' + cur;
            Exit;
          end;
        end
        else
        begin
          if not isLast then
          begin
            errMsg := 'destination path component is not a directory: ' + cur;
            Exit;
          end;
          if e.Kind = CONTAINER_KIND_DIR then
          begin
            errMsg := 'cannot replace file with directory: ' + cur;
            Exit;
          end;
          if not EntryIsRegularNoFollow(cur) then
          begin
            errMsg := 'destination entry is not a regular file: ' + cur;
            Exit;
          end;
        end;
      end
      else
        Break;
    end;
  end;
  Result := True;
end;

function ComposeXattrBlob(const attrs: TXattrList; out blob: string;
  out errMsg: string): Boolean;
var
  arr: TXattrList;
  i, j, k, c, nameLen, valLen: Integer;
  tmp: TXattrRaw;
  name, value: string;
  total, need: QWord;
  startPos: SizeInt;

  procedure PutBlobU32(var dst: string; var p: SizeInt; v: LongWord);
  begin
    dst[p + 1] := AnsiChar(v and $FF);
    dst[p + 2] := AnsiChar((v shr 8) and $FF);
    dst[p + 3] := AnsiChar((v shr 16) and $FF);
    dst[p + 4] := AnsiChar((v shr 24) and $FF);
    Inc(p, 4);
  end;
begin
  Result := False;
  blob := '';
  errMsg := '';
  if Length(attrs) > METADATA_MAX_XATTR_COUNT then
  begin
    errMsg := 'too many extended attributes';
    Exit;
  end;
  arr := nil;
  SetLength(arr, Length(attrs));
  for i := 0 to Length(attrs) - 1 do
    arr[i] := attrs[i];
  for i := 1 to Length(arr) - 1 do
  begin
    tmp := arr[i];
    j := i - 1;
    while (j >= 0) and (CompareStr(arr[j].Name, tmp.Name) > 0) do
    begin
      arr[j + 1] := arr[j];
      Dec(j);
    end;
    arr[j + 1] := tmp;
  end;
  total := 0;
  for k := 0 to Length(arr) - 1 do
  begin
    name := arr[k].Name;
    value := arr[k].Value;
    if (Length(name) < 6) or (Length(name) > METADATA_MAX_XATTR_NAME) or
       (Copy(name, 1, 5) <> 'user.') then
    begin
      errMsg := 'invalid extended attribute name';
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
    if k > 0 then
      if arr[k - 1].Name = name then
      begin
        errMsg := 'duplicate extended attribute name';
        Exit;
      end;
    if Length(value) > METADATA_MAX_XATTR_VALUE then
    begin
      errMsg := 'extended attribute value is too large';
      Exit;
    end;
    nameLen := Length(name);
    valLen := Length(value);
    need := QWord(8) + QWord(nameLen) + QWord(valLen);
    if (total > High(QWord) - need) or
       (total + need > QWord(METADATA_MAX_BLOB)) then
    begin
      errMsg := 'extended attribute metadata is too large';
      Exit;
    end;
    startPos := Length(blob);
    SetLength(blob, startPos + Integer(need));
    PutBlobU32(blob, startPos, LongWord(nameLen));
    PutBlobU32(blob, startPos, LongWord(valLen));
    if nameLen > 0 then Move(name[1], blob[startPos + 1], nameLen);
    Inc(startPos, nameLen);
    if valLen > 0 then Move(value[1], blob[startPos + 1], valLen);
    Inc(total, need);
  end;
  Result := True;
end;

function FillEntryMetadata(const fullPath, rel: string; var e: TContainerEntry;
  metadataFeatures: LongWord; var state: TRunState; const warnPath: string;
  out errMsg: string): Boolean;
var
  st: TEntryStatInfo;
  attrs: TXattrList;
  blob, xerr: string;
begin
  Result := False;
  errMsg := '';
  if not EntryStatNoFollow(fullPath, st) then
  begin
    errMsg := 'cannot stat "' + rel + '"';
    Exit;
  end;
  case e.Kind of
    CONTAINER_KIND_DIR: e.Mode := st.Mode and $3FF;
    CONTAINER_KIND_SYMLINK: e.Mode := 0;
  else
    e.Mode := st.Mode and $1FF;
  end;
  if (metadataFeatures and METADATA_FEATURE_OWNER) <> 0 then
  begin
    if st.Uid = $FFFFFFFF then e.Uid := 0 else e.Uid := st.Uid;
    if st.Gid = $FFFFFFFF then e.Gid := 0 else e.Gid := st.Gid;
  end
  else
  begin
    e.Uid := 0;
    e.Gid := 0;
  end;
  e.MtimeSec := st.MtimeSec;
  if e.MtimeSec < METADATA_MIN_MTIME_SEC then
    e.MtimeSec := METADATA_MIN_MTIME_SEC
  else if e.MtimeSec > METADATA_MAX_MTIME_SEC then
    e.MtimeSec := METADATA_MAX_MTIME_SEC;
  e.MtimeNsec := st.MtimeNsec;
  if e.MtimeNsec > 999999999 then e.MtimeNsec := 0;
  e.LinkId := 0;
  e.XattrBlob := '';
  if ((metadataFeatures and METADATA_FEATURE_XATTR) <> 0) and
     ((e.Kind = CONTAINER_KIND_FILE) or (e.Kind = CONTAINER_KIND_DIR)) then
  begin
    if EntryListXattrs(fullPath, attrs, xerr) then
    begin
      if not ComposeXattrBlob(attrs, blob, xerr) then
      begin
        WarnFile(warnPath, 'skipping xattrs for "' + rel + '": ' + xerr);
        Inc(state.Counts.Warnings);
        e.XattrBlob := '';
      end
      else
        e.XattrBlob := blob;
    end
    else
    begin
      WarnFile(warnPath, 'skipping xattrs for "' + rel + '": ' + xerr);
      Inc(state.Counts.Warnings);
      e.XattrBlob := '';
    end;
  end;
  Result := True;
end;

procedure ApplyEntryMetadata(const path: string; const e: TContainerEntry;
  const cont: TContainer; isSymlink: Boolean; var state: TRunState;
  const warnPath: string);
var
  attrs: TXattrList;
  err, berr: string;
  k: Integer;
begin
  if cont.MetadataPolicy = METADATA_NONE then Exit;
  if (cont.MetadataFeatures and METADATA_FEATURE_OWNER) <> 0 then
    EntrySetMetaOwner(path, e.Uid, e.Gid, err); { best effort }
  if (not isSymlink) and
     ((cont.MetadataFeatures and METADATA_FEATURE_XATTR) <> 0) and
     (e.XattrBlob <> '') then
  begin
    if ParseXattrBlob(e.XattrBlob, attrs, berr) then
      for k := 0 to Length(attrs) - 1 do
        EntrySetXattr(path, attrs[k].Name, attrs[k].Value, err); { best effort }
  end;
  if (not isSymlink) and
     ((cont.MetadataFeatures and METADATA_FEATURE_MODE) <> 0) then
  begin
    if not EntrySetMetaMode(path, e.Mode, err) then
    begin
      WarnFile(warnPath, 'cannot restore mode for "' + e.Name + '": ' + err);
      Inc(state.Counts.Warnings);
    end;
  end;
  if (cont.MetadataFeatures and METADATA_FEATURE_MTIME) <> 0 then
  begin
    if not EntrySetMetaTime(path, e.MtimeSec, e.MtimeNsec, isSymlink, err) then
    begin
      WarnFile(warnPath, 'cannot restore timestamp for "' + e.Name + '": ' + err);
      Inc(state.Counts.Warnings);
    end;
  end;
end;

procedure ApplyDirMetadata(const root: string; const cont: TContainer;
  var state: TRunState; const warnPath: string);
var
  idxs: array of Integer;
  count: Integer;

  function DirDepth(idx: Integer): Integer;
  var
    k: Integer;
    nm: string;
  begin
    Result := 0;
    nm := cont.Entries[idx].Name;
    for k := 1 to Length(nm) do
      if nm[k] = '/' then Inc(Result);
  end;

  function LessIdx(a, b: Integer): Boolean;
  var
    da, db: Integer;
  begin
    da := DirDepth(a);
    db := DirDepth(b);
    if da <> db then
      Result := da > db
    else
      Result := CompareStr(cont.Entries[a].Name, cont.Entries[b].Name) < 0;
  end;

  procedure SortIdx(lo, hi: Integer);
  var
    i, j, pivot, tmp: Integer;
  begin
    if lo >= hi then Exit;
    pivot := idxs[(lo + hi) div 2];
    i := lo;
    j := hi;
    while i <= j do
    begin
      while LessIdx(idxs[i], pivot) do Inc(i);
      while LessIdx(pivot, idxs[j]) do Dec(j);
      if i <= j then
      begin
        tmp := idxs[i];
        idxs[i] := idxs[j];
        idxs[j] := tmp;
        Inc(i);
        Dec(j);
      end;
    end;
    if lo < j then SortIdx(lo, j);
    if i < hi then SortIdx(i, hi);
  end;
var
  i: Integer;
  e: TContainerEntry;
begin
  count := 0;
  idxs := nil;
  for i := 0 to Length(cont.Entries) - 1 do
    if cont.Entries[i].Kind = CONTAINER_KIND_DIR then
    begin
      if count >= Length(idxs) then SetLength(idxs, count + 16);
      idxs[count] := i;
      Inc(count);
    end;
  if count = 0 then Exit;
  SortIdx(0, count - 1);
  for i := 0 to count - 1 do
  begin
    e := cont.Entries[idxs[i]];
    ApplyEntryMetadata(JoinPath(root, e.Name), e, cont, False, state, warnPath);
  end;
end;

procedure MakeTreeWritableQuiet(const root: string);
var
  des: TDirEntries;
  err: string;
  i: Integer;
begin
  if (root = '') or not EntryExists(root) then Exit;
  if EntryIsSymlinkNoFollow(root) then Exit;
  if EntryIsDirectory(root) then
  begin
    EntrySetMetaMode(root, &700, err);
    if ListDirectory(root, des, err) then
      for i := 0 to Length(des) - 1 do
        MakeTreeWritableQuiet(JoinPath(root, des[i].Name));
  end
  else
    EntrySetMetaMode(root, &600, err);
end;

function VerifyFileAgainstEntry(const path: string; const e: TContainerEntry;
  out errMsg: string): Boolean;
var
  fd: cint;
  size: QWord;
  digest: TSha256Digest;
  derr: string;
begin
  Result := False;
  errMsg := '';
  if not OpenInputFile(path, fd, size, errMsg) then
  begin
    errMsg := 'cannot open "' + e.Name + '": ' + errMsg;
    Exit;
  end;
  try
    if size <> e.Size then
    begin
      errMsg := 'size mismatch (expected ' + IntToStr(e.Size) +
        ' B, got ' + IntToStr(size) + ' B)';
      Exit;
    end;
    if not HashFdAndRewind(fd, e.Size, digest, derr) then
    begin
      errMsg := derr;
      Exit;
    end;
    if not DigestsEqual(digest, e.Sha256) then
    begin
      errMsg := 'SHA-256 checksum mismatch';
      Exit;
    end;
    Result := True;
  finally
    CloseFd(fd);
  end;
end;

function CopyHardlinkFallback(const srcPath, dstPath: string;
  const e: TContainerEntry; noSync: Boolean; out errMsg: string): Boolean;
var
  fd: cint;
  srcSize: QWord;
  ctx: TSha256Ctx;
  buf: array[0..65535] of Byte;
  got: csize_t;
  total: QWord;
  digest: TSha256Digest;
  a: TAtomicOut;
  derr: string;
begin
  Result := False;
  errMsg := '';
  if not OpenInputFile(srcPath, fd, srcSize, errMsg) then
  begin
    errMsg := 'cannot open base file: ' + errMsg;
    Exit;
  end;
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  try
    if srcSize <> e.Size then
    begin
      errMsg := 'base file size mismatch';
      Exit;
    end;
    if not AtomicBegin(a, dstPath, errMsg) then Exit;
    try
      Sha256Init(ctx);
      total := 0;
      repeat
        if StopRequested then
        begin
          AtomicAbort(a);
          HaltIfStopped;
        end;
        if not ReadFd(fd, buf[0], csize_t(SizeOf(buf)), got, derr) then
        begin
          AtomicAbort(a);
          errMsg := 'read failed: ' + derr;
          Exit;
        end;
        if got = 0 then Break;
        if not AtomicWrite(a, buf[0], got, derr) then
        begin
          AtomicAbort(a);
          errMsg := derr;
          Exit;
        end;
        Sha256Update(ctx, @buf[0], QWord(got));
        Inc(total, QWord(got));
      until False;
      if total <> e.Size then
      begin
        AtomicAbort(a);
        errMsg := 'size mismatch while copying hardlink';
        Exit;
      end;
      Sha256Final(ctx, digest);
      if not DigestsEqual(digest, e.Sha256) then
      begin
        AtomicAbort(a);
        errMsg := 'SHA-256 checksum mismatch while copying hardlink';
        Exit;
      end;
      if StopRequested then
      begin
        AtomicAbort(a);
        HaltIfStopped;
      end;
      if not AtomicCommit(a, False, noSync, errMsg) then Exit;
    finally
      if a.Active then AtomicAbort(a);
    end;
    if not VerifyFileAgainstEntry(dstPath, e, errMsg) then Exit;
    Result := True;
  finally
    CloseFd(fd);
  end;
end;

function CompareByteOrder(List: TStringList; a, b: Integer): Integer;
begin
  Result := CompareStr(List[a], List[b]);
end;

{ Encoder temporaries go next to the output; when nothing is written there,
  to the default temporary directory. }
procedure SetEncoderTempDir(const dest: string; noOutput: Boolean);
var
  dir: string;
begin
  dir := '';
  if not noOutput then
  begin
    dir := ExtractFileDir(dest);
    if dir = '' then
      dir := '.';
  end;
  lolz_tmp_set_dir(PAnsiChar(AnsiString(dir)));
end;

procedure ProcessAddContainer(const opts: TOptions; var state: TRunState;
  const input: string; var res: TFileResult);
var
  dest, errMsg, failMsg, headerData, manifestData, trailerData: string;
  a: TAtomicOut;
  entries: TContainerEntries;
  entryCount: Integer;
  opt: TContainerOptions;
  currentOffset, totalInput, totalSize: QWord;
  manifestSha: TSha256Digest;
  files, dirs, symlinks, hardlinks, i: Integer;
  seenNames, neededDirs, seenInodes: TStringList;
  filterInfo: TFilterInfo;
  filterActive, singleFile, splitActive, metadataActive: Boolean;
  metadataMode, metadataFeatures, containerVersion, nextLinkId: LongWord;
  srepResolved, srepVersion, singleRel, singleLname, errTmp: string;
  idxSingle: Integer;
  filterSeq: Integer;
  splitW: TSplitWriter;
  verifyReader: TPartReader;
  solid: Boolean;
  blocks: TContainerBlocks;
  solidIdx: array of Integer;     { entries holding data, in walk order }
  solidPath: array of string;     { their source paths }
  solidCount: Integer;

  procedure AbortOutput;
  begin
    if a.Active then AtomicAbort(a);
    if splitW <> nil then splitW.Abort;
  end;

  function OutWrite(const data: string; out err: string): Boolean;
  begin
    Result := False;
    err := '';
    if Length(data) = 0 then
    begin
      Result := True;
      Exit;
    end;
    if splitActive then
      Result := splitW.Write(data[1], csize_t(Length(data)), err)
    else
      Result := AtomicWrite(a, data[1], csize_t(Length(data)), err);
  end;

  procedure AddEntry(const e: TContainerEntry);
  begin
    if entryCount >= Length(entries) then
      SetLength(entries, entryCount + 16);
    entries[entryCount] := e;
    Inc(entryCount);
  end;

  { A link can be harmless by itself and still leave the tree through another
    one, so this needs the whole list. }
  procedure DropUnsafeSymlinks;
  var
    verdicts: TLinkVerdicts;
    diskLink: string;
    k, kept: Integer;
  begin
    CheckSymlinkTree(entries, '', verdicts, diskLink);
    kept := 0;
    for k := 0 to Length(entries) - 1 do
      if verdicts[k] >= lvUnbacked then
      begin
        WarnFile(input, 'skipping symlink "' + entries[k].Name +
          '": its target does not stay inside the archived tree');
        Inc(state.Counts.Warnings);
      end
      else
      begin
        if kept <> k then entries[kept] := entries[k];
        Inc(kept);
      end;
    entryCount := kept;
    SetLength(entries, kept);
  end;

  function MatchesInclude(const rel: string): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    for k := 0 to opts.IncludeCount - 1 do
      if GlobMatch(opts.Includes[k], rel) then
        Exit(True);
  end;

  function IsExcluded(const rel: string): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    for k := 0 to opts.ExcludeCount - 1 do
      if GlobMatch(opts.Excludes[k], rel) then
        Exit(True);
  end;

  procedure EncodeOne(const rel, fullPath: string);
  var
    fd: cint;
    size, stored: QWord;
    e: TContainerEntry;
    digest: TSha256Digest;
    err2: string;
    encSink: TlolySink;
    encState: TSinkState;
    inp: TlolyInput;
    encOpts: TlolyEncOptions;
    stats: TlolyCodecStats;
    cerr: TlolyError;
    stC: cint;
    t0: QWord;
    origData, filteredData: string;
  begin
    if failMsg <> '' then Exit;
    fd := -1;
    if not EntryIsRegularNoFollow(fullPath) then
    begin
      failMsg := 'entry "' + rel + '": not a regular file';
      Exit;
    end;
    if not OpenInputFile(fullPath, fd, size, err2) then
    begin
      failMsg := 'cannot open "' + rel + '": ' + err2;
      Exit;
    end;
    try
      e.Kind := CONTAINER_KIND_FILE;
      e.Name := rel;
      e.Size := size;
      e.StoredOffset := currentOffset;
      e.StoredSize := 0;
      e.Method := CONTAINER_METHOD_LOLZ;
      if solid then
      begin
        e.Method := CONTAINER_METHOD_SOLID;
        e.StoredOffset := 0;
      end;
      e.Flags := 0;
      e.FilterKind := filterInfo.Kind;
      e.FilterParams := filterInfo.Params;
      e.FilterVersion := filterInfo.Version;
      e.Mode := 0;
      e.Uid := 0;
      e.Gid := 0;
      e.MtimeSec := 0;
      e.MtimeNsec := 0;
      e.LinkId := 0;
      e.XattrBlob := '';
      e.SymlinkTarget := '';
      if metadataActive then
      begin
        if not FillEntryMetadata(fullPath, rel, e, metadataFeatures, state,
          input, err2) then
        begin
          failMsg := 'entry "' + rel + '": ' + err2;
          Exit;
        end;
      end;
      if solid then
      begin
        { Encoded after the walk, in an order that puts similar files
          together (EncodeSolid). }
        e.Sha256 := Sha256OfString('');
        if size > High(QWord) - totalInput then
        begin
          failMsg := 'container is too large';
          Exit;
        end;
        Inc(totalInput, size);
        if size > 0 then
        begin
          if solidCount >= Length(solidIdx) then
          begin
            SetLength(solidIdx, solidCount * 2 + 16);
            SetLength(solidPath, Length(solidIdx));
          end;
          solidIdx[solidCount] := entryCount;
          solidPath[solidCount] := fullPath;
          Inc(solidCount);
        end
        { Nothing is read for an empty file, so make sure it is one: /proc
          and the like report size 0 for files with content. }
        else if not HashFdAndRewind(fd, 0, digest, err2) then
        begin
          failMsg := 'entry "' + rel + '": ' + err2;
          Exit;
        end;
        AddEntry(e);
        Exit;
      end;
      origData := '';
      filteredData := '';
      ProgressBeginUnit(size);
      if filterInfo.Kind = FILTER_NONE then
      begin
        ProgressRange(0.0, 0.02);
        if not HashFdAndRewind(fd, size, digest, err2) then
        begin
          failMsg := 'entry "' + rel + '": ' + err2;
          Exit;
        end;
        e.Sha256 := digest;
      end
      else
      begin
        ProgressRange(0.0, 0.05);
        if not ReadFdWholeHashed(fd, size,
          origData, digest, err2) then
        begin
          failMsg := 'entry "' + rel + '": ' + err2;
          Exit;
        end;
        e.Sha256 := digest;
        ProgressRange(0.05, 0.35, UpperCase(FilterName(filterInfo.Kind)));
        t0 := MonoUs;
        if not ApplyFilterForwardEx(filterInfo, origData, srepResolved,
          FilterThreads(opts), @FilterProgressCb, nil, filteredData, err2) then
        begin
          failMsg := 'entry "' + rel + '": filter failed: ' + err2;
          if StopRequested then HaltIfStopped;
          Exit;
        end;
        Inc(res.CodecUs, MonoUs - t0);
        Inc(GFilterUs, MonoUs - t0);
        { the codec only reads the filtered stream }
        origData := '';
      end;

      if opts.DryRun then
        SetupSink(encSink, encState, smDiscard, nil)
      else if splitActive then
        SetupSink(encSink, encState, smSplit, nil, False, 0, splitW)
      else
        SetupSink(encSink, encState, smAtomic, @a);
      InitInput(inp);
      if filterInfo.Kind = FILTER_NONE then
      begin
        inp.kind := LOLY_IN_FD;
        inp.fd := fd;
        inp.size := SizeHint(size);
      end
      else
      begin
        inp.kind := LOLY_IN_BUFFER;
        if Length(filteredData) > 0 then
          inp.data := PByte(PAnsiChar(filteredData))
        else
          inp.data := nil;
        inp.size := csize_t(Length(filteredData));
        inp.offset := 0;
      end;
      FillEncOptions(opts, encOpts);
      InitStats(stats);
      InitError(cerr);
      if filterInfo.Kind = FILTER_NONE then
        ProgressRange(0.02, 1.0)
      else
        ProgressRange(0.35, 1.0);
      t0 := MonoUs;
      stC := loly_encode(@inp, @encSink, @encOpts, @stats, @cerr);
      Inc(res.CodecUs, MonoUs - t0);
      if stC <> LOLY_OK then
      begin
        failMsg := 'entry "' + rel + '": ' + CErrorText(cerr, stC, encState.ErrMsg);
        Exit;
      end;
      stored := encState.OutCount;
      if stored = 0 then
      begin
        failMsg := 'entry "' + rel + '": encoder produced an empty stream';
        Exit;
      end;
      if (stored > High(QWord) - currentOffset) or
         (size > High(QWord) - totalInput) then
      begin
        failMsg := 'container is too large';
        Exit;
      end;
      e.StoredSize := stored;
      e.StoredOffset := currentOffset;
      Inc(currentOffset, stored);
      Inc(totalInput, size);
      AddEntry(e);
      ProgressAddOutput(stored, size);
      ProgressEndUnit;
    finally
      if fd >= 0 then CloseFd(fd);
    end;
  end;

  { Files with the same extension, then the same name, go next to each other:
    matches only reach back as far as the dictionary. }
  procedure SortSolid;
  var
    keys: TStringList;
    i, p, k: Integer;
    leaf, ext: string;
    idx: array of Integer;
    paths: array of string;
  begin
    keys := TStringList.Create;
    try
      keys.CaseSensitive := True;
      for i := 0 to solidCount - 1 do
      begin
        leaf := LowerCase(BaseNameOf(entries[solidIdx[i]].Name));
        ext := '';
        for p := Length(leaf) downto 2 do
          if leaf[p] = '.' then
          begin
            ext := Copy(leaf, p + 1, MaxInt);
            Break;
          end;
        { #1 sorts below every byte a name may hold }
        keys.AddObject(ext + #1 + leaf + #1 + entries[solidIdx[i]].Name,
          TObject(PtrInt(i)));
      end;
      keys.Sorted := False;
      keys.CustomSort(@CompareByteOrder);
      idx := nil;
      paths := nil;
      SetLength(idx, solidCount);
      SetLength(paths, solidCount);
      for i := 0 to solidCount - 1 do
      begin
        k := PtrInt(keys.Objects[i]);
        idx[i] := solidIdx[k];
        paths[i] := solidPath[k];
      end;
      for i := 0 to solidCount - 1 do
      begin
        solidIdx[i] := idx[i];
        solidPath[i] := paths[i];
      end;
    finally
      keys.Free;
    end;
  end;

  { Read a whole file of the expected size into buf at offset `at`. }
  function ReadSolidFile(fd: cint; var buf: string; at, size: QWord;
    out digest: TSha256Digest; out err: string): Boolean;
  var
    done, chunk: QWord;
    got: csize_t;
    extra: Byte;
    ctx: TSha256Ctx;
  begin
    Result := False;
    err := '';
    done := 0;
    while done < size do
    begin
      if StopRequested then HaltIfStopped;
      chunk := size - done;
      if chunk > 65536 then chunk := 65536;
      if not ReadFd(fd, buf[SizeInt(at + done) + 1], csize_t(chunk), got, err) then
      begin
        err := 'read failed: ' + err;
        Exit;
      end;
      if got = 0 then
      begin
        err := 'file changed while reading (shorter than expected)';
        Exit;
      end;
      Inc(done, got);
    end;
    if not ReadFd(fd, extra, 1, got, err) then
    begin
      err := 'read failed: ' + err;
      Exit;
    end;
    if got > 0 then
    begin
      err := 'file changed while reading (larger than expected)';
      Exit;
    end;
    Sha256Init(ctx);
    Sha256Update(ctx, @buf[SizeInt(at) + 1], size);
    Sha256Final(ctx, digest);
    Result := True;
  end;

  { One block: sorted files [first, last] of total `raw` bytes -> one stream. }
  procedure EncodeBlock(first, last: Integer; raw: QWord);
  var
    i, n, fd: cint;
    size, at, stored, t0: QWord;
    buf, filtered, err2: string;
    direct: Boolean;
    encSink: TlolySink;
    encState: TSinkState;
    inp: TlolyInput;
    encOpts: TlolyEncOptions;
    stats: TlolyCodecStats;
    cerr: TlolyError;
    stC: cint;
    digest: TSha256Digest;
    what: string;

    function Name1: string;
    begin
      Result := entries[solidIdx[first]].Name;
    end;

  begin
    if failMsg <> '' then Exit;
    what := 'solid block ' + IntToStr(Length(blocks));
    if first = last then what := 'entry "' + Name1 + '"';
    ProgressBeginUnit(raw);
    fd := -1;
    buf := '';
    filtered := '';
    { A file alone in its block is streamed from the file, so a large one is
      not held twice in memory. }
    direct := (first = last) and (filterInfo.Kind = FILTER_NONE);
    try
      if direct then
      begin
        if not OpenInputFile(solidPath[first], fd, size, err2) then
        begin
          failMsg := 'cannot open "' + Name1 + '": ' + err2;
          Exit;
        end;
        if size <> raw then
        begin
          failMsg := what + ': file changed while reading';
          Exit;
        end;
        ProgressRange(0.0, 0.02);
        if not HashFdAndRewind(fd, size, digest, err2) then
        begin
          failMsg := what + ': ' + err2;
          Exit;
        end;
        entries[solidIdx[first]].Sha256 := digest;
        entries[solidIdx[first]].StoredOffset := 0;
        entries[solidIdx[first]].StoredSize := QWord(Length(blocks));
      end
      else
      begin
        if raw > QWord(High(SizeInt)) then
        begin
          failMsg := what + ': too large for this build';
          Exit;
        end;
        SetLength(buf, SizeInt(raw));
        at := 0;
        for i := first to last do
        begin
          n := solidIdx[i];
          size := entries[n].Size;
          if not OpenInputFile(solidPath[i], fd, stored, err2) then
          begin
            failMsg := 'cannot open "' + entries[n].Name + '": ' + err2;
            Exit;
          end;
          if stored <> size then
          begin
            failMsg := 'entry "' + entries[n].Name +
              '": file changed while reading';
            Exit;
          end;
          if not ReadSolidFile(fd, buf, at, size, digest, err2) then
          begin
            failMsg := 'entry "' + entries[n].Name + '": ' + err2;
            Exit;
          end;
          CloseFd(fd);
          fd := -1;
          entries[n].Sha256 := digest;
          entries[n].StoredOffset := at;
          entries[n].StoredSize := QWord(Length(blocks));
          Inc(at, size);
        end;
        if filterInfo.Kind <> FILTER_NONE then
        begin
          ProgressRange(0.05, 0.35, UpperCase(FilterName(filterInfo.Kind)));
          t0 := MonoUs;
          if not ApplyFilterForwardEx(filterInfo, buf, srepResolved,
            FilterThreads(opts), @FilterProgressCb, nil, filtered, err2) then
          begin
            failMsg := what + ': filter failed: ' + err2;
            if StopRequested then HaltIfStopped;
            Exit;
          end;
          Inc(res.CodecUs, MonoUs - t0);
          Inc(GFilterUs, MonoUs - t0);
          buf := filtered;
          filtered := '';
        end;
      end;

      if opts.DryRun then
        SetupSink(encSink, encState, smDiscard, nil)
      else if splitActive then
        SetupSink(encSink, encState, smSplit, nil, False, 0, splitW)
      else
        SetupSink(encSink, encState, smAtomic, @a);
      InitInput(inp);
      if direct then
      begin
        inp.kind := LOLY_IN_FD;
        inp.fd := fd;
        inp.size := SizeHint(raw);
        ProgressRange(0.02, 1.0);
      end
      else
      begin
        inp.kind := LOLY_IN_BUFFER;
        if Length(buf) > 0 then
          inp.data := PByte(PAnsiChar(buf))
        else
          inp.data := nil;
        inp.size := csize_t(Length(buf));
        inp.offset := 0;
        if filterInfo.Kind = FILTER_NONE then
          ProgressRange(0.02, 1.0)
        else
          ProgressRange(0.35, 1.0);
      end;
      FillEncOptions(opts, encOpts);
      { Every extra stream has its own history, which defeats a solid block:
        without -th use one.  The codec's default splits inputs of 16 MiB and
        more at levels 1-3; below that it is one stream anyway. }
      if (not opts.ThreadsGiven) and (opts.Codec.Level < 4) and
         (inp.size >= 16 * 1024 * 1024) then
        encOpts.threads := 1;
      InitStats(stats);
      InitError(cerr);
      t0 := MonoUs;
      stC := loly_encode(@inp, @encSink, @encOpts, @stats, @cerr);
      Inc(res.CodecUs, MonoUs - t0);
      if stC <> LOLY_OK then
      begin
        failMsg := what + ': ' + CErrorText(cerr, stC, encState.ErrMsg);
        Exit;
      end;
      stored := encState.OutCount;
      if stored = 0 then
      begin
        failMsg := what + ': encoder produced an empty stream';
        Exit;
      end;
      if stored > High(QWord) - currentOffset then
      begin
        failMsg := 'container is too large';
        Exit;
      end;
      n := Length(blocks);
      SetLength(blocks, n + 1);
      blocks[n].Offset := currentOffset;
      blocks[n].StoredSize := stored;
      blocks[n].RawSize := raw;
      Inc(currentOffset, stored);
      ProgressAddOutput(stored, raw);
      ProgressEndUnit;
    finally
      if fd >= 0 then CloseFd(fd);
    end;
  end;

  { Pack the collected files into blocks of at most opts.SolidBlock bytes; a
    file larger than that gets a block of its own. }
  procedure EncodeSolid;
  var
    i, first, j: Integer;
    raw, size, limit: QWord;
    links: TStringList;
  begin
    limit := opts.SolidBlock;
    SortSolid;
    first := 0;
    raw := 0;
    for i := 0 to solidCount - 1 do
    begin
      if (failMsg <> '') or StopRequested then Exit;
      size := entries[solidIdx[i]].Size;
      if (i > first) and ((raw >= limit) or (size > limit - raw)) then
      begin
        EncodeBlock(first, i - 1, raw);
        first := i;
        raw := 0;
      end;
      Inc(raw, size);
    end;
    if (solidCount > first) and (failMsg = '') and not StopRequested then
      EncodeBlock(first, solidCount - 1, raw);
    if failMsg <> '' then Exit;
    { hardlink entries repeat their base file's hash, known only now }
    links := TStringList.Create;
    try
      links.Sorted := True;
      for i := 0 to entryCount - 1 do
        if (entries[i].Kind = CONTAINER_KIND_FILE) and (entries[i].LinkId <> 0) then
          links.AddObject(IntToStr(entries[i].LinkId), TObject(PtrInt(i)));
      for i := 0 to entryCount - 1 do
        if (entries[i].Kind = CONTAINER_KIND_HARDLINK) and
           links.Find(IntToStr(entries[i].LinkId), j) then
          entries[i].Sha256 := entries[PtrInt(links.Objects[j])].Sha256;
    finally
      links.Free;
    end;
  end;

  { Pre-scan for --include: mark every directory whose subtree contains at
    least one included regular file (excluding excluded subtrees/files), so
    those ancestor directories are emitted even when no include pattern
    matches their own path.  Matching directories are kept directly by Walk;
    include lists never match symlinks/special files. }
  function ScanNeeded(const relDir: string): Boolean;
  var
    fullDir, rel, err2: string;
    des: TDirEntries;
    i: Integer;
    de: TDirEntry;
    childHas: Boolean;
  begin
    Result := False;
    if (failMsg <> '') or StopRequested then Exit;
    if relDir = '' then
      fullDir := input
    else
      fullDir := JoinPath(input, relDir);
    if not ListDirectory(fullDir, des, err2) then
    begin
      failMsg := 'cannot read directory "' + fullDir + '": ' + err2;
      Exit;
    end;
    for i := 0 to Length(des) - 1 do
    begin
      if (failMsg <> '') or StopRequested then Exit;
      de := des[i];
      if relDir = '' then
        rel := de.Name
      else
        rel := relDir + '/' + de.Name;
      if IsExcluded(rel) then Continue;
      if de.IsDir then
      begin
        childHas := ScanNeeded(rel);
        if (failMsg <> '') or StopRequested then Exit;
        if childHas then
        begin
          if neededDirs.IndexOf(rel) < 0 then
            neededDirs.Add(rel);
          Result := True;
        end;
      end
      else if de.IsRegular then
      begin
        if MatchesInclude(rel) then
          Result := True;
      end;
    end;
  end;

  { Bytes the walk below will store, for the progress bar only: unreadable
    entries are left for the walk to report. }
  procedure ScanSize(const relDir: string; var total: QWord);
  var
    fullDir, rel, err2: string;
    des: TDirEntries;
    i: Integer;
    de: TDirEntry;
    fd: cint;
    size: QWord;
  begin
    if StopRequested then Exit;
    if relDir = '' then
      fullDir := input
    else
      fullDir := JoinPath(input, relDir);
    if not ListDirectory(fullDir, des, err2) then Exit;
    for i := 0 to Length(des) - 1 do
    begin
      de := des[i];
      if relDir = '' then
        rel := de.Name
      else
        rel := relDir + '/' + de.Name;
      if IsExcluded(rel) or de.IsSymlink then Continue;
      if de.IsDir then
        ScanSize(rel, total)
      else if de.IsRegular and
              ((opts.IncludeCount = 0) or MatchesInclude(rel)) and
              OpenInputFile(JoinPath(input, rel), fd, size, err2) then
      begin
        CloseFd(fd);
        if size <= High(QWord) - total then Inc(total, size);
      end;
    end;
  end;

  { Progress total of a container add. }
  function InputSize: QWord;
  var
    fd: cint;
    err2: string;
  begin
    Result := 0;
    if not singleFile then
      ScanSize('', Result)
    else if OpenInputFile(input, fd, Result, err2) then
      CloseFd(fd);
  end;

  procedure Walk(const relDir: string);
  var
    fullDir, rel, err2, lname, target, linkKey, fullPath: string;
    des: TDirEntries;
    i, idx, prevIdx: Integer;
    de: TDirEntry;
    e: TContainerEntry;
    st: TEntryStatInfo;
    haveSt, keepDir: Boolean;
  begin
    if (failMsg <> '') or StopRequested then Exit;
    if relDir = '' then
      fullDir := input
    else
      fullDir := JoinPath(input, relDir);
    if not ListDirectory(fullDir, des, err2) then
    begin
      failMsg := 'cannot read directory "' + fullDir + '": ' + err2;
      Exit;
    end;
    if Length(des) > 1 then
      SortDirEntries(des, 0, Length(des) - 1);
    for i := 0 to Length(des) - 1 do
    begin
      if (failMsg <> '') or StopRequested then Exit;
      de := des[i];
      if relDir = '' then
        rel := de.Name
      else
        rel := relDir + '/' + de.Name;
      if IsExcluded(rel) then Continue;
      if de.Error <> '' then
      begin
        failMsg := 'cannot archive "' + JoinPath(input, rel) + '": ' + de.Error;
        Exit;
      end;
      if de.IsSymlink then
      begin
        if metadataActive and
           ((metadataFeatures and METADATA_FEATURE_SYMLINK) <> 0) and
           (opts.IncludeCount = 0) then
        begin
          fullPath := JoinPath(input, rel);
          target := '';
          if not EntryReadLink(fullPath, target, err2) then
          begin
            failMsg := 'cannot archive "' + fullPath + '": ' + err2;
            Exit;
          end;
          if not ValidateSymlinkTarget(rel, target, err2) then
          begin
            WarnFile(input, 'skipping symlink "' + rel + '": ' + err2);
            Inc(state.Counts.Warnings);
            Continue;
          end;
          if not ValidateContainerPath(rel, err2) then
          begin
            failMsg := 'cannot store path "' + rel + '": ' + err2;
            Exit;
          end;
          lname := LowerCase(rel);
          if seenNames.Find(lname, idx) then
          begin
            failMsg := 'duplicate or case-colliding path "' + rel + '"';
            Exit;
          end;
          seenNames.Add(lname);
          e.Kind := CONTAINER_KIND_SYMLINK;
          e.Name := rel;
          e.Size := 0;
          e.StoredOffset := 0;
          e.StoredSize := 0;
          e.Method := CONTAINER_METHOD_NONE;
          e.Flags := 0;
          e.Sha256 := Sha256OfString(target);
          e.FilterKind := FILTER_NONE;
          e.FilterParams := '';
          e.FilterVersion := '';
          e.Mode := 0;
          e.Uid := 0;
          e.Gid := 0;
          e.MtimeSec := 0;
          e.MtimeNsec := 0;
          e.LinkId := 0;
          e.XattrBlob := '';
          e.SymlinkTarget := target;
          if not FillEntryMetadata(fullPath, rel, e, metadataFeatures, state,
            input, err2) then
          begin
            failMsg := 'entry "' + rel + '": ' + err2;
            Exit;
          end;
          AddEntry(e);
        end
        else
        begin
          WarnFile(input, 'skipping symlink "' + rel + '"');
          Inc(state.Counts.Warnings);
        end;
        Continue;
      end;
      if (not de.IsDir) and (not de.IsRegular) then
      begin
        WarnFile(input, 'skipping special file "' + rel + '"');
        Inc(state.Counts.Warnings);
        Continue;
      end;
      if de.IsDir then
      begin
        keepDir := (opts.IncludeCount = 0) or MatchesInclude(rel) or
          (neededDirs.IndexOf(rel) >= 0);
        if keepDir then
        begin
          if not ValidateContainerPath(rel, err2) then
          begin
            failMsg := 'cannot store path "' + rel + '": ' + err2;
            Exit;
          end;
          lname := LowerCase(rel);
          if seenNames.Find(lname, idx) then
          begin
            failMsg := 'duplicate or case-colliding path "' + rel + '"';
            Exit;
          end;
          seenNames.Add(lname);
          e.Kind := CONTAINER_KIND_DIR;
          e.Name := rel;
          e.Size := 0;
          e.StoredOffset := 0;
          e.StoredSize := 0;
          e.Method := CONTAINER_METHOD_NONE;
          e.Flags := 0;
          FillChar(e.Sha256, SizeOf(e.Sha256), 0);
          e.FilterKind := FILTER_NONE;
          e.FilterParams := '';
          e.FilterVersion := '';
          e.Mode := 0;
          e.Uid := 0;
          e.Gid := 0;
          e.MtimeSec := 0;
          e.MtimeNsec := 0;
          e.LinkId := 0;
          e.XattrBlob := '';
          e.SymlinkTarget := '';
          if metadataActive then
          begin
            if not FillEntryMetadata(JoinPath(input, rel), rel, e,
              metadataFeatures, state, input, err2) then
            begin
              failMsg := 'entry "' + rel + '": ' + err2;
              Exit;
            end;
          end;
          AddEntry(e);
        end;
        Walk(rel);
        Continue;
      end;
      if de.IsRegular then
      begin
        if (opts.IncludeCount > 0) and not MatchesInclude(rel) then
          Continue;
        if not ValidateContainerPath(rel, err2) then
        begin
          failMsg := 'cannot store path "' + rel + '": ' + err2;
          Exit;
        end;
        lname := LowerCase(rel);
        if seenNames.Find(lname, idx) then
        begin
          failMsg := 'duplicate or case-colliding path "' + rel + '"';
          Exit;
        end;
        seenNames.Add(lname);
        fullPath := JoinPath(input, rel);
        haveSt := False;
        if metadataActive and
           ((metadataFeatures and METADATA_FEATURE_HARDLINK) <> 0) then
        begin
          if EntryStatNoFollow(fullPath, st) then haveSt := True;
        end;
        if haveSt and (st.NLink >= 2) and
           not ((st.Dev = 0) and (st.Ino = 0)) then
        begin
          linkKey := IntToStr(st.Dev) + ':' + IntToStr(st.Ino);
          if seenInodes.Find(linkKey, idx) then
          begin
            prevIdx := PtrInt(seenInodes.Objects[idx]);
            if (prevIdx < 0) or (prevIdx >= entryCount) or
               (entries[prevIdx].Kind <> CONTAINER_KIND_FILE) then
            begin
              failMsg := 'internal error: invalid hardlink map for "' + rel + '"';
              Exit;
            end;
            if entries[prevIdx].LinkId = 0 then
            begin
              if nextLinkId >= High(LongWord) then
              begin
                failMsg := 'too many hardlink groups';
                Exit;
              end;
              entries[prevIdx].LinkId := nextLinkId;
              Inc(nextLinkId);
            end;
            e.Kind := CONTAINER_KIND_HARDLINK;
            e.Name := rel;
            e.Size := entries[prevIdx].Size;
            e.StoredOffset := 0;
            e.StoredSize := 0;
            e.Method := CONTAINER_METHOD_NONE;
            e.Flags := 0;
            e.Sha256 := entries[prevIdx].Sha256;
            e.FilterKind := FILTER_NONE;
            e.FilterParams := '';
            e.FilterVersion := '';
            e.Mode := entries[prevIdx].Mode;
            e.Uid := entries[prevIdx].Uid;
            e.Gid := entries[prevIdx].Gid;
            e.MtimeSec := entries[prevIdx].MtimeSec;
            e.MtimeNsec := entries[prevIdx].MtimeNsec;
            e.LinkId := entries[prevIdx].LinkId;
            e.XattrBlob := entries[prevIdx].XattrBlob;
            e.SymlinkTarget := '';
            if e.Size > High(QWord) - totalInput then
            begin
              failMsg := 'container is too large';
              Exit;
            end;
            Inc(totalInput, e.Size);
            AddEntry(e);
            ProgressBeginUnit(e.Size);
            ProgressEndUnit;
            Continue;
          end;
        end;
        EncodeOne(rel, fullPath);
        if failMsg <> '' then Exit;
        if haveSt and (st.NLink >= 2) and
           not ((st.Dev = 0) and (st.Ino = 0)) then
        begin
          linkKey := IntToStr(st.Dev) + ':' + IntToStr(st.Ino);
          if not seenInodes.Find(linkKey, idx) then
            seenInodes.AddObject(linkKey, TObject(PtrInt(entryCount - 1)));
        end;
        Continue;
      end;
    end;
  end;

var
  t0, verifyStart: QWord;
  verified: Boolean;
begin
  res.IsContainer := True;
  singleFile := not EntryIsDirectory(input);
  filterInfo.Kind := FILTER_NONE;
  filterInfo.Params := '';
  filterInfo.Version := '';
  filterActive := opts.Filter.Kind <> FILTER_NONE;
  srepResolved := '';
  if filterActive then
  begin
    filterInfo.Kind := opts.Filter.Kind;
    filterInfo.Params := opts.Filter.Params;
    if filterInfo.Kind = FILTER_OSREP then
      filterInfo.Version := OsrepVersionString
    else if filterInfo.Kind = FILTER_SREP then
    begin
      if not EnsureSrepReady(opts.SrepPath, srepResolved, srepVersion,
        errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      filterInfo.Version := srepVersion;
    end
    else
    begin
      res.ErrorMsg := 'unsupported filter';
      Exit;
    end;
  end;
  metadataMode := opts.MetadataMode;
  metadataActive := (metadataMode = METADATA_BASIC) or
    (metadataMode = METADATA_FULL);
  if not metadataActive then
  begin
    metadataMode := METADATA_NONE;
    metadataFeatures := 0;
    containerVersion := CONTAINER_VERSION;
  end
  else
  begin
    containerVersion := CONTAINER_VERSION_V3;
    if metadataMode = METADATA_BASIC then
      metadataFeatures := METADATA_FEATURE_MTIME or METADATA_FEATURE_MODE
    else
      metadataFeatures := MetadataPlatformFeatures;
  end;
  solid := opts.Solid;
  if solid then
    containerVersion := CONTAINER_VERSION_SOLID;
  blocks := nil;
  solidIdx := nil;
  solidPath := nil;
  solidCount := 0;
  GFilterKind := filterInfo.Kind;
  dest := ResolveDest(opts, input);
  splitActive := opts.SplitSize > 0;
  if splitActive then
  begin
    res.SplitSize := opts.SplitSize;
    res.OutputName := SplitPartPath(dest, 1);
  end
  else
    res.OutputName := dest;
  if (not singleFile) and PathIsWithin(dest, input) then
  begin
    res.ErrorMsg := 'output path is inside the input directory: ' + dest;
    Exit;
  end;
  if splitActive then
  begin
    if not ClaimSplitOutput(state, opts, input, dest, errMsg) then
    begin
      res.ErrorMsg := errMsg;
      Exit;
    end;
  end
  else if not ClaimOutput(state, opts, input, dest, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  SetEncoderTempDir(dest, opts.DryRun);
  FillContainerOptions(opts, opt);
  if solid and not opts.ThreadsGiven then
    opt.Threads := 1;
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  splitW := nil;
  seenNames := TStringList.Create;
  seenNames.Sorted := True;
  seenNames.CaseSensitive := True;
  neededDirs := TStringList.Create;
  neededDirs.Sorted := False;
  seenInodes := TStringList.Create;
  seenInodes.Sorted := True;
  seenInodes.CaseSensitive := True;
  nextLinkId := 1;
  entries := nil;
  entryCount := 0;
  filterSeq := 0;
  currentOffset := CONTAINER_HEADER_SIZE;
  totalInput := 0;
  failMsg := '';
  try
    if (not singleFile) and (opts.IncludeCount > 0) then
    begin
      ScanNeeded('');
      if failMsg <> '' then
      begin
        res.ErrorMsg := failMsg;
        Exit;
      end;
      if StopRequested then HaltIfStopped;
    end;
    if ProgressEnabled then
      ProgressSetTotal(InputSize);
    BuildContainerHeaderV(containerVersion, headerData);
    if not opts.DryRun then
    begin
      if splitActive then
      begin
        splitW := TSplitWriter.Create(dest, opts.SplitSize, opts.NoSync);
        if not splitW.BeginWrite(errMsg) then
        begin
          res.ErrorMsg := errMsg;
          Exit;
        end;
      end
      else if not AtomicBegin(a, dest, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      if not OutWrite(headerData, errMsg) then
      begin
        AbortOutput;
        res.ErrorMsg := errMsg;
        Exit;
      end;
    end;
    if singleFile then
    begin
      singleRel := BaseNameOf(TrimTrailingSeparators(input));
      if (not IsExcluded(singleRel)) and
         ((opts.IncludeCount = 0) or MatchesInclude(singleRel)) then
      begin
        if not ValidateContainerPath(singleRel, errTmp) then
        begin
          failMsg := 'cannot store path "' + singleRel + '": ' + errTmp;
        end
        else
        begin
          singleLname := LowerCase(singleRel);
          if seenNames.Find(singleLname, idxSingle) then
            failMsg := 'duplicate or case-colliding path "' + singleRel + '"'
          else
          begin
            seenNames.Add(singleLname);
            EncodeOne(singleRel, input);
          end;
        end;
      end;
    end
    else
      Walk('');
    if solid and (failMsg = '') and not StopRequested then
      EncodeSolid;
    res.InBytes := totalInput;
    res.OriginalSize := totalInput;
    if StopRequested then HaltIfStopped;
    if failMsg <> '' then
    begin
      AbortOutput;
      res.ErrorMsg := failMsg;
      Exit;
    end;
    SetLength(entries, entryCount);
    DropUnsafeSymlinks;
    if solid then
      verified := SerializeManifestSolid(metadataMode, metadataFeatures,
        entries, blocks, opt, filterInfo, manifestData, errMsg)
    else
      verified := SerializeManifestV(containerVersion, metadataMode,
        metadataFeatures, entries, opt, filterInfo, manifestData, errMsg);
    if not verified then
    begin
      AbortOutput;
      res.ErrorMsg := errMsg;
      Exit;
    end;
    manifestSha := Sha256OfString(manifestData);
    if QWord(Length(manifestData)) > High(QWord) - currentOffset then
    begin
      AbortOutput;
      res.ErrorMsg := 'container is too large';
      Exit;
    end;
    totalSize := currentOffset + QWord(Length(manifestData)) + CONTAINER_TRAILER_SIZE;
    BuildContainerTrailerV(containerVersion, currentOffset,
      QWord(Length(manifestData)), totalSize, QWord(entryCount), manifestSha,
      trailerData);
    if not opts.DryRun then
    begin
      if not OutWrite(manifestData, errMsg) then
      begin
        AbortOutput;
        res.ErrorMsg := errMsg;
        Exit;
      end;
      if not OutWrite(trailerData, errMsg) then
      begin
        AbortOutput;
        res.ErrorMsg := errMsg;
        Exit;
      end;
    end;
    files := 0;
    dirs := 0;
    symlinks := 0;
    hardlinks := 0;
    for i := 0 to entryCount - 1 do
      case entries[i].Kind of
        CONTAINER_KIND_DIR: Inc(dirs);
        CONTAINER_KIND_SYMLINK: Inc(symlinks);
        CONTAINER_KIND_HARDLINK: Inc(hardlinks);
      else
        Inc(files);
      end;
    res.EntryCount := entryCount;
    res.FileCount := files;
    res.DirCount := dirs;
    res.SymlinkCount := symlinks;
    res.HardlinkCount := hardlinks;
    res.OutBytes := totalSize;
    res.HasCont := True;
    res.Cont.Version := containerVersion;
    res.Cont.MetadataPolicy := metadataMode;
    res.Cont.MetadataFeatures := metadataFeatures;
    res.Cont.Flags := 0;
    res.Cont.FileSize := totalSize;
    res.Cont.ManifestOffset := currentOffset;
    res.Cont.ManifestSize := QWord(Length(manifestData));
    res.Cont.EntryCount := entryCount;
    res.Cont.Opt := opt;
    res.Cont.FilterKind := filterInfo.Kind;
    res.Cont.FilterParams := filterInfo.Params;
    res.Cont.FilterVersion := filterInfo.Version;
    res.Cont.Blocks := blocks;
    if opts.DryRun then
    begin
      if splitActive then
      begin
        if not SplitPartCount(totalSize, opts.SplitSize, res.SplitParts, errMsg) then
        begin
          res.ErrorMsg := errMsg;
          Exit;
        end;
      end;
      res.Ok := True;
      Exit;
    end;
    if splitActive then
    begin
      if not splitW.FinishStaging(errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      res.SplitParts := splitW.PartCount;
    end;
    if StopRequested then
    begin
      AbortOutput;
      HaltIfStopped;
    end;
    if not opts.NoVerify then
    begin
      { the check runs the inverse filter too: count it as verification }
      res.FilterUs := GFilterUs;
      verifyStart := MonoUs;
      ProgressDone;
      ProgressPhase('Verifying', totalInput);
      if splitActive then
      begin
        verifyReader := splitW.StageReader(errMsg);
        if verifyReader = nil then
        begin
          AbortOutput;
          res.ErrorMsg := errMsg;
          Exit;
        end;
        try
          if not VerifyContainerSource(ContainerSourceFromParts(verifyReader),
            opts, DirOrDot(splitW.BasePath), errMsg) then
          begin
            AbortOutput;
            res.ErrorMsg := 'verification failed: ' + errMsg;
            Exit;
          end;
        finally
          verifyReader.Free;
        end;
      end
      else if not VerifyContainerFile(a.TmpPath, opts, errMsg) then
      begin
        AbortOutput;
        res.ErrorMsg := 'verification failed: ' + errMsg;
        Exit;
      end;
      Inc(res.VerifyUs, MonoUs - verifyStart);
      GFilterUs := res.FilterUs;
    end;
    if StopRequested then
    begin
      AbortOutput;
      HaltIfStopped;
    end;
    t0 := MonoUs;
    if splitActive then
    begin
      if not splitW.Publish(opts.Force, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
    end
    else if not AtomicCommit(a, opts.Force, opts.NoSync, errMsg) then
    begin
      res.ErrorMsg := errMsg;
      Exit;
    end;
    Inc(res.WriteUs, MonoUs - t0);
    res.Ok := True;
  finally
    AbortOutput;
    if splitW <> nil then
    begin
      splitW.Free;
      splitW := nil;
    end;
    neededDirs.Free;
    seenNames.Free;
    if seenInodes <> nil then seenInodes.Free;
  end;
end;

type
  { The output limit in force for one input. }
  TLimitKind = (lkNone, lkOption, lkDisk, lkFallback);
  TOutputLimit = record
    Kind: TLimitKind;
    Max: QWord;      { bytes; meaningless when Kind = lkNone }
    Dir: string;     { lkDisk/lkFallback: destination directory }
  end;

{ Limit given by --max-output alone (t, stdout): none unless nonzero. }
function OptionLimit(const opts: TOptions): TOutputLimit;
begin
  Result.Kind := lkNone;
  Result.Max := 0;
  Result.Dir := '';
  if opts.MaxOutput <> 0 then
  begin
    Result.Kind := lkOption;
    Result.Max := opts.MaxOutput;
  end;
end;

{ Limit of x writing to `dest`.  An explicit --max-output wins; otherwise the
  free space of the destination filesystem, queried now so that it accounts
  for what earlier inputs of this run already wrote.  The temporary/staging
  output lives in the parent of `dest`, next to any file -f will replace. }
function ExtractLimit(const opts: TOptions; const dest: string): TOutputLimit;
var
  avail: QWord;
begin
  Result := OptionLimit(opts);
  if opts.MaxOutputGiven then Exit;
  Result.Dir := ExtractFileDir(dest);
  if Result.Dir = '' then Result.Dir := '.';
  if QueryFreeSpace(Result.Dir, avail) then
  begin
    Result.Kind := lkDisk;
    Result.Max := avail;
  end
  else
  begin
    Result.Kind := lkFallback;
    Result.Max := DEFAULT_MAX_OUTPUT;
  end;
end;

{ max_output for the codec, where 0 means unlimited: a full disk is 1. }
function DecoderCap(const limit: TOutputLimit): QWord;
begin
  if limit.Kind = lkNone then Exit(0);
  Result := limit.Max;
  if Result = 0 then Result := 1;
end;

{ Why the limit stopped an output, and what changes it. }
function LimitReason(const limit: TOutputLimit): string;
begin
  case limit.Kind of
    lkOption:
      Result := '--max-output=' + IntToStr(limit.Max) +
        ' B; raise it, or use --max-output=0 for no limit';
    lkDisk:
      Result := 'only ' + IntToStr(limit.Max) + ' B free in ' + limit.Dir +
        '; free some space, choose another destination, or use ' +
        '--max-output=0 to try anyway';
    lkFallback:
      Result := 'the free space of ' + limit.Dir + ' is unknown, so output ' +
        'is limited to ' + IntToStr(limit.Max) +
        ' B; use --max-output=SIZE, or 0 for no limit';
  else
    Result := '';
  end;
end;

{ Append the reason to the codec's "exceeds max_output limit" error. }
function ExplainLimit(const msg: string; const limit: TOutputLimit): string;
begin
  Result := msg;
  if (limit.Kind <> lkNone) and (Pos('max_output limit', msg) > 0) then
    Result := msg + ' (' + LimitReason(limit) + ')';
end;

{ Refuse a container, before writing anything, when its declared sizes exceed
  the limit.  --max-output counts every path, hardlinks included; the disk
  limit counts file data only, since hardlinks normally take no space (the
  copy fallback fails with a plain write error if it does not fit). }
function CheckContainerLimit(const cont: TContainer; totalSize: QWord;
  const limit: TOutputLimit; out errMsg: string): Boolean;
var
  i: Integer;
  need: QWord;
begin
  errMsg := '';
  need := totalSize;
  if limit.Kind = lkDisk then
  begin
    need := 0;  { cannot overflow: a subset of the checked total }
    for i := 0 to Length(cont.Entries) - 1 do
      if cont.Entries[i].Kind = CONTAINER_KIND_FILE then
        Inc(need, cont.Entries[i].Size);
  end;
  Result := (limit.Kind = lkNone) or (need <= limit.Max);
  if Result then Exit;
  case limit.Kind of
    lkOption:
      errMsg := '--max-output exceeded: container declares ' +
        IntToStr(need) + ' B, limit ' + IntToStr(limit.Max) +
        ' B (raise it, or use --max-output=0 for no limit)';
    lkDisk:
      errMsg := 'not enough free space: container declares ' +
        IntToStr(need) + ' B, ' + LimitReason(limit);
  else
    errMsg := 'container declares ' + IntToStr(need) + ' B: ' +
      LimitReason(limit);
  end;
end;

{ The entries `x --include/--exclude` asks for.  Excludes also prune
  everything below a matching directory; includes match files, hardlinks and
  symlinks.  Directories above a selected entry are kept.  A selected hardlink
  whose base file is not selected becomes the file itself. }
function SelectEntries(const opts: TOptions; const cont: TContainer): TContainer;
var
  i, k, n, idx: Integer;
  keep: array of Boolean;
  parents, bases: TStringList;
  e, base: TContainerEntry;

  function Matches(const rel: string): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    for k := 0 to opts.IncludeCount - 1 do
      if GlobMatch(opts.Includes[k], rel) then Exit(True);
  end;

  function Excluded(const rel: string): Boolean;
  var
    k, p: Integer;
  begin
    Result := False;
    for k := 0 to opts.ExcludeCount - 1 do
    begin
      if GlobMatch(opts.Excludes[k], rel) then Exit(True);
      for p := 2 to Length(rel) do
        if (rel[p] = '/') and GlobMatch(opts.Excludes[k], Copy(rel, 1, p - 1)) then
          Exit(True);
    end;
  end;

  procedure KeepParents(const rel: string);
  var
    p: Integer;
  begin
    for p := 2 to Length(rel) do
      if rel[p] = '/' then
        parents.Add(Copy(rel, 1, p - 1));
  end;

begin
  Result := cont;
  if (opts.IncludeCount = 0) and (opts.ExcludeCount = 0) then Exit;
  keep := nil;
  SetLength(keep, Length(cont.Entries));
  parents := TStringList.Create;
  bases := TStringList.Create;
  try
    parents.CaseSensitive := True;
    parents.Sorted := True;
    parents.Duplicates := dupIgnore;
    bases.Sorted := True;
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      e := cont.Entries[i];
      if (e.Kind = CONTAINER_KIND_FILE) and (e.LinkId <> 0) then
        bases.AddObject(IntToStr(e.LinkId), TObject(PtrInt(i)));
      if e.Kind = CONTAINER_KIND_DIR then Continue;
      keep[i] := (not Excluded(e.Name)) and
        ((opts.IncludeCount = 0) or Matches(e.Name));
      if keep[i] then KeepParents(e.Name);
    end;
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      e := cont.Entries[i];
      if (e.Kind = CONTAINER_KIND_DIR) and (not Excluded(e.Name)) and
         ((opts.IncludeCount = 0) or Matches(e.Name)) then
      begin
        keep[i] := True;
        KeepParents(e.Name);
      end;
    end;
    for i := 0 to Length(cont.Entries) - 1 do
      if cont.Entries[i].Kind = CONTAINER_KIND_DIR then
        if parents.Find(cont.Entries[i].Name, idx) then keep[i] := True;
    Result.Entries := nil;
    SetLength(Result.Entries, Length(cont.Entries));
    n := 0;
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      if not keep[i] then Continue;
      e := cont.Entries[i];
      if (e.Kind = CONTAINER_KIND_HARDLINK) and
         bases.Find(IntToStr(e.LinkId), idx) then
      begin
        k := PtrInt(bases.Objects[idx]);
        if not keep[k] then
        begin
          base := cont.Entries[k];
          e.Kind := CONTAINER_KIND_FILE;
          e.Method := base.Method;
          e.StoredOffset := base.StoredOffset;
          e.StoredSize := base.StoredSize;
          e.FilterKind := base.FilterKind;
          e.FilterParams := base.FilterParams;
          e.FilterVersion := base.FilterVersion;
          { later links of the group now point at this entry }
          bases.Objects[idx] := TObject(PtrInt(i));
        end;
      end;
      Result.Entries[n] := e;
      Inc(n);
    end;
    SetLength(Result.Entries, n);
  finally
    parents.Free;
    bases.Free;
  end;
end;

procedure ProcessExtractContainer(const opts: TOptions; var state: TRunState;
  const input: string; const nameInput: string; const src: TContainerSource;
  var res: TFileResult);
var
  verdicts: TLinkVerdicts;
  diskLink: string;
  cont, whole: TContainer;
  errMsg, err2, dest, staging, target, linkErr: string;
  totalSize, outTotal, cUs, cap: QWord;
  files, dirs, symlinks, hardlinks, i, idx, canonIdx: Integer;
  stagingActive, suppressMeta, applyMeta, created, singleFile: Boolean;
  linkPass: Boolean;
  parent, baseName: string;
  e, canon: TContainerEntry;
  fa: TAtomicOut;
  sink: TlolySink;
  sinkState: TSinkState;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  digest: TSha256Digest;
  stC: cint;
  t0, entryUs, entryWriteUs: QWord;
  srcPath, dstPath, canonPath, key: string;
  canonMap: TStringList;
begin
  res.IsContainer := True;
  dest := ResolveContainerDest(opts, input, nameInput);
  res.OutputName := dest;
  if src.Parts <> nil then
    for i := 0 to src.Parts.Count - 1 do
      if SameFilePath(dest, src.Parts.PathOf(i)) then
      begin
        res.ErrorMsg := 'output would overwrite input ' + src.Parts.PathOf(i) +
          ': ' + dest;
        Exit;
      end;
  if not ReadContainerAtSource(src, cont, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.HasCont := True;
  res.Cont := cont;
  whole := cont;
  cont := SelectEntries(opts, whole);
  { A container made from one file (NAME.llyc holding just NAME, as written
    for a single input with a filter or metadata) gives back that file, not a
    folder around it.  -o keeps naming the output folder. }
  if (nameInput <> '') and (nameInput <> '-') then
    baseName := XOutputName(nameInput)
  else
    baseName := XOutputName(input);
  singleFile := (input <> '-') and (not opts.OutputGiven) and
    (Length(cont.Entries) = 1) and
    (cont.Entries[0].Kind = CONTAINER_KIND_FILE) and
    (cont.Entries[0].Name = ExtractFileName(baseName));
  if not ClaimContainerOutput(state, opts, input, dest, singleFile, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.OutputIsFolder := not singleFile;
  CountContainerEntries(cont, files, dirs, symlinks, hardlinks);
  res.EntryCount := Length(cont.Entries);
  res.FileCount := files;
  res.DirCount := dirs;
  res.SymlinkCount := symlinks;
  res.HardlinkCount := hardlinks;
  if ((opts.IncludeCount > 0) or (opts.ExcludeCount > 0)) and
     (Length(cont.Entries) = 0) then
  begin
    WarnFile(input, 'no entry matches --include/--exclude');
    Inc(state.Counts.Warnings);
  end;
  if not ContainerTotalSize(cont, totalSize, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.OriginalSize := totalSize;
  ProgressSetTotal(totalSize);
  if cont.FilterKind <> FILTER_NONE then
    UiHeaderTag(UpperCase(FilterName(cont.FilterKind)));
  GOutputSpeed := False;
  if not CheckContainerLimit(cont, totalSize, ExtractLimit(opts, dest),
    errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;

  if opts.DryRun then
  begin
    if cont.Version = CONTAINER_VERSION_SOLID then
      created := CheckSolidEntries(src, whole, cont, opts, '', opts.MaxOutput,
        outTotal, cUs, errMsg)
    else
      created := CheckContainerEntries(src, cont, opts, '', opts.MaxOutput,
        outTotal, cUs, errMsg);
    if not created then
    begin
      res.ErrorMsg := errMsg;
      Exit;
    end;
    res.CodecUs := cUs;
    res.OutBytes := outTotal;
    res.Ok := True;
    Exit;
  end;

  suppressMeta := opts.MetadataGiven and (opts.MetadataMode = METADATA_NONE);
  applyMeta := (cont.MetadataPolicy <> METADATA_NONE) and not suppressMeta;
  canonMap := nil;

  parent := ExtractFileDir(dest);
  if parent = '' then parent := '.';
  if not BeginStagingDir(parent, staging, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  stagingActive := True;
  try
    canonMap := TStringList.Create;
    canonMap.Sorted := True;
    canonMap.CaseSensitive := True;
    for i := 0 to Length(cont.Entries) - 1 do
      if (cont.Entries[i].Kind = CONTAINER_KIND_FILE) and
         (cont.Entries[i].LinkId <> 0) then
        canonMap.AddObject(IntToStr(cont.Entries[i].LinkId),
          TObject(PtrInt(i)));

    { 1. directories (metadata applied after all children exist) }
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      e := cont.Entries[i];
      if e.Kind = CONTAINER_KIND_DIR then
      begin
        target := JoinPath(staging, e.Name);
        if not EnsureDirPath(target, err2) then
        begin
          res.ErrorMsg := 'entry "' + e.Name + '": ' + err2;
          Exit;
        end;
      end;
    end;

    { 2a. solid blocks, cut back into files; empty files have no data }
    if cont.Version = CONTAINER_VERSION_SOLID then
    begin
      for i := 0 to Length(cont.Entries) - 1 do
      begin
        e := cont.Entries[i];
        if e.Kind <> CONTAINER_KIND_FILE then Continue;
        Inc(res.OutBytes, e.Size);
        if e.Size <> 0 then Continue;
        target := JoinPath(staging, e.Name);
        if not EnsureDirPath(ExtractFileDir(target), err2) then
        begin
          res.ErrorMsg := 'entry "' + e.Name + '": ' + err2;
          Exit;
        end;
        FillChar(fa, SizeOf(fa), 0);
        fa.Fd := -1;
        if not AtomicBegin(fa, target, errMsg) then
        begin
          res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
          Exit;
        end;
        if not AtomicCommit(fa, False, opts.NoSync, errMsg) then
        begin
          if fa.Active then AtomicAbort(fa);
          res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
          Exit;
        end;
      end;
      if not DecodeSolidBlocks(src, whole, cont, opts, staging, staging,
        res.CodecUs, res.WriteUs, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
    end;

    { 2b. regular file entry streams }
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      if StopRequested then HaltIfStopped;
      e := cont.Entries[i];
      if (e.Kind <> CONTAINER_KIND_FILE) or
         (cont.Version = CONTAINER_VERSION_SOLID) then Continue;
      target := JoinPath(staging, e.Name);
      if not EnsureDirPath(ExtractFileDir(target), err2) then
      begin
        res.ErrorMsg := 'entry "' + e.Name + '": ' + err2;
        Exit;
      end;
      ProgressBeginUnit(e.Size);
      if not CheckContainerStream(e, errMsg) then
      begin
        res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
        Exit;
      end;
      if e.FilterKind <> FILTER_NONE then
      begin
        FillChar(fa, SizeOf(fa), 0);
        fa.Fd := -1;
        if not AtomicBegin(fa, target, errMsg) then
        begin
          res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
          Exit;
        end;
        try
          if not DecodeFilteredEntry(e, src, opts.Threads, opts.SrepPath,
            staging, @fa, errMsg, entryUs, entryWriteUs) then
          begin
            AtomicAbort(fa);
            if StopRequested then HaltIfStopped;
            res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
            Exit;
          end;
          Inc(res.CodecUs, entryUs);
          Inc(res.WriteUs, entryWriteUs);
          if StopRequested then
          begin
            AtomicAbort(fa);
            HaltIfStopped;
          end;
          t0 := MonoUs;
          if not AtomicCommit(fa, False, opts.NoSync, errMsg) then
          begin
            res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
            Exit;
          end;
          Inc(res.WriteUs, MonoUs - t0);
        finally
          if fa.Active then AtomicAbort(fa);
        end;
        Inc(res.OutBytes, e.Size);
        ProgressEndUnit;
        Continue;
      end;
      FillChar(fa, SizeOf(fa), 0);
      fa.Fd := -1;
      if not AtomicBegin(fa, target, errMsg) then
      begin
        res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
        Exit;
      end;
      try
        SetupSink(sink, sinkState, smAtomic, @fa, True);
        if e.Size < High(QWord) then
          cap := e.Size + 1
        else
          cap := 0;
        FillDecOptions(opts.Threads, False, cap, decOpts);
        InitStats(stats);
        InitError(cerr);
        t0 := MonoUs;
        stC := DecodeStored(src, e.StoredOffset, e.StoredSize, sink, decOpts,
          stats, cerr, errMsg);
        Inc(res.CodecUs, MonoUs - t0);
        if stC <> LOLY_OK then
        begin
          if errMsg = '' then
            errMsg := CErrorText(cerr, stC, sinkState.ErrMsg);
          AtomicAbort(fa);
          res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
          Exit;
        end;
        if (sinkState.OutCount <> e.Size) or (stats.output_bytes <> e.Size) then
        begin
          errMsg := 'decoded size mismatch (expected ' + IntToStr(e.Size) +
            ' B, got ' + IntToStr(sinkState.OutCount) + ' B)';
          AtomicAbort(fa);
          res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
          Exit;
        end;
        Sha256Final(sinkState.HashCtx, digest);
        if not DigestsEqual(digest, e.Sha256) then
        begin
          errMsg := 'SHA-256 checksum mismatch';
          AtomicAbort(fa);
          res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
          Exit;
        end;
        if StopRequested then
        begin
          AtomicAbort(fa);
          HaltIfStopped;
        end;
        t0 := MonoUs;
        if not AtomicCommit(fa, False, opts.NoSync, errMsg) then
        begin
          res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
          Exit;
        end;
        Inc(res.WriteUs, MonoUs - t0);
        Inc(res.OutBytes, e.Size);
        ProgressEndUnit;
      finally
        if fa.Active then AtomicAbort(fa);
      end;
    end;

    { 3. hardlink entries: link to base file, verify each path, copy fallback }
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      if StopRequested then HaltIfStopped;
      e := cont.Entries[i];
      if e.Kind <> CONTAINER_KIND_HARDLINK then Continue;
      target := JoinPath(staging, e.Name);
      if not EnsureDirPath(ExtractFileDir(target), err2) then
      begin
        res.ErrorMsg := 'entry "' + e.Name + '": ' + err2;
        Exit;
      end;
      key := IntToStr(e.LinkId);
      if not canonMap.Find(key, idx) then
      begin
        res.ErrorMsg := 'entry "' + e.Name + '": missing hardlink base file';
        Exit;
      end;
      ProgressBeginUnit(e.Size);   { the hardlink check below reads the file }
      canonIdx := PtrInt(canonMap.Objects[idx]);
      canon := cont.Entries[canonIdx];
      canonPath := JoinPath(staging, canon.Name);
      created := EntryCreateHardlink(canonPath, target, linkErr);
      if created then
      begin
        if not VerifyFileAgainstEntry(target, e, err2) then
        begin
          res.ErrorMsg := 'entry "' + e.Name + '": ' + err2;
          Exit;
        end;
      end
      else
      begin
        if not CopyHardlinkFallback(canonPath, target, e, opts.NoSync, err2) then
        begin
          res.ErrorMsg := 'entry "' + e.Name + '": ' + err2;
          Exit;
        end;
      end;
      Inc(res.OutBytes, e.Size);
      ProgressEndUnit;
    end;

    { 4. symlink entries (escapes are refused at parse time; unsupported hosts
      warn).  The entries extracted here may be a selection, so judge them
      again, then once more against what is really on disk: a file system that
      matches names more loosely than the manifest check does. }
    CheckSymlinkTree(cont.Entries, '', verdicts, diskLink);
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      if StopRequested then HaltIfStopped;
      e := cont.Entries[i];
      if e.Kind <> CONTAINER_KIND_SYMLINK then Continue;
      target := JoinPath(staging, e.Name);
      { also for a link that is left out: other links were judged with its
        parents being directories }
      if not EnsureDirPath(ExtractFileDir(target), err2) then
      begin
        res.ErrorMsg := 'entry "' + e.Name + '": ' + err2;
        Exit;
      end;
      if verdicts[i] >= lvUnbacked then
      begin
        WarnFile(input, 'skipping symlink "' + e.Name +
          '": its target does not stay inside the extracted tree');
        Inc(state.Counts.Warnings);
        Continue;
      end;
      if not EntryCreateSymlink(e.SymlinkTarget, target, linkErr) then
      begin
        WarnFile(input, 'skipping symlink "' + e.Name + '": ' + linkErr);
        Inc(state.Counts.Warnings);
      end;
    end;

    CheckSymlinkTree(cont.Entries, staging, verdicts, diskLink, True);
    for i := 0 to Length(cont.Entries) - 1 do
    begin
      target := JoinPath(staging, cont.Entries[i].Name);
      if (verdicts[i] >= lvUnbacked) and EntryIsSymlinkNoFollow(target) then
      begin
        RemoveFileQuiet(target);
        WarnFile(input, 'skipping symlink "' + cont.Entries[i].Name +
          '": its target does not stay inside the extracted tree');
        Inc(state.Counts.Warnings);
      end;
    end;

    { 5. per-entry metadata after all content and hardlink checks }
    if applyMeta then
    begin
      for i := 0 to Length(cont.Entries) - 1 do
      begin
        e := cont.Entries[i];
        if (e.Kind <> CONTAINER_KIND_FILE) and
           (e.Kind <> CONTAINER_KIND_HARDLINK) and
           (e.Kind <> CONTAINER_KIND_SYMLINK) then Continue;
        target := JoinPath(staging, e.Name);
        if e.Kind = CONTAINER_KIND_SYMLINK then
        begin
          if not (EntryExists(target) or EntryIsSymlinkNoFollow(target)) then
            Continue;
          ApplyEntryMetadata(target, e, cont, True, state, input);
        end
        else
          ApplyEntryMetadata(target, e, cont, False, state, input);
      end;
    end;

    if StopRequested then HaltIfStopped;
    if singleFile then
    begin
      if not PublishFile(JoinPath(staging, cont.Entries[0].Name), dest,
        opts.Force, opts.NoSync, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      RemoveTreeQuiet(staging);
      UnregisterTempDir(staging);
      staging := '';
      stagingActive := False;
    end
    else if (not EntryExists(dest)) and (not EntryIsSymlinkNoFollow(dest)) then
    begin
      if applyMeta then
        ApplyDirMetadata(staging, cont, state, input);
      if not MoveDirNoReplace(staging, dest, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      UnregisterTempDir(staging);
      staging := '';
      stagingActive := False;
      if not opts.NoSync then SyncParentOf(dest);
    end
    else if EntryIsDirectory(dest) and not EntryIsSymlinkNoFollow(dest) then
    begin
      for i := 0 to Length(cont.Entries) - 1 do
      begin
        e := cont.Entries[i];
        if not PreflightMergeEntry(dest, e, errMsg) then
        begin
          res.ErrorMsg := errMsg;
          Exit;
        end;
      end;
      { new links must not lead through links already in the destination }
      CheckSymlinkTree(cont.Entries, dest, verdicts, diskLink);
      if diskLink <> '' then
      begin
        res.ErrorMsg := 'destination symlink target contains a symlink: ' +
          diskLink;
        Exit;
      end;
      { every directory first, including the parents of links left out: a
        link must never be published while a name it goes through is missing }
      for i := 0 to Length(cont.Entries) - 1 do
      begin
        e := cont.Entries[i];
        if e.Kind = CONTAINER_KIND_DIR then
          dstPath := JoinPath(dest, e.Name)
        else
          dstPath := ExtractFileDir(JoinPath(dest, e.Name));
        if not EnsureDirPath(dstPath, err2) then
        begin
          res.ErrorMsg := 'entry "' + e.Name + '": ' + err2;
          Exit;
        end;
      end;
      { links last, and taken back if one of them cannot be moved, since they
        may go through each other }
      for linkPass := False to True do
        for i := 0 to Length(cont.Entries) - 1 do
        begin
          e := cont.Entries[i];
          if (e.Kind = CONTAINER_KIND_DIR) or
             ((e.Kind = CONTAINER_KIND_SYMLINK) <> linkPass) then Continue;
          srcPath := JoinPath(staging, e.Name);
          if linkPass then
            if not EntryIsSymlinkNoFollow(srcPath) then Continue;
          dstPath := JoinPath(dest, e.Name);
          if not MovePathReplace(srcPath, dstPath, errMsg) then
          begin
            res.ErrorMsg := 'entry "' + e.Name + '": ' + errMsg;
            if linkPass then
              for idx := 0 to i - 1 do
                if (cont.Entries[idx].Kind = CONTAINER_KIND_SYMLINK) and
                   not EntryIsSymlinkNoFollow(
                     JoinPath(staging, cont.Entries[idx].Name)) then
                begin
                  dstPath := JoinPath(dest, cont.Entries[idx].Name);
                  if EntryIsSymlinkNoFollow(dstPath) then
                    RemoveFileQuiet(dstPath);
                end;
            Exit;
          end;
        end;
      if applyMeta then
        ApplyDirMetadata(dest, cont, state, input);
      RemoveTreeQuiet(staging);
      UnregisterTempDir(staging);
      staging := '';
      stagingActive := False;
      if not opts.NoSync then SyncParentOf(dest);
    end
    else
    begin
      { appeared since the check: a folder never replaces a file, even with -f }
      res.ErrorMsg := 'output exists and is not a folder: ' + dest;
      Exit;
    end;
    res.Ok := True;
  finally
    if canonMap <> nil then canonMap.Free;
    if stagingActive and (staging <> '') then
    begin
      MakeTreeWritableQuiet(staging);
      RemoveTreeQuiet(staging);
      UnregisterTempDir(staging);
    end;
  end;
end;

procedure ProcessTestContainer(const opts: TOptions;
  const src: TContainerSource; var res: TFileResult);
var
  cont: TContainer;
  errMsg: string;
  totalSize, outTotal, cUs: QWord;
  files, dirs, symlinks, hardlinks: Integer;
begin
  res.IsContainer := True;
  if not ReadContainerAtSource(src, cont, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.HasCont := True;
  res.Cont := cont;
  CountContainerEntries(cont, files, dirs, symlinks, hardlinks);
  res.EntryCount := Length(cont.Entries);
  res.FileCount := files;
  res.DirCount := dirs;
  res.SymlinkCount := symlinks;
  res.HardlinkCount := hardlinks;
  if not ContainerTotalSize(cont, totalSize, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.OriginalSize := totalSize;
  ProgressSetTotal(totalSize);
  if cont.FilterKind <> FILTER_NONE then
    UiHeaderTag(UpperCase(FilterName(cont.FilterKind)));
  GOutputSpeed := False;
  if not CheckContainerLimit(cont, totalSize, OptionLimit(opts), errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  if not CheckContainerEntries(src, cont, opts, '', opts.MaxOutput, outTotal,
    cUs, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.CodecUs := cUs;
  res.OutBytes := outTotal;
  res.Ok := True;
end;

procedure ProcessInspectContainer(const src: TContainerSource;
  var res: TFileResult);
var
  cont: TContainer;
  errMsg: string;
  files, dirs, symlinks, hardlinks: Integer;
  totalSize: QWord;
begin
  res.IsContainer := True;
  if not ReadContainerAtSource(src, cont, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  CountContainerEntries(cont, files, dirs, symlinks, hardlinks);
  if not ContainerTotalSize(cont, totalSize, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.HasCont := True;
  res.Cont := cont;
  res.OriginalSize := totalSize;
  res.EntryCount := Length(cont.Entries);
  res.FileCount := files;
  res.DirCount := dirs;
  res.SymlinkCount := symlinks;
  res.HardlinkCount := hardlinks;
  res.OutBytes := cont.FileSize;
  res.Ok := True;
end;

function EmitFileToStdout(const path: string; out errMsg: string): Boolean;
var
  fd: cint;
  size: QWord;
  buf: array[0..IO_CHUNK_SIZE - 1] of Byte;
  got: csize_t;
begin
  Result := False;
  errMsg := '';
  fd := -1;
  if not OpenInputFile(path, fd, size, errMsg) then Exit;
  try
    repeat
      if StopRequested then HaltIfStopped;
      if not ReadFd(fd, buf[0], csize_t(SizeOf(buf)), got, errMsg) then
      begin
        errMsg := 'read spool failed: ' + errMsg;
        Exit;
      end;
      if got = 0 then Break;
      if not WriteStdoutAll(buf[0], got, errMsg) then Exit;
    until False;
    Result := True;
  finally
    if fd >= 0 then CloseFd(fd);
  end;
end;

function FileIsContainerPath(const path: string): Boolean;
var
  fd: cint;
  size: QWord;
  errMsg: string;
begin
  Result := False;
  if not EntryIsRegularFollowing(path) then Exit;
  fd := -1;
  size := 0;
  if not OpenInputFile(path, fd, size, errMsg) then Exit;
  try
    Result := FileIsContainer(fd, size);
  finally
    if fd >= 0 then CloseFd(fd);
  end;
end;

function SpoolStdin(out a: TAtomicOut; out spoolPath: string;
  out errMsg: string): Boolean;
var
  buf: array[0..IO_CHUNK_SIZE - 1] of Byte;
  got: csize_t;
begin
  Result := False;
  spoolPath := '';
  errMsg := '';
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  if not AtomicBegin(a, JoinPath(SystemTempDir, 'loly-stdin'), errMsg) then
    Exit;
  repeat
    if StopRequested then
    begin
      AtomicAbort(a);
      HaltIfStopped;
    end;
    if not ReadStdinChunk(buf[0], csize_t(SizeOf(buf)), got, errMsg) then
    begin
      AtomicAbort(a);
      Exit;
    end;
    if StopRequested then
    begin
      AtomicAbort(a);
      HaltIfStopped;
    end;
    if got = 0 then Break;
    if StopRequested then
    begin
      AtomicAbort(a);
      HaltIfStopped;
    end;
    if not AtomicWrite(a, buf[0], got, errMsg) then
    begin
      AtomicAbort(a);
      Exit;
    end;
  until False;
  spoolPath := a.TmpPath;
  Result := True;
end;

{ ------------------------------------------------------------------------- }{ Per-command file processing                                                }
{ ------------------------------------------------------------------------- }
procedure InitResult(out res: TFileResult; cmd: TCommand; const filename: string;
  dry: Boolean);
begin
  FillChar(res, SizeOf(res), 0);
  res.Command := cmd;
  res.FileName := filename;
  res.DryRun := dry;
  res.StartUs := MonoUs;
end;

procedure ProcessAdd(const opts: TOptions; var state: TRunState;
  const input: string; var res: TFileResult);
var
  inFd: cint;
  inSize: QWord;
  errMsg, dest, actualInput: string;
  a, outSpool: TAtomicOut;
  sink: TlolySink;
  sinkState: TSinkState;
  inp: TlolyInput;
  encOpts: TlolyEncOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  st: cint;
  t0: QWord;
  stdoutMode: Boolean;
  splitActive: Boolean;
  splitW: TSplitWriter;
  verifyReader: TPartReader;
begin
  inFd := -1;
  splitW := nil;
  splitActive := False;
  verifyReader := nil;
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  FillChar(outSpool, SizeOf(outSpool), 0);
  outSpool.Fd := -1;
  stdoutMode := OutputIsStdout(opts);
  if EntryIsSymlinkNoFollow(input) and EntryIsDirectory(input) then
  begin
    res.ErrorMsg := 'symlinked directories are not supported';
    Exit;
  end;
  if EntryIsDirectory(input) then
  begin
    if stdoutMode then
    begin
      res.ErrorMsg := 'container output cannot be written to stdout (-o -)';
      Exit;
    end;
    ProcessAddContainer(opts, state, input, res);
    Exit;
  end;
  if opts.Filter.Kind <> FILTER_NONE then
  begin
    if stdoutMode then
    begin
      res.ErrorMsg := 'container output cannot be written to stdout (-o -)';
      Exit;
    end;
    ProcessAddContainer(opts, state, input, res);
    Exit;
  end;
  actualInput := ActualInputPath(input);
  if not OpenInputFile(actualInput, inFd, inSize, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.InBytes := inSize;
  ProgressSetTotal(inSize);
  try
    splitActive := opts.SplitSize > 0;
    if stdoutMode then
    begin
      dest := '-';
      res.OutputName := '-';
    end
    else if splitActive then
    begin
      dest := ResolveDest(opts, input);
      res.SplitSize := opts.SplitSize;
      res.OutputName := SplitPartPath(dest, 1);
      if not ClaimSplitOutput(state, opts, input, dest, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
    end
    else
    begin
      dest := ResolveDest(opts, input);
      res.OutputName := dest;
      if not ClaimOutput(state, opts, input, dest, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
    end;

    SetEncoderTempDir(dest, stdoutMode or opts.DryRun);
    if opts.DryRun then
    begin
      SetupSink(sink, sinkState, smDiscard, nil);
      InitInput(inp);
      inp.kind := LOLY_IN_FD;
      inp.fd := inFd;
      inp.size := SizeHint(inSize);
      FillEncOptions(opts, encOpts);
      InitStats(stats);
      InitError(cerr);
      t0 := MonoUs;
      st := loly_encode(@inp, @sink, @encOpts, @stats, @cerr);
      Inc(res.CodecUs, MonoUs - t0);
      if st <> LOLY_OK then
      begin
        SetCodecFailure(res, st, CErrorText(cerr, st, sinkState.ErrMsg));
        Exit;
      end;
      res.OutBytes := sinkState.OutCount;
      if splitActive then
      begin
        if not SplitPartCount(res.OutBytes, opts.SplitSize, res.SplitParts, errMsg) then
        begin
          res.ErrorMsg := errMsg;
          Exit;
        end;
      end;
      res.Ok := True;
      Exit;
    end;

    if stdoutMode then
    begin
      { Encode into a registered temporary spool, verify it, then copy the
        finished stream to stdout.  A failure/cancel before the copy leaves
        stdout empty and the temporary is removed in every exit path. }
      if not AtomicBegin(outSpool, JoinPath(SystemTempDir, 'loly-stdout'),
        errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      try
        SetupSink(sink, sinkState, smAtomic, @outSpool);
        InitInput(inp);
        inp.kind := LOLY_IN_FD;
        inp.fd := inFd;
        inp.size := SizeHint(inSize);
        FillEncOptions(opts, encOpts);
        InitStats(stats);
        InitError(cerr);
        t0 := MonoUs;
        st := loly_encode(@inp, @sink, @encOpts, @stats, @cerr);
        Inc(res.CodecUs, MonoUs - t0);
        if st <> LOLY_OK then
        begin
          errMsg := CErrorText(cerr, st, sinkState.ErrMsg);
          AtomicAbort(outSpool);
          SetCodecFailure(res, st, errMsg);
          Exit;
        end;
        if StopRequested then
        begin
          AtomicAbort(outSpool);
          StopNow;
        end;
        res.OutBytes := sinkState.OutCount;
        ProgressAddOutput(res.OutBytes, inSize);

        if not opts.NoVerify then
        begin
          t0 := MonoUs;
          if not VerifyEncoded(outSpool.TmpPath, actualInput, inSize,
            opts.Threads, errMsg) then
          begin
            AtomicAbort(outSpool);
            res.ErrorMsg := 'verification failed: ' + errMsg;
            Exit;
          end;
          Inc(res.VerifyUs, MonoUs - t0);
        end;
        if StopRequested then
        begin
          AtomicAbort(outSpool);
          StopNow;
        end;

        t0 := MonoUs;
        if not EmitFileToStdout(outSpool.TmpPath, errMsg) then
        begin
          AtomicAbort(outSpool);
          res.ErrorMsg := errMsg;
          Exit;
        end;
        Inc(res.WriteUs, MonoUs - t0);
        AtomicAbort(outSpool);
        res.Ok := True;
        Exit;
      finally
        if outSpool.Active then
          AtomicAbort(outSpool);
      end;
    end;

    if splitActive then
    begin
      splitW := TSplitWriter.Create(dest, opts.SplitSize, opts.NoSync);
      if not splitW.BeginWrite(errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      SetupSink(sink, sinkState, smSplit, nil, False, 0, splitW);
    end
    else
    begin
      if not AtomicBegin(a, dest, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      SetupSink(sink, sinkState, smAtomic, @a);
    end;
    InitInput(inp);
    inp.kind := LOLY_IN_FD;
    inp.fd := inFd;
    inp.size := SizeHint(inSize);
    FillEncOptions(opts, encOpts);
    InitStats(stats);
    InitError(cerr);
    t0 := MonoUs;
    st := loly_encode(@inp, @sink, @encOpts, @stats, @cerr);
    Inc(res.CodecUs, MonoUs - t0);
    if st <> LOLY_OK then
    begin
      errMsg := CErrorText(cerr, st, sinkState.ErrMsg);
      if splitW <> nil then splitW.Abort else AtomicAbort(a);
      SetCodecFailure(res, st, errMsg);
      Exit;
    end;
    if StopRequested then
    begin
      if splitW <> nil then splitW.Abort else AtomicAbort(a);
      StopNow;
    end;
    res.OutBytes := sinkState.OutCount;
    ProgressAddOutput(res.OutBytes, inSize);
    if splitActive then
    begin
      if not splitW.FinishStaging(errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
      res.SplitParts := splitW.PartCount;
    end;

    if not opts.NoVerify then
    begin
      t0 := MonoUs;
      if splitActive then
      begin
        verifyReader := splitW.StageReader(errMsg);
        if verifyReader = nil then
        begin
          res.ErrorMsg := errMsg;
          Exit;
        end;
        try
          if not VerifyEncodedReader(verifyReader, actualInput, inSize, opts.Threads,
            errMsg) then
          begin
            res.ErrorMsg := 'verification failed: ' + errMsg;
            Exit;
          end;
        finally
          verifyReader.Free;
          verifyReader := nil;
        end;
      end
      else if not VerifyEncoded(a.TmpPath, actualInput, inSize, opts.Threads, errMsg) then
      begin
        AtomicAbort(a);
        res.ErrorMsg := 'verification failed: ' + errMsg;
        Exit;
      end;
      Inc(res.VerifyUs, MonoUs - t0);
    end;
    if StopRequested then
    begin
      if splitW <> nil then splitW.Abort else AtomicAbort(a);
      StopNow;
    end;

    t0 := MonoUs;
    if splitActive then
    begin
      if not splitW.Publish(opts.Force, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
    end
    else if not AtomicCommit(a, opts.Force, opts.NoSync, errMsg) then
    begin
      res.ErrorMsg := errMsg;
      Exit;
    end;
    Inc(res.WriteUs, MonoUs - t0);
    res.Ok := True;
  finally
    if splitW <> nil then
    begin
      splitW.Abort;
      splitW.Free;
      splitW := nil;
    end;
    if a.Active then
      AtomicAbort(a);
    if inFd >= 0 then
      CloseFd(inFd);
  end;
end;

procedure ProcessExtract(const opts: TOptions; var state: TRunState;
  const input: string; var res: TFileResult);
var
  inFd: cint;
  inSize: QWord;
  errMsg, dest, actualInput, nameInput: string;
  a: TAtomicOut;
  sink: TlolySink;
  sinkState: TSinkState;
  inp: TlolyInput;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  st: cint;
  t0: QWord;
  stdoutMode: Boolean;
  parts: TPartReader;
  isSplit: Boolean;
  src: TContainerSource;
  i: Integer;
  limit: TOutputLimit;
begin
  inFd := -1;
  parts := nil;
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  stdoutMode := OutputIsStdout(opts);
  actualInput := ActualInputPath(input);
  parts := nil;
  if not OpenStreamInput(actualInput, parts, inFd, inSize, isSplit, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.InBytes := inSize;
  ProgressSetInputSize(inSize);
  if parts <> nil then
  begin
    res.InputParts := parts.Count;
    nameInput := parts.BasePath;
  end
  else
    nameInput := input;
  try
    if parts <> nil then
      src := ContainerSourceFromParts(parts)
    else
      src := ContainerSourceFromFd(inFd, inSize);
    if FileIsContainerSource(src) then
    begin
      if stdoutMode then
      begin
        res.ErrorMsg := 'container extraction cannot be written to stdout (-o -)';
        Exit;
      end;
      ProcessExtractContainer(opts, state, input, nameInput, src, res);
      Exit;
    end;
    if (opts.IncludeCount > 0) or (opts.ExcludeCount > 0) then
    begin
      res.ErrorMsg := '--include/--exclude select entries of a .llyc container; this is a raw stream';
      Exit;
    end;
    if stdoutMode then
    begin
      dest := '-';
      res.OutputName := '-';
    end
    else
    begin
      dest := ResolveDest(opts, input, nameInput);
      res.OutputName := dest;
      if parts <> nil then
        for i := 0 to parts.Count - 1 do
          if SameFilePath(dest, parts.PathOf(i)) then
          begin
            res.ErrorMsg := 'output would overwrite input ' + parts.PathOf(i) +
              ': ' + dest;
            Exit;
          end;
      if not ClaimOutput(state, opts, input, dest, errMsg) then
      begin
        res.ErrorMsg := errMsg;
        Exit;
      end;
    end;
    InitInput(inp);
    inp.kind := LOLY_IN_FD;
    inp.fd := inFd;
    inp.size := SizeHint(inSize);
    InitStats(stats);
    InitError(cerr);
    { The original size of a raw stream is unknown: the codec enforces the
      limit while it decodes. }
    if stdoutMode then
      limit := OptionLimit(opts)
    else
      limit := ExtractLimit(opts, dest);

    if opts.DryRun then
    begin
      FillDecOptions(opts.Threads, True, DecoderCap(limit), decOpts);
      t0 := MonoUs;
      if parts <> nil then
        st := loly_decode_stream(@PartStreamReadCb, parts, inSize, nil,
          @decOpts, @stats, @cerr)
      else
        st := loly_decode(@inp, nil, @decOpts, @stats, @cerr);
      Inc(res.CodecUs, MonoUs - t0);
      if st <> LOLY_OK then
      begin
        SetCodecFailure(res, st, ExplainLimit(CErrorText(cerr, st, ''), limit));
        Exit;
      end;
      res.OutBytes := stats.output_bytes;
      res.Ok := True;
      Exit;
    end;

    if stdoutMode then
    begin
      { Decode directly to stdout.  Late errors/cancellation can leave a
        partial decoded prefix on stdout; no output temp is involved. }
      SetupSink(sink, sinkState, smStdout, nil);
      FillDecOptions(opts.Threads, False, DecoderCap(limit), decOpts);
      t0 := MonoUs;
      if parts <> nil then
        st := loly_decode_stream(@PartStreamReadCb, parts, inSize, @sink,
          @decOpts, @stats, @cerr)
      else
        st := loly_decode(@inp, @sink, @decOpts, @stats, @cerr);
      Inc(res.CodecUs, MonoUs - t0);
      res.OutBytes := sinkState.OutCount;
      if st <> LOLY_OK then
      begin
        errMsg := ExplainLimit(CErrorText(cerr, st, sinkState.ErrMsg), limit);
        SetCodecFailure(res, st, errMsg);
        Exit;
      end;
      if StopRequested then StopNow;
      res.Ok := True;
      Exit;
    end;

    if not AtomicBegin(a, dest, errMsg) then
    begin
      res.ErrorMsg := errMsg;
      Exit;
    end;
    SetupSink(sink, sinkState, smAtomic, @a);
    FillDecOptions(opts.Threads, False, DecoderCap(limit), decOpts);
    t0 := MonoUs;
    if parts <> nil then
      st := loly_decode_stream(@PartStreamReadCb, parts, inSize, @sink,
        @decOpts, @stats, @cerr)
    else
      st := loly_decode(@inp, @sink, @decOpts, @stats, @cerr);
    Inc(res.CodecUs, MonoUs - t0);
    if st <> LOLY_OK then
    begin
      errMsg := ExplainLimit(CErrorText(cerr, st, sinkState.ErrMsg), limit);
      AtomicAbort(a);
      SetCodecFailure(res, st, errMsg);
      Exit;
    end;
    if StopRequested then
    begin
      AtomicAbort(a);
      StopNow;
    end;
    res.OutBytes := sinkState.OutCount;
    t0 := MonoUs;
    if not AtomicCommit(a, opts.Force, opts.NoSync, errMsg) then
    begin
      res.ErrorMsg := errMsg;
      Exit;
    end;
    Inc(res.WriteUs, MonoUs - t0);
    res.Ok := True;
  finally
    if a.Active then
      AtomicAbort(a);
    if inFd >= 0 then
      CloseFd(inFd);
    if parts <> nil then
      parts.Free;
  end;
end;

procedure ProcessTest(const opts: TOptions; const input: string; var res: TFileResult);
var
  inFd: cint;
  inSize: QWord;
  errMsg: string;
  inp: TlolyInput;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  st: cint;
  t0: QWord;
  parts: TPartReader;
  isSplit: Boolean;
  src: TContainerSource;
begin
  inFd := -1;
  parts := nil;
  if not OpenStreamInput(ActualInputPath(input), parts, inFd, inSize, isSplit, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.InBytes := inSize;
  ProgressSetInputSize(inSize);
  if parts <> nil then
    res.InputParts := parts.Count;
  try
    if parts <> nil then
      src := ContainerSourceFromParts(parts)
    else
      src := ContainerSourceFromFd(inFd, inSize);
    if FileIsContainerSource(src) then
    begin
      ProcessTestContainer(opts, src, res);
      Exit;
    end;
    InitInput(inp);
    inp.kind := LOLY_IN_FD;
    inp.fd := inFd;
    inp.size := SizeHint(inSize);
    FillDecOptions(opts.Threads, True, opts.MaxOutput, decOpts);
    InitStats(stats);
    InitError(cerr);
    t0 := MonoUs;
    if parts <> nil then
      st := loly_decode_stream(@PartStreamReadCb, parts, inSize, nil,
        @decOpts, @stats, @cerr)
    else
      st := loly_decode(@inp, nil, @decOpts, @stats, @cerr);
    Inc(res.CodecUs, MonoUs - t0);
    if st <> LOLY_OK then
    begin
      SetCodecFailure(res, st,
        ExplainLimit(CErrorText(cerr, st, ''), OptionLimit(opts)));
      Exit;
    end;
    res.OutBytes := stats.output_bytes;
    res.Ok := True;
  finally
    if inFd >= 0 then CloseFd(inFd);
    if parts <> nil then parts.Free;
  end;
end;

procedure ProcessInspect(const opts: TOptions; const input: string; var res: TFileResult);
var
  inFd: cint;
  inSize: QWord;
  errMsg: string;
  inp: TlolyInput;
  info: TlolyStreamInfo;
  cerr: TlolyError;
  st: cint;
  t0: QWord;
  parts: TPartReader;
  isSplit: Boolean;
  src: TContainerSource;
begin
  inFd := -1;
  parts := nil;
  if not OpenStreamInput(ActualInputPath(input), parts, inFd, inSize, isSplit, errMsg) then
  begin
    res.ErrorMsg := errMsg;
    Exit;
  end;
  res.InBytes := inSize;
  if parts <> nil then
    res.InputParts := parts.Count;
  try
    if parts <> nil then
      src := ContainerSourceFromParts(parts)
    else
      src := ContainerSourceFromFd(inFd, inSize);
    if FileIsContainerSource(src) then
    begin
      ProcessInspectContainer(src, res);
      Exit;
    end;
    InitInput(inp);
    inp.kind := LOLY_IN_FD;
    inp.fd := inFd;
    inp.size := SizeHint(inSize);
    InitStreamInfo(info);
    InitError(cerr);
    t0 := MonoUs;
    if parts <> nil then
      st := loly_inspect_stream(@PartStreamReadCb, parts, inSize, @info, @cerr)
    else
      st := loly_inspect(@inp, @info, @cerr);
    Inc(res.CodecUs, MonoUs - t0);
    if st <> LOLY_OK then
    begin
      SetCodecFailure(res, st, CErrorText(cerr, st, ''));
      Exit;
    end;
    res.Info := info;
    res.InfoValid := True;
    res.OutBytes := info.stored_bytes;
    res.Ok := True;
  finally
    if inFd >= 0 then CloseFd(inFd);
    if parts <> nil then parts.Free;
  end;
end;

procedure ProcessBench(const opts: TOptions; const input: string; var res: TFileResult);
var
  run: Integer;
  inFd: cint;
  inSize: QWord;
  errMsg, dest: string;
  a: TAtomicOut;
  sink: TlolySink;
  sinkState: TSinkState;
  inp: TlolyInput;
  encOpts: TlolyEncOptions;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  cerr: TlolyError;
  st: cint;
  t0, encUs, decUs: QWord;
  tmpFd: cint;
  tmpSize: QWord;
  firstSize: QWord;
begin
  inFd := -1;
  tmpFd := -1;
  FillChar(a, SizeOf(a), 0);
  a.Fd := -1;
  firstSize := 0;
  dest := JoinPath(SystemTempDir, 'loly-bench.unused');
  for run := 1 to opts.Runs do
  begin
    if StopRequested then StopNow;
    inFd := -1;
    if not OpenInputFile(ActualInputPath(input), inFd, inSize, errMsg) then
    begin
      res.ErrorMsg := errMsg;
      Exit;
    end;
    if run = 1 then
    begin
      firstSize := inSize;
      res.InBytes := inSize;
    end;
    FillChar(a, SizeOf(a), 0);
    a.Fd := -1;
    if not AtomicBegin(a, dest, errMsg) then
    begin
      CloseFd(inFd);
      res.ErrorMsg := errMsg;
      Exit;
    end;
    try
      SetupSink(sink, sinkState, smAtomic, @a);
      InitInput(inp);
      inp.kind := LOLY_IN_FD;
      inp.fd := inFd;
      inp.size := SizeHint(inSize);
      FillEncOptions(opts, encOpts);
      InitStats(stats);
      InitError(cerr);
      { each run gets an equal share of the bar, mostly for the encode }
      ProgressRange((run - 1) / opts.Runs, (run - 0.1) / opts.Runs);
      t0 := MonoUs;
      st := loly_encode(@inp, @sink, @encOpts, @stats, @cerr);
      encUs := MonoUs - t0;
      if st <> LOLY_OK then
      begin
        errMsg := CErrorText(cerr, st, sinkState.ErrMsg);
        AtomicAbort(a);
        SetCodecFailure(res, st, errMsg);
        Exit;
      end;
      res.OutBytes := sinkState.OutCount;
      CloseFd(inFd);
      inFd := -1;
      if StopRequested then
      begin
        AtomicAbort(a);
        StopNow;
      end;
      tmpFd := -1;
      if not OpenInputFile(a.TmpPath, tmpFd, tmpSize, errMsg) then
      begin
        AtomicAbort(a);
        res.ErrorMsg := 'cannot reopen temporary stream: ' + errMsg;
        Exit;
      end;
      try
        SetupSink(sink, sinkState, smDiscard, nil);
        InitInput(inp);
        inp.kind := LOLY_IN_FD;
        inp.fd := tmpFd;
        inp.size := SizeHint(tmpSize);
        FillDecOptions(opts.Threads, False, 0, decOpts);
        InitStats(stats);
        InitError(cerr);
        ProgressRange((run - 0.1) / opts.Runs, run / opts.Runs);
        t0 := MonoUs;
        st := loly_decode(@inp, @sink, @decOpts, @stats, @cerr);
        decUs := MonoUs - t0;
        if st <> LOLY_OK then
        begin
          errMsg := CErrorText(cerr, st, sinkState.ErrMsg);
          AtomicAbort(a);
          SetCodecFailure(res, st, errMsg);
          Exit;
        end;
      finally
        if tmpFd >= 0 then CloseFd(tmpFd);
        tmpFd := -1;
        AtomicAbort(a);
      end;
      if sinkState.OutCount <> firstSize then
      begin
        res.ErrorMsg := 'round-trip mismatch: decoded ' + IntToStr(sinkState.OutCount) +
          ' B, input ' + IntToStr(firstSize) + ' B';
        Exit;
      end;
      if (res.BenchRuns = 0) or (encUs < res.BestEncUs) then res.BestEncUs := encUs;
      if (res.BenchRuns = 0) or (decUs < res.BestDecUs) then res.BestDecUs := decUs;
      Inc(res.BenchRuns);
    finally
      if inFd >= 0 then CloseFd(inFd);
    end;
  end;
  res.Ok := True;
end;

{ ------------------------------------------------------------------------- }{ Human / JSON result output and summary                                     }
{ ------------------------------------------------------------------------- }
function LdmfText(v: cuint): string;
begin
  case v of
    0: Result := 'off';
    1: Result := 'on';
  else
    Result := 'unknown';
  end;
end;

function LmodeText(v: cuint): string;
begin
  case v of
    0: Result := '0 (interleaved)';
    1: Result := '1 (independent)';
  else
    Result := 'unknown';
  end;
end;

function ContainerOptionsJson(const opt: TContainerOptions): string;
var
  o: TJsonObj;
begin
  JsonInit(o);
  JsonAddInt(o, 'level', opt.Level);
  JsonAddQWord(o, 'threads', QWord(opt.Threads));
  JsonAddInt(o, 'lmode', opt.LMode);
  JsonAddInt(o, 'parser_paths', opt.ParserPaths);
  JsonAddQWord(o, 'dict_size', opt.DictSize);
  JsonAddQWord(o, 'block_size', opt.BlockSize);
  JsonAddInt(o, 'ldmf', opt.LDMF);
  JsonAddInt(o, 'detect', opt.Detect);
  JsonAddInt(o, 'oh', opt.OH);
  JsonAddInt(o, 'os', opt.OS_);
  Result := JsonLine(o);
end;

function Oct4Text(v: LongWord): string;
var
  k: Integer;
begin
  Result := '';
  for k := 3 downto 0 do
    Result := Result + IntToStr((v shr (k * 3)) and 7);
end;

function NsecText(v: LongWord): string;
var
  s: string;
begin
  s := IntToStr(v);
  while Length(s) < 9 do s := '0' + s;
  Result := s;
end;

function MetadataFeaturesJson(features: LongWord): string;
var
  body: string;

  procedure Add(const name: string);
  begin
    if body <> '' then body := body + ',';
    body := body + '"' + name + '"';
  end;
begin
  body := '';
  if (features and METADATA_FEATURE_MTIME) <> 0 then Add('mtime');
  if (features and METADATA_FEATURE_MODE) <> 0 then Add('mode');
  if (features and METADATA_FEATURE_OWNER) <> 0 then Add('owner');
  if (features and METADATA_FEATURE_HARDLINK) <> 0 then Add('hardlink');
  if (features and METADATA_FEATURE_SYMLINK) <> 0 then Add('symlink');
  if (features and METADATA_FEATURE_XATTR) <> 0 then Add('xattr');
  Result := '[' + body + ']';
end;

function XattrNamesJson(const blob: string): string;
var
  attrs: TXattrList;
  err: string;
  i: Integer;
begin
  attrs := nil;
  if not ParseXattrBlob(blob, attrs, err) then Exit('[]');
  Result := '[';
  for i := 0 to Length(attrs) - 1 do
  begin
    if i > 0 then Result := Result + ',';
    Result := Result + '"' + JsonEscape(attrs[i].Name) + '"';
  end;
  Result := Result + ']';
end;

function ContainerEntryMetaText(const cont: TContainer;
  const e: TContainerEntry): string;
var
  attrs: TXattrList;
  err: string;
  xcount: Integer;
begin
  Result := '';
  if (cont.Version < CONTAINER_VERSION_V3) or
     (cont.MetadataPolicy = METADATA_NONE) then Exit;
  Result := '  [meta: mode ' + Oct4Text(e.Mode) +
    ', mtime ' + IntToStr(e.MtimeSec) + '.' + NsecText(e.MtimeNsec);
  if (cont.MetadataFeatures and METADATA_FEATURE_OWNER) <> 0 then
    Result := Result + ', uid ' + IntToStr(e.Uid) + ', gid ' + IntToStr(e.Gid);
  xcount := 0;
  if ParseXattrBlob(e.XattrBlob, attrs, err) then xcount := Length(attrs);
  if xcount > 0 then
    Result := Result + ', xattrs ' + IntToStr(xcount);
  if e.LinkId <> 0 then
    Result := Result + ', hardlink_group ' + IntToStr(e.LinkId);
  Result := Result + ']';
end;

function ContainerEntriesJson(const cont: TContainer): string;
var
  i: Integer;
  e: TContainerEntry;
  o: TJsonObj;
begin
  Result := '[';
  for i := 0 to Length(cont.Entries) - 1 do
  begin
    e := cont.Entries[i];
    JsonInit(o);
    JsonAddStr(o, 'path', e.Name);
    if e.Kind = CONTAINER_KIND_DIR then
      JsonAddStr(o, 'kind', 'dir')
    else if e.Kind = CONTAINER_KIND_SYMLINK then
      JsonAddStr(o, 'kind', 'symlink')
    else if e.Kind = CONTAINER_KIND_HARDLINK then
      JsonAddStr(o, 'kind', 'hardlink')
    else
      JsonAddStr(o, 'kind', 'file');
    JsonAddQWord(o, 'size', e.Size);
    if (cont.Version = CONTAINER_VERSION_SOLID) and
       (e.Kind = CONTAINER_KIND_FILE) then
    begin
      if e.Size > 0 then
      begin
        JsonAddQWord(o, 'block', e.StoredSize);
        JsonAddQWord(o, 'block_offset', e.StoredOffset);
      end;
    end
    else
      JsonAddQWord(o, 'stored_size', e.StoredSize);
    JsonAddQWord(o, 'method', QWord(e.Method));
    JsonAddStr(o, 'sha256', Sha256Hex(e.Sha256));
    JsonAddStr(o, 'filter', FilterName(e.FilterKind));
    JsonAddStr(o, 'filter_params', e.FilterParams);
    JsonAddStr(o, 'filter_version', e.FilterVersion);
    if (cont.Version >= CONTAINER_VERSION_V3) and
       (cont.MetadataPolicy <> METADATA_NONE) then
    begin
      JsonAddStr(o, 'mode', Oct4Text(e.Mode));
      JsonAddInt(o, 'mtime_sec', e.MtimeSec);
      JsonAddInt(o, 'mtime_nsec', Int64(e.MtimeNsec));
      if (cont.MetadataFeatures and METADATA_FEATURE_OWNER) <> 0 then
      begin
        JsonAddQWord(o, 'uid', QWord(e.Uid));
        JsonAddQWord(o, 'gid', QWord(e.Gid));
      end;
      if (cont.MetadataFeatures and METADATA_FEATURE_XATTR) <> 0 then
        if e.XattrBlob <> '' then
          JsonAddRaw(o, 'xattrs', XattrNamesJson(e.XattrBlob));
      if e.LinkId <> 0 then
        JsonAddQWord(o, 'hardlink_group', QWord(e.LinkId));
      if e.Kind = CONTAINER_KIND_SYMLINK then
        JsonAddStr(o, 'symlink_target', e.SymlinkTarget);
    end;
    if i > 0 then Result := Result + ',';
    Result := Result + JsonLine(o);
  end;
  Result := Result + ']';
end;

function OptIntText(v: Integer): string;
begin
  if v < 0 then
    Result := 'default'
  else
    Result := IntToStr(v);
end;

procedure PrintContainerInfoHuman(const res: TFileResult);
var
  line: string;
begin
  OutWriteLn(res.FileName);
  OutWriteLn('  format: loly container (version ' + IntToStr(res.Cont.Version) + ')');
  if res.InputParts > 0 then
    OutWriteLn('  parts: ' + IntToStr(res.InputParts));
  line := '  entries: ' + IntToStr(res.EntryCount) + ' (' +
    IntToStr(res.FileCount) + ' files, ' + IntToStr(res.DirCount) +
    ' directories';
  if res.SymlinkCount > 0 then
    line := line + ', ' + IntToStr(res.SymlinkCount) + ' symlinks';
  if res.HardlinkCount > 0 then
    line := line + ', ' + IntToStr(res.HardlinkCount) + ' hardlinks';
  OutWriteLn(line + ')');
  OutWriteLn('  original_size: ' + IntToStr(res.OriginalSize) + ' B (' +
    FormatSize(res.OriginalSize) + ')');
  OutWriteLn('  stored_bytes: ' + IntToStr(res.Cont.FileSize) + ' B (' +
    FormatSize(res.Cont.FileSize) + ')');
  OutWriteLn('  manifest_bytes: ' + IntToStr(res.Cont.ManifestSize) + ' B');
  if res.Cont.Version = CONTAINER_VERSION_SOLID then
    OutWriteLn('  method: solid, ' + IntToStr(Length(res.Cont.Blocks)) +
      ' block(s), one ' + LOLY_FORMAT_NAME + ' ' + LOLY_FORMAT_TAG +
      ' stream each')
  else
    OutWriteLn('  method: per-entry ' + LOLY_FORMAT_NAME + ' ' + LOLY_FORMAT_TAG + ' stream');
  OutWriteLn('  filter: ' + FilterName(res.Cont.FilterKind));
  if res.Cont.FilterKind <> FILTER_NONE then
  begin
    OutWriteLn('  filter_params: ' + res.Cont.FilterParams);
    OutWriteLn('  filter_version: ' + res.Cont.FilterVersion);
  end;
  if (res.Cont.Version = CONTAINER_VERSION_V3) or
     (res.Cont.MetadataPolicy <> METADATA_NONE) then
  begin
    OutWriteLn('  metadata: ' + MetadataPolicyName(res.Cont.MetadataPolicy));
    if res.Cont.MetadataPolicy <> METADATA_NONE then
      OutWriteLn('  metadata_features: ' +
        MetadataFeaturesText(res.Cont.MetadataFeatures, ', '));
  end;
  OutWriteLn('  options: level ' + OptIntText(res.Cont.Opt.Level) +
    ', threads ' + IntToStr(res.Cont.Opt.Threads) +
    ', lmode ' + OptIntText(res.Cont.Opt.LMode) +
    ', parser-paths ' + OptIntText(res.Cont.Opt.ParserPaths) +
    ', ldmf ' + OptIntText(res.Cont.Opt.LDMF) +
    ', detect ' + OptIntText(res.Cont.Opt.Detect));
end;

procedure PrintContainerListHuman(const res: TFileResult);
var
  i: Integer;
  e: TContainerEntry;
  line: string;
begin
  line := res.FileName + ': loly container, ' + IntToStr(res.EntryCount) +
    ' entries (' + IntToStr(res.FileCount) + ' files, ' +
    IntToStr(res.DirCount) + ' directories';
  if res.SymlinkCount > 0 then
    line := line + ', ' + IntToStr(res.SymlinkCount) + ' symlinks';
  if res.HardlinkCount > 0 then
    line := line + ', ' + IntToStr(res.HardlinkCount) + ' hardlinks';
  line := line + '), filter ' + FilterName(res.Cont.FilterKind);
  if res.Cont.Version = CONTAINER_VERSION_SOLID then
    line := line + ', solid (' + IntToStr(Length(res.Cont.Blocks)) + ' blocks)';
  if (res.Cont.Version = CONTAINER_VERSION_V3) or
     (res.Cont.MetadataPolicy <> METADATA_NONE) then
    line := line + ', metadata ' + MetadataPolicyName(res.Cont.MetadataPolicy) +
      ' (' + MetadataFeaturesText(res.Cont.MetadataFeatures, ',') + ')';
  OutWriteLn(line);
  if res.InputParts > 0 then
    OutWriteLn('  parts: ' + IntToStr(res.InputParts));
  for i := 0 to Length(res.Cont.Entries) - 1 do
  begin
    e := res.Cont.Entries[i];
    if e.Kind = CONTAINER_KIND_DIR then
      OutWriteLn('  d  ' + e.Name + '/' + ContainerEntryMetaText(res.Cont, e))
    else if e.Kind = CONTAINER_KIND_SYMLINK then
      OutWriteLn('  l  ' + e.Name + ' -> ' + e.SymlinkTarget +
        ContainerEntryMetaText(res.Cont, e))
    else if e.Kind = CONTAINER_KIND_HARDLINK then
      OutWriteLn('  h  ' + IntToStr(e.Size) + ' B  stored 0 B  ' + e.Name +
        ContainerEntryMetaText(res.Cont, e))
    else
    begin
      if res.Cont.Version <> CONTAINER_VERSION_SOLID then
        line := '  f  ' + IntToStr(e.Size) + ' B  stored ' +
          IntToStr(e.StoredSize) + ' B  ' + e.Name
      else if e.Size = 0 then
        line := '  f  0 B  ' + e.Name
      else
        line := '  f  ' + IntToStr(e.Size) + ' B  block ' +
          IntToStr(e.StoredSize) + '  ' + e.Name;
      if e.FilterKind <> FILTER_NONE then
        line := line + '  [' + FilterName(e.FilterKind) + ']';
      OutWriteLn(line + ContainerEntryMetaText(res.Cont, e));
    end;
  end;
end;

procedure PrintInfoHuman(const res: TFileResult);
begin
  OutWriteLn(res.FileName);
  OutWriteLn('  format: ' + LOLY_FORMAT_NAME + ' ' + LOLY_FORMAT_TAG + ' (version ' +
    IntToStr(res.Info.format_version) + ')');
  if res.InputParts > 0 then
    OutWriteLn('  parts: ' + IntToStr(res.InputParts));
  if res.Info.original_size > 0 then
    OutWriteLn('  original_size: ' + IntToStr(res.Info.original_size) + ' B (' +
      FormatSize(res.Info.original_size) + ')')
  else
    OutWriteLn('  original_size: unknown (not stored in the stream)');
  OutWriteLn('  stored_bytes: ' + IntToStr(res.Info.stored_bytes) + ' B (' +
    FormatSize(res.Info.stored_bytes) + ')');
  OutWriteLn('  block_size: ' + IntToStr(res.Info.block_size) + ' B');
  OutWriteLn('  dict_size: ' + IntToStr(res.Info.dict_size) + ' B');
  OutWriteLn('  ldmf: ' + LdmfText(res.Info.ldmf));
  OutWriteLn('  lmode: ' + LmodeText(res.Info.lmode));
  if res.Info.threads > 0 then
    OutWriteLn('  threads: ' + IntToStr(res.Info.threads));
  if StreamInfoPreview(res.Info) <> '' then
    OutWriteLn('  ' + StreamInfoPreview(res.Info));
end;

procedure PrintListHuman(const res: TFileResult);
var
  line: string;
begin
  if res.Info.original_size > 0 then
    line := IntToStr(res.Info.original_size) + ' B'
  else
    line := 'unknown';
  line := res.FileName + '  original ' + line + ', stored ' +
    IntToStr(res.Info.stored_bytes) + ' B, ldmf ' + LdmfText(res.Info.ldmf) +
    ', mode ' + LmodeText(res.Info.lmode);
  if res.InputParts > 0 then
    line := line + '  (' + IntToStr(res.InputParts) + ' parts)';
  OutWriteLn(line);
end;

procedure PrintBenchHuman(const res: TFileResult);
begin
  OutWriteLn(res.FileName + ': encode best ' + FormatMsFixed(res.BestEncUs) +
    ', decode best ' + FormatMsFixed(res.BestDecUs) + ' (' +
    IntToStr(res.BenchRuns) + ' run(s), ' + IntToStr(res.OutBytes) +
    ' B encoded)');
end;

procedure EmitJsonResult(const opts: TOptions; const res: TFileResult);
var
  o, so: TJsonObj;
  i: TlolyStreamInfo;
  total: QWord;
begin
  JsonInit(o);
  JsonAddStr(o, 'file', res.FileName);
  JsonAddStr(o, 'command', CommandName(res.Command));
  JsonAddBool(o, 'ok', res.Ok);
  if res.OutputName <> '' then
    JsonAddStr(o, 'output', res.OutputName);
  if res.DryRun then
    JsonAddBool(o, 'dry_run', True);
  JsonAddQWord(o, 'in_bytes', res.InBytes);
  JsonAddQWord(o, 'out_bytes', res.OutBytes);
  if res.Bug then
    JsonAddBool(o, 'internal_error', True);
  if not res.Ok then
    JsonAddStr(o, 'error', res.ErrorMsg)
  else
  begin
    if res.SplitSize > 0 then
    begin
      JsonAddQWord(o, 'split_size', res.SplitSize);
      JsonAddInt(o, 'split_parts', res.SplitParts);
    end;
    if res.InputParts > 0 then
      JsonAddInt(o, 'parts', res.InputParts);
    if res.InfoValid then
    begin
      i := res.Info;
      JsonAddInt(o, 'format_version', i.format_version);
      JsonAddQWord(o, 'original_size', i.original_size);
      JsonAddQWord(o, 'stored_bytes', i.stored_bytes);
      JsonAddQWord(o, 'block_size', i.block_size);
      JsonAddQWord(o, 'dict_size', i.dict_size);
      JsonAddInt(o, 'ldmf', i.ldmf);
      JsonAddInt(o, 'lmode', i.lmode);
      JsonAddInt(o, 'threads', i.threads);
      if StreamInfoPreview(i) <> '' then
        JsonAddStr(o, 'preview', StreamInfoPreview(i));
    end;
    if res.IsContainer then
    begin
      JsonAddBool(o, 'container', True);
      JsonAddInt(o, 'entry_count', res.EntryCount);
      JsonAddInt(o, 'file_count', res.FileCount);
      JsonAddInt(o, 'dir_count', res.DirCount);
      JsonAddInt(o, 'symlink_count', res.SymlinkCount);
      JsonAddInt(o, 'hardlink_count', res.HardlinkCount);
      if res.HasCont then
      begin
        JsonAddInt(o, 'container_version', res.Cont.Version);
        if res.Cont.Version = CONTAINER_VERSION_SOLID then
        begin
          JsonAddBool(o, 'solid', True);
          JsonAddInt(o, 'solid_blocks', Length(res.Cont.Blocks));
        end;
        JsonAddQWord(o, 'original_size', res.OriginalSize);
        JsonAddQWord(o, 'stored_bytes', res.Cont.FileSize);
        JsonAddQWord(o, 'manifest_bytes', res.Cont.ManifestSize);
        JsonAddStr(o, 'filter', FilterName(res.Cont.FilterKind));
        JsonAddStr(o, 'filter_params', res.Cont.FilterParams);
        JsonAddStr(o, 'filter_version', res.Cont.FilterVersion);
        JsonAddStr(o, 'metadata_policy',
          MetadataPolicyName(res.Cont.MetadataPolicy));
        JsonAddRaw(o, 'metadata_features',
          MetadataFeaturesJson(res.Cont.MetadataFeatures));
        JsonAddRaw(o, 'options', ContainerOptionsJson(res.Cont.Opt));
        if res.Command = cmdList then
          JsonAddRaw(o, 'entries', ContainerEntriesJson(res.Cont));
      end;
    end;
    if res.Command = cmdBench then
    begin
      JsonAddInt(o, 'runs', res.BenchRuns);
      JsonAddRaw(o, 'best_encode_ms', FormatMs(res.BestEncUs));
      JsonAddRaw(o, 'best_decode_ms', FormatMs(res.BestDecUs));
    end;
  end;
  if opts.Stats and (res.Command in [cmdAdd, cmdExtract, cmdTest]) then
  begin
    total := res.TotalUs;
    if total = 0 then total := MonoUs - res.StartUs;
    JsonInit(so);
    JsonAddRaw(so, 'codec_ms', FormatMs(res.CodecUs));
    JsonAddRaw(so, 'verify_ms', FormatMs(res.VerifyUs));
    JsonAddRaw(so, 'write_ms', FormatMs(res.WriteUs));
    JsonAddRaw(so, 'total_ms', FormatMs(total));
    JsonAddRaw(o, 'stats', JsonLine(so));
  end;
  OutWriteLn(JsonLine(o));
  OutFlush;
end;

{ "389.00 MiB -> 121.00 MiB (31.1%)  1m42s": input and output sizes, the
  compressed size as a share of the original, and the time. }
function SizesText(cmd: TCommand; inBytes, outBytes, us: QWord): string;
var
  original, packed_: QWord;
  permille: QWord;
begin
  if cmd = cmdExtract then
  begin
    original := outBytes;
    packed_ := inBytes;
  end
  else
  begin
    original := inBytes;
    packed_ := outBytes;
  end;
  Result := FormatSize(inBytes) + ' -> ' + FormatSize(outBytes);
  if original > 0 then
  begin
    permille := QWord(Round((Double(packed_) * 1000.0) / Double(original)));
    Result := Result + ' (' + IntToStr(permille div 10) + '.' +
      IntToStr(permille mod 10) + '%)';
  end;
  Result := Result + '  ' + FormatDuration(us);
end;

{ What to do about an error, for the human message only: the "error" string
  of --json stays as it was. }
function ErrorAdvice(cmd: TCommand; const msg: string): string;
begin
  Result := '';
  if DiskFullSeen and (Pos('write failed', msg) > 0) then
    Result := ' (free some space, or write elsewhere with -o or --output-dir)'
  else if Pos('output directory does not exist', msg) > 0 then
    Result := ' (create it first)'
  else if (SizeOf(Pointer) < 8) and IsOutOfMemory(msg) then
    Result := ' (this is the 32-bit build, limited to a few GiB: use the 64-bit one)'
  else if (cmd in [cmdAdd, cmdBench]) and IsOutOfMemory(msg) then
    Result := ' (try a smaller --dict or fewer --threads)'
  else if IsOutOfMemory(msg) then
    Result := ' (not enough free memory on this system)'
  else if cmd in [cmdExtract, cmdTest, cmdInfo, cmdList] then
  begin
    if Pos('invalid stream header', msg) > 0 then
      Result := ' (not a loly/lolz compressed file, or it is damaged)'
    else if Pos('truncated', msg) > 0 then
      Result := ' (the file is incomplete: copy or download it again)'
    else if Pos('checksum mismatch', msg) > 0 then
      Result := ' (the file is damaged: get a fresh copy)';
  end;
end;

{ ---- summary for a terminal --------------------------------------------- }

{ `text` in at most `width` columns (cut in the middle). }
function FitName(const text: string; width: Integer): string;
var
  used: Integer;
begin
  Result := ProgressClipName(text, width,
    {$ifdef WINDOWS}False{$else}True{$endif}, used);
end;

function SummaryWidth(toOut: Boolean): Integer;
begin
  Result := StreamColumns(toOut);
  if Result <= 0 then Result := 80;
  Dec(Result);
end;

const
  NOBREAK = #31;

function UiSep: string;
begin
  if UiUnicode then Result := ' ' + #$C2#$B7 + ' ' else Result := ' | ';
end;

function UiArrow: string;
begin
  if UiUnicode then Result := #$E2#$86#$92 else Result := '->';
end;

{ "  label      value"; what does not fit goes on the next line under the
  value, between items or words, so no line wraps by itself. }
procedure SummaryRow(toOut: Boolean; const lab: string;
  const items: array of string; const sep: string);
{ NOBREAK in an item is a space the line is not cut at. }
var
  i, p, width, labelCols: Integer;
  line, rest, word, gap, indent: string;
  empty: Boolean;

  function Shown(const text: string): string;
  begin
    Result := StringReplace(text, NOBREAK, ' ', [rfReplaceAll]);
  end;

  { An item as it is cut into words: on very narrow terminals at every
    space. }
  function Cuttable(const text: string): string;
  begin
    if width - labelCols < 20 then Result := Shown(text) else Result := text;
  end;

  function LongestWord: Integer;
  var
    k, q: Integer;
    tail: string;
  begin
    Result := 0;
    for k := 0 to High(items) do
    begin
      tail := Cuttable(items[k]);
      while tail <> '' do
      begin
        q := Pos(' ', tail);
        if q = 0 then q := Length(tail) + 1;
        if UiColumns(Copy(tail, 1, q - 1)) > Result then
          Result := UiColumns(Copy(tail, 1, q - 1));
        Delete(tail, 1, q);
      end;
    end;
  end;

  procedure Add;
  begin
    if empty then
      line := line + word
    else if UiColumns(line + gap + word) <= width then
      line := line + gap + word
    else
    begin
      OutWriteLn(FitName(Shown(line), width));
      line := indent + word;
    end;
    empty := False;
  end;

begin
  width := SummaryWidth(toOut);
  labelCols := 13;
  if width < 36 then labelCols := 11;
  indent := StringOfChar(' ', labelCols);
  line := '  ' + lab + StringOfChar(' ', labelCols - 2 - Length(lab));
  if (width < 28) or (LongestWord > width - labelCols) then
  begin
    { very narrow: the label alone, the value below it }
    OutWriteLn(FitName('  ' + lab, width));
    labelCols := 4;
    indent := StringOfChar(' ', labelCols);
    line := indent;
  end;
  empty := True;
  for i := 0 to High(items) do
  begin
    if items[i] = '' then Continue;
    gap := sep;
    if UiColumns(items[i]) <= width - labelCols then
    begin
      word := Cuttable(items[i]);
      Add;
      Continue;
    end;
    rest := Cuttable(items[i]);
    while rest <> '' do
    begin
      p := Pos(' ', rest);
      if p = 0 then p := Length(rest) + 1;
      word := Copy(rest, 1, p - 1);
      Delete(rest, 1, p);
      if word = '' then Continue;
      Add;
      gap := ' ';
    end;
  end;
  if not empty then OutWriteLn(FitName(Shown(line), width));
end;

{ A path as the summary shows it: one kind of separator on Windows, where '/'
  and '\' both work. }
function ShownPath(const path: string): string;
begin
  {$ifdef WINDOWS}
  Result := StringReplace(path, '/', '\', [rfReplaceAll]);
  {$else}
  Result := path;
  {$endif}
end;

{ The parts of the total time: wall clock, one after another, so with `other`
  (reading, hashing and whatever else was not timed) they make up the total.
  '' when there is nothing to split. }
function TimeBreakdown(const res: TFileResult; total: QWord): string;
const
  MIN_SHOWN_US = 100000;   { less would read 0.0s }
var
  parts: array of string;
  i: Integer;
  accounted, codec: QWord;

  procedure Part(const lab: string; us: QWord);
  begin
    Inc(accounted, us);
    if us < MIN_SHOWN_US then Exit;
    SetLength(parts, Length(parts) + 1);
    parts[High(parts)] := lab + NOBREAK + UiClock(us, True);
  end;

  procedure FilterPart;
  begin
    if GFilterKind <> FILTER_NONE then
      Part(UpperCase(FilterName(GFilterKind)), GFilterUs);
  end;

begin
  parts := nil;
  accounted := 0;
  { the codec calls include the filter and the writes made from the sink }
  codec := res.CodecUs;
  if codec >= GFilterUs + GCodecWriteUs then
    Dec(codec, GFilterUs + GCodecWriteUs)
  else
    codec := 0;
  if res.Command = cmdAdd then
  begin
    FilterPart;
    Part('compress', codec);
  end
  else
  begin
    { decoding runs before the inverse filter }
    Part('decode', codec);
    FilterPart;
  end;
  Part('verify', res.VerifyUs);
  Part('write', res.WriteUs);
  if total > accounted then Part('other', total - accounted);
  Result := '';
  if Length(parts) < 2 then Exit;
  Result := '(' + parts[0];
  for i := 1 to High(parts) do
  begin
    { the dot stays with the part before it }
    if UiUnicode then Result := Result + NOBREAK + #$C2#$B7 + ' '
    else Result := Result + NOBREAK + '| ';
    Result := Result + parts[i];
  end;
  Result := Result + ')';
end;

function Permille(part, whole: QWord): string;
var
  p: QWord;
begin
  p := QWord(Round((Double(part) * 1000.0) / Double(whole)));
  Result := IntToStr(p div 10) + '.' + IntToStr(p mod 10) + '%';
end;

{ The sizes and, when both belong to the same data, the ratio. }
procedure SummarySizes(toOut: Boolean; cmd: TCommand; inBytes, outBytes: QWord;
  comparable: Boolean);
var
  original, packed_: QWord;
  value, ratio: string;
begin
  if cmd = cmdAdd then
  begin
    original := inBytes;
    packed_ := outBytes;
  end
  else
  begin
    original := outBytes;
    packed_ := inBytes;
  end;
  value := UiSize(inBytes) + ' ' + UiArrow + ' ' + UiSize(outBytes);
  if cmd = cmdTest then value := value + ' decoded';
  ratio := '';
  if comparable and (original > 0) then
  begin
    ratio := Permille(packed_, original);
    if (cmd = cmdAdd) and (packed_ < original) then
      ratio := ratio + ', saves ' + UiSize(original - packed_)
    else if (cmd = cmdAdd) and (packed_ > original) then
      ratio := ratio + ', adds ' + UiSize(packed_ - original);
    ratio := '(' + ratio + ')';
  end;
  SummaryRow(toOut, 'size', [value, ratio], '   ');
end;

procedure SummarySpeedMemory(toOut: Boolean; original, us: QWord;
  memory: Boolean);
var
  peak: QWord;
begin
  if (original > 0) and (us >= 100000) then
    SummaryRow(toOut, 'speed',
      [UiSize(QWord(Round(Double(original) * 1000000.0 / Double(us)))) + '/s'], '');
  if not memory then Exit;
  peak := PeakMemoryBytes;
  if peak > 0 then
    SummaryRow(toOut, 'memory', [UiSize(peak) + ' peak'], '');
end;

{ What was really checked, or ''. }
function VerifiedText(const opts: TOptions; const res: TFileResult): string;
begin
  Result := '';
  if (res.Command = cmdAdd) and (opts.NoVerify or res.DryRun) then Exit;
  if res.IsContainer then
  begin
    if res.FileCount > 0 then Result := 'SHA-256 ok';
  end
  else if res.Command = cmdAdd then
    Result := 'byte-for-byte ok';
  { a raw stream stores no checksum: x and t only decode it }
end;

function Plural(n: Integer; const word: string): string;
begin
  Result := IntToStr(n) + ' ' + word;
  if n <> 1 then Result := Result + 's';
end;

procedure PrintSummary(const opts: TOptions; const res: TFileResult;
  toOut: Boolean);
var
  width: Integer;
  total, original: QWord;
  mark, name, dest, extra, verified, line: string;
  compact, selected: Boolean;

  procedure Title(const text: string);
  begin
    UiWrite(toOut, tcGreen, mark);
    OutWriteLn(' ' + text);
  end;

begin
  width := SummaryWidth(toOut);
  total := MonoUs - res.StartUs;
  if UiUnicode then mark := #$E2#$9C#$94 else mark := 'OK';
  compact := opts.InputCount > 1;
  selected := (opts.IncludeCount > 0) or (opts.ExcludeCount > 0);
  name := ShownPath(res.FileName);
  dest := '';
  if res.Command <> cmdTest then
  begin
    dest := ShownPath(res.OutputName);
    if res.OutputIsFolder and
       ((dest = '') or (dest[Length(dest)] <> PathDelim)) then
      dest := dest + PathDelim;
  end;
  extra := '';
  if res.DryRun then extra := ' (dry run)';
  if res.Command = cmdExtract then original := res.OutBytes
  else if res.Command = cmdAdd then original := res.InBytes
  else original := res.OutBytes;
  verified := VerifiedText(opts, res);

  if compact then
  begin
    { one line per file: the figures go first when it does not fit }
    line := UiSize(res.InBytes) + ' ' + UiArrow + ' ' + UiSize(res.OutBytes) +
      '  ' + UiClock(total, True);
    if verified <> '' then line := line + '  verified';
    if dest <> '' then name := name + ' ' + UiArrow + ' ' + dest;
    name := name + extra;
    if UiColumns(mark) + 3 + UiColumns(name) + UiColumns(line) <= width then
      Title(name + '  ' + line)
    else
    begin
      Title(FitName(name, width - UiColumns(mark) - 1));
      if 2 + UiColumns(line) > width then
        line := UiSize(res.InBytes) + ' ' + UiArrow + ' ' + UiSize(res.OutBytes);
      OutWriteLn(FitName('  ' + line, width));
    end;
    Exit;
  end;

  if dest = '' then
    Title(FitName(name + extra, width - UiColumns(mark) - 1))
  else if UiColumns(mark + name + dest + extra) + 4 <= width then
    Title(name + ' ' + UiArrow + ' ' + dest + extra)
  else
  begin
    Title(FitName(name, width - UiColumns(mark) - 1));
    OutWriteLn('  ' + UiArrow + ' ' +
      FitName(dest + extra, width - 3 - UiColumns(UiArrow)));
  end;
  SummarySizes(toOut, res.Command, res.InBytes, res.OutBytes,
    not ((res.Command = cmdExtract) and selected));
  if res.IsContainer and (res.EntryCount > 1) then
  begin
    line := '';
    if res.DirCount > 0 then line := Plural(res.DirCount, 'folder');
    extra := '';
    if res.SymlinkCount + res.HardlinkCount > 0 then
      extra := Plural(res.SymlinkCount + res.HardlinkCount, 'link');
    SummaryRow(toOut, 'entries', [Plural(res.FileCount, 'file'), line, extra], ', ');
  end;
  if (res.SplitSize > 0) and res.DryRun then
    SummaryRow(toOut, 'parts', [IntToStr(res.SplitParts)], '')
  else if res.SplitSize > 0 then
    SummaryRow(toOut, 'parts', [IntToStr(res.SplitParts) + ' written'], '');
  if res.InputParts > 0 then
    SummaryRow(toOut, 'parts', [IntToStr(res.InputParts) + ' read'], '');

  SummaryRow(toOut, 'time',
    [UiClock(total, True), TimeBreakdown(res, total)], '   ');

  SummarySpeedMemory(toOut, original, total,
    { an external SREP runs in its own process: its memory is not seen }
    GFilterKind <> FILTER_SREP);
  if verified <> '' then
    SummaryRow(toOut, 'verified', [verified], '');
end;

procedure EmitResult(const opts: TOptions; const res: TFileResult);
var
  total: QWord;
  line: string;
begin
  if not res.Ok then
  begin
    if res.ErrorMsg = '' then
      ErrorFile(res.FileName, 'unknown error')
    else
      ErrorFile(res.FileName, res.ErrorMsg +
        ErrorAdvice(res.Command, res.ErrorMsg));
    if opts.JsonOut then
      EmitJsonResult(opts, res);
    Exit;
  end;
  if opts.JsonOut then
  begin
    EmitJsonResult(opts, res);
    Exit;
  end;
  if (not opts.Quiet) and (res.Command in [cmdAdd, cmdExtract, cmdTest]) and
     UiFancy(not GBinaryStdout) then
  begin
    PrintSummary(opts, res, not GBinaryStdout);
    if opts.Stats then
    begin
      total := res.TotalUs;
      if total = 0 then total := MonoUs - res.StartUs;
      SummaryRow(not GBinaryStdout, 'stats',
        ['codec ' + FormatMsFixed(res.CodecUs),
         'verify ' + FormatMsFixed(res.VerifyUs),
         'write ' + FormatMsFixed(res.WriteUs),
         'total ' + FormatMsFixed(total)], ', ');
    end;
    OutFlush;
  end
  else if not opts.Quiet then
  begin
    case res.Command of
      cmdAdd, cmdExtract:
        begin
          line := res.FileName + ' -> ' + res.OutputName;
          if res.OutputIsFolder then line := line + PathDelim;
          line := line + ': OK';
          if res.DryRun then line := line + ' (dry run)';
          line := line + '  ' + SizesText(res.Command, res.InBytes,
            res.OutBytes, MonoUs - res.StartUs);
          if res.IsContainer then
            line := line + '  (container: ' + IntToStr(res.EntryCount) + ' entries)';
          if res.SplitSize > 0 then
            line := line + '  (split: ' + IntToStr(res.SplitParts) + ' parts)';
          if res.InputParts > 0 then
            line := line + '  (input: ' + IntToStr(res.InputParts) + ' parts)';
          OutWriteLn(line);
        end;
      cmdTest:
        begin
          line := res.FileName + ': OK  ' + IntToStr(res.OutBytes) + ' B decoded';
          if res.IsContainer then
            line := line + '  (container: ' + IntToStr(res.EntryCount) + ' entries)';
          if res.InputParts > 0 then
            line := line + '  (input: ' + IntToStr(res.InputParts) + ' parts)';
          OutWriteLn(line + '  ' + FormatDuration(MonoUs - res.StartUs));
        end;
      cmdInfo:
        if res.HasCont then
          PrintContainerInfoHuman(res)
        else
          PrintInfoHuman(res);
      cmdList:
        if res.HasCont then
          PrintContainerListHuman(res)
        else
          PrintListHuman(res);
      cmdBench:
        PrintBenchHuman(res);
    end;
    if opts.Stats and (res.Command in [cmdAdd, cmdExtract, cmdTest]) then
    begin
      total := res.TotalUs;
      if total = 0 then total := MonoUs - res.StartUs;
      OutWriteLn('  stats: codec ' + FormatMsFixed(res.CodecUs) + ', verify ' +
        FormatMsFixed(res.VerifyUs) + ', write ' + FormatMsFixed(res.WriteUs) +
        '; total ' + FormatMsFixed(total));
    end;
    OutFlush;
  end;
end;

procedure ProcessAndEmit(const opts: TOptions; var state: TRunState;
  const input: string);
var
  res: TFileResult;
begin
  InitResult(res, opts.Command, input, opts.DryRun);
  GFilterUs := 0;
  GCodecWriteUs := 0;
  GFilterKind := FILTER_NONE;
  InitProgressUI(opts, input, state.Counts.Files + 1, opts.InputCount);
  DiskFullSeen := False;
  try
    case opts.Command of
      cmdAdd: ProcessAdd(opts, state, input, res);
      cmdExtract: ProcessExtract(opts, state, input, res);
      cmdTest: ProcessTest(opts, input, res);
      cmdInfo, cmdList: ProcessInspect(opts, input, res);
      cmdBench: ProcessBench(opts, input, res);
    end;
  except
    on E: EOutOfMemory do
    begin
      res.Ok := False;
      res.ErrorMsg := 'out of memory';
    end;
    on E: Exception do
    begin
      res.Ok := False;
      res.Bug := True;
      res.ErrorMsg := 'internal error: ' + E.ClassName + ': ' + E.Message;
    end;
  end;
  if res.Ok then
    ProgressDone;
  ProgressFinish;
  if StopRequested then
    StopNow;
  if GFilterKind = FILTER_SREP then GExternalFilter := True;
  Inc(state.Counts.Files);
  if res.Ok then
  begin
    Inc(state.Counts.Ok);
    Inc(state.TotalIn, res.InBytes);
    Inc(state.TotalOut, res.OutBytes);
  end
  else
  begin
    Inc(state.Counts.Errors);
    if res.Bug then Inc(state.Counts.Bugs);
  end;
  EmitResult(opts, res);
end;

function ComputeExitCode(const state: TRunState): Integer;
begin
  if state.Counts.Bugs > 0 then
    Result := EXIT_INTERNAL_ERROR
  else if (state.Counts.Errors > 0) or (state.Counts.Files = 0) then
    Result := EXIT_FILE_ERROR
  else
    Result := EXIT_OK;
end;

procedure EmitSummary(const opts: TOptions; const state: TRunState; exitCode: Integer);
var
  inner: TJsonObj;
  toOut: Boolean;
  us: QWord;
begin
  if opts.JsonOut then
  begin
    JsonInit(inner);
    JsonAddStr(inner, 'command', CommandName(opts.Command));
    JsonAddInt(inner, 'files', state.Counts.Files);
    JsonAddInt(inner, 'ok', state.Counts.Ok);
    JsonAddInt(inner, 'errors', state.Counts.Errors);
    JsonAddInt(inner, 'warnings', state.Counts.Warnings);
    if opts.CleanTemps then
      JsonAddInt(inner, 'temps_removed', state.TempsRemoved);
    JsonAddInt(inner, 'exit_code', exitCode);
    OutWriteLn('{"summary":' + JsonLine(inner) + '}');
    OutFlush;
  end
  else if (not opts.Quiet) and (opts.Command in [cmdAdd, cmdExtract, cmdTest]) and
    UiFancy(not GBinaryStdout) and (state.Counts.Errors = 0) and
    (state.Counts.Ok = state.Counts.Files) then
  begin
    toOut := not GBinaryStdout;
    if state.Counts.Files > 1 then
    begin
      SummaryRow(toOut, 'total', [IntToStr(state.Counts.Ok) + ' ok',
        Plural(state.Counts.Errors, 'error'),
        Plural(state.Counts.Warnings, 'warning')], UiSep);
      SummarySizes(toOut, opts.Command, state.TotalIn, state.TotalOut,
        (opts.IncludeCount = 0) and (opts.ExcludeCount = 0));
      us := MonoUs - state.StartUs;
      SummaryRow(toOut, 'time', [UiClock(us, True)], '');
      if opts.Command = cmdAdd then
        SummarySpeedMemory(toOut, state.TotalIn, us, not GExternalFilter)
      else
        SummarySpeedMemory(toOut, state.TotalOut, us, not GExternalFilter);
    end
    else if state.Counts.Warnings > 0 then
      SummaryRow(toOut, 'warnings', [IntToStr(state.Counts.Warnings)], '');
    OutFlush;
  end
  else if not opts.Quiet then
  begin
    if (state.Counts.Ok > 1) and (opts.Command in [cmdAdd, cmdExtract]) then
      OutWriteLn('total: ' + SizesText(opts.Command, state.TotalIn,
        state.TotalOut, MonoUs - state.StartUs))
    else if (state.Counts.Ok > 1) and (opts.Command = cmdTest) then
      OutWriteLn('total: ' + IntToStr(state.TotalOut) + ' B decoded  ' +
        FormatDuration(MonoUs - state.StartUs));
    OutWriteLn(IntToStr(state.Counts.Files) + ' file(s)  ' +
      IntToStr(state.Counts.Ok) + ' ok  ' + IntToStr(state.Counts.Errors) +
      ' error(s)  ' + IntToStr(state.Counts.Warnings) + ' warning(s)');
    OutFlush;
  end;
end;

{ The header of the working block. }
procedure InitUi(const opts: TOptions);
var
  cmd, level, threads, filter, solid: string;
begin
  cmd := CommandName(opts.Command);
  case opts.Command of
    cmdAdd: cmd := 'compress';
    cmdExtract: cmd := 'extract';
    cmdTest: cmd := 'test';
  end;
  level := '';
  if opts.Command in [cmdAdd, cmdBench] then
  begin
    if opts.Codec.Level > 0 then level := 'level ' + IntToStr(opts.Codec.Level)
    else level := 'level 3';
  end;
  { the codec chooses its own count when -th is not given }
  if opts.ThreadsGiven and (opts.Threads = 1) then threads := '1 thread'
  else if opts.ThreadsGiven and (opts.Threads > 1) then
    threads := IntToStr(opts.Threads) + ' threads'
  else threads := 'auto threads';
  filter := '';
  if opts.Filter.Kind <> FILTER_NONE then
    filter := UpperCase(FilterName(opts.Filter.Kind));
  solid := '';
  if opts.Solid then solid := 'solid';
  UiInit(opts.NoColor, ['loly ' + LOLY_VERSION, cmd, level, threads, filter, solid]);
end;

function RunFiles(const opts: TOptions): Integer;
var
  state: TRunState;
  i: Integer;
  exitCode: Integer;
  spool: TAtomicOut;
  spoolActive: Boolean;
  spoolPath, errMsg: string;
  res: TFileResult;
begin
  FillChar(state, SizeOf(state), 0);
  state.StartUs := MonoUs;
  FillChar(spool, SizeOf(spool), 0);
  spool.Fd := -1;
  spoolActive := False;
  GStdinSpoolPath := '';
  GBinaryStdout := OutputIsStdout(opts);
  try
    SetLength(state.InputKeys, opts.InputCount);
    SetLength(state.InputNames, opts.InputCount);
    for i := 0 to opts.InputCount - 1 do
    begin
      state.InputKeys[i] := PathKey(opts.Inputs[i]);
      state.InputNames[i] := opts.Inputs[i];
    end;
    if (opts.InputCount = 1) and (opts.Inputs[0] = '-') then
    begin
      if not SpoolStdin(spool, spoolPath, errMsg) then
      begin
        InitResult(res, opts.Command, '-', opts.DryRun);
        res.Ok := False;
        res.ErrorMsg := errMsg;
        Inc(state.Counts.Files);
        Inc(state.Counts.Errors);
        EmitResult(opts, res);
        exitCode := ComputeExitCode(state);
        EmitSummary(opts, state, exitCode);
        Result := exitCode;
        Exit;
      end;
      spoolActive := True;
      GStdinSpoolPath := spoolPath;
    end;
    if GBinaryStdout and (opts.Command = cmdExtract) and
       FileIsContainerPath(ActualInputPath(opts.Inputs[0])) then
    begin
      ErrorLine('container extraction cannot be written to stdout (-o -)');
      WriteLn(StdErr, 'Try ''loly --help'' for usage.');
      Flush(StdErr);
      Result := EXIT_USAGE_ERROR;
      Exit;
    end;
    InitUi(opts);
    if opts.CleanTemps then
      PerformCleanTemps(opts, state);
    for i := 0 to opts.InputCount - 1 do
    begin
      if StopRequested then StopNow;
      ProcessAndEmit(opts, state, opts.Inputs[i]);
    end;
    exitCode := ComputeExitCode(state);
    EmitSummary(opts, state, exitCode);
    Result := exitCode;
  finally
    GStdinSpoolPath := '';
    if spoolActive then
      AtomicAbort(spool);
    GBinaryStdout := False;
  end;
end;

{ ------------------------------------------------------------------------- }{ selftest: pure-Pascal checks of the safety layer                           }
{ ------------------------------------------------------------------------- }
function ReadWholeString(const path: string; out s: string): Boolean;
var
  fs: TFileStream;
begin
  Result := False;
  s := '';
  try
    fs := TFileStream.Create(path, fmOpenRead or fmShareDenyNone);
    try
      SetLength(s, fs.Size);
      if fs.Size > 0 then
        fs.ReadBuffer(s[1], fs.Size);
      Result := True;
    finally
      fs.Free;
    end;
  except
    Result := False;
  end;
end;

function RunSelftest(const opts: TOptions): Integer;
var
  passed, failed: Integer;
  caps: cuint;
  cv: string;
  p: PAnsiChar;
  tmpPid, tmpSeq: QWord;
  errTmp: string;
  optTmp: TOptions;

  procedure Check(const name: string; cond: Boolean; const detail: string);
  begin
    if cond then
      Inc(passed)
    else
    begin
      Inc(failed);
      ErrorLine('selftest: check "' + name + '" failed: ' + detail);
    end;
  end;

  function SizeIs(const s: string; want: QWord): Boolean;
  var
    v: QWord;
  begin
    Result := ParseSize(s, v) and (v = want);
  end;

  function SizeRejected(const s: string): Boolean;
  var
    v: QWord;
  begin
    Result := not ParseSize(s, v);
  end;

  procedure AtomicChecks;
  var
    base, dir, dest, err, got, tmpName: string;
    seq: Integer;
    a: TAtomicOut;
    data: array[0..11] of Byte;
    ok: Boolean;
    dirExists: Boolean;

    procedure PutData(const text: string);
    var
      i: Integer;
    begin
      FillChar(data, SizeOf(data), 0);
      for i := 1 to Length(text) do
        data[i - 1] := Ord(text[i]);
    end;
  begin
    base := SystemTempDir;
    dir := '';
    for seq := 0 to 999 do
    begin
      dir := JoinPath(base, '.loly-selftest-' + IntToStr(CurrentPid) + '-' + IntToStr(seq));
      if TryMkdirNew(dir, dirExists) then Break;
      dir := '';
      if not dirExists then Break;
    end;
    if dir = '' then
    begin
      Check('atomic temp directory', False, 'cannot create a private directory under ' + base);
      Exit;
    end;
    dest := JoinPath(dir, 'out.bin');
    try
      PutData('hello world');
      FillChar(a, SizeOf(a), 0);
      a.Fd := -1;
      ok := AtomicBegin(a, dest, err);
      Check('atomic begin', ok, err);
      if ok then
      begin
        tmpName := a.TmpPath;
        ok := AtomicWrite(a, data[0], 11, err);
        Check('atomic write', ok, err);
        ok := AtomicCommit(a, False, False, err);
        Check('atomic commit no-clobber', ok, err);
        ok := ReadWholeString(dest, got);
        Check('atomic readback', ok and (got = 'hello world'),
          'read ' + IntToStr(Length(got)) + ' B');
        Check('atomic temp gone after commit', not EntryExists(tmpName),
          tmpName + ' still exists');
      end;

      FillChar(a, SizeOf(a), 0);
      a.Fd := -1;
      ok := AtomicBegin(a, dest, err);
      if ok then
      begin
        tmpName := a.TmpPath;
        AtomicWrite(a, data[0], 11, err);
        ok := AtomicCommit(a, False, False, err);
        Check('atomic refuses existing output', (not ok) and (Pos('already exists', err) > 0), err);
        Check('atomic old output kept', ReadWholeString(dest, got) and (got = 'hello world'), got);
        Check('atomic temp gone after refused commit', not EntryExists(tmpName), tmpName);
      end
      else
        Check('atomic begin (existing)', False, err);

      FillChar(a, SizeOf(a), 0);
      a.Fd := -1;
      PutData('replaced!!!');
      ok := AtomicBegin(a, dest, err);
      if ok then
      begin
        AtomicWrite(a, data[0], 11, err);
        ok := AtomicCommit(a, True, False, err);
        Check('atomic force replace', ok, err);
        Check('atomic replaced content', ReadWholeString(dest, got) and (got = 'replaced!!!'), got);
      end
      else
        Check('atomic begin (force)', False, err);

      FillChar(a, SizeOf(a), 0);
      a.Fd := -1;
      ok := AtomicBegin(a, dest, err);
      if ok then
      begin
        tmpName := a.TmpPath;
        AtomicWrite(a, data[0], 11, err);
        AtomicAbort(a);
        Check('atomic abort removes temp', not EntryExists(tmpName), tmpName);
        Check('atomic abort keeps output', ReadWholeString(dest, got) and (got = 'replaced!!!'), got);
      end
      else
        Check('atomic begin (abort)', False, err);
    finally
      RemoveFileQuiet(dest);
      RemoveDirQuiet(dir);
    end;
  end;

  procedure MetadataChecks;
  var
    attrs: TXattrList;
    blob, err: string;
    ok: Boolean;

    procedure Put32(var dst: string; var p: Integer; v: LongWord);
    begin
      dst[p + 1] := AnsiChar(v and $FF);
      dst[p + 2] := AnsiChar((v shr 8) and $FF);
      dst[p + 3] := AnsiChar((v shr 16) and $FF);
      dst[p + 4] := AnsiChar((v shr 24) and $FF);
      Inc(p, 4);
    end;

    function MakeBlob(const name, value: string): string;
    var
      p: Integer;
    begin
      Result := '';
      SetLength(Result, 8 + Length(name) + Length(value));
      p := 0;
      Put32(Result, p, LongWord(Length(name)));
      Put32(Result, p, LongWord(Length(value)));
      if Length(name) > 0 then Move(name[1], Result[p + 1], Length(name));
      Inc(p, Length(name));
      if Length(value) > 0 then Move(value[1], Result[p + 1], Length(value));
    end;
  begin
    Check('symlink target safe relative',
      ValidateSymlinkTarget('sub/link', '../file.txt', err), err);
    Check('symlink target rejects escape',
      not ValidateSymlinkTarget('link', '../../outside', err) and
      (Pos('escapes', err) > 0), err);
    Check('symlink target rejects absolute',
      not ValidateSymlinkTarget('link', '/etc/passwd', err), err);
    Check('symlink target rejects backslash/colon',
      (not ValidateSymlinkTarget('link', 'a\b', err)) and
      (not ValidateSymlinkTarget('link', 'a:b', err)), err);
    Check('metadata policy names',
      (MetadataPolicyName(METADATA_NONE) = 'none') and
      (MetadataPolicyName(METADATA_BASIC) = 'basic') and
      (MetadataPolicyName(METADATA_FULL) = 'full'), 'policy names');
    blob := MakeBlob('user.test', 'value');
    ok := ParseXattrBlob(blob, attrs, err) and (Length(attrs) = 1) and
      (attrs[0].Name = 'user.test') and (attrs[0].Value = 'value');
    Check('xattr blob user.* roundtrip', ok, err);
    Check('xattr blob rejects non-user namespace',
      not ParseXattrBlob(MakeBlob('security.evil', 'x'), attrs, err), err);
    Check('xattr blob rejects truncation',
      not ParseXattrBlob('abc', attrs, err), err);
  end;

  { filt decodes to inp keeping only OsrepReadBackSpan bytes; a budget
    smaller than the input and its match distances asks for a file. }
  function WindowDecodes(const f: TFilterInfo; const filt, inp: string): Boolean;
  var
    inS: TStringStream;
    outS, refS: TFilterStream;
    span, budget: QWord;
    got, want: TSha256Digest;
    err: string;
  begin
    Result := False;
    outS := nil;
    refS := TFilterStream.Create(nil, True);
    inS := TStringStream.Create(filt);
    try
      budget := OsrepWindowBudget;
      OsrepWindowBudget := 4096;
      Result := not OsrepReadBackSpan(inS, QWord(Length(inp)), span);
      OsrepWindowBudget := budget;
      if not (Result and OsrepReadBackSpan(inS, QWord(Length(inp)), span)) then
        Exit(False);
      outS := TFilterStream.CreateWindow(span);
      Result := OsrepInverseStream(f, inS, outS, QWord(Length(inp)), nil, nil,
        err);
      refS.Write(inp[1], Length(inp));
      outS.Digest(got);
      refS.Digest(want);
      Result := Result and DigestsEqual(got, want);
    finally
      inS.Free;
      outS.Free;
      refS.Free;
    end;
  end;

  procedure FilterChecks;
  var
    f: TFilterInfo;
    canon, err, inp, filt, filtN, outp: string;
    cap: QWord;
    okAll: Boolean;
    k: Integer;
  begin
    Check('filter names',
      (FilterName(FILTER_NONE) = 'none') and
      (FilterName(FILTER_OSREP) = 'osrep') and
      (FilterName(FILTER_SREP) = 'srep'), 'filter names');
    Check('osrep version text',
      (OsrepVersionString = 'OSREP 1.3.1'), OsrepVersionString);

    Check('osrep default filter', MakeOsrepFilter('', False, f, err) and
      (f.Kind = FILTER_OSREP) and
      (f.Params = 'minlen=512,align=16,block=8388608,digest=off'),
      f.Params + ' ' + err);
    Check('osrep params override', MakeOsrepFilter(
      'minlen=64,align=1,block=64K,digest=on', True, f, err) and
      (f.Params = 'minlen=64,align=1,block=65536,digest=on'),
      f.Params + ' ' + err);
    Check('osrep params reject range',
      not MakeOsrepFilter('minlen=5', True, f, err), 'minlen=5');
    Check('osrep params reject key',
      not MakeOsrepFilter('bogus=1', True, f, err), 'bogus=1');

    Check('srep default filter', MakeSrepFilter('', False, f, err) and
      (f.Kind = FILTER_SREP) and (f.Params = '-m3'),
      f.Params + ' ' + err);
    Check('srep params canonical', ParseSrepParams(' -m3  -l64 -c64 ',
      canon, err) and (canon = '-m3 -l64 -c64'), canon + ' ' + err);
    Check('srep params reject option', not ParseSrepParams('-delete',
      canon, err), '-delete');
    Check('srep params reject path', not ParseSrepParams('/bin/sh',
      canon, err), '/bin/sh');

    inp := '';
    for k := 1 to 100 do
      inp := inp + 'ABCDEFGH' + '0123456789';
    f.Kind := FILTER_OSREP;
    f.Params := 'minlen=512,align=16,block=8388608,digest=off';
    f.Version := OsrepVersionString;
    err := '';
    okAll := ApplyFilterForward(f, inp, '', filt, err);
    Check('osrep forward', okAll and (Length(filt) > 0), err);
    if okAll then
    begin
      err := '';
      okAll := ApplyFilterInverse(f, filt, '', QWord(Length(inp)), outp, err);
      Check('osrep inverse', okAll, err);
      if okAll then
        Check('osrep roundtrip', outp = inp, 'content differs');
      Check('osrep decode cap', FilterDecodeCap(f, QWord(Length(inp)),
        cap, err) and (cap >= QWord(Length(filt))), err);
    end;
    err := '';
    okAll := ApplyFilterForward(f, '', '', filt, err);
    Check('osrep empty forward', okAll and (Length(filt) > 0), err);
    if okAll then
    begin
      err := '';
      okAll := ApplyFilterInverse(f, filt, '', 0, outp, err);
      Check('osrep empty inverse', okAll and (outp = ''), err);
    end;

    { 3 MiB, several 256 KiB finder pieces: threads must not change bytes }
    SetLength(inp, 3 * 1024 * 1024);
    for k := 1 to Length(inp) do
      inp[k] := AnsiChar(((k mod 700001) * 7 + (k mod 700001) shr 9) and 255);
    for k := 0 to 1 do
    begin
      if k = 0 then
        f.Params := 'minlen=512,align=16,block=8388608,digest=off'
      else if not MakeOsrepFilter('mode=m3,block=64K', True, f, err) then
        f.Params := '';
      err := '';
      okAll := ApplyFilterForwardEx(f, inp, '', 1, nil, nil, filt, err) and
        ApplyFilterForwardEx(f, inp, '', 4, nil, nil, filtN, err) and
        (filt = filtN) and (Length(filt) < Length(inp)) and
        ApplyFilterInverse(f, filt, '', QWord(Length(inp)), outp, err) and
        (outp = inp);
      if k = 0 then
        Check('osrep m6 threads 1 = 4', okAll, err)
      else
        Check('osrep v6 threads 1 = 4', okAll, err);
      { without a file, sources are read back from a window of the output }
      if okAll then
        if k = 0 then
          Check('osrep m6 window', WindowDecodes(f, filt, inp), 'window')
        else
          Check('osrep v6 window', WindowDecodes(f, filt, inp), 'window');
      { the same stream marked as a later format: the error says so }
      if okAll then
      begin
        filt[4] := '9';
        err := '';
        okAll := not ApplyFilterInverse(f, filt, '', QWord(Length(inp)),
          outp, err) and (Pos('newer OSREP', err) > 0);
        if k = 0 then
          Check('osrep m6 newer stream', okAll, err)
        else
          Check('osrep v6 newer stream', okAll, err);
      end;
    end;
  end;

  procedure ProgressChecks;
  const
    CJK = #$E6#$97#$A5#$E6#$9C#$AC;   { two wide characters }
  var
    cols: Integer;
    s: string;
  begin
    s := ProgressClipName('data.bin', 20, True, cols);
    Check('progress short name kept', (s = 'data.bin') and (cols = 8), s);
    s := ProgressClipName('a-very-long-file-name.tar', 12, True, cols);
    Check('progress long name clipped', (s = 'a-ver..e.tar') and (cols = 12), s);
    s := ProgressClipName(CJK + CJK + CJK, 8, True, cols);
    Check('progress wide characters counted twice',
      (cols <= 8) and (Pos('..', s) > 0), s);
    s := ProgressClipName('a'#10'b'#27#$FF, 20, True, cols);
    Check('progress name control and invalid bytes', (s = 'a?b??') and (cols = 5), s);
    s := ProgressLine('', 'Compressing', 'data.bin', 80, 42, '1.2 MiB/s', '0:07 left');
    Check('progress line', s = 'Compressing data.bin [#########-------------]' +
      '  42%    1.2 MiB/s  0:07 left', s);
    s := ProgressLine('[12/34] ', 'Benchmarking', StringOfChar('n', 200), 500, 100,
      '1023.9 KiB/s', '99:59:59 left');
    Check('progress line fits 78 columns', Length(s) <= 78, s);
    s := ProgressLine('', 'Verifying', 'data.bin', 30, 7, '1.2 MiB/s', '0:07 left');
    Check('progress narrow terminal', (Length(s) <= 29) and (Pos('7%', s) > 0), s);
    Check('progress no early estimate', (ProgressEstimate(1500000, 0.5) = '') and
      (ProgressEstimate(5000000, 0.001) = ''), 'early');
    Check('progress estimate', ProgressEstimate(10000000, 0.2) = '0:41 left',
      ProgressEstimate(10000000, 0.2));
  end;

begin
  passed := 0;
  failed := 0;

  Check('size 0', SizeIs('0', 0), '0');
  Check('size 1K', SizeIs('1K', 1024), '1K');
  Check('size 64m', SizeIs('64m', 64 * 1024 * 1024), '64m');
  Check('size 256M', SizeIs('256M', 256 * 1024 * 1024), '256M');
  Check('size 1G', SizeIs('1G', QWord(1024) * 1024 * 1024), '1G');
  Check('size rejects empty', SizeRejected(''), 'empty');
  Check('size rejects suffix only', SizeRejected('M'), 'M');
  Check('size rejects decimal', SizeRejected('1.5M'), '1.5M');
  Check('size rejects negative', SizeRejected('-1'), '-1');
  Check('size rejects unknown suffix', SizeRejected('1X'), '1X');
  Check('size rejects spaces', SizeRejected(' 1M') and SizeRejected('1M '), 'spaces');
  Check('size rejects overflow', SizeRejected('18446744073709551615G'), 'overflow');

  Check('sha256 empty', Sha256Hex(Sha256OfString('')) =
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', 'empty');
  Check('sha256 abc', Sha256Hex(Sha256OfString('abc')) =
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad', 'abc');
  Check('sha256 56-byte padding edge',
    Sha256Hex(Sha256OfString('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq')) =
    '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1', '56-byte');
  Check('sha256 vectors, lengths 0..200, chunked updates', Sha256SelfTest,
    'known answers');

  Check('container path accepts nested/space/unicode',
    ValidateContainerPath('nested/deep/café-ü 日本.txt', errTmp), 'safe path');
  Check('container path rejects dotdot',
    (not ValidateContainerPath('../escape', errTmp)), '../');
  Check('container path rejects absolute',
    (not ValidateContainerPath('/abs/path', errTmp)), '/abs');
  Check('container path rejects backslash',
    (not ValidateContainerPath('a\b', errTmp)), 'backslash');
  Check('container path rejects colon',
    (not ValidateContainerPath('a:b', errTmp)), 'colon');
  Check('container path rejects empty component',
    (not ValidateContainerPath('a//b', errTmp)), 'a//b');

  Check('glob pattern validates', ValidateGlobPattern('*.txt', errTmp), errTmp);
  Check('glob pattern rejects empty', not ValidateGlobPattern('', errTmp), '');
  Check('glob pattern rejects NUL', not ValidateGlobPattern('a'#0'b', errTmp), 'aNULb');
  Check('glob star matches basename', GlobMatch('*.txt', 'keep.txt'), 'keep.txt');
  Check('glob star crosses slash', GlobMatch('*.txt', 'sub/deep/a.txt'), 'sub/deep/a.txt');
  Check('glob pattern matches full path', GlobMatch('sub/*.tmp', 'sub/deep/a.tmp'), 'sub/deep/a.tmp');
  Check('glob is case-sensitive', not GlobMatch('*.txt', 'KEEP.TXT'), 'KEEP.TXT');
  Check('glob ? matches one char', GlobMatch('?.txt', 'a.txt') and
    not GlobMatch('?.txt', 'ab.txt'), '?.txt');
  Check('glob ? matches one UTF-8 char', GlobMatch('a?c', 'a' + #$C3 + #$A9 + 'c'), 'aec');
  Check('glob literal chars only', GlobMatch('[a].b', '[a].b') and
    not GlobMatch('[a].b', 'a.b'), '[a].b');
  Check('glob star matches empty sequence', GlobMatch('a*b', 'ab') and
    GlobMatch('*', '') and GlobMatch('', ''), 'empty');

  InitOptions(optTmp);
  Check('option defaults no entry filters',
    (optTmp.IncludeCount = 0) and (optTmp.ExcludeCount = 0), 'counts');
  AddInclude(optTmp, '*.txt');
  AddInclude(optTmp, 'docs/*');
  AddExclude(optTmp, '*.log');
  Check('option include/exclude append',
    (optTmp.IncludeCount = 2) and (optTmp.Includes[0] = '*.txt') and
    (optTmp.Includes[1] = 'docs/*') and (optTmp.ExcludeCount = 1) and
    (optTmp.Excludes[0] = '*.log'), 'entry lists');

  Check('name a plain', AOutputName('file') = 'file.lly', AOutputName('file'));
  Check('name a path', AOutputName('dir/file.bin') = 'file.bin.lly', AOutputName('dir/file.bin'));
  Check('name x strip lly', XOutputName('file.lly') = 'file', XOutputName('file.lly'));
  Check('name x strip loly', XOutputName('file.loly') = 'file', XOutputName('file.loly'));
  Check('name x strip lolz', XOutputName('file.lolz') = 'file', XOutputName('file.lolz'));
  Check('name x upper', XOutputName('dir/file.LOLY') = 'file', XOutputName('dir/file.LOLY'));
  Check('name x other', XOutputName('file.bin') = 'file.bin.out', XOutputName('file.bin'));
  Check('name x dot', XOutputName('.lly') = '.lly.out', XOutputName('.lly'));
  Check('name x double', XOutputName('a.lly.lly') = 'a.lly', XOutputName('a.lly.lly'));
  Check('name a stdin', AOutputName('-') = 'stdin.lly', AOutputName('-'));
  Check('name x stdin', XOutputName('-') = 'stdin.out', XOutputName('-'));
  Check('name container stdin', ContainerOutputName('-') = 'stdin.llyc', ContainerOutputName('-'));

  Check('json quote/backslash', JsonEscape('a"b\c') = 'a\"b\\c', JsonEscape('a"b\c'));
  Check('json newline', JsonEscape('a'#10'b') = 'a\nb', JsonEscape('a'#10'b'));
  Check('json control', JsonEscape(#1) = '\u0001', JsonEscape(#1));

  Check('temp name ok', ParseLolyTempName('.loly-tmp-123-0', tmpPid, tmpSeq) and
    (tmpPid = 123) and (tmpSeq = 0), '.loly-tmp-123-0');
  Check('temp name reject missing seq', not ParseLolyTempName('.loly-tmp-123', tmpPid, tmpSeq), '');
  Check('temp name reject alpha', not ParseLolyTempName('.loly-tmp-a-1', tmpPid, tmpSeq), '');
  Check('temp name reject extra dash', not ParseLolyTempName('.loly-tmp-1-2-3', tmpPid, tmpSeq), '');
  Check('temp name reject other prefix', not ParseLolyTempName('loly-tmp-1-2', tmpPid, tmpSeq), '');
  Check('temp name reject suffix', not ParseLolyTempName('.loly-tmp-1-2.bak', tmpPid, tmpSeq), '');

  AtomicChecks;
  FilterChecks;
  MetadataChecks;
  ProgressChecks;

  caps := loly_codec_capabilities;
  p := loly_codec_version;
  if p = nil then cv := 'unknown' else cv := string(AnsiString(p));
  if not opts.Quiet then
  begin
    WriteLn('codec core: ', cv);
    if caps = 0 then
      WriteLn('codec checks: skipped (no codec capabilities in this build)')
    else
      WriteLn('codec capabilities: ', caps);
    WriteLn('selftest: ', passed, ' checks passed, ', failed, ' failed');
    Flush(Output);
  end;
  if failed > 0 then
    Result := EXIT_FILE_ERROR
  else
    Result := EXIT_OK;
end;

{ ------------------------------------------------------------------------- }{ Entry point                                                                }
{ ------------------------------------------------------------------------- }
function RunCommand(const opts: TOptions): Integer;
begin
  {$ifdef LOLY_DECODER_ONLY}
  if opts.Command in [cmdAdd, cmdBench] then
  begin
    ErrorLine('command "' + CommandName(opts.Command) +
      '" requires the encoder, which is not included in this decoder-only build');
    Result := EXIT_FILE_ERROR;
    Exit;
  end;
  {$endif}
  if opts.Command = cmdSelftest then
  begin
    Result := RunSelftest(opts);
    Exit;
  end;
  Result := RunFiles(opts);
end;

end.
