# loly build system: FreePascal safety/CLI layer + C codec core.
#
#   make            release build -> build/loly
#   make debug      debug build   -> build/loly (separate objects/units)
#   make windows-x64  Win64 build -> build/windows-x64/loly.exe
#   make clean      remove build/ and stray compiler output
#   make check      build and run tests/cli/cli_smoke.sh
#
# Requirements: fpc (3.2.2 tested), gcc (C99), POSIX make/shell. No external
# libraries. Every src/c/*.c is compiled and linked automatically.
# Win64 cross build additionally needs fpc with the win64 RTL (fpc -Twin64),
# x86_64-w64-mingw32-gcc and the mingw-w64 import/static libraries (kernel32,
# msvcrt, mingwex, libgcc).  Override WIN_CC/WIN_FPC if needed.

CC      ?= gcc
FPC     ?= fpc
BUILD   ?= build
SRC     ?= src

WIN_CC  ?= x86_64-w64-mingw32-gcc
WIN_FPC ?= fpc

FPC_SRC   := $(SRC)/fpc
C_SRC     := $(SRC)/c
FPC_MAIN  := $(FPC_SRC)/loly.lpr
FPC_UNITS := $(wildcard $(FPC_SRC)/*.pas)
C_FILES   := $(wildcard $(C_SRC)/*.c)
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
                -Fu$(FPC_SRC) -FU$(WIN_UNIT_DIR) -FE$(WIN_BUILD) \
                -Fi$(WIN_BUILD) -Fl$(WIN_LIBDIR) -Fl$(WIN_GCCLIBDIR)

.PHONY: all release debug windows-x64 clean check _build FORCE

all: release

release:
	@$(MAKE) --no-print-directory MODE=release _build

debug:
	@$(MAKE) --no-print-directory MODE=debug _build

_build: $(C_OBJS)
	@test -d "$(OBJ_DIR)" || mkdir -p "$(OBJ_DIR)"
	@test -d "$(FPC_UNIT_DIR)" || mkdir -p "$(FPC_UNIT_DIR)"
	@test -d "$(BUILD)" || mkdir -p "$(BUILD)"
	$(FPC) $(FPCFLAGS) -Fu$(FPC_SRC) -FU$(FPC_UNIT_DIR) -FE$(BUILD) \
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

check: all
	tests/cli/cli_smoke.sh

clean:
	rm -rf $(BUILD)
	rm -f $(FPC_SRC)/*.ppu $(FPC_SRC)/*.o $(FPC_SRC)/*.a

# Keep the variable referenced so `make` does not warn about unused names.
FORCE:
