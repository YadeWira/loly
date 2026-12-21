# loly build system: FreePascal safety/CLI layer + C codec core.
#
#   make                    release build -> build/loly (decoder + encoder)
#   make debug              debug build   -> build/loly (separate objects/units)
#   make windows-x64        Win64 build   -> build/windows-x64/loly.exe
#   make linux-x86          Linux i386 decoder-only -> build/linux-x86/loly
#   make windows-x86        Win32 decoder-only      -> build/windows-x86/loly.exe
#   make linux-x64-decoder  Linux x64 decoder-only  -> build/linux-x64-decoder/loly
#   make windows-x64-decoder Win64 decoder-only     -> build/windows-x64-decoder/loly.exe
#   make clean              remove build/ and stray compiler output
#   make check              build and run tests/cli/cli_smoke.sh
#
# Requirements: fpc (3.2.2 tested), gcc (C99), POSIX make/shell. No external
# libraries. Every src/c/*.c (except the decoder-only encoder stub) is
# compiled and linked automatically into the full build.
# Win64 cross build additionally needs fpc with the win64 RTL (fpc -Twin64),
# x86_64-w64-mingw32-gcc and the mingw-w64 import/static libraries (kernel32,
# msvcrt, mingwex, libgcc).  Override WIN_CC/WIN_FPC if needed.
# 32-bit decoder-only targets need the local i386 toolchain (see
# tools/toolchain/README.md and docs/PLATFORMS.md); override
# LOLY_I386_TOOLCHAIN (or X86_FPC/X86_LINUX_RTL/X86_WIN32_RTL/X86_CC/
# X86_WIN_CC) if it is installed elsewhere.  Decoder-only targets compile a
# subset of src/c with -DLOLY_DECODER_ONLY and FPC with -dLOLY_DECODER_ONLY
# (no encoder modules, no winpthreads).

CC      ?= gcc
FPC     ?= fpc
BUILD   ?= build
SRC     ?= src

WIN_CC  ?= x86_64-w64-mingw32-gcc
WIN_FPC ?= fpc

# Local i386 FreePascal/C toolchain (produced by tools/toolchain/setup_i386.sh).
LOLY_I386_TOOLCHAIN ?= /mnt/IA_LAB/agentes/loly/toolchain/i386
X86_FPC        ?= $(LOLY_I386_TOOLCHAIN)/usr/lib/i386-linux-gnu/fpc/3.2.2/ppc386
X86_LINUX_RTL  ?= $(LOLY_I386_TOOLCHAIN)/usr/lib/i386-linux-gnu/fpc/3.2.2/units/i386-linux/rtl
X86_WIN32_RTL  ?= $(LOLY_I386_TOOLCHAIN)/units/i386-win32
X86_CC         ?= gcc
X86_WIN_CC     ?= i686-w64-mingw32-gcc

FPC_SRC   := $(SRC)/fpc
OSREP_DIR := contrib/osrep
C_SRC     := $(SRC)/c
FPC_MAIN  := $(FPC_SRC)/loly.lpr
FPC_UNITS := $(wildcard $(FPC_SRC)/*.pas)
# Full build: every C module except the decoder-only encoder stub.
C_FILES   := $(filter-out $(C_SRC)/loly_dec_only.c,$(wildcard $(C_SRC)/*.c))
# Decoder-only build: decoder modules + the tiny loly_encode stub.
C_DEC_ONLY_FILES := $(addprefix $(C_SRC)/, \
  loly_dec.c loly_dec_only.c \
  lolz_common.c lolz_framing.c lolz_ldmf.c lolz_lz.c lolz_models.c \
  lolz_rans.c lolz_tables.c)
C_HEADERS := $(wildcard $(C_SRC)/*.h)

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
  CFLAGS        := -std=c99 -O0 -g3 -DDEBUG $(C_WARN) -Isrc/c
  FPCFLAGS      := -Mobjfpc -Sh -O- -gl -Cr -Co -Ct -Ci -Sa -dLOLY_DEBUG
else
  OBJ_DIR       := $(BUILD)/release/obj
  FPC_UNIT_DIR  := $(BUILD)/release/fpc
  CFLAGS        := -std=c99 -O3 -g -DNDEBUG $(C_WARN) -fno-strict-aliasing \
                   -fstack-protector-strong -D_FORTIFY_SOURCE=2 -Isrc/c
  FPCFLAGS      := -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa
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
                -mcmodel=small -D__USE_MINGW_ANSI_STDIO=0 -Isrc/c
WIN_LIBDIR   := $(dir $(shell $(WIN_CC) -print-file-name=libkernel32.a))
WIN_GCCLIBDIR := $(dir $(shell $(WIN_CC) -print-file-name=libgcc.a))
WIN_FPCFLAGS := -Twin64 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa \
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
                 -D_FORTIFY_SOURCE=2 -Isrc/c
X86_LIBGCCDIR := $(dir $(shell $(X86_CC) -m32 -print-libgcc-file-name))
X86_FPCFLAGS  := -n -Tlinux -Pi386 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa \
                 -Xs -dLOLY_DECODER_ONLY -Fu$(X86_LINUX_RTL) -Fu$(FPC_SRC) -Fu$(OSREP_DIR) \
                 -FU$(X86_UNIT_DIR) -FE$(X86_BUILD)

# ---- Windows i386 decoder-only (PE32) -------------------------------------
# -Xs strips COFF symbols: FPC 3.2.2's internal PE linker otherwise crashes
# (EAccessViolation) while writing symbols for the i386 C objects.
WINX_BUILD    := $(BUILD)/windows-x86
WINX_OBJ_DIR  := $(WINX_BUILD)/obj
WINX_UNIT_DIR := $(WINX_BUILD)/fpc
WINX_OBJS_INC := $(WINX_BUILD)/loly_win_objs.inc
WINX_C_OBJS   := $(patsubst $(C_SRC)/%.c,$(WINX_OBJ_DIR)/%.o,$(C_DEC_ONLY_FILES))
WINX_CFLAGS   := -std=c99 -O3 -g -DNDEBUG -DLOLY_DECODER_ONLY $(C_WARN) \
                 -fno-strict-aliasing -D__USE_MINGW_ANSI_STDIO=0 -Isrc/c
WINX_LIBDIR   := $(dir $(shell $(X86_WIN_CC) -print-file-name=libkernel32.a))
WINX_GCCLIBDIR := $(dir $(shell $(X86_WIN_CC) -print-file-name=libgcc.a))
WINX_FPCFLAGS := -n -Twin32 -Pi386 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa \
                 -Xs -dLOLY_DECODER_ONLY -Fu$(X86_WIN32_RTL) -Fu$(FPC_SRC) -Fu$(OSREP_DIR) \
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
                  -D_FORTIFY_SOURCE=2 -Isrc/c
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
WX64D_FPCFLAGS := -Twin64 -Mobjfpc -Sh -O2 -Cr -Co -Ct -Ci -Sa \
                 -dLOLY_DECODER_ONLY -Fu$(FPC_SRC) -Fu$(OSREP_DIR) -FU$(WX64D_UNIT_DIR) \
                 -FE$(WX64D_BUILD) -Fi$(WX64D_BUILD) \
                 -Fl$(WIN_LIBDIR) -Fl$(WIN_GCCLIBDIR)

.PHONY: all release debug windows-x64 linux-x86 windows-x86 \
        linux-x64-decoder windows-x64-decoder clean check _build FORCE

all: release

release:
	@$(MAKE) --no-print-directory MODE=release _build

debug:
	@$(MAKE) --no-print-directory MODE=debug _build

_build: $(C_OBJS)
	@test -d "$(OBJ_DIR)" || mkdir -p "$(OBJ_DIR)"
	@test -d "$(FPC_UNIT_DIR)" || mkdir -p "$(FPC_UNIT_DIR)"
	@test -d "$(BUILD)" || mkdir -p "$(BUILD)"
	$(FPC) $(FPCFLAGS) -Fu$(FPC_SRC) -Fu$(OSREP_DIR) -FU$(FPC_UNIT_DIR) -FE$(BUILD) \
	  -o$(OUT) $(LINK_OBJS) $(FPC_MAIN)

$(OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) $(CFLAGS) -c $< -o $@

windows-x64: $(WIN_C_OBJS) $(WIN_OBJS_INC)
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
	     printf '{$$L %s}\n' "$$(realpath "$$o")"; \
	   done ) > $@

# ---- Linux i386 decoder-only ----------------------------------------------
linux-x86: $(X86_C_OBJS)
	@test -x "$(X86_FPC)" || { echo "ERROR: i386 FPC not found at $(X86_FPC) (set LOLY_I386_TOOLCHAIN or run tools/toolchain/setup_i386.sh)" >&2; exit 1; }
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
windows-x86: $(WINX_C_OBJS) $(WINX_OBJS_INC)
	@test -x "$(X86_FPC)" || { echo "ERROR: i386 FPC not found at $(X86_FPC) (set LOLY_I386_TOOLCHAIN or run tools/toolchain/setup_i386.sh)" >&2; exit 1; }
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
	     printf '{$$L %s}\n' "$$(realpath "$$o")"; \
	   done ) > $@

# ---- Linux x64 decoder-only -----------------------------------------------
linux-x64-decoder: $(LX64D_C_OBJS)
	@test -d "$(LX64D_UNIT_DIR)" || mkdir -p "$(LX64D_UNIT_DIR)"
	@test -d "$(LX64D_BUILD)" || mkdir -p "$(LX64D_BUILD)"
	@rm -f "$(LX64D_BUILD)/loly"
	$(FPC) $(LX64D_FPCFLAGS) $(LX64D_LINK_OBJS) \
	  -o$(LX64D_BUILD)/loly $(FPC_MAIN)

$(LX64D_OBJ_DIR)/%.o: $(C_SRC)/%.c $(C_HEADERS)
	@test -d "$(@D)" || mkdir -p "$(@D)"
	$(CC) $(LX64D_CFLAGS) -c $< -o $@

# ---- Windows x64 decoder-only ---------------------------------------------
windows-x64-decoder: $(WX64D_C_OBJS) $(WX64D_OBJS_INC)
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
	     printf '{$$L %s}\n' "$$(realpath "$$o")"; \
	   done ) > $@

check: all
	tests/cli/cli_smoke.sh
	tests/cli/container_smoke.sh
	tests/cli/srep_smoke.sh

clean:
	rm -rf $(BUILD)
	rm -f $(FPC_SRC)/*.ppu $(FPC_SRC)/*.o $(FPC_SRC)/*.a

# Keep the variable referenced so `make` does not warn about unused names.
FORCE:
