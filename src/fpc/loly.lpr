{
  loly -- open-source reconstruction of the lolz v22c4b compressor.
  Modern CLI/safety layer in FreePascal; codec hot paths in C (src/c/).
}
program loly;

{$mode objfpc}{$H+}

{ Safety checks are mandatory: range, overflow, stack, I/O and assertions. }
{$ifopt R-}{$fatal loly: range checks ($R+) are mandatory}{$endif}
{$ifopt Q-}{$fatal loly: overflow checks ($Q+) are mandatory}{$endif}

uses
  {$ifdef UNIX} cthreads, {$endif}
  SysUtils, loly_defs, loly_util, loly_cli, loly_commands, loly_sys;

var
  opts: TOptions;
  code: Integer;
begin
  code := EXIT_OK;
  try
    InitOptions(opts);
    ParseArgs(opts);
    InstallSignalHandlers;
    code := RunCommand(opts);
    CleanupAllTemps;
  except
    on E: Exception do
    begin
      CleanupAllTemps;
      ErrorLine('internal error: ' + E.ClassName + ': ' + E.Message);
      code := EXIT_INTERNAL_ERROR;
    end;
  end;
  Flush(Output);
  Flush(StdErr);
  Halt(code);
end.
