{
  loly_util -- pure helpers: messages, size parsing/formatting, JSON, names.
  Part of loly, the open-source reconstruction of lolz v22c4b.
}
unit loly_util;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, loly_defs;

{ Minimal JSON object builder for one-line objects. }
type
  TJsonObj = record
    Body: string;
    Count: Integer;
  end;

procedure JsonInit(var o: TJsonObj);
procedure JsonAddRaw(var o: TJsonObj; const key, rawValue: string);
procedure JsonAddStr(var o: TJsonObj; const key, value: string);
procedure JsonAddBool(var o: TJsonObj; const key: string; value: Boolean);
procedure JsonAddQWord(var o: TJsonObj; const key: string; value: QWord);
procedure JsonAddInt(var o: TJsonObj; const key: string; value: Int64);
function JsonLine(const o: TJsonObj): string;

{ Output to stderr with the family prefixes; callers pass the file name in
  `msg` (or use ErrorFile) so every error names the file it is about. }
var
  { Set by the progress bar: erases its line before a message is printed. }
  BeforeMessage: procedure = nil;

procedure ErrorLine(const msg: string);
procedure ErrorFile(const filename, msg: string);
procedure WarnLine(const msg: string);
procedure WarnFile(const filename, msg: string);

{ Strict size parser: decimal digits with an optional binary suffix K, M or G
  (case-insensitive, 1024-based).  Rejects empty strings, signs, spaces,
  extra suffixes and overflow. "0" is accepted and yields 0. }
function ParseSize(const s: string; out v: QWord): Boolean;

{ Human-readable byte count using binary units (integer hundredths, no locale
  decimal separator issues). }
function FormatSize(v: QWord): string;

{ Microseconds as milliseconds with three decimals, e.g. "12.345" (valid as a
  JSON number too). }
function FormatMs(us: QWord): string;
function FormatMsFixed(us: QWord): string;
{ "3.2s", "1m42s", "2h03m05s". }
function FormatDuration(us: QWord): string;

{ JSON string escaping (UTF-8 bytes pass through; control chars -> \u00XX). }
function JsonEscape(const s: string): string;
function BoolJson(b: Boolean): string;

{ Default names for a/x: a NAME -> NAME.lly; a DIR -> DIR.llyc;
  x strips a case-insensitive .llyc (container root -> NAME) or .lly, .loly,
  .lolz -> NAME, anything else -> NAME.out.  The stdin name "-" maps to
  stdin.lly / stdin.out / stdin.llyc when an -o directory or --output-dir asks
  for a base name. }
function XOutputName(const filename: string): string;
function AOutputName(const filename: string): string;
function ContainerOutputName(const input: string): string;
function TrimTrailingSeparators(const s: string): string;

{ Path helpers.  The separators are '/' and, on Windows, '\': on Unix a
  backslash is an ordinary byte of a name. }
const
  PathSeparators = [{$ifdef WINDOWS}'\', {$endif}'/'];

function EndsWithSeparator(const s: string): Boolean;
function JoinPath(const dir, name: string): string;
function BaseNameOf(const path: string): string;

implementation

procedure ErrorLine(const msg: string);
begin
  if Assigned(BeforeMessage) then BeforeMessage();
  WriteLn(StdErr, 'ERROR: ', msg);
  Flush(StdErr);
end;

procedure ErrorFile(const filename, msg: string);
begin
  if filename <> '' then
    ErrorLine(filename + ': ' + msg)
  else
    ErrorLine(msg);
end;

procedure WarnLine(const msg: string);
begin
  if Assigned(BeforeMessage) then BeforeMessage();
  WriteLn(StdErr, 'WARNING: ', msg);
  Flush(StdErr);
end;

procedure WarnFile(const filename, msg: string);
begin
  if filename <> '' then
    WarnLine(filename + ': ' + msg)
  else
    WarnLine(msg);
end;

function ParseSize(const s: string; out v: QWord): Boolean;
var
  i: Integer;
  numPart: string;
  mult: QWord;
  n: QWord;
  c: Char;
begin
  Result := False;
  v := 0;
  if s = '' then Exit;
  numPart := s;
  mult := 1;
  c := UpCase(s[Length(s)]);
  if c in ['K', 'M', 'G'] then
  begin
    case c of
      'K': mult := QWord(1) shl 10;
      'M': mult := QWord(1) shl 20;
      'G': mult := QWord(1) shl 30;
    end;
    numPart := Copy(s, 1, Length(s) - 1);
  end;
  if numPart = '' then Exit;
  for i := 1 to Length(numPart) do
    if not (numPart[i] in ['0'..'9']) then Exit;
  if not TryStrToQWord(numPart, n) then Exit;
  if (n > 0) and (n > High(QWord) div mult) then Exit;
  v := n * mult;
  Result := True;
end;

function FormatSize(v: QWord): string;
const
  UnitNames: array[0..4] of string = ('B', 'KiB', 'MiB', 'GiB', 'TiB');
var
  u: Integer;
  unitBytes: QWord;
  whole, frac: QWord;
begin
  if v < 1024 then
  begin
    Result := IntToStr(v) + ' B';
    Exit;
  end;
  unitBytes := 1024;
  u := 1;
  while (u < 4) and (v div unitBytes >= 1024) do
  begin
    Inc(u);
    unitBytes := unitBytes * 1024;
  end;
  whole := v div unitBytes;
  frac := ((v mod unitBytes) * 100 + (unitBytes div 2)) div unitBytes;
  if frac >= 100 then
  begin
    Inc(whole);
    frac := 0;
  end;
  Result := IntToStr(whole) + '.' + Copy('00' + IntToStr(frac), Length('00' + IntToStr(frac)) - 1, 2) + ' ' + UnitNames[u];
end;

function FormatDuration(us: QWord): string;
var
  secs, tenths: QWord;

  function Two(v: QWord): string;
  begin
    Result := IntToStr(v);
    if v < 10 then Result := '0' + Result;
  end;

begin
  secs := us div 1000000;
  if secs < 60 then
  begin
    tenths := us div 100000;
    Result := IntToStr(tenths div 10) + '.' + IntToStr(tenths mod 10) + 's';
  end
  else if secs < 3600 then
    Result := IntToStr(secs div 60) + 'm' + Two(secs mod 60) + 's'
  else
    Result := IntToStr(secs div 3600) + 'h' + Two((secs mod 3600) div 60) +
      'm' + Two(secs mod 60) + 's';
end;

function FormatMs(us: QWord): string;
var
  whole, frac: QWord;
  fs: string;
begin
  whole := us div 1000;
  frac := us mod 1000;
  fs := IntToStr(frac);
  while Length(fs) < 3 do fs := '0' + fs;
  Result := IntToStr(whole) + '.' + fs;
end;

function FormatMsFixed(us: QWord): string;
begin
  Result := FormatMs(us) + ' ms';
end;

function JsonEscape(const s: string): string;
var
  i: Integer;
  ch: Char;
  code: Integer;
begin
  Result := '';
  for i := 1 to Length(s) do
  begin
    ch := s[i];
    case ch of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #8: Result := Result + '\b';
      #9: Result := Result + '\t';
      #10: Result := Result + '\n';
      #12: Result := Result + '\f';
      #13: Result := Result + '\r';
    else
      code := Ord(ch);
      if code < 32 then
        Result := Result + '\u00' + LowerCase(IntToHex(code, 2))
      else
        Result := Result + ch;
    end;
  end;
end;

function BoolJson(b: Boolean): string;
begin
  if b then Result := 'true' else Result := 'false';
end;

procedure JsonInit(var o: TJsonObj);
begin
  o.Body := '';
  o.Count := 0;
end;

procedure JsonAddRaw(var o: TJsonObj; const key, rawValue: string);
begin
  if o.Count > 0 then o.Body := o.Body + ',';
  o.Body := o.Body + '"' + key + '":' + rawValue;
  Inc(o.Count);
end;

procedure JsonAddStr(var o: TJsonObj; const key, value: string);
begin
  JsonAddRaw(o, key, '"' + JsonEscape(value) + '"');
end;

procedure JsonAddBool(var o: TJsonObj; const key: string; value: Boolean);
begin
  JsonAddRaw(o, key, BoolJson(value));
end;

procedure JsonAddQWord(var o: TJsonObj; const key: string; value: QWord);
begin
  JsonAddRaw(o, key, IntToStr(value));
end;

procedure JsonAddInt(var o: TJsonObj; const key: string; value: Int64);
begin
  JsonAddRaw(o, key, IntToStr(value));
end;

function JsonLine(const o: TJsonObj): string;
begin
  Result := '{' + o.Body + '}';
end;

function XOutputName(const filename: string): string;
var
  name, low: string;
  n: Integer;
begin
  if filename = '-' then
  begin
    Result := 'stdin.out';
    Exit;
  end;
  name := BaseNameOf(filename);
  low := LowerCase(name);
  n := Length(name);
  if (n > 5) and (Copy(low, n - 4, 5) = '.llyc') then
    Result := Copy(name, 1, n - 5)
  else if (n > 4) and (Copy(low, n - 3, 4) = '.lly') then
    Result := Copy(name, 1, n - 4)
  else if (n > 5) and ((Copy(low, n - 4, 5) = '.loly') or
                       (Copy(low, n - 4, 5) = '.lolz')) then
    Result := Copy(name, 1, n - 5)
  else
    Result := name + '.out';
end;

function AOutputName(const filename: string): string;
begin
  if filename = '-' then
  begin
    Result := 'stdin.lly';
    Exit;
  end;
  Result := BaseNameOf(filename) + '.lly';
end;

function TrimTrailingSeparators(const s: string): string;
begin
  Result := s;
  while (Length(Result) > 1) and (Result[Length(Result)] in PathSeparators) do
    Delete(Result, Length(Result), 1);
end;

function ContainerOutputName(const input: string): string;
var
  s, base, expanded: string;
begin
  if input = '-' then
  begin
    Result := 'stdin.llyc';
    Exit;
  end;
  s := TrimTrailingSeparators(input);
  base := BaseNameOf(s);
  if (base = '') or (base = '.') or (base = '..') or
     ((Length(s) = 1) and (s[1] in PathSeparators)) then
  begin
    expanded := ExpandFileName(input);
    while (Length(expanded) > 1) and (expanded[Length(expanded)] in PathSeparators) do
      Delete(expanded, Length(expanded), 1);
    base := BaseNameOf(expanded);
    if (base = '') or (base = '.') or (base = '..') then
      base := 'loly';
  end;
  Result := base + '.llyc';
end;

function EndsWithSeparator(const s: string): Boolean;
begin
  Result := (s <> '') and (s[Length(s)] in PathSeparators);
end;

function JoinPath(const dir, name: string): string;
var
  d: string;
begin
  d := dir;
  if (d = '') or (d = '.') then
    Result := name
  else if EndsWithSeparator(d) then
    Result := d + name
  else
    Result := d + '/' + name;
end;

function BaseNameOf(const path: string): string;
var
  i: Integer;
begin
  Result := path;
  for i := Length(path) downto 1 do
    if path[i] in PathSeparators then
    begin
      Result := Copy(path, i + 1, MaxInt);
      Exit;
    end;
end;

end.
