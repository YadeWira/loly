{
  loly_sha256 -- self-contained SHA-256 (FIPS 180-4).

  Used by the loly container format for per-entry and manifest integrity.
  No external libraries; streaming API so large files/streams hash in chunks.
  Buffering and padding live here; the compression function is in
  src/c/lolz_sha256.c, linked into the program like the rest of the C core
  (built without the Pascal range/overflow checks, which made it very slow).
}
unit loly_sha256;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, ctypes;

type
  TSha256Digest = array[0..31] of Byte;

  TSha256Ctx = record
    State: array[0..7] of LongWord;
    Buffer: array[0..63] of Byte;
    BufLen: LongWord;
    TotalLen: QWord;   { bytes fed so far }
  end;

procedure Sha256Init(var c: TSha256Ctx);
procedure Sha256Update(var c: TSha256Ctx; data: PByte; len: QWord);
procedure Sha256UpdateStr(var c: TSha256Ctx; const s: string);
procedure Sha256Final(var c: TSha256Ctx; out digest: TSha256Digest);
function Sha256OfData(data: PByte; len: QWord): TSha256Digest;
function Sha256OfString(const s: string): TSha256Digest;
function Sha256Hex(const digest: TSha256Digest): string;
function DigestsEqual(const a, b: TSha256Digest): Boolean;
{ Known-answer checks: FIPS 180 examples, every length 0..200, and the same
  data fed in pieces. }
function Sha256SelfTest: Boolean;

implementation

procedure lolz_sha256_blocks(state: PLongWord; data: PByte; nblocks: cuint64);
  cdecl; external;

procedure Sha256Init(var c: TSha256Ctx);
begin
  c.State[0] := $6a09e667;
  c.State[1] := $bb67ae85;
  c.State[2] := $3c6ef372;
  c.State[3] := $a54ff53a;
  c.State[4] := $510e527f;
  c.State[5] := $9b05688c;
  c.State[6] := $1f83d9ab;
  c.State[7] := $5be0cd19;
  c.BufLen := 0;
  c.TotalLen := 0;
  FillChar(c.Buffer, SizeOf(c.Buffer), 0);
end;

procedure Sha256Update(var c: TSha256Ctx; data: PByte; len: QWord);
var
  p: PByte;
  take: QWord;
begin
  if (len = 0) or (data = nil) then Exit;
  p := data;
  Inc(c.TotalLen, len);
  if c.BufLen > 0 then
  begin
    take := 64 - QWord(c.BufLen);
    if take > len then take := len;
    Move(p^, c.Buffer[c.BufLen], SizeInt(take));
    Inc(c.BufLen, LongWord(take));
    Inc(p, SizeInt(take));
    Dec(len, take);
    if c.BufLen = 64 then
    begin
      lolz_sha256_blocks(@c.State[0], @c.Buffer[0], 1);
      c.BufLen := 0;
    end;
  end;
  if len >= 64 then
  begin
    take := len and not QWord(63);
    lolz_sha256_blocks(@c.State[0], p, len shr 6);
    Inc(p, SizeInt(take));
    Dec(len, take);
  end;
  if len > 0 then
  begin
    Move(p^, c.Buffer[0], SizeInt(len));
    c.BufLen := LongWord(len);
  end;
end;

procedure Sha256UpdateStr(var c: TSha256Ctx; const s: string);
var
  p: PByte;
begin
  if Length(s) = 0 then Exit;
  p := PByte(PAnsiChar(s));
  Sha256Update(c, p, QWord(Length(s)));
end;

procedure Sha256Final(var c: TSha256Ctx; out digest: TSha256Digest);
var
  bitLen: QWord;
  i: Integer;
  p: PByte;
begin
  bitLen := QWord(c.TotalLen shl 3);
  c.Buffer[c.BufLen] := $80;
  Inc(c.BufLen);
  if c.BufLen > 56 then
  begin
    if c.BufLen < 64 then
      FillChar(c.Buffer[c.BufLen], 64 - c.BufLen, 0);
    lolz_sha256_blocks(@c.State[0], @c.Buffer[0], 1);
    c.BufLen := 0;
  end;
  FillChar(c.Buffer[c.BufLen], 56 - c.BufLen, 0);
  c.Buffer[56] := Byte((bitLen shr 56) and $FF);
  c.Buffer[57] := Byte((bitLen shr 48) and $FF);
  c.Buffer[58] := Byte((bitLen shr 40) and $FF);
  c.Buffer[59] := Byte((bitLen shr 32) and $FF);
  c.Buffer[60] := Byte((bitLen shr 24) and $FF);
  c.Buffer[61] := Byte((bitLen shr 16) and $FF);
  c.Buffer[62] := Byte((bitLen shr 8) and $FF);
  c.Buffer[63] := Byte(bitLen and $FF);
  lolz_sha256_blocks(@c.State[0], @c.Buffer[0], 1);
  p := @digest[0];
  for i := 0 to 7 do
  begin
    p[0] := Byte((c.State[i] shr 24) and $FF);
    p[1] := Byte((c.State[i] shr 16) and $FF);
    p[2] := Byte((c.State[i] shr 8) and $FF);
    p[3] := Byte(c.State[i] and $FF);
    Inc(p, 4);
  end;
end;

function Sha256OfData(data: PByte; len: QWord): TSha256Digest;
var
  c: TSha256Ctx;
begin
  Sha256Init(c);
  Sha256Update(c, data, len);
  Sha256Final(c, Result);
end;

function Sha256OfString(const s: string): TSha256Digest;
var
  c: TSha256Ctx;
begin
  Sha256Init(c);
  Sha256UpdateStr(c, s);
  Sha256Final(c, Result);
end;

function Sha256Hex(const digest: TSha256Digest): string;
const
  HexDigits: array[0..15] of Char = '0123456789abcdef';
var
  i: Integer;
begin
  Result := '';
  SetLength(Result, 64);
  for i := 0 to 31 do
  begin
    Result[i * 2 + 1] := HexDigits[digest[i] shr 4];
    Result[i * 2 + 2] := HexDigits[digest[i] and $0F];
  end;
end;

function DigestsEqual(const a, b: TSha256Digest): Boolean;
var
  i: Integer;
  diff: Byte;
begin
  diff := 0;
  for i := 0 to 31 do
    diff := diff or (a[i] xor b[i]);
  Result := diff = 0;
end;

function Sha256SelfTest: Boolean;
var
  data: array[0..199] of Byte;
  c, acc: TSha256Ctx;
  d, one: TSha256Digest;
  i, n, off, step: Integer;
  million: string;
begin
  Result := (Sha256Hex(Sha256OfString('')) =
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')
    and (Sha256Hex(Sha256OfString('abc')) =
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
    and (Sha256Hex(Sha256OfString(
      'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq')) =
      '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1')
    and (Sha256Hex(Sha256OfString(
      'abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmn' +
      'hijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu')) =
      'cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1');

  million := StringOfChar('a', 1000000);
  Result := Result and (Sha256Hex(Sha256OfString(million)) =
    'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0');

  { SHA-256 of the concatenated digests of every prefix length 0..200
    (expected value computed with an independent implementation). }
  for i := 0 to High(data) do
    data[i] := Byte((i * 131 + 7) and $FF);
  Sha256Init(acc);
  for n := 0 to 200 do
  begin
    d := Sha256OfData(@data[0], QWord(n));
    Sha256Update(acc, @d[0], SizeOf(d));
    { same prefix in uneven pieces, hitting every buffer offset }
    Sha256Init(c);
    off := 0;
    step := 1 + (n mod 67);
    while off < n do
    begin
      if step > n - off then step := n - off;
      Sha256Update(c, @data[off], QWord(step));
      Inc(off, step);
      step := 1 + ((step * 7 + 3) mod 131);
    end;
    Sha256Final(c, one);
    Result := Result and DigestsEqual(d, one);
  end;
  Sha256Final(acc, d);
  Result := Result and (Sha256Hex(d) =
    'f9be27f65ce096e9153691cee0f5949b0e477b1afb72e8fa01644e3860e834c5');
end;

end.
