# The C consumers link the SDK; the Goose consumer builds the source package.
SDK_INCLUDE ?= ../../include
SDK_LIBRARY ?= ../../build/public/libgoossql.a
GOOSE ?= ../../build/tools/goose-v2026.5/goose
CC ?= cc
CPPFLAGS += -I$(SDK_INCLUDE)
CFLAGS ?= -O2
CFLAGS += -std=c11 -Wall -Wextra -Werror -fno-fast-math -ffp-contract=off
LDLIBS += -lm -pthread

.PHONY: all goose-report clean
all: inventory inventory-report

inventory: inventory.c $(SDK_LIBRARY)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< $(SDK_LIBRARY) $(LDFLAGS) $(LDLIBS) -o $@

inventory-report: report.c $(SDK_LIBRARY)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< $(SDK_LIBRARY) $(LDFLAGS) $(LDLIBS) -o $@

goose-report: inventory-goose-report
inventory-goose-report: report.goose $(wildcard ../../src/*.goose ../../src/*.build ../../platform/*.c ../../platform/*.h ../../platform/*/*.c ../../include/*.h) ../../src/contract.registry
	$(GOOSE) build $< -o $@ --cc "$(CC)"

clean:
	rm -f inventory inventory-report inventory-goose-report
