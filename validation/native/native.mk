# Invoke from the repository root:
# make -f validation/native/native.mk native-interrupt-tools
# This only builds primitive-observer tools, not the SQL SDK or qualification.
CC ?= cc
BOUNDARY_BUILD ?= build/validation/native
BOUNDARY_CFLAGS ?= -O2
BOUNDARY_NATIVE_SOURCES := platform/native.c platform/linux/io.c
BOUNDARY_NATIVE_HEADERS := platform/native.h platform/internal.h platform/posix_io.h

.PHONY: native-interrupt-tools
native-interrupt-tools: $(BOUNDARY_BUILD)/interrupt.so $(BOUNDARY_BUILD)/native-probe

$(BOUNDARY_BUILD)/interrupt.so: validation/native/interrupt.c
	@mkdir -p $(BOUNDARY_BUILD)
	$(CC) -std=c11 $(BOUNDARY_CFLAGS) -Wall -Wextra -Werror -fPIC -shared $< -ldl -pthread -o $@

$(BOUNDARY_BUILD)/native-probe: validation/native/native_probe.c $(BOUNDARY_NATIVE_SOURCES) $(BOUNDARY_NATIVE_HEADERS)
	@mkdir -p $(BOUNDARY_BUILD)
	$(CC) -std=c11 $(BOUNDARY_CFLAGS) -Wall -Wextra -Werror -Iplatform $(BOUNDARY_NATIVE_SOURCES) $< -pthread -o $@
