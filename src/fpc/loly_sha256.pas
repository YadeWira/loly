{
  loly_sha256 -- self-contained SHA-256 (FIPS 180-4) in FreePascal.

  Used by the loly container format for per-entry and manifest integrity.
  No external libraries; streaming API so large files/streams hash in chunks.
  Arithmetic avoids overflowing native integer checks (all 32-bit adds are
  done in QWord and masked), so builds with range/overflow checks stay safe.
}
unit loly_sha256;

{$mode objfpc}{$H+}

interface

uses
  SysUtils;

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

implementation

const
  K: array[0..63] of LongWord = (
    $428a2f98, $71374491, $b5c0fbcf, $e9b5dba5,
    $3956c25b, $59f111f1, $923f82a4, $ab1c5ed5,
    $d807aa98, $12835b01, $243185be, $550c7dc3,
    $72be5d74, $80deb1fe, $9bdc06a7, $c19bf174,
    $e49b69c1, $efbe4786, $0fc19dc6, $240ca1cc,
    $2de92c6f, $4a7484aa, $5cb0a9dc, $76f988da,
    $983e5152, $a831c66d, $b00327c8, $bf597fc7,
    $c6e00bf3, $d5a79147, $06ca6351, $14292967,
    $27b70a85, $2e1b2138, $4d2c6dfc, $53380d13,
    $650a7354, $766a0abb, $81c2c92e, $92722c85,
    $a2bfe8a1, $a81a664b, $c24b8b70, $c76c51a3,
    $d192e819, $d6990624, $f40e3585, $106aa070,
    $19a4c116, $1e376c08, $2748774c, $34b0bcb5,
    $391c0cb3, $4ed8aa4a, $5b9cca4f, $682e6ff3,
    $748f82ee, $78a5636f, $84c87814, $8cc70208,
    $90befffa, $a4506ceb, $bef9a3f7, $c67178f2
  );

function Add32(a, b: LongWord): LongWord; inline;
begin
  Result := LongWord((QWord(a) + QWord(b)) and $FFFFFFFF);
end;

function RotR(x: LongWord; n: Integer): LongWord; inline;
begin
  Result := LongWord(((QWord(x) shr n) or
             ((QWord(x) shl (32 - n)) and $FFFFFFFF)) and $FFFFFFFF);
end;

function Shr32(x: LongWord; n: Integer): LongWord; inline;
begin
  Result := LongWord(QWord(x) shr n);
end;

function Ch(x, y, z: LongWord): LongWord; inline;
begin
  Result := (x and y) xor ((not x) and z);
end;

function Maj(x, y, z: LongWord): LongWord; inline;
begin
  Result := (x and y) xor (x and z) xor (y and z);
end;

function BigSigma0(x: LongWord): LongWord; inline;
begin
  Result := RotR(x, 2) xor RotR(x, 13) xor RotR(x, 22);
end;

function BigSigma1(x: LongWord): LongWord; inline;
begin
  Result := RotR(x, 6) xor RotR(x, 11) xor RotR(x, 25);
end;

function SmallSigma0(x: LongWord): LongWord; inline;
begin
  Result := RotR(x, 7) xor RotR(x, 18) xor Shr32(x, 3);
end;

function SmallSigma1(x: LongWord): LongWord; inline;
begin
  Result := RotR(x, 17) xor RotR(x, 19) xor Shr32(x, 10);
end;

procedure Transform(var c: TSha256Ctx; block: PByte);
var
  w: array[0..63] of LongWord;
  a, b, cc, d, e, f, g, h, t1, t2: LongWord;
  i: Integer;
  p: PByte;
begin
  p := block;
  for i := 0 to 15 do
  begin
    w[i] := LongWord((QWord(p[0]) shl 24) or (QWord(p[1]) shl 16) or
                     (QWord(p[2]) shl 8) or QWord(p[3]));
    Inc(p, 4);
  end;
  for i := 16 to 63 do
    w[i] := Add32(Add32(SmallSigma1(w[i - 2]), w[i - 7]),
                  Add32(SmallSigma0(w[i - 15]), w[i - 16]));

  a := c.State[0];
  b := c.State[1];
  cc := c.State[2];
  d := c.State[3];
  e := c.State[4];
  f := c.State[5];
  g := c.State[6];
  h := c.State[7];

  for i := 0 to 63 do
  begin
    t1 := Add32(Add32(Add32(h, BigSigma1(e)), Ch(e, f, g)),
                Add32(K[i], w[i]));
    t2 := Add32(BigSigma0(a), Maj(a, b, cc));
    h := g;
    g := f;
    f := e;
    e := Add32(d, t1);
    d := cc;
    cc := b;
    b := a;
    a := Add32(t1, t2);
  end;

  c.State[0] := Add32(c.State[0], a);
  c.State[1] := Add32(c.State[1], b);
  c.State[2] := Add32(c.State[2], cc);
  c.State[3] := Add32(c.State[3], d);
  c.State[4] := Add32(c.State[4], e);
  c.State[5] := Add32(c.State[5], f);
  c.State[6] := Add32(c.State[6], g);
  c.State[7] := Add32(c.State[7], h);
end;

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
      Transform(c, @c.Buffer[0]);
      c.BufLen := 0;
    end;
  end;
  while len >= 64 do
  begin
    Transform(c, p);
    Inc(p, 64);
    Dec(len, 64);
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
    Transform(c, @c.Buffer[0]);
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
  Transform(c, @c.Buffer[0]);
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

end.
