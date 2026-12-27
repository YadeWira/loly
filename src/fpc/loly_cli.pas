{
  loly_cli -- strict argument parsing, help and version text.
  Part of loly, the open-source reconstruction of lolz v22c4b.
}
unit loly_cli;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, ctypes, loly_defs, loly_util, loly_capi, loly_filter,
  loly_sys, loly_container;

procedure PrintHelp(code: Integer);
procedure PrintVersion;

{ Fills opts from the process arguments.  Prints help/version and halts with
  0 when asked; prints an ERROR: line and halts with 2 on any usage error. }
procedure ParseArgs(out opts: TOptions);

implementation

const
  BuiltFPC = {$I %FPCVERSION%};
  BuiltCPU = {$I %FPCTARGETCPU%};
  BuiltOS = {$I %FPCTARGETOS%};

const
  KnownOptions: array[0..51] of string = (
    '--help', '--version', '--force', '--dry-run', '--quiet', '--progress',
    '--no-progress', '--no-color', '--stats', '--json', '--no-verify', '--no-sync',
    '--clean-temps', '--split', '--include', '--exclude', '--solid', '--metadata',
    '--no-metadata', '--output', '--output-dir', '--threads', '--max-output',
    '--runs', '--level', '--dict', '--block-size', '--lmode',
    '--parser-paths', '--ldmf', '--ldmf-min-len', '--ldmf-memory',
    '--ldmf-parser', '--detect', '--oh', '--os', '--fba', '--fbb', '--rolz', '--osrep',
    '--srep', '--srep-path', '-o', '-th', '-f', '-n', '-q', '-r', '-d', '-b',
    '-s', '-D');
  KnownCommands: array[0..7] of string = (
    'a', 'x', 't', 'info', 'list', 'bench', 'selftest', 'compat');

{ Edit distance with adjacent transpositions. }
function EditDistance(const a, b: string): Integer;
var
  d: array of array of Integer;
  i, j, cost: Integer;

  procedure Lower(var v: Integer; w: Integer);
  begin
    if w < v then v := w;
  end;

begin
  SetLength(d, Length(a) + 1, Length(b) + 1);
  for i := 0 to Length(a) do d[i][0] := i;
  for j := 0 to Length(b) do d[0][j] := j;
  for i := 1 to Length(a) do
    for j := 1 to Length(b) do
    begin
      if a[i] = b[j] then cost := 0 else cost := 1;
      d[i][j] := d[i - 1][j - 1] + cost;
      Lower(d[i][j], d[i - 1][j] + 1);
      Lower(d[i][j], d[i][j - 1] + 1);
      if (i > 1) and (j > 1) and (a[i] = b[j - 1]) and (a[i - 1] = b[j]) then
        Lower(d[i][j], d[i - 2][j - 2] + 1);
    end;
  Result := d[Length(a)][Length(b)];
end;

{ ' (did you mean X?)' for a mistyped word, or '' when nothing is close.
  Options are compared without their dashes, so -force finds --force. }
function Suggestion(const word: string; const known: array of string): string;

  function Bare(const s: string): string;
  var
    k: Integer;
  begin
    k := 1;
    while (k <= Length(s)) and (s[k] = '-') do Inc(k);
    Result := LowerCase(Copy(s, k, MaxInt));
  end;

var
  w, k, best: string;
  i, dist, bestDist: Integer;
begin
  Result := '';
  w := word;
  if Pos('=', w) > 0 then w := Copy(w, 1, Pos('=', w) - 1);
  w := Bare(w);
  if (Length(w) < 2) or (Length(w) > 32) then Exit;
  best := '';
  bestDist := MaxInt;
  for i := 0 to High(known) do
  begin
    k := Bare(known[i]);
    if Length(k) < 2 then Continue;
    dist := EditDistance(w, k);
    if dist < bestDist then
    begin
      bestDist := dist;
      best := known[i];
    end;
  end;
  { one mistake in a short word, two in a long one }
  if (bestDist <= 1) or ((bestDist = 2) and (Length(w) >= 5)) then
    Result := ' (did you mean ' + best + '?)';
end;

procedure PrintHelp(code: Integer);
begin
  WriteLn('loly ', LOLY_VERSION, ' - ', LOLY_FORMAT_NOTE, ' codec');
  {$ifdef LOLY_DECODER_ONLY}
  WriteLn('build: decoder-only (capabilities: decode, inspect; a/bench and compat pack unavailable)');
  {$endif}
  WriteLn;
  WriteLn('usage: loly a [options] FILE|DIR... compress: FILE -> FILE.lly, DIR -> DIR.llyc container');
  WriteLn('       loly x [options] FILE...      decompress: .lly/.loly/.lolz -> FILE; .llyc container -> DIR');
  WriteLn('       loly t [options] FILE...      test: decode and verify, write nothing');
  WriteLn('       loly info FILE...             inspect each stream header (or container summary)');
  WriteLn('       loly list FILE...             one-line stream summary (or container entries)');
  WriteLn('       loly bench [options] FILE...  time encode and decode');
  WriteLn('       loly selftest                 internal checks of this build');
  WriteLn('       loly compat pack|unpack ...   legacy lolz_x64.exe / cls-lolz_*.exe grammar');
  WriteLn('       loly --version, -V            version and codec details');
  WriteLn('       loly --help, -h               this text');
  WriteLn;
  WriteLn('common options:');
  WriteLn('  -o PATH                output path with one input, or a directory');
  WriteLn('  --output=PATH          same as -o PATH');
  WriteLn('  -o -                   write the raw stream to stdout (a, x; not with --json/containers/--split)');
  WriteLn('  -                      read input from stdin (a/x need -o; no mixing with files)');
  WriteLn('  -D DIR, --output-dir=DIR  output directory (created outputs keep their base name)');
  WriteLn('  -f, --force            replace an existing output (a, x)');
  WriteLn('  -th N, --threads=N     worker threads, 0 (auto) or 1..', MAX_THREADS);
  WriteLn('                         a: default is auto at levels 1-3, one stream at 4-5;');
  WriteLn('                         auto gives each stream at least 8 MiB of input;');
  WriteLn('                         --threads=1 keeps everything on one CPU');
  WriteLn('                         x, t and verification: one thread per stream or, with');
  WriteLn('                         --lmode=1, per block; at most N (default one per CPU,');
  WriteLn('                         and at most 4 with --lmode=1)');
  WriteLn('                         (--osrep encoder: same N, at most 64; without -th or with 0,');
  WriteLn('                         one per CPU up to 8; its output does not depend on it)');
  WriteLn('  -n, --dry-run          do everything except write or publish (a, x)');
  WriteLn('  -q, --quiet            only errors');
  WriteLn('  --progress=MODE        progress on stderr: auto (TTY default), always, never (a, x, t, bench)');
  WriteLn('  --no-progress          same as --progress=never');
  WriteLn('  --no-color             no color on a terminal (so does a non-empty NO_COLOR)');
  WriteLn('  --stats                per-file timing (a, x, t)');
  WriteLn('  --json                 one JSON object per file, then a summary object');
  WriteLn('  --no-verify            a: skip decoding the encoded stream to verify it');
  WriteLn('  --no-sync              a, x: do not fsync the output before publishing');
  WriteLn('  --clean-temps          a, x: remove stale loly temporaries in output directories');
  WriteLn('  -s SIZE, --split=SIZE  a: write split parts BASE.001, BASE.002, ... of SIZE bytes');
  WriteLn('                         (1K..1T; concatenated parts are one valid stream/container;');
  WriteLn('                         x/t/info/list auto-read contiguous .001, .002, ... parts;');
  WriteLn('                         stdin - works with a regular output base, not with -o -)');
  WriteLn('  --                     everything after it is an input file');
  WriteLn;
  WriteLn('folders / containers (docs/CONTAINER.md):');
  WriteLn('  loly a DIR             create a .llyc container with relative paths and empty dirs');
  WriteLn('  loly a -o out.llyc DIR write the container to out.llyc');
  WriteLn('  loly x [options] C.llyc  extract to C/ (or -o DIR); detect containers by content magic');
  WriteLn('  loly list C.llyc       list container entries;  loly info C.llyc  summary');
  WriteLn('  loly t C.llyc          verify every entry stream, size and SHA-256, write nothing');
  WriteLn('  symlinks/special files are skipped with a warning (default); safe relative symlinks');
  WriteLn('  are stored by --metadata=full; paths are validated against traversal/absolute/');
  WriteLn('  backslash/duplicates on both creation and extraction.');
  WriteLn;
  WriteLn('decoder options (x, t):');
  WriteLn('  --max-output=SIZE      cap decoded output (K/M/G binary; 0 = no limit).  Default:');
  WriteLn('                         x is limited by the free space of the destination,');
  WriteLn('                         t and output to stdout are unlimited');
  WriteLn;
  WriteLn('encoder options (a):');
  WriteLn('  -1 .. -5, --level=N    preset 1..5 (default 3):');
  WriteLn('                           1: dict 16M, block 16M, parser-paths 1, ldmf off');
  WriteLn('                           2: dict 32M, block 32M, parser-paths 2, ldmf off');
  WriteLn('                           3: dict 64M, block 32M, parser-paths 4, ldmf on');
  WriteLn('                           4: dict 256M, block 64M, parser-paths 8, ldmf on, ldmf-parser 1');
  WriteLn('                           5: dict 1024M, block 128M, parser-paths 16, ldmf on, ldmf-parser 2');
  WriteLn('  -d SIZE, --dict=SIZE   dictionary size, 16M..2032M');
  WriteLn('  -b SIZE, --block-size=SIZE  block size, 2M..512M');
  WriteLn('  --lmode=0|1            block layout: 0 interleaved (default), 1 independent blocks');
  WriteLn('  --parser-paths=N       LZ parser paths, 1..256');
  WriteLn('  --ldmf=on|off          long-distance match finder (on/off; 1/0 also accepted)');
  WriteLn('  --ldmf-min-len=N       ldmf minimum length exponent, 5..12');
  WriteLn('  --ldmf-memory=N        ldmf memory ratio, 0..9');
  WriteLn('  --ldmf-parser=N        ldmf parser level, 0..2');
  WriteLn('  --detect=on|off        automatic data detection (on/off; 1/0 also accepted)');
  WriteLn('  --oh=N                 context order, 8..14');
  WriteLn('  --os=N                 secondary context order, 0..oh');
  WriteLn('  --fba=N                feedback threshold A, 0..4096 (clears --fbb)');
  WriteLn('  --fbb=N                feedback threshold B, 0..4096 (clears --fba)');
  WriteLn('  --rolz                 extra match type: text usually 1-3 % smaller; slower to');
  WriteLn('                         compress and to decompress (off by default)');
  WriteLn('  Explicit encoder options override the values of --level.');
  WriteLn;
  WriteLn('container filters (a; .llyc only; raw .lly/.loly/.lolz streams stay v22c4b):');
  WriteLn('  --osrep                dedup entries with embedded ', OsrepVersionString, ' (v7/-m6 default, in-process)');
  WriteLn('  --osrep=PARAMS         PARAMS comma list; --osrep:PARAMS accepted; mode=m6 default');
  WriteLn('                         m6: minlen=32..65536, align=1..4096, block=64K..256M, digest=on|off');
  WriteLn('                             defaults minlen=512,align=16,block=8M,digest=off');
  WriteLn('                         mode=m0..m5/mx (v6): minlen=4..65536, block=4K..256M, digest=on|off,');
  WriteLn('                             stride, chain, threads=0..64, seed, dup=on|off (m1/m2 implicit)');
  WriteLn('  --srep                 dedup entries with external SREP driver/library (default -m3)');
  WriteLn('  --srep=PARAMS          SREP encode switches (e.g. --srep=''-m3 -l64 -c64''); paths rejected');
  WriteLn('  --srep-path=PATH       SREP executable or shared library (libsrep.so/srep.dll; else');
  WriteLn('                         next to loly then PATH; libraries preferred over executables)');
  WriteLn('  filtered regular FILE -> FILE.llyc (single-entry container); DIR -> DIR.llyc');
  WriteLn('  --osrep and --srep are exclusive (exit 2); SREP 3.94+ recommended (3.93a warns);');
  WriteLn('  decoding a filtered container needs the embedded OSREP or the SREP driver.');
  WriteLn;
  WriteLn('solid containers (a; off by default):');
  WriteLn('  --solid                files share one stream, so what they have in common is stored');
  WriteLn('  --solid=SIZE           once; SIZE is the most data per stream (block), 64K..1G,');
  WriteLn('                         default 64M. A larger file gets a block of its own. Uses one');
  WriteLn('                         thread unless -th is given (more streams compress worse).');
  WriteLn('                         Damage or selective x costs a whole block. Needs loly 0.8+.');
  WriteLn;
  WriteLn('container entry selection (a, x; only entries in .llyc containers):');
  WriteLn('  -i GLOB, --include=GLOB  keep only matching entries (repeatable; OR within list)');
  WriteLn('  -x GLOB, --exclude=GLOB  drop matching entries/directories and subtrees (repeatable)');
  WriteLn('                         globs: case-sensitive full relative /-paths; * = any chars');
  WriteLn('                         (may cross /), ? = one char, other bytes literal; exclude wins');
  WriteLn('                         unfiltered regular FILE inputs are refused (exit 2)');
  WriteLn;
  WriteLn('container metadata policy (a/x; .llyc only; opt-in; default none writes v2):');
  WriteLn('  -m MODE, --metadata=MODE  none (default; v2 container, no metadata); basic (v3: mtime');
  WriteLn('                         seconds+ns and rwx bits for files/dirs); full (v3: basic +');
  WriteLn('                         POSIX uid/gid, hardlink identity, safe relative symlinks and');
  WriteLn('                         user.* xattrs where supported; Windows stores mtime, mode');
  WriteLn('                         and NTFS hardlink identity)');
  WriteLn('  --no-metadata          alias for --metadata=none; on x also suppresses restoring');
  WriteLn('                         stored modes/times/owner/xattrs (entries still extracted)');
  WriteLn;
  WriteLn('bench option:');
  WriteLn('  -r N, --runs=N         measured runs, 1..', MAX_BENCH_RUNS, ' (default 3; best used)');
  WriteLn;
  WriteLn('legacy compatibility (native, separate from the modern parser):');
  WriteLn('  loly compat pack [legacy opts...] IN OUT     original lolz_x64.exe CLI');
  WriteLn('  loly compat unpack [CLS.ini opts] IN OUT     original cls-lolz_x64/x86.exe');
  WriteLn('  loly compat cls ...                          CLS transfer invocation (Windows)');
  WriteLn('  loly compat --help                           legacy switches, mapping, CLS.ini');
  WriteLn('  argv[0] aliases lolz_x64.exe, cls-lolz_x64.exe, cls-lolz_x86.exe (symlinks/copies)');
  WriteLn;
  WriteLn('exit status: 0 ok, 1 file error, 2 usage error, 3 internal bug');
  WriteLn('             (128+sig when stopped by SIGINT/SIGTERM/SIGHUP)');
  WriteLn('errors go to stderr as "ERROR: FILE: ..."; a final summary line is');
  WriteLn('printed unless -q or --json.');
  Flush(Output);
  Halt(code);
end;

procedure PrintVersion;
var
  caps: cuint;
  capText: string;
  cv, modeText: string;
  p: PAnsiChar;
begin
  {$ifdef LOLY_DEBUG}
  modeText := 'debug';
  {$else}
  modeText := 'release';
  {$endif}
  {$ifdef LOLY_DECODER_ONLY}
  modeText := modeText + ' (decoder-only)';
  {$endif}
  caps := loly_codec_capabilities;
  capText := '';
  if (caps and LOLY_CAP_DECODE) <> 0 then capText := capText + 'decode ';
  if (caps and LOLY_CAP_ENCODE) <> 0 then capText := capText + 'encode ';
  if (caps and LOLY_CAP_INSPECT) <> 0 then capText := capText + 'inspect ';
  if capText = '' then capText := 'none';
  p := loly_codec_version;
  if p = nil then cv := 'unknown' else cv := string(AnsiString(p));
  WriteLn(LOLY_NAME, ' ', LOLY_VERSION, ' (', LOLY_FORMAT_NOTE, ')');
  WriteLn('codec core: ', cv, ' (capabilities: ', Trim(capText), ')');
  WriteLn('build: FreePascal ', BuiltFPC, ', ', BuiltCPU, '-', BuiltOS, ' ', modeText);
  {$ifdef LOLY_DECODER_ONLY}
  WriteLn('features: decoder-only (decode + inspect; no encoder)');
  {$endif}
  WriteLn('compat: native legacy lolz_x64.exe / cls-lolz_*.exe CLI (loly compat pack|unpack)');
  WriteLn('container filters: ', OsrepVersionString, ' embedded (v7/-m6, v6/-m0..-m5); SREP executable or shared library (optional)');
  Flush(Output);
end;

procedure ParseArgs(out opts: TOptions);
var
  args: array of string;
  argCount, i, n: Integer;
  a, v: string;
  lv: string;
  onlyFiles: Boolean;
  b: Integer;
  sv: QWord;
  effOH: Integer;
  osrepGiven, srepGiven: Boolean;
  stdinUsed: Boolean;
  fTmp: TFilterInfo;
  errTmp: string;

  procedure UsageError(const msg: string);
  begin
    ErrorLine(msg);
    WriteLn(StdErr, 'Try ''loly --help'' for usage.');
    Flush(StdErr);
    Halt(EXIT_USAGE_ERROR);
  end;

  function NextValue(const optName: string): string;
  begin
    if i >= argCount then
      UsageError(optName + ' needs a value');
    Inc(i);
    Result := args[i];
  end;

  function MatchValue(const optName: string; out val: string): Boolean;
  var
    len: Integer;
  begin
    Result := False;
    val := '';
    len := Length(optName);
    if (Length(a) >= len + 1) and (Copy(a, 1, len + 1) = optName + '=') then
    begin
      val := Copy(a, len + 2, MaxInt);
      Result := True;
    end
    else if a = optName then
    begin
      val := NextValue(optName);
      Result := True;
    end;
  end;

  function StrictInt(const s: string; out value: Integer): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    value := 0;
    if s = '' then Exit;
    for k := 1 to Length(s) do
      if not (s[k] in ['0'..'9']) then Exit;
    Result := TryStrToInt(s, value);
  end;

  procedure SetIntOpt(const optName, val: string; lo, hi: Integer; var dest: Integer);
  var
    x: Integer;
  begin
    if (not StrictInt(val, x)) or (x < lo) or (x > hi) then
      UsageError(optName + ': a number from ' + IntToStr(lo) + ' to ' + IntToStr(hi) +
        ', not "' + val + '"');
    dest := x;
  end;

  procedure SetSizeOpt(const optName, val: string; lo, hi: QWord; var dest: QWord);
  var
    x: QWord;
  begin
    if not ParseSize(val, x) then
      UsageError(optName + ': a size like 64M or 1G, not "' + val + '"');
    if (x < lo) or (x > hi) then
      UsageError(optName + ': must be ' + FormatSize(lo) + ' to ' + FormatSize(hi) +
        ', not "' + val + '"');
    dest := x;
  end;

  procedure SetBoolOpt(const optName, val: string; var dest: Integer);
  var
    lv: string;
  begin
    lv := LowerCase(val);
    if (lv = 'on') or (lv = '1') then
      dest := 1
    else if (lv = 'off') or (lv = '0') then
      dest := 0
    else
      UsageError(optName + ': on or off, not "' + val + '"');
  end;

  procedure SetThreads(const optName, val: string);
  var
    x: Integer;
  begin
    if (not StrictInt(val, x)) or (x < 0) or (x > MAX_THREADS) then
      UsageError(optName + ': 0 (auto) or a number from 1 to ' +
        IntToStr(MAX_THREADS) + ', not "' + val + '"');
    opts.Threads := x;
    opts.ThreadsGiven := True;
  end;

  procedure SetRuns(const optName, val: string);
  var
    x: Integer;
  begin
    if (not StrictInt(val, x)) or (x < 1) or (x > MAX_BENCH_RUNS) then
      UsageError(optName + ': a number from 1 to ' + IntToStr(MAX_BENCH_RUNS) +
        ', not "' + val + '"');
    opts.Runs := x;
    opts.RunsGiven := True;
  end;

begin
  InitOptions(opts);
  osrepGiven := False;
  srepGiven := False;
  SetLength(args, SysArgCount + 1);
  for n := 0 to SysArgCount do
    args[n] := SysArgStr(n);
  argCount := SysArgCount;

  if argCount = 0 then
    PrintHelp(EXIT_USAGE_ERROR);

  a := args[1];
  if (a = '-h') or (a = '--help') then
    PrintHelp(EXIT_OK)
  else if (a = '--version') or (a = '-V') then
  begin
    PrintVersion;
    Halt(EXIT_OK);
  end
  else if a = 'a' then opts.Command := cmdAdd
  else if a = 'x' then opts.Command := cmdExtract
  else if a = 't' then opts.Command := cmdTest
  else if a = 'info' then opts.Command := cmdInfo
  else if a = 'list' then opts.Command := cmdList
  else if a = 'bench' then opts.Command := cmdBench
  else if a = 'selftest' then opts.Command := cmdSelftest
  else if (a <> '') and (a[1] = '-') then
    UsageError('unknown option "' + a + '"' + Suggestion(a, KnownOptions))
  else
    UsageError('unknown command "' + a + '": a, x, t, info, list, bench or selftest' +
      Suggestion(a, KnownCommands));

  onlyFiles := False;
  i := 2;
  while i <= argCount do
  begin
    a := args[i];
    if onlyFiles or (a = '') or (a[1] <> '-') or (a = '-') then
    begin
      AddInput(opts, a);
      Inc(i);
      Continue;
    end;
    if a = '--' then
    begin
      onlyFiles := True;
      Inc(i);
      Continue;
    end;

    { Short forms are exact aliases of the long options; values are a separate
      argument, as with -o. }
    if (Length(a) = 2) and (a[2] in ['1'..'5']) then a := '--level=' + a[2]
    else if a = '-d' then a := '--dict'
    else if a = '-b' then a := '--block-size'
    else if a = '-s' then a := '--split'
    else if a = '-m' then a := '--metadata'
    else if a = '-i' then a := '--include'
    else if a = '-x' then a := '--exclude'
    else if a = '-D' then a := '--output-dir';

    if (a = '-h') or (a = '--help') then
      PrintHelp(EXIT_OK)
    else if (a = '--version') or (a = '-V') then
    begin
      PrintVersion;
      Halt(EXIT_OK);
    end
    else if (a = '-f') or (a = '--force') then opts.Force := True
    else if (a = '-n') or (a = '--dry-run') then opts.DryRun := True
    else if (a = '-q') or (a = '--quiet') then opts.Quiet := True
    else if a = '--no-progress' then
    begin
      opts.Progress := pmNever;
      opts.ProgressGiven := True;
    end
    else if MatchValue('--progress', v) then
    begin
      lv := LowerCase(v);
      if lv = 'auto' then
        opts.Progress := pmAuto
      else if lv = 'always' then
        opts.Progress := pmAlways
      else if lv = 'never' then
        opts.Progress := pmNever
      else
        UsageError('--progress: auto, always or never, not "' + v + '"');
      opts.ProgressGiven := True;
    end
    else if a = '--no-color' then opts.NoColor := True
    else if a = '--stats' then opts.Stats := True
    else if a = '--json' then opts.JsonOut := True
    else if a = '--no-verify' then opts.NoVerify := True
    else if a = '--no-sync' then opts.NoSync := True
    else if a = '--clean-temps' then opts.CleanTemps := True
    else if MatchValue('--split', v) then
    begin
      if not ParseSize(v, sv) then
        UsageError('--split: a size like 1K, 64M or 1G, not "' + v + '"');
      if (sv < SPLIT_MIN_SIZE) or (sv > SPLIT_MAX_SIZE) then
        UsageError('--split: must be ' + FormatSize(SPLIT_MIN_SIZE) + ' to ' +
          FormatSize(SPLIT_MAX_SIZE) + ', not "' + v + '"');
      opts.SplitSize := sv;
      opts.SplitGiven := True;
    end
    else if MatchValue('--include', v) then
    begin
      if not ValidateGlobPattern(v, errTmp) then
        UsageError('--include: ' + errTmp);
      AddInclude(opts, v);
    end
    else if MatchValue('--exclude', v) then
    begin
      if not ValidateGlobPattern(v, errTmp) then
        UsageError('--exclude: ' + errTmp);
      AddExclude(opts, v);
    end
    else if MatchValue('--metadata', v) then
    begin
      lv := LowerCase(v);
      if lv = 'none' then
        opts.MetadataMode := METADATA_NONE
      else if lv = 'basic' then
        opts.MetadataMode := METADATA_BASIC
      else if lv = 'full' then
        opts.MetadataMode := METADATA_FULL
      else
        UsageError('--metadata: none, basic or full, not "' + v + '"');
      opts.MetadataGiven := True;
    end
    else if a = '--solid' then
    begin
      opts.Solid := True;
      opts.SolidBlock := CONTAINER_SOLID_DEFAULT_BLOCK;
    end
    else if Copy(a, 1, 8) = '--solid=' then
    begin
      v := Copy(a, 9, MaxInt);
      if not ParseSize(v, sv) then
        UsageError('--solid: a block size like 16M or 256M, not "' + v + '"');
      if (sv < CONTAINER_SOLID_MIN_BLOCK) or (sv > CONTAINER_SOLID_MAX_BLOCK) then
        UsageError('--solid: the block size must be ' +
          FormatSize(CONTAINER_SOLID_MIN_BLOCK) + ' to ' +
          FormatSize(CONTAINER_SOLID_MAX_BLOCK) + ', not "' + v + '"');
      opts.Solid := True;
      opts.SolidBlock := sv;
    end
    else if a = '--no-metadata' then
    begin
      opts.MetadataMode := METADATA_NONE;
      opts.MetadataGiven := True;
    end

    else if a = '-o' then
    begin
      v := NextValue('-o');
      if v = '' then UsageError('-o needs a non-empty path');
      opts.OutputArg := v;
      opts.OutputGiven := True;
    end
    else if MatchValue('--output', v) then
    begin
      if v = '' then UsageError('--output needs a non-empty path');
      opts.OutputArg := v;
      opts.OutputGiven := True;
    end
    else if MatchValue('--output-dir', v) then
    begin
      if v = '' then UsageError('--output-dir needs a non-empty directory');
      opts.OutputDir := v;
      opts.OutputDirGiven := True;
    end
    else if a = '-th' then
      SetThreads('-th', NextValue('-th'))
    else if MatchValue('--threads', v) then
      SetThreads('--threads', v)
    else if MatchValue('--max-output', v) then
    begin
      if not ParseSize(v, sv) then
        UsageError('--max-output: a size like 256M, 1G or 0, not "' + v + '"');
      opts.MaxOutput := sv;
      opts.MaxOutputGiven := True;
    end
    else if a = '-r' then
      SetRuns('-r', NextValue('-r'))
    else if MatchValue('--runs', v) then
      SetRuns('--runs', v)

    else if MatchValue('--level', v) then
    begin
      SetIntOpt('--level', v, MIN_LEVEL, MAX_LEVEL, opts.Codec.Level);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--dict', v) then
    begin
      SetSizeOpt('--dict', v, MIN_DICT_SIZE, MAX_DICT_SIZE, opts.Codec.DictSize);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--block-size', v) then
    begin
      SetSizeOpt('--block-size', v, MIN_BLOCK_SIZE, MAX_BLOCK_SIZE, opts.Codec.BlockSize);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--lmode', v) then
    begin
      SetIntOpt('--lmode', v, 0, 1, opts.Codec.LMode);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--parser-paths', v) then
    begin
      SetIntOpt('--parser-paths', v, 1, MAX_PARSER_PATHS, opts.Codec.ParserPaths);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--ldmf', v) then
    begin
      SetBoolOpt('--ldmf', v, b);
      opts.Codec.LDMF := b;
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--ldmf-min-len', v) then
    begin
      SetIntOpt('--ldmf-min-len', v, MIN_LDMF_MIN_LEN, MAX_LDMF_MIN_LEN, opts.Codec.LDMFMinLen);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--ldmf-memory', v) then
    begin
      SetIntOpt('--ldmf-memory', v, MIN_LDMF_MEMORY, MAX_LDMF_MEMORY, opts.Codec.LDMFMemory);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--ldmf-parser', v) then
    begin
      SetIntOpt('--ldmf-parser', v, MIN_LDMF_PARSER, MAX_LDMF_PARSER, opts.Codec.LDMFParser);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--detect', v) then
    begin
      SetBoolOpt('--detect', v, b);
      opts.Codec.Detect := b;
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--oh', v) then
    begin
      SetIntOpt('--oh', v, MIN_OH, MAX_OH, opts.Codec.OH);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--os', v) then
    begin
      SetIntOpt('--os', v, 0, MAX_OH, opts.Codec.OS_);
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--fba', v) then
    begin
      SetIntOpt('--fba', v, 0, MAX_FBA, opts.Codec.FBA);
      opts.Codec.FBB := -1; { legacy -fba and -fbb are mutually exclusive }
      opts.Codec.AnyGiven := True;
    end
    else if MatchValue('--fbb', v) then
    begin
      SetIntOpt('--fbb', v, 0, MAX_FBB, opts.Codec.FBB);
      opts.Codec.FBA := -1;
      opts.Codec.AnyGiven := True;
    end

    else if a = '--rolz' then
    begin
      opts.Codec.Rolz := True;
      opts.Codec.AnyGiven := True;
    end

    else if a = '--osrep' then
    begin
      if srepGiven then
        UsageError('--osrep and --srep are mutually exclusive');
      if not MakeOsrepFilter('', False, fTmp, errTmp) then
        UsageError('--osrep: ' + errTmp);
      opts.Filter := fTmp;
      opts.FilterSet := True;
      osrepGiven := True;
    end
    else if (Copy(a, 1, 8) = '--osrep=') or (Copy(a, 1, 8) = '--osrep:') then
    begin
      v := Copy(a, 9, MaxInt);
      if srepGiven then
        UsageError('--osrep and --srep are mutually exclusive');
      if not MakeOsrepFilter(v, True, fTmp, errTmp) then
        UsageError('--osrep: ' + errTmp);
      opts.Filter := fTmp;
      opts.FilterSet := True;
      osrepGiven := True;
    end
    else if a = '--srep' then
    begin
      if osrepGiven then
        UsageError('--osrep and --srep are mutually exclusive');
      if not MakeSrepFilter('', False, fTmp, errTmp) then
        UsageError('--srep: ' + errTmp);
      opts.Filter := fTmp;
      opts.FilterSet := True;
      srepGiven := True;
    end
    else if (Copy(a, 1, 7) = '--srep=') or (Copy(a, 1, 7) = '--srep:') then
    begin
      v := Copy(a, 8, MaxInt);
      if osrepGiven then
        UsageError('--osrep and --srep are mutually exclusive');
      if not MakeSrepFilter(v, True, fTmp, errTmp) then
        UsageError('--srep: ' + errTmp);
      opts.Filter := fTmp;
      opts.FilterSet := True;
      srepGiven := True;
    end
    else if MatchValue('--srep-path', v) then
    begin
      if v = '' then
        UsageError('--srep-path needs a non-empty path');
      opts.SrepPath := v;
      opts.SrepPathGiven := True;
    end

    { Helpful refusals for glued or old-style spellings. }
    else if Copy(a, 1, 3) = '-th' then
      UsageError('"' + a + '": write -th N (separate value)')
    else if Copy(a, 1, 2) = '-o' then
      UsageError('"' + a + '": write -o PATH (separate value)')
    else if (Length(a) > 2) and (a[2] in ['d', 'b', 's']) and
            (a[3] in ['0'..'9', '=']) then
      UsageError('"' + a + '": write -' + a[2] + ' SIZE (separate value)')
    else if (Length(a) > 2) and (a[2] in ['m', 'i', 'x', 'D']) and (a[3] = '=') then
      UsageError('"' + a + '": write -' + a[2] + ' VALUE (separate value)')
    else
      UsageError('unknown option "' + a + '"' + Suggestion(a, KnownOptions));

    Inc(i);
  end;

  if (opts.InputCount = 0) and (opts.Command <> cmdSelftest) then
    UsageError('no input files');
  if (opts.Command = cmdSelftest) and (opts.InputCount > 0) then
    UsageError('selftest takes no input files');

  if opts.OutputGiven and opts.OutputDirGiven then
    UsageError('-o/--output and --output-dir are exclusive');
  if (opts.OutputGiven or opts.OutputDirGiven) and
     not (opts.Command in [cmdAdd, cmdExtract]) then
    UsageError('-o/--output-dir are for a and x');
  if opts.Force and not (opts.Command in [cmdAdd, cmdExtract]) then
    UsageError('-f/--force is for a and x');
  if opts.DryRun and not (opts.Command in [cmdAdd, cmdExtract]) then
    UsageError('-n/--dry-run is for a and x');
  if opts.NoVerify and (opts.Command <> cmdAdd) then
    UsageError('--no-verify is for a');
  if opts.NoSync and not (opts.Command in [cmdAdd, cmdExtract]) then
    UsageError('--no-sync is for a and x');
  if opts.CleanTemps and not (opts.Command in [cmdAdd, cmdExtract]) then
    UsageError('--clean-temps is for a and x');
  if opts.MaxOutputGiven and not (opts.Command in [cmdExtract, cmdTest]) then
    UsageError('--max-output is for x and t');
  if opts.ThreadsGiven and not (opts.Command in [cmdAdd, cmdExtract, cmdTest, cmdBench]) then
    UsageError('-th/--threads is for a, x, t and bench');
  if opts.Stats and not (opts.Command in [cmdAdd, cmdExtract, cmdTest]) then
    UsageError('--stats is for a, x and t');
  if opts.ProgressGiven and
     not (opts.Command in [cmdAdd, cmdExtract, cmdTest, cmdBench]) then
    UsageError('--progress/--no-progress is for a, x, t and bench');
  if opts.JsonOut and (opts.Command = cmdSelftest) then
    UsageError('--json is not for selftest');
  if opts.RunsGiven and (opts.Command <> cmdBench) then
    UsageError('-r/--runs is for bench');

  if opts.SplitGiven and (opts.Command <> cmdAdd) then
    UsageError('--split is for a');
  if opts.Codec.AnyGiven and (opts.Command <> cmdAdd) then
    UsageError('encoder parameter options are for a');
  if opts.FilterSet and (opts.Command <> cmdAdd) then
    UsageError('filter options --osrep/--srep are for a');
  if ((opts.IncludeCount > 0) or (opts.ExcludeCount > 0)) and
     not (opts.Command in [cmdAdd, cmdExtract]) then
    UsageError('entry selection options --include/--exclude are for a and x');
  if opts.Solid and (opts.Command <> cmdAdd) then
    UsageError('--solid is for a');
  if osrepGiven and srepGiven then
    UsageError('--osrep and --srep are mutually exclusive');
  if opts.SrepPathGiven and
     not (opts.Command in [cmdAdd, cmdExtract, cmdTest]) then
    UsageError('--srep-path is for a, x and t');
  if opts.MetadataGiven then
  begin
    if not (opts.Command in [cmdAdd, cmdExtract]) then
      UsageError('--metadata/--no-metadata are for a and x');
    if (opts.Command = cmdExtract) and (opts.MetadataMode <> METADATA_NONE) then
      UsageError('--metadata=basic|full is for a; x accepts --metadata=none/--no-metadata');
  end;
  if (opts.Command = cmdAdd) and (opts.MetadataMode <> METADATA_NONE) then
    for i := 0 to opts.InputCount - 1 do
      if EntryIsRegularFollowing(opts.Inputs[i]) and
         (opts.Filter.Kind = FILTER_NONE) then
        UsageError('--metadata needs a directory or filtered file input, not raw file "' +
          opts.Inputs[i] + '"');
  if (opts.Command = cmdAdd) and
     ((opts.IncludeCount > 0) or (opts.ExcludeCount > 0)) and
     (opts.Filter.Kind = FILTER_NONE) then
    for i := 0 to opts.InputCount - 1 do
      if EntryIsRegularFollowing(opts.Inputs[i]) then
        UsageError('--include/--exclude need a directory or filtered file input, not raw file "' +
          opts.Inputs[i] + '"');

  if (opts.Command = cmdAdd) and opts.Solid and
     (opts.Filter.Kind = FILTER_NONE) then
    for i := 0 to opts.InputCount - 1 do
      if EntryIsRegularFollowing(opts.Inputs[i]) then
        UsageError('--solid needs a directory or filtered file input, not raw file "' +
          opts.Inputs[i] + '"');

  if opts.Codec.OS_ >= 0 then
  begin
    effOH := opts.Codec.OH;
    if effOH < 0 then effOH := DEFAULT_OH;
    if opts.Codec.OS_ > effOH then
      UsageError('--os must be 0..' + IntToStr(effOH) + ' (--oh=' + IntToStr(effOH) + ')');
  end;

  { Streaming paths: "-" input means stdin, "-o -" means stdout.  Keep the
    policy strict: stdin cannot be mixed with file inputs (or repeated), and
    a/x require an explicit output for stdin.  Raw streams only reach stdout;
    container/filter output and --json cannot share the binary stdout. }
  if opts.OutputDirGiven and (opts.OutputDir = '-') then
    UsageError('--output-dir cannot be "-"; use -o - for stdout');
  stdinUsed := False;
  for i := 0 to opts.InputCount - 1 do
    if opts.Inputs[i] = '-' then
    begin
      if stdinUsed or (opts.InputCount > 1) then
        UsageError('"-" (stdin) cannot be combined with other inputs');
      stdinUsed := True;
    end;
  if stdinUsed then
  begin
    if (opts.Command in [cmdAdd, cmdExtract]) and
       not (opts.OutputGiven or opts.OutputDirGiven) then
      UsageError('stdin input "-" requires -o PATH, -o -, or --output-dir');
    if (opts.Command = cmdAdd) and
       (opts.FilterSet or (opts.Filter.Kind <> FILTER_NONE) or
        (opts.IncludeCount > 0) or (opts.ExcludeCount > 0)) then
      UsageError('stdin input "-" cannot be used with container filters or --include/--exclude');
    if (opts.Command = cmdAdd) and opts.Solid then
      UsageError('--solid needs a directory or filtered file input, not stdin "-"');
    if (opts.Command = cmdAdd) and opts.MetadataGiven and
       (opts.MetadataMode <> METADATA_NONE) then
      UsageError('--metadata=basic|full needs a directory or filtered file input, not stdin "-"');
  end;
  if opts.OutputGiven and (opts.OutputArg = '-') then
  begin
    if opts.InputCount > 1 then
      UsageError('-o - (stdout) requires a single input');
    if opts.JsonOut then
      UsageError('--json cannot be combined with stdout output (-o -)');
    if opts.SplitGiven then
      UsageError('--split output cannot be written to stdout (-o -); use a file base or --output-dir');
    if opts.Command = cmdAdd then
    begin
      if opts.FilterSet or (opts.Filter.Kind <> FILTER_NONE) or opts.Solid or
         (opts.IncludeCount > 0) or (opts.ExcludeCount > 0) then
        UsageError('container output cannot be written to stdout (-o -)');
      for i := 0 to opts.InputCount - 1 do
        if (opts.Inputs[i] <> '-') and EntryIsDirectory(opts.Inputs[i]) then
          UsageError('container output cannot be written to stdout (-o -): input is a directory');
    end;
  end;

  if opts.OutputGiven and (opts.InputCount > 1) then
    if not (EndsWithSeparator(opts.OutputArg) or DirectoryExists(opts.OutputArg)) then
      UsageError('-o with several inputs must name a directory');
end;

end.
