# This project consumes only the SDK's public headers and library outputs.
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
inventory-goose-report: report.goose report.c $(SDK_LIBRARY)
	$(GOOSE) --standalone -o inventory_report_generated.c report.goose
	$(CC) $(CPPFLAGS) $(CFLAGS) -DINVENTORY_GOOSE -c report.c -o inventory_report_bridge.o
	$(CC) -std=c11 -O2 inventory_report_generated.c inventory_report_bridge.o $(SDK_LIBRARY) $(LDFLAGS) $(LDLIBS) -o $@

clean:
	rm -f inventory inventory-report inventory-goose-report inventory_report_generated.c inventory_report_bridge.o
