# SPDX-License-Identifier: GPL-2.0-only
CC ?= cc
CFLAGS ?= -O2 -g
CPPFLAGS ?=
LDFLAGS ?=
JSON_C_CFLAGS ?=
JSON_C_LIBS ?= -ljson-c
WARNINGS = -std=c11 -Wall -Wextra -Werror -Wformat=2 -Wstrict-prototypes
USER = src/userspace
COMMON = $(USER)/common.c $(USER)/qmp.c $(USER)/policy.c
PREFIX ?= /usr
DESTDIR ?=
CONTROL_PATHS = -DIDISP_FUNCTIONS_PATH='"$(PREFIX)/libexec/pve-idisp-guard/idisp-functions.sh"' -DIDISP_CTL_PATH='"$(PREFIX)/sbin/idisp-ctl"' -DIDISP_DAEMON_PATH='"$(PREFIX)/libexec/pve-idisp-guard/idisp-daemon"'
.PHONY: all userspace modules check check-integration install install-control clean dist
all: userspace
userspace: build/idisp-daemon build/idisp-ctl
build:
	mkdir -p build
build/idisp-daemon: $(COMMON) $(USER)/daemon.c $(USER)/guard.h | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) $(COMMON) $(USER)/daemon.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
build/idisp-ctl: $(COMMON) $(USER)/ctl.c $(USER)/guard.h | build
	$(CC) $(CPPFLAGS) $(CONTROL_PATHS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) $(COMMON) $(USER)/ctl.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
build/test-policy: $(COMMON) tests/test-policy.c $(USER)/guard.h | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) -I$(USER) $(COMMON) tests/test-policy.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
build/idisp-ctl-test: $(COMMON) $(USER)/ctl.c $(USER)/guard.h tests/dispatch-fixture.sh | build
	$(CC) $(CPPFLAGS) -DIDISP_TESTING -DIDISP_FUNCTIONS_PATH='"$(CURDIR)/tests/dispatch-fixture.sh"' $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) $(COMMON) $(USER)/ctl.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
build/test-tasks: $(COMMON) tests/test-tasks.c $(USER)/guard.h | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) -DIDISP_TESTING -I$(USER) $(COMMON) tests/test-tasks.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
check: userspace build/test-policy build/test-tasks build/idisp-ctl-test
	./build/test-policy
	./build/test-tasks
	bash tests/test-shell.sh
	bash tests/test-runtime.sh
	bash tests/test-vm-config.sh
	bash tests/test-control.sh
	bash tests/test-kernels.sh
	bash tests/test-dkms.sh
build/idisp-daemon-test: $(COMMON) $(USER)/daemon.c $(USER)/guard.h | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) -DIDISP_TESTING $(COMMON) $(USER)/daemon.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
build/qmp-fixture: tests/qmp-fixture.c | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) $< $(LDFLAGS) $(JSON_C_LIBS) -o $@
check-integration: build/idisp-daemon-test build/qmp-fixture
	bash tests/test-integration.sh
modules:
	bash scripts/build-modules.sh
install: userspace install-control
	install -d $(DESTDIR)$(PREFIX)/lib/systemd/system
	install -m 0755 build/idisp-daemon $(DESTDIR)$(PREFIX)/libexec/pve-idisp-guard/
	install -m 0644 packaging/pve-idisp-recover@.service $(DESTDIR)$(PREFIX)/lib/systemd/system/
# Publish the backwards-compatible script before exposing the new CLI.
install-control: build/idisp-ctl
	install -d $(DESTDIR)$(PREFIX)/libexec/pve-idisp-guard $(DESTDIR)$(PREFIX)/sbin
	@set -eu; \
		script=; ctl=$$(mktemp "$(DESTDIR)$(PREFIX)/sbin/.idisp-ctl.XXXXXXXX"); \
		trap 'rm -f -- "$$ctl" "$$script"' EXIT; \
		script=$$(mktemp "$(DESTDIR)$(PREFIX)/libexec/pve-idisp-guard/.idisp-functions.XXXXXXXX"); \
		install -m 0755 build/idisp-ctl "$$ctl"; \
		install -m 0644 runtime/idisp-functions.sh "$$script"; \
		mv -fT "$$script" "$(DESTDIR)$(PREFIX)/libexec/pve-idisp-guard/idisp-functions.sh"; \
		mv -fT "$$ctl" "$(DESTDIR)$(PREFIX)/sbin/idisp-ctl"
dist:
	bash scripts/package.sh
clean:
	@echo 'Build files are retained. Remove the build directory explicitly when no process uses it.'
