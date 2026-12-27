{
  examples/loly_pascal_demo.pas -- minimal FreePascal public API example.

  Uses the documented Pascal facade unit loly_capi (mirror of the C ABI in
  src/c/loly_dec.h) to encode a memory buffer, inspect the stream, decode it
  back with byte comparison, and check the test-only mode.  CLI units
  (loly_commands, loly_cli, loly_sys, ...) are internal and not used here.

  Build (links the C codec objects from the release build; cthreads selects
  the Linux dynamic linker and libc/pthread support):
    fpc -Mobjfpc -Sh -Fu src/fpc -FU /tmp/loly-pas-units \
        $(for o in build/lib-linux-x64/obj/*.o build/lib-linux-x64/obj/dec/*.o; do printf -- " -k%s" "$o"; done) \
        examples/loly_pascal_demo.pas -o /tmp/loly_pascal_demo
  Run: /tmp/loly_pascal_demo
}
program loly_pascal_demo;

{$mode objfpc}{$H+}

uses
  {$ifdef UNIX} cthreads, {$endif}
  SysUtils, ctypes, loly_capi;

type
  TMemBuf = record
    Data: array of Byte;
    Len: SizeInt;
  end;
  PMemBuf = ^TMemBuf;

function MemWrite(user_data: Pointer; data: PByte; len: csize_t): cint; cdecl;
var
  b: PMemBuf;
  oldLen: SizeInt;
begin
  Result := cint(LOLY_OK);
  if len = 0 then Exit;
  b := PMemBuf(user_data);
  if csize_t(High(SizeInt) - b^.Len) < len then
  begin
    Result := cint(LOLY_ERR_FILE);
    Exit;
  end;
  oldLen := b^.Len;
  SetLength(b^.Data, oldLen + SizeInt(len));
  Move(data^, b^.Data[oldLen], SizeInt(len));
  b^.Len := oldLen + SizeInt(len);
end;

function ErrText(const e: TlolyError): string;
begin
  Result := ErrorMessageOf(e);
  if Result = '' then
    Result := '(no message)';
end;

procedure InitInputBuf(var inp: TlolyInput; const data; len: SizeInt);
begin
  InitInput(inp);
  inp.kind := LOLY_IN_BUFFER;
  if len > 0 then
    inp.data := PByte(@data)
  else
    inp.data := nil;
  inp.size := csize_t(len);
  inp.offset := 0;
end;

procedure InitSinkBuf(var sink: TlolySink; var buf: TMemBuf);
begin
  InitSink(sink);
  buf.Data := nil;
  buf.Len := 0;
  sink.write := @MemWrite;
  sink.user_data := @buf;
end;

var
  plain: array of Byte;
  line: string;
  i: SizeInt;
  encBuf, decBuf: TMemBuf;
  inp: TlolyInput;
  sink: TlolySink;
  encOpts: TlolyEncOptions;
  decOpts: TlolyDecOptions;
  stats: TlolyCodecStats;
  info: TlolyStreamInfo;
  err: TlolyError;
  st: cint;
  ok: Boolean;
  plainLen: SizeInt;
begin
  plainLen := 4096;
  SetLength(plain, plainLen);
  line := 'loly Pascal API demo line'#10;
  for i := 0 to plainLen - 1 do
    plain[i] := Ord(line[(i mod Length(line)) + 1]);

  ok := True;
  st := loly_codec_capabilities;
  if (st and LOLY_CAP_ENCODE) = 0 then
  begin
    WriteLn('FAIL: encoder not available in this build');
    Halt(1);
  end;

  { Encode: memory buffer -> memory sink. }
  InitInputBuf(inp, plain[0], plainLen);
  InitSinkBuf(sink, encBuf);
  InitEncOptions(encOpts);
  encOpts.level := 1;
  encOpts.threads := 1;
  encOpts.ldmf := 0;
  encOpts.detect := 0;
  InitStats(stats);
  InitError(err);
  st := loly_encode(@inp, @sink, @encOpts, @stats, @err);
  if st <> LOLY_OK then
  begin
    WriteLn('FAIL: loly_encode: ', ErrText(err));
    ok := False;
  end
  else if (encBuf.Len = 0) or (stats.output_bytes <> QWord(encBuf.Len)) then
  begin
    WriteLn('FAIL: loly_encode size mismatch');
    ok := False;
  end;

  { Inspect the encoded stream header. }
  if ok then
  begin
    InitInputBuf(inp, encBuf.Data[0], encBuf.Len);
    InitStreamInfo(info);
    InitError(err);
    st := loly_inspect(@inp, @info, @err);
    if (st <> LOLY_OK) or (info.format_version <> 22) or
       (info.stored_bytes <> QWord(encBuf.Len)) then
    begin
      WriteLn('FAIL: loly_inspect: ', ErrText(err));
      ok := False;
    end;
  end;

  { Decode back and compare bytes. }
  if ok then
  begin
    InitInputBuf(inp, encBuf.Data[0], encBuf.Len);
    InitSinkBuf(sink, decBuf);
    InitDecOptions(decOpts);
    decOpts.threads := 1;
    decOpts.max_output := QWord(plainLen) + 1;
    InitStats(stats);
    InitError(err);
    st := loly_decode(@inp, @sink, @decOpts, @stats, @err);
    if st <> LOLY_OK then
    begin
      WriteLn('FAIL: loly_decode: ', ErrText(err));
      ok := False;
    end
    else if (decBuf.Len <> plainLen) or
            (not CompareMem(@decBuf.Data[0], @plain[0], plainLen)) or
            (stats.output_bytes <> QWord(plainLen)) then
    begin
      WriteLn('FAIL: loly_decode roundtrip mismatch');
      ok := False;
    end;
  end;

  { Test-only decode: validates without a sink. }
  if ok then
  begin
    InitInputBuf(inp, encBuf.Data[0], encBuf.Len);
    InitDecOptions(decOpts);
    decOpts.flags := LOLY_DEC_F_TEST_ONLY;
    InitStats(stats);
    InitError(err);
    st := loly_decode(@inp, nil, @decOpts, @stats, @err);
    if (st <> LOLY_OK) or (stats.output_bytes <> QWord(plainLen)) then
    begin
      WriteLn('FAIL: loly_decode TEST_ONLY: ', ErrText(err));
      ok := False;
    end;
  end;

  if ok then
    WriteLn('PASS: loly Pascal API demo: ', plainLen, ' B -> ',
      encBuf.Len, ' B -> ', decBuf.Len, ' B')
  else
    Halt(1);
end.
