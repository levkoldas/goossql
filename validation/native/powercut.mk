# From the repository root:
# make -f validation/native/powercut.mk native-vm-tools
# python3 validation/native/test_virtualblock.py --output build/evidence/native-vbd-cases
# python3 validation/native/provision_vm.py fetch --output build/tools/native-vm-assets
# python3 validation/native/provision_vm.py image --packages build/tools/native-vm-assets \
#   --output build/tools/native-vm-image --probe build/validation/native/native-probe \
#   --interposer build/validation/native/interrupt.so --gate build/validation/native/powercut-gate.so
# python3 validation/native/powercut.py --guest build/tools/native-vm-image \
#   --output build/evidence/native-vm-smoke --smoke
# Remove --smoke and choose another NEW output for the full mutation/reopen matrix.
# This builds observers only; no engine/native qualification flags are changed.
include validation/native/native.mk

.PHONY: native-vm-tools
native-vm-tools: native-interrupt-tools $(BOUNDARY_BUILD)/powercut-gate.so

$(BOUNDARY_BUILD)/powercut-gate.so: validation/native/powercut_gate.c
	@mkdir -p $(BOUNDARY_BUILD)
	$(CC) -std=c11 $(BOUNDARY_CFLAGS) -Wall -Wextra -Werror -fPIC -shared $< -o $@
