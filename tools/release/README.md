# Release staging tooling

`make_release.sh` builds (unless `--no-build`) and stages the six loly
binaries plus downloadable archives and `SHA256SUMS` under `dist/`:

- Linux x86_64 full binary (decode + encode), Linux x86/x64 decoder-only;
- Windows x86_64 full binary (decode + encode), Windows x86/x64 decoder-only;
- `loly-<version>-linux.tar.gz` and `loly-<version>-windows.zip` with
  `README.md`, `NEWS`, `LICENSE`, `docs/CLI.md`, `docs/CONTAINER.md`,
  `docs/SREP.md`, `docs/PLATFORMS.md`, bundled OSREP license/attribution
  (`licenses/OSREP-*`) and the platform binaries.

Usage:

```sh
tools/release/make_release.sh            # build all targets and stage dist/
tools/release/make_release.sh --no-build # package existing build/ artifacts
```

The version defaults to `LOLY_VERSION` in `src/fpc/loly_defs.pas`.  All
targets, including the i386 decoder-only builds, must be available as
described in `docs/PLATFORMS.md`.  The `dist/` directory is generated output
and is not tracked in git.
