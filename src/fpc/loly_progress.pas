{
  loly_progress -- the one progress bar on stderr.

  One phase at a time (Compressing, Verifying, Extracting, Testing,
  Benchmarking) over one input file.  A phase may consist of several units
  (container entries) and each unit of several steps (hash, filter, codec);
  callers report only the fraction of the current step.  The shown fraction
  never goes back within a phase.

  On a terminal the line is redrawn in place with CR (no ANSI escapes) and
  never reaches the last column; redirected (--progress=always) it prints one
  plain line per update.
}
unit loly_progress;

{$mode objfpc}{$H+}

interface

{ Set up for one input.  `name` is the file name to show, `verb` the first
  phase. }
procedure ProgressInit(enabled, isTTY: Boolean; fileIndex, totalFiles: Integer;
  const name, verb: string);
function ProgressEnabled: Boolean;

{ Start a new phase of `total` bytes (0: unknown). }
procedure ProgressPhase(const verb: string; total: QWord);
{ Size of the current phase, when known only after ProgressInit. }
procedure ProgressSetTotal(total: QWord);

{ A unit of `size` bytes within the phase; ProgressEndUnit counts it done. }
procedure ProgressBeginUnit(size: QWord);
procedure ProgressEndUnit;
{ The following reports cover the part lo..hi of the current unit.  A `stage`
  (the filter at work) is shown after the verb until the next range or phase. }
procedure ProgressRange(lo, hi: Double; const stage: string = '');
{ Fraction of the current range.  speedBytes is the number of bytes handled so
  far in this phase, or 0 to derive it from the fraction and the total. }
procedure ProgressSet(frac: Double; speedBytes: QWord = 0);
{ Give no time left for now: the codec does not yet know how much work the
  current unit is.  Ignored for a unit that is a small part of the phase. }
procedure ProgressHoldEstimate(hold: Boolean);

{ Draw the phase as complete (only if it was drawn at all). }
procedure ProgressDone;
{ Erase the terminal line (before printing a message). }
procedure ProgressClear;
procedure ProgressFinish;

{ Exposed for selftest. }
function ProgressClipName(const name: string; maxCols: Integer;
  zeroWidth: Boolean; out cols: Integer): string;
function ProgressLine(const prefix, verb, name: string; columns: Integer;
  pct: Integer; const speed, left: string): string;
function ProgressEstimate(elapsedUs: QWord; frac: Double): string;

implementation

uses
  SysUtils, loly_util, loly_sys;

const
  TTY_INTERVAL_US = 100000;
  LINE_INTERVAL_US = 500000;
  { No speed before this, no time left before that (or below that fraction):
    early figures are noise. }
  MIN_SPEED_US = 1000000;
  MIN_LEFT_US = 2000000;
  MIN_LEFT_FRAC = 0.03;
  MAX_LEFT_SECS = 100 * 3600;
  MAX_COLUMNS = 80;
  BAR_MIN = 10;
  BAR_MAX = 30;
  PCT_COLS = 5;      { " 100%" }
  SPEED_COLS = 13;   { " 1023.9 KiB/s" }
  LEFT_COLS = 15;    { "  99:59:59 left" }

type
  TState = record
    Enabled, IsTTY: Boolean;
    FileIndex, TotalFiles: Integer;
    Name, Verb: string;
    Stage: string;
    Total, Base, UnitSize: QWord;
    Lo, Hi, Frac: Double;
    Bytes: QWord;
    StartUs, LastUs: QWord;
    Drawn: Boolean;
    Hold: Boolean;
    LineCols: Integer;   { columns in use by the terminal line, 0: none }
  end;

var
  S: TState;

{ ---- display width ------------------------------------------------------- }

{ Columns of one code point: East Asian wide characters take two; combining
  marks take none on Unix terminals (Windows consoles may give them a cell, so
  there they count as one: overestimating only shortens the line). }
function CodeWidth(c: LongWord; zeroWidth: Boolean): Integer;
begin
  if zeroWidth and
     (((c >= $0300) and (c <= $036F)) or ((c >= $0591) and (c <= $05BD)) or
      ((c >= $0610) and (c <= $061A)) or ((c >= $064B) and (c <= $065F)) or
      ((c >= $0E34) and (c <= $0E3A)) or ((c >= $1AB0) and (c <= $1AFF)) or
      ((c >= $1DC0) and (c <= $1DFF)) or ((c >= $200B) and (c <= $200F)) or
      ((c >= $20D0) and (c <= $20FF)) or ((c >= $3099) and (c <= $309A)) or
      ((c >= $FE00) and (c <= $FE0F)) or ((c >= $FE20) and (c <= $FE2F))) then
    Exit(0);
  if ((c >= $1100) and (c <= $115F)) or ((c >= $2E80) and (c <= $A4CF)) or
     ((c >= $AC00) and (c <= $D7A3)) or ((c >= $F900) and (c <= $FAFF)) or
     ((c >= $FE30) and (c <= $FE4F)) or ((c >= $FF00) and (c <= $FF60)) or
     ((c >= $FFE0) and (c <= $FFE6)) or ((c >= $1F300) and (c <= $1F64F)) or
     ((c >= $1F900) and (c <= $1F9FF)) or ((c >= $20000) and (c <= $3FFFD)) then
    Exit(2);
  Result := 1;
end;

type
  TGlyph = record
    Text: string;
    Cols: Integer;
  end;

{ The name as characters with their widths.  Control characters and bytes that
  are not valid UTF-8 become '?' so they cannot break the line. }
function SplitGlyphs(const name: string; zeroWidth: Boolean;
  out total: Integer): specialize TArray<TGlyph>;
var
  i, n, need, k, count: Integer;
  b: Byte;
  c: LongWord;
  ok: Boolean;
  g: TGlyph;
begin
  Result := nil;
  SetLength(Result, Length(name));
  count := 0;
  total := 0;
  i := 1;
  n := Length(name);
  while i <= n do
  begin
    b := Byte(name[i]);
    case b of
      $00..$7F: begin need := 1; c := b; end;
      $C2..$DF: begin need := 2; c := b and $1F; end;
      $E0..$EF: begin need := 3; c := b and $0F; end;
      $F0..$F4: begin need := 4; c := b and $07; end;
    else
      begin need := 0; c := 0; end;
    end;
    ok := (need > 0) and (i + need - 1 <= n);
    if ok then
      for k := 1 to need - 1 do
        if (Byte(name[i + k]) and $C0) <> $80 then
        begin
          ok := False;
          Break;
        end
        else
          c := (c shl 6) or (Byte(name[i + k]) and $3F);
    if (not ok) or (c < 32) or ((c >= $7F) and (c < $A0)) or
       ((c >= $202A) and (c <= $202E)) or ((c >= $2066) and (c <= $2069)) then
    begin
      g.Text := '?';
      g.Cols := 1;
      if not ok then need := 1;
    end
    else
    begin
      g.Text := Copy(name, i, need);
      g.Cols := CodeWidth(c, zeroWidth);
    end;
    Result[count] := g;
    Inc(count);
    Inc(total, g.Cols);
    Inc(i, need);
  end;
  SetLength(Result, count);
end;

{ The name in at most maxCols columns, shortened in the middle with '..' so the
  extension stays visible. }
function ProgressClipName(const name: string; maxCols: Integer;
  zeroWidth: Boolean; out cols: Integer): string;
var
  glyphs: specialize TArray<TGlyph>;
  i, total, tailCols, headCols, first: Integer;
  tail: string;
begin
  glyphs := SplitGlyphs(name, zeroWidth, total);
  Result := '';
  cols := 0;
  if total <= maxCols then
  begin
    for i := 0 to Length(glyphs) - 1 do
      Result := Result + glyphs[i].Text;
    cols := total;
    Exit;
  end;
  if maxCols < 2 then Exit;
  tail := '';
  tailCols := 0;
  first := Length(glyphs);
  while (first > 0) and (tailCols + glyphs[first - 1].Cols <= (maxCols - 2) div 2) do
  begin
    Dec(first);
    tail := glyphs[first].Text + tail;
    Inc(tailCols, glyphs[first].Cols);
  end;
  headCols := 0;
  i := 0;
  while (i < first) and (headCols + glyphs[i].Cols <= maxCols - 2 - tailCols) do
  begin
    Result := Result + glyphs[i].Text;
    Inc(headCols, glyphs[i].Cols);
    Inc(i);
  end;
  Result := Result + '..' + tail;
  cols := headCols + 2 + tailCols;
end;

{ ---- figures ------------------------------------------------------------- }

function SpeedText(bytes, elapsedUs: QWord): string;
const
  Units: array[0..4] of string = ('B', 'KiB', 'MiB', 'GiB', 'TiB');
var
  rate: Double;
  u: Integer;
  tenths: Int64;
begin
  Result := '';
  if (elapsedUs < MIN_SPEED_US) or (bytes = 0) then Exit;
  rate := (Double(bytes) * 1000000.0) / Double(elapsedUs);
  u := 0;
  while (rate >= 1024.0) and (u < 4) do
  begin
    rate := rate / 1024.0;
    Inc(u);
  end;
  if rate >= 1.0e6 then Exit;
  tenths := Trunc(rate * 10.0);
  if u = 0 then
    Result := IntToStr(tenths div 10) + ' B/s'
  else
    Result := IntToStr(tenths div 10) + '.' + IntToStr(tenths mod 10) + ' ' +
      Units[u] + '/s';
end;

{ "M:SS left" (or "H:MM:SS left"), or '' while an estimate means nothing. }
function ProgressEstimate(elapsedUs: QWord; frac: Double): string;
var
  left: Double;
  secs, h, m: Int64;

  function Two(v: Int64): string;
  begin
    Result := IntToStr(v);
    if v < 10 then Result := '0' + Result;
  end;

begin
  Result := '';
  if (elapsedUs < MIN_LEFT_US) or (frac < MIN_LEFT_FRAC) or (frac >= 1.0) then
    Exit;
  left := (Double(elapsedUs) / 1000000.0) * (1.0 - frac) / frac;
  if left >= MAX_LEFT_SECS then Exit;
  secs := Trunc(left) + 1;
  h := secs div 3600;
  m := (secs mod 3600) div 60;
  if h > 0 then
    Result := IntToStr(h) + ':' + Two(m) + ':' + Two(secs mod 60) + ' left'
  else
    Result := IntToStr(m) + ':' + Two(secs mod 60) + ' left';
end;

{ The terminal line, at most min(columns, 80) - 2 columns wide (room for the
  ^C a terminal echoes, without wrapping):
  [2/5] Compressing name [#####-----]  50%  1.2 MiB/s  0:42 left
  On narrow terminals the speed, then the time left, then the bar go. }
function ProgressLine(const prefix, verb, name: string; columns: Integer;
  pct: Integer; const speed, left: string): string;
var
  width, fixed, speedCols, leftCols, barCols, nameCols, used, filled, avail: Integer;
  shown, pctText: string;
begin
  if (columns <= 0) or (columns > MAX_COLUMNS) then columns := MAX_COLUMNS;
  width := columns - 2;
  speedCols := SPEED_COLS;
  leftCols := LEFT_COLS;
  barCols := BAR_MIN + 3;   { " [" bar "]" }
  fixed := Length(prefix) + Length(verb) + 1 + PCT_COLS;
  if fixed + barCols + speedCols + leftCols + 12 > width then speedCols := 0;
  if fixed + barCols + speedCols + leftCols + 8 > width then leftCols := 0;
  if fixed + barCols + 8 > width then barCols := 0;
  avail := width - fixed - barCols - speedCols - leftCols;
  if avail < 0 then avail := 0;
  shown := ProgressClipName(name, avail,
    {$ifdef WINDOWS}False{$else}True{$endif}, nameCols);
  Result := prefix + verb + ' ' + shown;
  used := Length(prefix) + Length(verb) + 1 + nameCols;
  if barCols > 0 then
  begin
    barCols := width - used - 3 - PCT_COLS - speedCols - leftCols;
    if barCols > BAR_MAX then barCols := BAR_MAX;
    if barCols < BAR_MIN then barCols := BAR_MIN;
    filled := pct * barCols div 100;
    Result := Result + ' [' + StringOfChar('#', filled) +
      StringOfChar('-', barCols - filled) + ']';
  end;
  pctText := IntToStr(pct) + '%';
  Result := Result + StringOfChar(' ', PCT_COLS - Length(pctText)) + pctText;
  if (speedCols > 0) and ((speed <> '') or (left <> '')) then
    Result := Result + StringOfChar(' ', speedCols - Length(speed)) + speed;
  if (leftCols > 0) and (left <> '') then
    Result := Result + '  ' + left;
  { a very narrow terminal: cut the ASCII-only part that does not fit }
  if (avail = 0) and (Length(Result) > width) then
    SetLength(Result, width);
end;

{ Columns of an ASCII-framed line whose only non-ASCII part is the name. }
function LineColumns(const line: string): Integer;
begin
  SplitGlyphs(line, {$ifdef WINDOWS}False{$else}True{$endif}, Result);
end;

{ ---- drawing ------------------------------------------------------------- }

procedure ProgressClear;
var
  n, width: Integer;
begin
  if S.LineCols = 0 then Exit;
  { two more: a terminal echoes ^C after the line.  Unix terminals do not
    wrap on writing the last column, Windows consoles do (and echo nothing) }
  n := S.LineCols + 2;
  width := StdErrColumns;
  {$ifdef WINDOWS}
  Dec(width);
  {$endif}
  if (width > 0) and (n > width) then n := width;
  if n < S.LineCols then n := S.LineCols;
  Write(StdErr, #13, StringOfChar(' ', n), #13);
  Flush(StdErr);
  S.LineCols := 0;
end;

procedure Draw(force, done: Boolean);
var
  nowUs, elapsed, bytes: QWord;
  pct, cols: Integer;
  prefix, line, speed, left, verb: string;
  interval: QWord;
begin
  nowUs := MonoUs;
  if S.IsTTY then interval := TTY_INTERVAL_US else interval := LINE_INTERVAL_US;
  if (not force) and S.Drawn and (nowUs >= S.LastUs) and
     (nowUs - S.LastUs < interval) then
    Exit;
  if nowUs > S.StartUs then elapsed := nowUs - S.StartUs else elapsed := 0;
  pct := Trunc(S.Frac * 100.0);
  if pct < 0 then pct := 0;
  if done then
    pct := 100
  else if pct > 99 then
    pct := 99;
  bytes := S.Bytes;
  if (bytes = 0) and (S.Total > 0) then
    bytes := QWord(Trunc(S.Frac * Double(S.Total)));
  speed := SpeedText(bytes, elapsed);
  left := '';
  if (not done) and
     not (S.Hold and ((S.UnitSize = 0) or (S.UnitSize >= S.Total div 2))) then
    left := ProgressEstimate(elapsed, S.Frac);
  prefix := '';
  if S.TotalFiles > 1 then
    prefix := '[' + IntToStr(S.FileIndex) + '/' + IntToStr(S.TotalFiles) + '] ';
  verb := S.Verb;
  if S.Stage <> '' then verb := verb + ' (' + S.Stage + ')';
  if S.IsTTY then
  begin
    line := ProgressLine(prefix, verb, S.Name, StdErrColumns, pct, speed, left);
    cols := LineColumns(line);
    Write(StdErr, #13, line);
    if cols < S.LineCols then
      Write(StdErr, StringOfChar(' ', S.LineCols - cols));
    S.LineCols := cols;
  end
  else
  begin
    line := 'loly: progress [' + IntToStr(S.FileIndex) + '/' +
      IntToStr(S.TotalFiles) + '] ' + verb + ' ' +
      ProgressClipName(S.Name, MaxInt, False, cols) + ' ' + IntToStr(pct) + '%';
    if speed <> '' then line := line + ' ' + speed;
    if left <> '' then line := line + ' ' + left;
    WriteLn(StdErr, line);
  end;
  Flush(StdErr);
  S.Drawn := True;
  S.LastUs := nowUs;
end;

{ ---- state --------------------------------------------------------------- }

procedure ProgressInit(enabled, isTTY: Boolean; fileIndex, totalFiles: Integer;
  const name, verb: string);
begin
  S := Default(TState);
  S.Enabled := enabled;
  S.IsTTY := isTTY;
  S.FileIndex := fileIndex;
  S.TotalFiles := totalFiles;
  S.Name := name;
  ProgressPhase(verb, 0);
end;

function ProgressEnabled: Boolean;
begin
  Result := S.Enabled;
end;

procedure ProgressPhase(const verb: string; total: QWord);
begin
  S.Verb := verb;
  S.Stage := '';
  S.Total := total;
  S.Base := 0;
  S.UnitSize := 0;
  S.Lo := 0.0;
  S.Hi := 1.0;
  S.Frac := 0.0;
  S.Bytes := 0;
  S.Drawn := False;
  S.Hold := False;
  S.StartUs := MonoUs;
end;

procedure ProgressSetTotal(total: QWord);
begin
  S.Total := total;
end;

procedure ProgressBeginUnit(size: QWord);
begin
  S.UnitSize := size;
  S.Lo := 0.0;
  S.Hi := 1.0;
end;

procedure ProgressEndUnit;
begin
  if S.UnitSize <= High(QWord) - S.Base then
    Inc(S.Base, S.UnitSize);
  S.UnitSize := 0;
  S.Lo := 0.0;
  S.Hi := 1.0;
  if S.Enabled and (S.Total > 0) then
  begin
    if S.Base / S.Total > S.Frac then S.Frac := S.Base / S.Total;
    if S.Frac > 1.0 then S.Frac := 1.0;
    Draw(False, False);
  end;
end;

procedure ProgressRange(lo, hi: Double; const stage: string);
var
  changed: Boolean;
begin
  changed := S.Stage <> stage;
  S.Lo := lo;
  S.Hi := hi;
  S.Stage := stage;
  { say it at once: an external SREP may report nothing while it runs }
  if changed and S.Enabled and ((stage <> '') or S.Drawn) then
    Draw(True, False);
end;

procedure ProgressSet(frac: Double; speedBytes: QWord);
var
  f: Double;
begin
  if not S.Enabled then Exit;
  if frac < 0.0 then frac := 0.0;
  if frac > 1.0 then frac := 1.0;
  f := S.Lo + frac * (S.Hi - S.Lo);
  { in a phase of several units, f is a fraction of the current one }
  if (S.Total > 0) and (S.UnitSize > 0) then
    f := (Double(S.Base) + f * Double(S.UnitSize)) / Double(S.Total);
  if f > 1.0 then f := 1.0;
  if f > S.Frac then S.Frac := f;
  if speedBytes > S.Bytes then S.Bytes := speedBytes;
  Draw(not S.Drawn, False);
end;

procedure ProgressHoldEstimate(hold: Boolean);
begin
  S.Hold := hold;
end;

procedure ProgressDone;
begin
  if not (S.Enabled and S.Drawn) then Exit;
  S.Frac := 1.0;
  Draw(True, True);
end;

procedure ProgressFinish;
begin
  ProgressClear;
  S.Enabled := False;
end;

initialization
  BeforeMessage := @ProgressClear;
end.
