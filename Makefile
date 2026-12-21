# loly build system: FreePascal safety/CLI layer + C codec core.
#
#   make            release build -> build/loly
#   make debug      debug build   -> build/loly (separate objects/units)
#   make clean      remove build/ and stray compiler output
#   make check      build and run tests/cli/cli_smoke.sh
#
# Requirements: fpc (3.2.2 tested), gcc (C99), POSIX make/shell. No external
# libraries. Every src/c/*.c is compiled and linked automatically.

CC      ?= gcc
FPC     ?= fpc
BUILD   ?= build
SRC     ?= src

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

.PHONY: all release debug clean check _build FORCE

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

check: all
	tests/cli/cli_smoke.sh

clean:
	rm -rf $(BUILD)
	rm -f $(FPC_SRC)/*.ppu $(FPC_SRC)/*.o $(FPC_SRC)/*.a

# Keep the variable referenced so `make` does not warn about unused names.
FORCE:
