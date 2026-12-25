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

uses
  loly_sys;

{ Set up for one input.  `name` is the file name to show, `verb` the first
  phase. }
procedure ProgressInit(enabled, isTTY: Boolean; fileIndex, totalFiles: Integer;
  const name, verb: string);
function ProgressEnabled: Boolean;

{ Once per run.  The header is printed above the first working block. }
procedure UiInit(noColor: Boolean; const header: array of string);
{ One more item for the header, if it is not printed yet. }
procedure UiHeaderTag(const tag: string);
{ Whether the stream is a terminal that gets the block and summary layout
  (not TERM=dumb). }
function UiFancy(toOut: Boolean): Boolean;
function UiUnicode: Boolean;
{ Text in a color (plain with --no-color / NO_COLOR); only if UiFancy. }
procedure UiWrite(toOut: Boolean; color: TTermColor; const text: string);
function UiColumns(const text: string): Integer;
{ "698 MiB", "1.75 GiB": three figures. }
function UiSize(bytes: QWord): string;
{ "4.2s" (short and below 10 s), "3:41", "1:02:03". }
function UiClock(us: QWord; short: Boolean): string;

{ Draw the multi-line block (after ProgressInit; terminals only). }
procedure ProgressSetFancy(fancy: Boolean);
{ The size shown next to the name when the phase total is not the original. }
procedure ProgressSetInputSize(size: QWord);
{ `stored` bytes of output are finished for `raw` bytes of input. }
procedure ProgressAddOutput(stored, raw: QWord);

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
  SysUtils, loly_util;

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
  BLOCK_WIDTH = 46;  { name line and bar; the figures may run past them }
  BLOCK_MIN_COLS = 10;
  BLOCK_MIN_ROWS = 6;
  VERB_COLS = 13;    { "Compressing  " }
  MAX_BLOCK = 4;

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
    Fancy: Boolean;      { the multi-line block instead of the one line }
    FileStartUs: QWord;
    ShownSize, OutStored, OutRaw: QWord;
    BlockCols: array[0..MAX_BLOCK - 1] of Integer;
    BlockCount: Integer; { lines of the block on screen, 0: none }
  end;

var
  S: TState;
  GColor: Boolean = True;
  GHeader: array of string;
  GHeaderDone: Boolean = False;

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

{ ---- style --------------------------------------------------------------- }

procedure UiInit(noColor: Boolean; const header: array of string);
var
  i: Integer;
begin
  GColor := (not noColor) and (EnvStr('NO_COLOR') = '');
  SetLength(GHeader, Length(header));
  for i := 0 to High(header) do
    GHeader[i] := header[i];
  GHeaderDone := False;
end;

procedure UiHeaderTag(const tag: string);
var
  i: Integer;
begin
  if GHeaderDone or (tag = '') then Exit;
  for i := 0 to High(GHeader) do
    if GHeader[i] = tag then Exit;
  SetLength(GHeader, Length(GHeader) + 1);
  GHeader[High(GHeader)] := tag;
end;

function UiFancy(toOut: Boolean): Boolean;
begin
  Result := StreamIsTTY(toOut) and (EnvStr('TERM') <> 'dumb');
end;

function UiUnicode: Boolean;
begin
  Result := TermUnicode;
end;

procedure UiWrite(toOut: Boolean; color: TTermColor; const text: string);
var
  paint: Boolean;
begin
  paint := GColor and (color <> tcDefault);
  if paint then TermColor(toOut, color);
  if toOut then Write(Output, text) else Write(StdErr, text);
  if paint then TermColor(toOut, tcDefault);
end;

function UiColumns(const text: string): Integer;
begin
  SplitGlyphs(text, {$ifdef WINDOWS}False{$else}True{$endif}, Result);
end;

function UiSize(bytes: QWord): string;
const
  Units: array[1..4] of string = ('KiB', 'MiB', 'GiB', 'TiB');
var
  v: Double;
  u, decimals: Integer;
  scaled, scale: Int64;
  frac: string;
begin
  if bytes < 1024 then
    Exit(IntToStr(bytes) + ' B');
  v := Double(bytes) / 1024.0;
  u := 1;
  while (v >= 1023.5) and (u < 4) do
  begin
    v := v / 1024.0;
    Inc(u);
  end;
  if v < 9.995 then begin decimals := 2; scale := 100; end
  else if v < 99.95 then begin decimals := 1; scale := 10; end
  else begin decimals := 0; scale := 1; end;
  scaled := Round(v * scale);
  Result := IntToStr(scaled div scale);
  if decimals > 0 then
  begin
    frac := IntToStr(scaled mod scale);
    while Length(frac) < decimals do frac := '0' + frac;
    Result := Result + '.' + frac;
  end;
  Result := Result + ' ' + Units[u];
end;

function Two(v: QWord): string;
begin
  Result := IntToStr(v);
  if v < 10 then Result := '0' + Result;
end;

function UiClock(us: QWord; short: Boolean): string;
var
  secs, tenths: QWord;
begin
  secs := us div 1000000;
  if short and (secs < 10) then
  begin
    tenths := us div 100000;
    Exit(IntToStr(tenths div 10) + '.' + IntToStr(tenths mod 10) + 's');
  end;
  if secs >= 3600 then
    Result := IntToStr(secs div 3600) + ':' + Two((secs mod 3600) div 60) +
      ':' + Two(secs mod 60)
  else
    Result := IntToStr(secs div 60) + ':' + Two(secs mod 60);
end;

{ ---- the working block --------------------------------------------------- }

function Separator: string;
begin
  if TermUnicode then Result := ' ' + #$C2#$B7 + ' ' else Result := ' | ';
end;

{ The items that fit in `width` columns, joined; the last ones go first. }
function JoinFit(const items: array of string; width: Integer): string;
var
  i: Integer;
  next: string;
begin
  Result := '';
  for i := 0 to High(items) do
  begin
    if items[i] = '' then Continue;
    if Result = '' then next := items[i]
    else next := Result + Separator + items[i];
    if UiColumns(next) > width then
    begin
      { a first item too long on its own is ASCII: cut it }
      if Result = '' then Result := Copy(items[i], 1, width);
      Exit;
    end;
    Result := next;
  end;
end;

{ Whether narrowing the window rewraps lines already written.  Terminals
  differ (xterm, the Linux and old Windows consoles do not), and going up too
  far erases the user's earlier output, so only known ones count. }
function TermRewraps: Boolean;
begin
  Result := (EnvStr('XTERM_VERSION') = '') and (EnvStr('TERM') <> 'linux') and
    ((EnvStr('TMUX') <> '') or (EnvStr('VTE_VERSION') <> '') or
     (EnvStr('KITTY_WINDOW_ID') <> '') or (EnvStr('WT_SESSION') <> ''));
end;

{ Screen rows the block takes. }
function BlockRows(cols: Integer): Integer;
var
  i: Integer;
begin
  if not TermRewraps then Exit(S.BlockCount);
  Result := 0;
  for i := 0 to S.BlockCount - 1 do
    if (cols > 0) and (S.BlockCols[i] > cols) then
      Inc(Result, (S.BlockCols[i] + cols - 1) div cols)
    else
      Inc(Result);
end;

procedure BlockClear;
begin
  if S.BlockCount = 0 then Exit;
  TermUp(BlockRows(StdErrColumns) - 1);
  TermClearBelow;
  Flush(StdErr);
  S.BlockCount := 0;
end;

procedure DrawBlock(pct: Integer; bytes, elapsed: QWord;
  const speed, left: string);
var
  cols, width, barCols, halves, full, half, verbCols, nameCols, n, i: Integer;
  nowUs: QWord;
  verb, size, prefix, name, detail, times, amount, output, fill, rest: string;
  lines: array[0..MAX_BLOCK - 1] of string;
  uni: Boolean;

  procedure EndLine(index, used: Integer);
  begin
    S.BlockCols[index] := used;
    TermClearEOL;
  end;

  function Repeated(const glyph: string; count: Integer): string;
  var
    k: Integer;
  begin
    Result := '';
    for k := 1 to count do
      Result := Result + glyph;
  end;

begin
  cols := StdErrColumns;
  if (cols <= 0) or (cols > 80) then cols := 80;
  width := cols - 2;
  if width > BLOCK_WIDTH then width := BLOCK_WIDTH;
  uni := TermUnicode;
  nowUs := MonoUs;

  { name ......... size }
  prefix := '';
  if S.TotalFiles > 1 then
    prefix := '[' + IntToStr(S.FileIndex) + '/' + IntToStr(S.TotalFiles) + '] ';
  size := '';
  if S.ShownSize > 0 then size := UiSize(S.ShownSize);
  if Length(prefix) + Length(size) + 10 > width then size := '';
  n := width - Length(prefix);
  if size <> '' then Dec(n, Length(size) + 2);
  if n < 0 then n := 0;
  name := ProgressClipName(S.Name, n,
    {$ifdef WINDOWS}False{$else}True{$endif}, nameCols);
  lines[0] := Copy(prefix, 1, width) + name;
  if size <> '' then
    lines[0] := lines[0] +
      StringOfChar(' ', width - Length(prefix) - nameCols - Length(size)) + size;

  { verb  bar  pct }
  verb := S.Verb;
  if S.Stage <> '' then verb := verb + ' (' + S.Stage + ')';
  verbCols := Length(verb) + 2;
  if verbCols < VERB_COLS then verbCols := VERB_COLS;
  barCols := width - verbCols - PCT_COLS;
  if not uni then Dec(barCols, 2);
  if barCols < 8 then
  begin
    barCols := 0;
    verbCols := Length(verb);
  end;

  if S.Total > 0 then
  begin
    amount := UiSize(bytes) + ' of ' + UiSize(S.Total);
  end
  else if S.Bytes > 0 then
  begin
    if S.Verb = 'Testing' then amount := UiSize(S.Bytes) + ' decoded'
    else amount := UiSize(S.Bytes) + ' written';
  end
  else
    amount := '';
  { very narrow: the amount alone rather than cut in two }
  if UiColumns(amount) > cols - 2 then amount := UiSize(bytes);
  output := '';
  if (S.OutRaw > 0) and (S.OutStored > 0) then
    output := 'output ' + UiSize(S.OutStored) + ' (' +
      Format('%d.%d', [Round(S.OutStored * 1000.0 / S.OutRaw) div 10,
        Round(S.OutStored * 1000.0 / S.OutRaw) mod 10]) + '%)';
  detail := JoinFit([amount, speed, output], cols - 2);
  times := '';
  if nowUs > S.FileStartUs then
    times := 'elapsed ' + UiClock(nowUs - S.FileStartUs, False);
  times := JoinFit([times, left], width);

  if not GHeaderDone then
  begin
    GHeaderDone := True;
    if Length(GHeader) > 0 then
      WriteLn(StdErr, JoinFit(GHeader, cols - 2));
  end;
  if S.BlockCount > 0 then TermUp(BlockRows(StdErrColumns) - 1);

  Write(StdErr, lines[0]);
  EndLine(0, UiColumns(lines[0]));
  Write(StdErr, #10);

  if verbCols + PCT_COLS > width then verb := Copy(verb, 1, width - PCT_COLS);
  UiWrite(False, tcCyan, verb);
  n := Length(verb);
  if barCols > 0 then
  begin
    Write(StdErr, StringOfChar(' ', verbCols - n));
    if uni then
    begin
      halves := pct * barCols * 2 div 100;
      full := halves div 2;
      half := halves mod 2;
      fill := Repeated(#$E2#$94#$81, full);            { heavy line }
      if half = 1 then fill := fill + #$E2#$95#$B8;    { heavy left half }
      rest := Repeated(#$E2#$94#$80, barCols - full - half);
      UiWrite(False, tcGreen, fill);
      Write(StdErr, rest);
      n := verbCols + barCols;
    end
    else
    begin
      full := pct * barCols div 100;
      Write(StdErr, '[');
      UiWrite(False, tcGreen, StringOfChar('#', full));
      Write(StdErr, StringOfChar('-', barCols - full), ']');
      n := verbCols + barCols + 2;
    end;
  end;
  Write(StdErr, Format('%*s', [PCT_COLS, IntToStr(pct) + '%']));
  EndLine(1, n + PCT_COLS);
  i := 2;

  if detail <> '' then
  begin
    Write(StdErr, #10, detail);
    EndLine(i, UiColumns(detail));
    Inc(i);
  end;
  if times <> '' then
  begin
    Write(StdErr, #10, times);
    EndLine(i, UiColumns(times));
    Inc(i);
  end;
  S.BlockCount := i;
  TermClearBelow;
end;

{ ---- drawing ------------------------------------------------------------- }

procedure ProgressClear;
var
  n, width: Integer;
begin
  ThreadTextSetup;
  BlockClear;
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
  ThreadTextSetup;   { called from the codec's worker threads too }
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
  cols := StdErrColumns;
  if S.IsTTY and S.Fancy and (cols > 0) and (cols < BLOCK_MIN_COLS) then
    BlockClear   { too narrow to show anything without wrapping }
  else if S.IsTTY and S.Fancy and
     ((StdErrRows = 0) or (StdErrRows >= BLOCK_MIN_ROWS)) then
  begin
    DrawBlock(pct, bytes, elapsed, speed, left);
  end
  else if S.IsTTY then
  begin
    BlockClear;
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
  S.FileStartUs := MonoUs;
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
  if total > 0 then S.ShownSize := total;
end;

procedure ProgressSetInputSize(size: QWord);
begin
  if S.ShownSize = 0 then S.ShownSize := size;
end;

procedure ProgressSetFancy(fancy: Boolean);
begin
  S.Fancy := fancy;
end;

procedure ProgressAddOutput(stored, raw: QWord);
begin
  Inc(S.OutStored, stored);
  Inc(S.OutRaw, raw);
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
