# loly build system: FreePascal safety/CLI layer + C codec core.
#
#   make                    release build -> build/loly (decoder + encoder)
#   make debug              debug build   -> build/loly (separate objects/units)
#   make windows-x64        Win64 build   -> build/windows-x64/loly.exe
#   make linux-x86          Linux i386 decoder-only -> build/linux-x86/loly
#   make windows-x86        Win32 decoder-only      -> build/windows-x86/loly.exe
#   make linux-x64-decoder  Linux x64 decoder-only  -> build/linux-x64-decoder/loly
#   make windows-x64-decoder Win64 decoder-only     -> build/windows-x64-decoder/loly.exe
#   make static-linux-x64   static Linux x64 full   -> build/static-linux-x64/loly
#   make static-linux-x64-decoder static Linux x64 decoder-only -> build/static-linux-x64-decoder/loly
#   make static-linux-x86   static Linux i386 decoder-only -> build/static-linux-x86/loly
#   make lib-shared         the four shared libraries (libloly.so, loly.dll):
#                           x64 full, x86 decoder-only
#   make check_shared       build them and load and use each (Wine for the DLLs)
#   make check              build and run tests/cli/cli_smoke.sh
#   make check_repro        rebuild in two clean paths and compare SHA-256
#   make check_static       verify static Linux x64 binaries (file/ldd/selftest)
#
# Reproducible builds: SOURCE_DATE_EPOCH defaults to 1797811200
# (2026-12-21T00:00:00Z) and is exported for compilers/packaging; release C
# objects use -ffile-prefix-map/-fdebug-prefix-map/-fno-ident and release FPC
# targets pass -Xs explicitly (Windows PE: -k-static, timestamp zero).
#
# Requirements: FreePascal 3.2.4, gcc (C99), POSIX make/shell. No external
# libraries. Every src/c/*.c (except the decoder-only encoder stub) and
# src/c/dec/*.c is
# compiled and linked automatically into the full build.
# tools/toolchain/setup_fpc.sh installs FreePascal 3.2.4 with every RTL the
# targets need under LOLY_FPC_TOOLCHAIN (default
# ~/.local/share/loly/fpc-3.2.4).  When that directory has no compiler, `fpc`
# from PATH is used.  Either way the version must be FPC_VERSION.
# Win64 cross build also needs x86_64-w64-mingw32-gcc and the mingw-w64
# import/static libraries (kernel32, msvcrt, mingwex, libgcc).  Override
# WIN_CC/WIN_FPC if needed.
# 32-bit decoder-only targets use the toolchain's ppc386 (override
# X86_FPC/X86_LINUX_RTL/X86_WIN32_RTL/X86_CC/X86_WIN_CC), see
# tools/toolchain/README.md and docs/PLATFORMS.md.  Decoder-only targets compile a
# subset of src/c with -DLOLY_DECODER_ONLY and FPC with -dLOLY_DECODER_ONLY
# (no encoder modules, no winpthreads).  Static Linux targets also need the
# static libc/libgcc archives (libc6-dev / gcc-multilib for i386) and link
# with GNU ld --no-pie via FPC -Xt.

CC      ?= gcc
AR      ?= ar

FPC_VERSION         ?= 3.2.4
LOLY_FPC_TOOLCHAIN  ?= $(HOME)/.local/share/loly/fpc-$(FPC_VERSION)
ifneq ($(wildcard $(LOLY_FPC_TOOLCHAIN)/bin/fpc),)
FPC     ?= $(LOLY_FPC_TOOLCHAIN)/bin/fpc
else
FPC     ?= fpc
endif
BUILD   ?= build
SRC     ?= src

# Fixed default timestamp for reproducible builds; override in the environment
# (the release script uses the same default).
SOURCE_DATE_EPOCH ?= 1797811200
export SOURCE_DATE_EPOCH
# Normalize source paths in C debug info/__FILE__ and drop GCC .ident comment.
REPRO_CFLAGS := -ffile-prefix-map=$(CURDIR)=. -fdebug-prefix-map=$(CURDIR)=. \
                -fno-ident

WIN_CC  ?= x86_64-w64-mingw32-gcc
WIN_FPC ?= $(FPC)

# i386 compiler and RTL units (from the same toolchain directory).
X86_FPC_LIB    := $(LOLY_FPC_TOOLCHAIN)/lib/fpc/$(FPC_VERSION)
X86_FPC        ?= $(X86_FPC_LIB)/ppc386
X86_LINUX_RTL  ?= $(X86_FPC_LIB)/units/i386-linux/rtl
X86_WIN32_RTL  ?= $(X86_FPC_LIB)/units/i386-win32/rtl
X86_CC         ?= gcc
X86_WIN_CC     ?= i686-w64-mingw32-gcc

FPC_SRC   := $(SRC)/fpc
OSREP_DIR := contrib/osrep
C_SRC     := $(SRC)/c
FPC_MAIN  := $(FPC_SRC)/loly.lpr
FPC_UNITS := $(wildcard $(FPC_SRC)/*.pas)
# Full build: every C module except the decoder-only encoder stub.
# The decoder core lives in $(C_SRC)/dec (see its README.md).
DEC_CORE  := $(wildcard $(C_SRC)/dec/*.c)
C_FILES   := $(filter-out $(C_SRC)/loly_dec_only.c,$(wildcard $(C_SRC)/*.c)) \
             $(DEC_CORE)
# Decoder-only build: decoder modules + the tiny loly_encode stub.
C_DEC_ONLY_FILES := $(addprefix $(C_SRC)/, \
  loly_dec.c loly_dec_only.c lolz_sha256.c) $(DEC_CORE)
C_HEADERS := $(wildcard $(C_SRC)/*.h $(C_SRC)/dec/*.h $(C_SRC)/dec/*.inc)

# Select the mode before the conditionals below.  `make debug` recurses with
# MODE=debug; `make` and `make release` build MODE=release.
MODE := release
ifeq ($(filter debug,$(MAKECMDGOALS)),debug)
MODE := debug
endif

OUT := $(BUILD)/loly

C_WARN := -Wall -Wextra -Wpedantic -Wshadow -Wstrict-prototypes \
          -Wmissing-prototypes -Wold-style-definition

ifeq ($(MODE),debug)
  OBJ_DIR       := $(BUILD)/debug/obj
  FPC_UNIT_DIR  := $(BUILD)/debug/fpc
  CFLAGS        := -std=c99 -O0 -g3 -DDEBUG $(C_WARN) $(REPRO_CFLAGS) -Isrc/c
  FPCFLAGS      := -Mobjfpc -Sh -O- -gl -Cr -Co -Ct -Ci -Sa -dLOLY_DEBUG
else
  OBJ_DIR       := $(BUILD)/release/obj
  FPC_UNIT_DIR  := $(BUILD)/release/fpc
  CFLAGS        := -std=c99 -O3 -g -DNDEBUG $(C_WARN) -fno-strict-aliasing \
                   -fstack-protector-strong -D_FORTIFY_SOURCE=2 $(REPRO_CFLAGS) -Isrc/c
  FPCFLAGS      := -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs
endif

# The bundled OSREP native objects cover Linux/Windows x86, x86_64 and
# Linux arm64; other hosts (macOS) use the equivalent pure-Pascal units.
HOST_OS := $(shell uname -s 2>/dev/null)
ifeq ($(HOST_OS),Darwin)
  FPCFLAGS += -dOSREP_NO_NATIVE
endif

C_OBJS := $(patsubst $(C_SRC)/%.c,$(OBJ_DIR)/%.o,$(C_FILES))
LINK_OBJS := $(foreach o,$(C_OBJS),-k$(o))

# Win64 cross build: separate objects/units/output under build/windows-x64/.
WIN_BUILD    := $(BUILD)/windows-x64
WIN_OBJ_DIR  := $(WIN_BUILD)/obj
WIN_UNIT_DIR := $(WIN_BUILD)/fpc
WIN_OBJS_INC := $(WIN_BUILD)/loly_win_objs.inc
WIN_C_OBJS   := $(patsubst $(C_SRC)/%.c,$(WIN_OBJ_DIR)/%.o,$(C_FILES))
# -mcmodel=small avoids GCC .rdata$.refptr COMDAT pointer slots that the FPC
# internal linker does not retain; __USE_MINGW_ANSI_STDIO=0 uses msvcrt's
# C99 vsnprintf wrapper without pulling extra mingwex/atexit dependencies.
WIN_CFLAGS   := -std=c99 -O3 -g -DNDEBUG $(C_WARN) -fno-strict-aliasing \
                -mcmodel=small -D__USE_MINGW_ANSI_STDIO=0 $(REPRO_CFLAGS) -Isrc/c
WIN_LIBDIR   := $(dir $(shell $(WIN_CC) -print-file-name=libkernel32.a))
WIN_GCCLIBDIR := $(dir $(shell $(WIN_CC) -print-file-name=libgcc.a))
# -k-static: static libgcc/import libraries only (no mingw runtime DLLs);
# -k--no-insert-timestamp: deterministic PE COFF timestamp (FPC writes 0).
WIN_FPCFLAGS := -Twin64 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs \
                -k-static -k--no-insert-timestamp \
                -Fu$(FPC_SRC) -Fu$(OSREP_DIR) -FU$(WIN_UNIT_DIR) -FE$(WIN_BUILD) \
                -Fi$(WIN_BUILD) -Fl$(WIN_LIBDIR) -Fl$(WIN_GCCLIBDIR)

# ---- Linux i386 decoder-only (ELF32) --------------------------------------
X86_BUILD     := $(BUILD)/linux-x86
X86_OBJ_DIR   := $(X86_BUILD)/obj
X86_UNIT_DIR  := $(X86_BUILD)/fpc
X86_C_OBJS    := $(patsubst $(C_SRC)/%.c,$(X86_OBJ_DIR)/%.o,$(C_DEC_ONLY_FILES))
X86_LINK_OBJS := $(foreach o,$(X86_C_OBJS),-k$(o))
X86_CFLAGS    := -m32 -std=c99 -O3 -g -DNDEBUG -DLOLY_DECODER_ONLY $(C_WARN) \
                 -fno-strict-aliasing -fstack-protector-strong \
                 -D_FORTIFY_SOURCE=2 $(REPRO_CFLAGS) -Isrc/c
X86_LIBGCCDIR := $(dir $(shell $(X86_CC) -m32 -print-libgcc-file-name))
X86_FPCFLAGS  := -n -Tlinux -Pi386 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa \
                 -Xs -dLOLY_DECODER_ONLY -Fu$(X86_LINUX_RTL) -Fu$(FPC_SRC) -Fu$(OSREP_DIR) \
                 -FU$(X86_UNIT_DIR) -FE$(X86_BUILD)

# ---- Windows i386 decoder-only (PE32) -------------------------------------
# -Xs strips COFF symbols: FPC 3.2.x's internal PE linker otherwise crashes
# (EAccessViolation) while writing symbols for the i386 C objects.
WINX_BUILD    := $(BUILD)/windows-x86
WINX_OBJ_DIR  := $(WINX_BUILD)/obj
WINX_UNIT_DIR := $(WINX_BUILD)/fpc
WINX_OBJS_INC := $(WINX_BUILD)/loly_win_objs.inc
WINX_C_OBJS   := $(patsubst $(C_SRC)/%.c,$(WINX_OBJ_DIR)/%.o,$(C_DEC_ONLY_FILES))
WINX_CFLAGS   := -std=c99 -O3 -g -DNDEBUG -DLOLY_DECODER_ONLY $(C_WARN) \
                 -fno-strict-aliasing -D__USE_MINGW_ANSI_STDIO=0 $(REPRO_CFLAGS) -Isrc/c
WINX_LIBDIR   := $(dir $(shell $(X86_WIN_CC) -print-file-name=libkernel32.a))
WINX_GCCLIBDIR := $(dir $(shell $(X86_WIN_CC) -print-file-name=libgcc.a))
WINX_FPCFLAGS := -n -Twin32 -Pi386 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa \
                 -Xs -k-static -k--no-insert-timestamp \
                 -dLOLY_DECODER_ONLY -Fu$(X86_WIN32_RTL) -Fu$(FPC_SRC) -Fu$(OSREP_DIR) \
                 -FU$(WINX_UNIT_DIR) -FE$(WINX_BUILD) -Fi$(WINX_BUILD) \
                 -Fl$(WINX_LIBDIR) -Fl$(WINX_GCCLIBDIR)

# ---- Linux x64 decoder-only (host toolchain) ------------------------------
LX64D_BUILD    := $(BUILD)/linux-x64-decoder
LX64D_OBJ_DIR  := $(LX64D_BUILD)/obj
LX64D_UNIT_DIR := $(LX64D_BUILD)/fpc
LX64D_C_OBJS   := $(patsubst $(C_SRC)/%.c,$(LX64D_OBJ_DIR)/%.o,$(C_DEC_ONLY_FILES))
LX64D_LINK_OBJS := $(foreach o,$(LX64D_C_OBJS),-k$(o))
LX64D_CFLAGS   := -std=c99 -O3 -g -DNDEBUG -DLOLY_DECODER_ONLY $(C_WARN) \
                  -fno-strict-aliasing -fstack-protector-strong \
                  -D_FORTIFY_SOURCE=2 $(REPRO_CFLAGS) -Isrc/c
LX64D_FPCFLAGS := -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs \
                  -dLOLY_DECODER_ONLY \
                  -Fu$(FPC_SRC) -Fu$(OSREP_DIR) -FU$(LX64D_UNIT_DIR) -FE$(LX64D_BUILD)

# ---- Windows x64 decoder-only (cross build) -------------------------------
WX64D_BUILD    := $(BUILD)/windows-x64-decoder
WX64D_OBJ_DIR  := $(WX64D_BUILD)/obj
WX64D_UNIT_DIR := $(WX64D_BUILD)/fpc
WX64D_OBJS_INC := $(WX64D_BUILD)/loly_win_objs.inc
WX64D_C_OBJS   := $(patsubst $(C_SRC)/%.c,$(WX64D_OBJ_DIR)/%.o,$(C_DEC_ONLY_FILES))
WX64D_CFLAGS   := $(WIN_CFLAGS) -DLOLY_DECODER_ONLY
WX64D_FPCFLAGS := -Twin64 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs \
                 -k-static -k--no-insert-timestamp \
                 -dLOLY_DECODER_ONLY -Fu$(FPC_SRC) -Fu$(OSREP_DIR) -FU$(WX64D_UNIT_DIR) \
                 -FE$(WX64D_BUILD) -Fi$(WX64D_BUILD) \
                 -Fl$(WIN_LIBDIR) -Fl$(WIN_GCCLIBDIR)

# ---- Static Linux x64 full -------------------------------------------------
# Fully static (FPC RTL + C codec + libc.a) non-PIE ELF.  glibc 2.34+ static
# startup references _dl_relocate_static_pie (normally supplied by crt1.o);
# FPC uses its own si_c.o, so a tiny generated stub defines it.
SLX64_BUILD    := $(BUILD)/static-linux-x64
SLX64_OBJ_DIR  := $(SLX64_BUILD)/obj
SLX64_UNIT_DIR := $(SLX64_BUILD)/fpc
SLX64_C_OBJS   := $(patsubst $(C_SRC)/%.c,$(SLX64_OBJ_DIR)/%.o,$(C_FILES))
SLX64_LINK_OBJS := $(foreach o,$(SLX64_C_OBJS),-k$(o))
SLX64_STUB_O   := $(SLX64_BUILD)/static_stub.o
SLX64_CFLAGS   := -std=c99 -O3 -g -DNDEBUG $(C_WARN) \
                  -fno-strict-aliasing -fstack-protector-strong \
                  -D_FORTIFY_SOURCE=2 -fno-pie $(REPRO_CFLAGS) -Isrc/c
SLX64_FPCFLAGS := -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs -dOSREP_NO_THREADS \
                  -Fu$(FPC_SRC) -Fu$(OSREP_DIR) -FU$(SLX64_UNIT_DIR) \
                  -FE$(SLX64_BUILD)

# ---- Static Linux x64 decoder-only ----------------------------------------
SLX64D_BUILD    := $(BUILD)/static-linux-x64-decoder
SLX64D_OBJ_DIR  := $(SLX64D_BUILD)/obj
SLX64D_UNIT_DIR := $(SLX64D_BUILD)/fpc
SLX64D_C_OBJS   := $(patsubst $(C_SRC)/%.c,$(SLX64D_OBJ_DIR)/%.o,$(C_DEC_ONLY_FILES))
SLX64D_LINK_OBJS := $(foreach o,$(SLX64D_C_OBJS),-k$(o))
SLX64D_STUB_O   := $(SLX64D_BUILD)/static_stub.o
SLX64D_CFLAGS   := -std=c99 -O3 -g -DNDEBUG -DLOLY_DECODER_ONLY $(C_WARN) \
                   -fno-strict-aliasing -fstack-protector-strong \
                   -D_FORTIFY_SOURCE=2 -fno-pie $(REPRO_CFLAGS) -Isrc/c
SLX64D_FPCFLAGS := -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs \
                   -dLOLY_DECODER_ONLY -dOSREP_NO_THREADS \
                   -Fu$(FPC_SRC) -Fu$(OSREP_DIR) -FU$(SLX64D_UNIT_DIR) \
                   -FE$(SLX64D_BUILD)

# ---- Static Linux i386 decoder-only ---------------------------------------
# i386 glibc static startup also needs crti.o/crtn.o (_init/_fini), which
# FPC's generated link script does not include for this target.
SX86_BUILD    := $(BUILD)/static-linux-x86
SX86_OBJ_DIR  := $(SX86_BUILD)/obj
SX86_UNIT_DIR := $(SX86_BUILD)/fpc
SX86_C_OBJS   := $(patsubst $(C_SRC)/%.c,$(SX86_OBJ_DIR)/%.o,$(C_DEC_ONLY_FILES))
SX86_LINK_OBJS := $(foreach o,$(SX86_C_OBJS),-k$(o))
SX86_STUB_O   := $(SX86_BUILD)/static_stub.o
SX86_CRTI     := $(shell $(X86_CC) -m32 -print-file-name=crti.o)
SX86_CRTN     := $(shell $(X86_CC) -m32 -print-file-name=crtn.o)
SX86_CFLAGS   := -m32 -std=c99 -O3 -g -DNDEBUG -DLOLY_DECODER_ONLY $(C_WARN) \
                 -fno-strict-aliasing -fstack-protector-strong \
                 -D_FORTIFY_SOURCE=2 -fno-pie $(REPRO_CFLAGS) -Isrc/c
SX86_FPCFLAGS := -n -Tlinux -Pi386 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa -Xs \
                 -dLOLY_DECODER_ONLY -dOSREP_NO_THREADS -Fu$(X86_LINUX_RTL) -Fu$(FPC_SRC) -Fu$(OSREP_DIR) \
                 -FU$(SX86_UNIT_DIR) -FE$(SX86_BUILD)

# Plain `make` builds the release, whatever targets come first below.
.DEFAULT_GOAL := all

.PHONY: check-win-console
check-win-console: windows-x64
	python3 tests/cli/win_console.py $(WIN_BUILD)/loly.exe

.PHONY: all release debug windows-x64 linux-x86 windows-x86 \
        linux-x64-decoder windows-x64-decoder \
        static-linux-x64 static-linux-x64-decoder static-linux-x86 \
        clean check check_repro check_static _build FORCE \
        check-fpc check-fpc-win check-fpc-x86 \
        lib lib-linux-x64 lib-linux-x64-decoder lib-decoder examples \
        lib-shared lib-shared-linux-x64 lib-shared-linux-x86 \
        lib-shared-windows-x64 lib-shared-windows-x86 check_shared

all: release

# Refuse to build with any other compiler version.
# $(call fpc_version_check,compiler)
define fpc_version_check
	@v=$$($(1) -iV 2>/dev/null) || v="not found"; \
	if [ "$$v" != "$(FPC_VERSION)" ]; then \
	  echo "ERROR: FreePascal $(FPC_VERSION) required, '$(1)' is: $$v" >&2; \
	  echo "Run tools/toolchain/setup_fpc.sh (or set LOLY_FPC_TOOLCHAIN / FPC=...)." >&2; \
	  exit 1; \
	fi
endef

check-fpc:
	$(call fpc_version_check,$(FPC))
check-fpc-win:
	$(call fpc_version_check,$(WIN_FPC))
check-fpc-x86:
	$(call fpc_version_check,$(X86_FPC))

release:
	@$(MAKE) --no-print-directory MODE=release _build

debug:
	@$(MAKE) --no-print-directory MODE=debug _build

_build: $(C_OBJS) | check-fpc
	@test -d "$(OBJ_DIR)" || mkdir -p "$(OBJ_DIR)"
	@test -d "$(FPC_UNIT_DIR)" || mkdir -p "$(FPC_UNIT_DIR)"
	@test -d "$(BUILD)" || mkdir -p "$(BUILD)"
	$(FPC) $(FPCFLAGS) -Fu$(FPC_SRC) -Fu$(OSREP_DIR) -FU$(FPC_UNIT_DIR) -FE$(BUILD) \
	  -o$(OUT) $(LINK_OBJS) $(FPC_MAIN)

$(OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) $(CFLAGS) -c $< -o $@

windows-x64: $(WIN_C_OBJS) $(WIN_OBJS_INC) | check-fpc-win
	@test -d "$(WIN_UNIT_DIR)" || mkdir -p "$(WIN_UNIT_DIR)"
	@test -d "$(WIN_BUILD)" || mkdir -p "$(WIN_BUILD)"
	@rm -f "$(WIN_BUILD)/loly.exe"
	$(WIN_FPC) $(WIN_FPCFLAGS) -o$(WIN_BUILD)/loly.exe $(FPC_MAIN)

$(WIN_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(WIN_CC) $(WIN_CFLAGS) -c $< -o $@

$(WIN_OBJS_INC): $(WIN_C_OBJS)
	@test -d "$(WIN_BUILD)" || mkdir -p "$(WIN_BUILD)"
	@( printf '{$$linklib mingwex}\n'; printf '{$$linklib msvcrt}\n'; \
	   printf '{$$linklib kernel32}\n'; printf '{$$linklib gcc}\n'; \
	   for o in $(WIN_C_OBJS); do \
	     p=$$(realpath "$$o"); p=$${p#$(CURDIR)/}; \
	     printf '{$$L %s}\n' "$$p"; \
	   done ) > $@

# ---- Linux i386 decoder-only ----------------------------------------------
linux-x86: $(X86_C_OBJS) | check-fpc-x86
	@test -d "$(X86_UNIT_DIR)" || mkdir -p "$(X86_UNIT_DIR)"
	@test -d "$(X86_BUILD)" || mkdir -p "$(X86_BUILD)"
	@rm -f "$(X86_BUILD)/loly"
	$(X86_FPC) $(X86_FPCFLAGS) $(X86_LINK_OBJS) \
	  -Fl"$(X86_LIBGCCDIR)" -k-lgcc -k-lpthread \
	  -o$(X86_BUILD)/loly $(FPC_MAIN)

$(X86_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(X86_CC) $(X86_CFLAGS) -c $< -o $@

# ---- Windows i386 decoder-only --------------------------------------------
windows-x86: $(WINX_C_OBJS) $(WINX_OBJS_INC) | check-fpc-x86
	@test -d "$(WINX_UNIT_DIR)" || mkdir -p "$(WINX_UNIT_DIR)"
	@test -d "$(WINX_BUILD)" || mkdir -p "$(WINX_BUILD)"
	@rm -f "$(WINX_BUILD)/loly.exe"
	$(X86_FPC) $(WINX_FPCFLAGS) -o$(WINX_BUILD)/loly.exe $(FPC_MAIN)

$(WINX_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(X86_WIN_CC) $(WINX_CFLAGS) -c $< -o $@

$(WINX_OBJS_INC): $(WINX_C_OBJS)
	@test -d "$(WINX_BUILD)" || mkdir -p "$(WINX_BUILD)"
	@( printf '{$$linklib mingwex}\n'; printf '{$$linklib msvcrt}\n'; \
	   printf '{$$linklib kernel32}\n'; printf '{$$linklib gcc}\n'; \
	   for o in $(WINX_C_OBJS); do \
	     p=$$(realpath "$$o"); p=$${p#$(CURDIR)/}; \
	     printf '{$$L %s}\n' "$$p"; \
	   done ) > $@

# ---- Linux x64 decoder-only -----------------------------------------------
linux-x64-decoder: $(LX64D_C_OBJS) | check-fpc
	@test -d "$(LX64D_UNIT_DIR)" || mkdir -p "$(LX64D_UNIT_DIR)"
	@test -d "$(LX64D_BUILD)" || mkdir -p "$(LX64D_BUILD)"
	@rm -f "$(LX64D_BUILD)/loly"
	$(FPC) $(LX64D_FPCFLAGS) $(LX64D_LINK_OBJS) \
	  -o$(LX64D_BUILD)/loly $(FPC_MAIN)

$(LX64D_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) $(LX64D_CFLAGS) -c $< -o $@

# ---- Windows x64 decoder-only ---------------------------------------------
windows-x64-decoder: $(WX64D_C_OBJS) $(WX64D_OBJS_INC) | check-fpc-win
	@test -d "$(WX64D_UNIT_DIR)" || mkdir -p "$(WX64D_UNIT_DIR)"
	@test -d "$(WX64D_BUILD)" || mkdir -p "$(WX64D_BUILD)"
	@rm -f "$(WX64D_BUILD)/loly.exe"
	$(WIN_FPC) $(WX64D_FPCFLAGS) -o$(WX64D_BUILD)/loly.exe $(FPC_MAIN)

$(WX64D_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(WIN_CC) $(WX64D_CFLAGS) -c $< -o $@

$(WX64D_OBJS_INC): $(WX64D_C_OBJS)
	@test -d "$(WX64D_BUILD)" || mkdir -p "$(WX64D_BUILD)"
	@( printf '{$$linklib mingwex}\n'; printf '{$$linklib msvcrt}\n'; \
	   printf '{$$linklib kernel32}\n'; printf '{$$linklib gcc}\n'; \
	   for o in $(WX64D_C_OBJS); do \
	     p=$$(realpath "$$o"); p=$${p#$(CURDIR)/}; \
	     printf '{$$L %s}\n' "$$p"; \
	   done ) > $@

# ---- Static Linux x64 full ------------------------------------------------
static-linux-x64: $(SLX64_C_OBJS) $(SLX64_STUB_O) | check-fpc
	@test -d "$(SLX64_UNIT_DIR)" || mkdir -p "$(SLX64_UNIT_DIR)"
	@test -d "$(SLX64_BUILD)" || mkdir -p "$(SLX64_BUILD)"
	@rm -f "$(SLX64_BUILD)/loly"
	$(FPC) $(SLX64_FPCFLAGS) -Xt -k--no-pie -k$(SLX64_STUB_O) \
	  $(SLX64_LINK_OBJS) -o$(SLX64_BUILD)/loly $(FPC_MAIN)

$(SLX64_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) $(SLX64_CFLAGS) -c $< -o $@

$(SLX64_STUB_O): Makefile
	@test -d "$(@D)" || mkdir -p "$(@D)"
	@printf '/* generated for static glibc startup */\nvoid _dl_relocate_static_pie(void) {}\n' \
	  > $(@D)/static_stub.c
	$(CC) -c -O2 -fno-pic -fno-pie $(@D)/static_stub.c -o $@

# ---- Static Linux x64 decoder-only ----------------------------------------
static-linux-x64-decoder: $(SLX64D_C_OBJS) $(SLX64D_STUB_O) | check-fpc
	@test -d "$(SLX64D_UNIT_DIR)" || mkdir -p "$(SLX64D_UNIT_DIR)"
	@test -d "$(SLX64D_BUILD)" || mkdir -p "$(SLX64D_BUILD)"
	@rm -f "$(SLX64D_BUILD)/loly"
	$(FPC) $(SLX64D_FPCFLAGS) -Xt -k--no-pie -k$(SLX64D_STUB_O) \
	  $(SLX64D_LINK_OBJS) -o$(SLX64D_BUILD)/loly $(FPC_MAIN)

$(SLX64D_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) $(SLX64D_CFLAGS) -c $< -o $@

$(SLX64D_STUB_O): Makefile
	@test -d "$(@D)" || mkdir -p "$(@D)"
	@printf '/* generated for static glibc startup */\nvoid _dl_relocate_static_pie(void) {}\n' \
	  > $(@D)/static_stub.c
	$(CC) -c -O2 -fno-pic -fno-pie $(@D)/static_stub.c -o $@

# ---- Static Linux i386 decoder-only ---------------------------------------
static-linux-x86: $(SX86_C_OBJS) $(SX86_STUB_O) | check-fpc-x86
	@test -f "$(SX86_CRTI)" || { echo "ERROR: 32-bit crti.o not found at $(SX86_CRTI) (install gcc-multilib/libc6-dev-i386)" >&2; exit 1; }
	@test -f "$(SX86_CRTN)" || { echo "ERROR: 32-bit crtn.o not found at $(SX86_CRTN) (install gcc-multilib/libc6-dev-i386)" >&2; exit 1; }
	@test -d "$(SX86_UNIT_DIR)" || mkdir -p "$(SX86_UNIT_DIR)"
	@test -d "$(SX86_BUILD)" || mkdir -p "$(SX86_BUILD)"
	@rm -f "$(SX86_BUILD)/loly"
	$(X86_FPC) $(SX86_FPCFLAGS) -Xt -k--no-pie -k$(SX86_STUB_O) \
	  -k$(SX86_CRTI) -k$(SX86_CRTN) $(SX86_LINK_OBJS) \
	  -Fl"$(X86_LIBGCCDIR)" -k-lgcc -k-lpthread \
	  -o$(SX86_BUILD)/loly $(FPC_MAIN)

$(SX86_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(X86_CC) $(SX86_CFLAGS) -c $< -o $@

$(SX86_STUB_O): Makefile
	@test -d "$(@D)" || mkdir -p "$(@D)"
	@printf '/* generated for static glibc startup */\nvoid _dl_relocate_static_pie(void) {}\n' \
	  > $(@D)/static_stub.c
	$(X86_CC) -m32 -c -O2 -fno-pic -fno-pie $(@D)/static_stub.c -o $@

# ---- public C library package (static archive) ----------------------------
# The public header is src/c/loly.h (which includes the stable ABI header
# src/c/loly_dec.h, ABI version 2).  `make lib` / `make lib-linux-x64` builds
# a standalone PIC static library containing the decoder, inspect and encoder
# modules with no external dependencies; `make lib-linux-x64-decoder` builds
# the decoder-only subset (loly_encode is the NOT_IMPLEMENTED stub).
LIB_BUILD     := $(BUILD)/lib-linux-x64
LIB_OBJ_DIR   := $(LIB_BUILD)/obj
LIB_ARCHIVE   := $(LIB_BUILD)/libloly.a
LIB_CFLAGS    := $(CFLAGS) -fPIC -DLOLY_NO_ENV_HOOKS
LIB_OBJS      := $(patsubst $(C_SRC)/%.c,$(LIB_OBJ_DIR)/%.o,$(C_FILES))

LIB_DEC_BUILD   := $(BUILD)/lib-linux-x64-decoder
LIB_DEC_OBJ_DIR := $(LIB_DEC_BUILD)/obj
LIB_DEC_ARCHIVE := $(LIB_DEC_BUILD)/libloly.a
LIB_DEC_CFLAGS  := $(LX64D_CFLAGS) -fPIC -DLOLY_NO_ENV_HOOKS
LIB_DEC_OBJS    := $(patsubst $(C_SRC)/%.c,$(LIB_DEC_OBJ_DIR)/%.o,$(C_DEC_ONLY_FILES))

EXAMPLES_BIN := $(BUILD)/examples/loly_c_api_demo

lib: lib-linux-x64
lib-linux-x64: $(LIB_ARCHIVE)
lib-linux-x64-decoder lib-decoder: $(LIB_DEC_ARCHIVE)

$(LIB_ARCHIVE): $(LIB_OBJS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	rm -f "$@"
	$(AR) rcs "$@" $(LIB_OBJS)

$(LIB_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) $(LIB_CFLAGS) -c $< -o $@

$(LIB_DEC_ARCHIVE): $(LIB_DEC_OBJS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	rm -f "$@"
	$(AR) rcs "$@" $(LIB_DEC_OBJS)

$(LIB_DEC_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) $(LIB_DEC_CFLAGS) -c $< -o $@

examples: $(EXAMPLES_BIN)

$(EXAMPLES_BIN): examples/loly_c_api_demo.c $(C_SRC)/loly.h $(C_SRC)/loly_dec.h $(LIB_ARCHIVE)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) -std=c99 -O2 -g $(C_WARN) -Isrc/c examples/loly_c_api_demo.c $(LIB_ARCHIVE) -o $@

# ---- shared libraries -----------------------------------------------------
# libloly.so and loly.dll: x86_64 with the full codec, i386 decoder-only (the
# 32-bit encoder is not offered).  They export the functions listed in
# src/c/loly.def and nothing else, and have no LOLY_ENC_* environment hooks.
# The i386 ones realign the stack: callers may only keep 4-byte alignment.
# The export list is applied by the linker (a version script made from the
# .def file on Linux): -fvisibility=hidden would hide the listed ones too.
# Not built on macOS.
ABI_VERSION := 2
DEF_FILE    := $(C_SRC)/loly.def
SO_SONAME   := libloly.so.$(ABI_VERSION)
AR_WIN      ?= x86_64-w64-mingw32-dlltool
AR_WINX     ?= i686-w64-mingw32-dlltool

SH_CFLAGS  := -DLOLY_NO_ENV_HOOKS
SH_SO_LINK := -shared -s -pthread -Wl,-soname,$(SO_SONAME) -Wl,-z,defs \
              -Wl,-z,relro,-z,now
SH_DLL_LINK := -shared -s -static-libgcc -Wl,--no-insert-timestamp \
               -Wl,--exclude-all-symbols

# $(call shared_objs,dir,sources)
shared_objs = $(patsubst $(C_SRC)/%.c,$(1)/obj/%.o,$(2))

# $(call shared_compile,dir,compiler,flags variable)
define shared_compile
$(1)/obj/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$$(@D)" || mkdir -p "$$(@D)"
	$(2) $$($(3)) $(SH_CFLAGS) -c $$< -o $$@
endef

# $(call shared_so,target,dir,compiler,machine flags,sources,flags variable)
define shared_so
$(1): $(2)/libloly.so
$(2)/libloly.so: $(call shared_objs,$(2),$(5)) $(2)/loly.map
	$(3) $(4) $$(SH_SO_LINK) -Wl,--version-script=$(2)/loly.map \
	  -o $$@ $(call shared_objs,$(2),$(5))
	ln -sf libloly.so $(2)/$(SO_SONAME)

$(2)/loly.map: $(DEF_FILE)
	@test -d "$$(@D)" || mkdir -p "$$(@D)"
	{ echo '{ global:'; sed -n 's/^ *\(loly_[a-z_]*\) *$$$$/\1;/p' $$<; \
	  echo 'local: *; };'; } > $$@

$(call shared_compile,$(2),$(3),$(6))
endef

# $(call shared_dll,target,dir,compiler,dlltool,sources,flags variable)
define shared_dll
$(1): $(2)/loly.dll $(2)/libloly.dll.a $(2)/loly.def
$(2)/loly.dll: $(call shared_objs,$(2),$(5)) $(DEF_FILE)
	$(3) $$(SH_DLL_LINK) -o $$@ $(call shared_objs,$(2),$(5)) $(DEF_FILE)

$(2)/libloly.dll.a: $(DEF_FILE)
	@test -d "$$(@D)" || mkdir -p "$$(@D)"
	$(4) -d $$< -D loly.dll -l $$@

$(2)/loly.def: $(DEF_FILE)
	@test -d "$$(@D)" || mkdir -p "$$(@D)"
	cp $$< $$@

$(call shared_compile,$(2),$(3),$(6))
endef

SH_LX64 := $(BUILD)/shared-linux-x64
SH_LX86 := $(BUILD)/shared-linux-x86
SH_WX64 := $(BUILD)/shared-windows-x64
SH_WX86 := $(BUILD)/shared-windows-x86

SH_LX64_CFLAGS := $(CFLAGS) -fPIC
SH_LX86_CFLAGS := $(X86_CFLAGS) -fPIC -mstackrealign
SH_WX64_CFLAGS := $(WIN_CFLAGS)
SH_WX86_CFLAGS := $(WINX_CFLAGS) -mstackrealign

$(eval $(call shared_so,lib-shared-linux-x64,$(SH_LX64),$$(CC),,$(C_FILES),SH_LX64_CFLAGS))
$(eval $(call shared_so,lib-shared-linux-x86,$(SH_LX86),$$(X86_CC),-m32,$(C_DEC_ONLY_FILES),SH_LX86_CFLAGS))
$(eval $(call shared_dll,lib-shared-windows-x64,$(SH_WX64),$$(WIN_CC),$$(AR_WIN),$(C_FILES),SH_WX64_CFLAGS))
$(eval $(call shared_dll,lib-shared-windows-x86,$(SH_WX86),$$(X86_WIN_CC),$$(AR_WINX),$(C_DEC_ONLY_FILES),SH_WX86_CFLAGS))

lib-shared: lib-shared-linux-x64 lib-shared-linux-x86 \
            lib-shared-windows-x64 lib-shared-windows-x86

check_shared: lib-shared
	tests/shared/shared_smoke.sh linux-x64 linux-x86 windows-x64 windows-x86

ifneq ($(HOST_OS),Darwin)
SHARED_CHECK_DEP := lib-shared-linux-x64
endif

# Test program for the SHA-256 unit (hashes files in random-sized pieces).
# It links the library's object: $(OBJ_DIR) is filled by the `release`
# sub-make, so depending on it here would compile it twice at once under -j.
SHA_KAT_DIR := $(BUILD)/test-sha256
SHA_KAT_BIN := $(SHA_KAT_DIR)/sha256_kat

$(SHA_KAT_BIN): tests/sha256/sha256_kat.lpr $(FPC_SRC)/loly_sha256.pas $(LIB_OBJ_DIR)/lolz_sha256.o | check-fpc
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(FPC) $(FPCFLAGS) -Fu$(FPC_SRC) -FU$(SHA_KAT_DIR) -FE$(SHA_KAT_DIR) \
	  -o$@ -k$(LIB_OBJ_DIR)/lolz_sha256.o tests/sha256/sha256_kat.lpr

# Threaded decoder against the serial one.  It watches and fails thread
# creation and allocations with GNU ld's --wrap, so it is not built on macOS.
ifneq ($(HOST_OS),Darwin)
MT_TEST_BIN := $(BUILD)/test-mt/mtdec_test
endif

$(BUILD)/test-mt/mtdec_test: tests/mt/mtdec_test.c $(C_SRC)/loly.h $(C_SRC)/loly_dec.h $(LIB_ARCHIVE)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) -std=c99 -O2 -g $(C_WARN) -Isrc/c $< $(LIB_ARCHIVE) -lpthread \
	  -Wl,--wrap=pthread_create,--wrap=malloc,--wrap=calloc,--wrap=realloc \
	  -o $@

# The library on a caller thread with a small stack (POSIX threads).
STACK_TEST_BIN := $(BUILD)/test-stack/stack_test

$(STACK_TEST_BIN): tests/stack/stack_test.c $(C_SRC)/loly.h $(C_SRC)/loly_dec.h $(LIB_ARCHIVE)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) -std=c99 -O2 -g $(C_WARN) -Isrc/c $< $(LIB_ARCHIVE) -lpthread -o $@

# Values of the constant tables, and the generated cost table header.
TABLES_TEST_BIN := $(BUILD)/test-tables/tables_check

$(TABLES_TEST_BIN): tests/tables/tables_check.c $(C_SRC)/lolz_tables.h $(LIB_ARCHIVE)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) -std=c99 -O2 -g $(C_WARN) -Isrc/c $< $(LIB_ARCHIVE) -o $@

# The streaming encoder and the encoder's failure paths.
STREAM_TEST_BIN := $(BUILD)/test-stream/stream_test

$(STREAM_TEST_BIN): tests/stream/stream_test.c $(C_SRC)/loly.h $(C_SRC)/loly_dec.h $(LIB_ARCHIVE)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) -std=c99 -O2 -g $(C_WARN) -Isrc/c $< $(LIB_ARCHIVE) -lpthread -o $@

check: all examples $(SHARED_CHECK_DEP) $(LIB_ARCHIVE) $(LIB_DEC_ARCHIVE) $(SHA_KAT_BIN) $(MT_TEST_BIN) $(TABLES_TEST_BIN) $(STACK_TEST_BIN) $(STREAM_TEST_BIN)
	python3 -I tools/gen_price_table.py --check
	$(TABLES_TEST_BIN)
	tests/sha256/sha256_smoke.sh $(SHA_KAT_BIN)
	$(MT_TEST_BIN)
	$(STACK_TEST_BIN)
	$(STREAM_TEST_BIN)
	tests/cli/stream_smoke.sh
	tests/cli/cli_smoke.sh
	tests/cli/container_smoke.sh
	tests/cli/solid_smoke.sh
	tests/cli/srep_smoke.sh
	tests/cli/input_smoke.sh
	tests/api_smoke.sh
	$(if $(SHARED_CHECK_DEP),tests/shared/shared_smoke.sh linux-x64)
	tests/regress/run.sh $(BUILD)/loly

check_static: static-linux-x64 static-linux-x64-decoder
	@file "$(SLX64_BUILD)/loly" | grep -q 'statically linked'
	@file "$(SLX64D_BUILD)/loly" | grep -q 'statically linked'
	@if ldd "$(SLX64_BUILD)/loly" >/dev/null 2>&1; then \
	   echo "ERROR: $(SLX64_BUILD)/loly is dynamically linked" >&2; exit 1; fi
	@if ldd "$(SLX64D_BUILD)/loly" >/dev/null 2>&1; then \
	   echo "ERROR: $(SLX64D_BUILD)/loly is dynamically linked" >&2; exit 1; fi
	@timeout -s KILL 600 $(SLX64_BUILD)/loly selftest >/dev/null
	@timeout -s KILL 600 $(SLX64D_BUILD)/loly selftest >/dev/null
	tests/cli/static_smoke.sh $(SLX64_BUILD)/loly
	@echo "static Linux x64 checks passed"

check_repro:
	tools/release/check_repro.sh

clean:
	rm -rf $(BUILD)
	rm -f $(FPC_SRC)/*.ppu $(FPC_SRC)/*.o $(FPC_SRC)/*.a

# Keep the variable referenced so `make` does not warn about unused names.
FORCE:
