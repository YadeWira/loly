# Reparse points on real Windows (NTFS): a junction is a link, a reparse point
# that is no name surrogate is an ordinary file or directory, and one that
# cannot be read is an error naming it.  Run by hand on a Windows machine:
#   pwsh -File reparse_win.ps1 C:\path\to\loly.exe
param([Parameter(Mandatory)][string]$Loly)
$ErrorActionPreference = 'Stop'
$Loly = (Resolve-Path $Loly).Path

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class Reparse {
  [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern SafeFileHandle CreateFileW(string name, uint access, uint share,
    IntPtr sa, uint disposition, uint flags, IntPtr template);
  [DllImport("kernel32", SetLastError = true)]
  static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inBuf,
    int inLen, IntPtr outBuf, int outLen, out int returned, IntPtr overlapped);
  // a third-party (GUID) reparse point with a tag no filter driver handles
  public static void Set(string path, uint tag) {
    var buf = new byte[28];
    BitConverter.GetBytes(tag).CopyTo(buf, 0);
    BitConverter.GetBytes((ushort)4).CopyTo(buf, 4);
    new Guid("6f3f3a41-2f0e-4c57-9d0a-5e7b1c0a9d11").ToByteArray().CopyTo(buf, 8);
    // OPEN_EXISTING, BACKUP_SEMANTICS | OPEN_REPARSE_POINT
    using (var h = CreateFileW(path, 0x40000000, 7, IntPtr.Zero, 3,
                               0x02200000, IntPtr.Zero)) {
      int n;
      if (h.IsInvalid || !DeviceIoControl(h, 0x900A4, buf, buf.Length,
                                          IntPtr.Zero, 0, out n, IntPtr.Zero))
        throw new Win32Exception(Marshal.GetLastWin32Error());
    }
  }
}
'@

$work = Join-Path $env:TEMP "loly-reparse-$PID"
$script:fails = 0
function Check($what, $ok) {
  if (-not $ok) { $script:fails++; Write-Host "FAIL: $what`n  $script:out" }
}
function Run { $script:out = (& $Loly @args 2>&1 | Out-String); $script:rc = $LASTEXITCODE }

New-Item -ItemType Directory "$work\in\sub", "$work\other" | Out-Null
Set-Location $work
try {
  Set-Content in\plain 'plain'
  Set-Content in\sub\f 'in a subdirectory'
  Set-Content other\behind 'behind the junction'
  New-Item -ItemType Junction -Path in\junction -Target "$work\other" | Out-Null

  Run a in -o j.llyc
  Check 'junction: exit' ($rc -eq 0)
  Check 'junction: skipped as a link' ($out -match 'skipping symlink "junction"')
  Run x j.llyc -o xj
  Check 'junction: not followed' (-not (Test-Path xj\junction))

  # extraction never writes through a junction
  Run a in\sub -o s.llyc
  New-Item -ItemType Directory dest, target | Out-Null
  New-Item -ItemType Junction -Path dest\s -Target "$work\target" | Out-Null
  Run x s.llyc -o dest\s -f
  Check 'extract into junction: refused' ($rc -ne 0)
  Check 'extract into junction: target untouched' (-not (Get-ChildItem target))
  [IO.Directory]::Delete("$work\dest\s")

  # no surrogate bit and no driver: the file cannot be opened
  Set-Content in\custom 'x'
  [Reparse]::Set("$work\in\custom", 0x00001234)
  foreach ($solid in @(), @('--solid')) {
    Remove-Item u.llyc -ErrorAction Ignore
    Run a in @solid -o u.llyc
    Check "unreadable file $solid : exit" ($rc -eq 1)
    Check "unreadable file $solid : named" (($out -match 'custom') -and ($out -match '0x00001234'))
    Check "unreadable file $solid : nothing published" (-not (Test-Path u.llyc))
  }
  Run a in\custom -o c.lly
  Check 'unreadable single file: exit' ($rc -eq 1)
  Run a in --exclude=custom -o e.llyc
  Check 'unreadable file excluded: exit' ($rc -eq 0)
  Remove-Item -Force in\custom

  # a surrogate tag other than symlink and junction is a link too
  Set-Content in\surrogate 'x'
  [Reparse]::Set("$work\in\surrogate", 0x20001234)
  Run a in -o g.llyc
  Check 'other surrogate: skipped as a link' (($rc -eq 0) -and ($out -match 'skipping symlink "surrogate"'))
  Remove-Item -Force in\surrogate

  # directory bit (0x10000000): a custom point may sit on a non-empty directory
  [Reparse]::Set("$work\in\sub", 0x10001234)
  Remove-Item d.llyc -ErrorAction Ignore
  Run a in -o d.llyc
  if ($rc -eq 0) {
    Run x d.llyc -o xd
    Check 'reparse directory: content archived' (Test-Path xd\sub\f)
  } else {
    Check 'reparse directory: named' ($out -match 'sub')
    Check 'reparse directory: nothing published' (-not (Test-Path d.llyc))
  }
  Write-Host "reparse directory: rc=$rc"
}
finally {
  Set-Location $env:TEMP
  cmd /c rmdir /s /q $work
}
Write-Host "reparse_win: $script:fails failure(s)"
exit [int]($script:fails -ne 0)
