# Release staging and reproducibility tooling

`make_release.sh` builds (unless `--no-build`) and stages the six loly
binaries plus downloadable archives and `SHA256SUMS` under `dist/` (or the
directory selected with `--dist DIR`):

- Linux x86_64 full binary (decode + encode), Linux x86/x64 decoder-only;
- Windows x86_64 full binary (decode + encode), Windows x86/x64 decoder-only;
- `loly-<version>-linux.tar.gz` and `loly-<version>-windows.zip` with
  `README.md`, `NEWS`, `LICENSE`, `docs/CLI.md`, `docs/CONTAINER.md`,
  `docs/SREP.md`, `docs/API.md`, `docs/PLATFORMS.md`, bundled OSREP license/attribution
  (`licenses/OSREP-*`) and the platform binaries;
- in both archives the shared libraries (`lib/x86_64` full, `lib/x86`
  decoder-only, checksums in `lib/SHA256SUMS`) and the C headers (`include/`);
  the Windows one also carries `licenses/MINGW-W64-RUNTIME.txt`.

Usage:

```sh
tools/release/make_release.sh                         # build all targets and stage dist/
tools/release/make_release.sh --no-build              # package existing build/ artifacts
tools/release/make_release.sh --no-build --dist /tmp/out
tools/release/make_release.sh 0.5.2 --dist /tmp/out   # explicit version + output dir
```

The version defaults to `LOLY_VERSION` in `src/fpc/loly_defs.pas`.  All
targets, including the i386 decoder-only builds, must be available as
described in `docs/PLATFORMS.md`.  The `dist/` directory is generated output
and is not tracked in git.  `--dist` refuses `/` and is intended for safe
dry-runs to a scratch directory.

## Reproducible packaging

`SOURCE_DATE_EPOCH` (default `1797811200` = 2026-12-21T00:00:00Z) controls
every timestamp in the staged archives and is exported to `make` when
building:

- staged files/directories are normalized to `644`/`755` (binaries `755`) and
  touched to `@SOURCE_DATE_EPOCH`;
- `loly-<version>-linux.tar.gz` is a sorted GNU tar stream
  (`--sort=name --format=gnu --mtime=@$SOURCE_DATE_EPOCH --owner=0
  --group=0 --numeric-owner`) through `gzip -9 -n` (zero gzip MTIME and no
  stored name);
- `loly-<version>-windows.zip` is created from a sorted file list with
  `zip -X -q -D -@` (ZIP DOS timestamps are limited to 1980-2107, so keep
  `SOURCE_DATE_EPOCH` in that range; `-X` strips extra attributes);
- `SHA256SUMS` uses a fixed, deterministic artifact order under `LC_ALL=C`.

`check_repro.sh` verifies reproducible builds and packaging:

```sh
tools/release/check_repro.sh                 # default: linux-x64 + windows-x64, two clean paths
tools/release/check_repro.sh --all           # + decoder-only, x86, static Linux targets
tools/release/check_repro.sh --release       # also compare archives/SHA256SUMS in two temp paths
tools/release/check_repro.sh --release linux-x64  # rebuild only linux-x64, plus packaging check
```

Each selected target is built from a clean source copy in two different
absolute paths with the same `SOURCE_DATE_EPOCH`; digests must match
byte-for-byte.  `--release` requires the six normal `build/` artifacts and the four shared
libraries (`make lib-shared`) and
runs `make_release.sh --no-build --dist DIR` twice in different paths.
`--keep` keeps the temporary work directory for inspection.  The Makefile
targets are `make check_repro` and `make check_static` (static Linux x64
binaries); see `docs/PLATFORMS.md` for details and limitations.
