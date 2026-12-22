{ sha256_kat SEED FILE... -- print "<digest>  <file>" like sha256sum, feeding
  the loly_sha256 unit in random-sized pieces.  SEED 0 feeds each file whole.
  "sha256_kat --impl" names the compression path in use. }
program sha256_kat;

{$mode objfpc}{$H+}
{$linklib c}   { the C object uses libc (stack protector) }

uses
  SysUtils, Classes, ctypes, loly_sha256;

function lolz_sha256_accelerated: cint; cdecl; external;

var
  i: Integer;
  seed, off, step, total: Int64;
  f: TFileStream;
  data: array of Byte;
  c: TSha256Ctx;
  d: TSha256Digest;
begin
  if ParamStr(1) = '--impl' then
  begin
    if lolz_sha256_accelerated <> 0 then
      WriteLn('sha-ni')
    else
      WriteLn('portable');
    Halt(0);
  end;
  seed := StrToInt64(ParamStr(1));
  RandSeed := LongInt(seed);
  for i := 2 to ParamCount do
  begin
    f := TFileStream.Create(ParamStr(i), fmOpenRead or fmShareDenyNone);
    try
      total := f.Size;
      SetLength(data, total + 1);
      if total > 0 then f.ReadBuffer(data[0], total);
    finally
      f.Free;
    end;
    Sha256Init(c);
    off := 0;
    while off < total do
    begin
      if seed = 0 then
        step := total
      else
        case Random(4) of
          0: step := Random(8);          { includes empty updates }
          1: step := 60 + Random(10);    { around the block size }
          2: step := Random(200);
        else
          step := Random(70000);
        end;
      if step > total - off then step := total - off;
      Sha256Update(c, @data[off], QWord(step));
      Inc(off, step);
    end;
    Sha256Final(c, d);
    WriteLn(Sha256Hex(d), '  ', ParamStr(i));
  end;
end.
