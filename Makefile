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
HOME_DIR = /opt/pve-idisp-guard
ROOT = $(DESTDIR)$(HOME_DIR)
UNIT = pve-idisp-recover@.service
DESTDIR ?=
.PHONY: all userspace check check-integration install install-control clean dist
all: userspace
userspace: build/idisp-daemon build/idisp-ctl
CLI_TARGETS = build/idisp-daemon build/idisp-ctl build/idisp-daemon-test build/idisp-ctl-test
$(CLI_TARGETS): VERSION
$(CLI_TARGETS): override CPPFLAGS += -DIDISP_VERSION='"$(file <VERSION)"'
build:
	mkdir -p build
export TMPDIR := $(CURDIR)/build
build/idisp-daemon: $(COMMON) $(USER)/daemon.c $(USER)/guard.h | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) $(COMMON) $(USER)/daemon.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
build/idisp-ctl: $(COMMON) $(USER)/ctl.c $(USER)/guard.h | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) $(COMMON) $(USER)/ctl.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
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
	bash tests/test-cli.sh
	bash tests/test-history.sh
	bash tests/test-temporary.sh
	bash tests/test-diagnostics.sh
	bash tests/test-migration.sh
	bash tests/test-dkms.sh
	bash tests/test-dkms-source.sh
build/idisp-daemon-test: $(COMMON) $(USER)/daemon.c $(USER)/guard.h | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) -DIDISP_TESTING $(COMMON) $(USER)/daemon.c $(LDFLAGS) $(JSON_C_LIBS) -o $@
build/qmp-fixture: tests/qmp-fixture.c | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) $< $(LDFLAGS) $(JSON_C_LIBS) -o $@
check-integration: build/idisp-daemon-test build/qmp-fixture
	bash tests/test-integration.sh
install: userspace install-control
	install -d -m 0755 $(ROOT)/systemd $(DESTDIR)/usr/lib/systemd/system
	install -d -m 0700 $(ROOT)/config $(ROOT)/vm
	install -m 0755 build/idisp-daemon $(ROOT)/bin/.daemon.new
	mv -fT $(ROOT)/bin/.daemon.new $(ROOT)/bin/idisp-daemon
	install -m 0644 packaging/$(UNIT) $(ROOT)/systemd/
	ln -sfnT $(HOME_DIR)/systemd/$(UNIT) $(DESTDIR)/usr/lib/systemd/system/$(UNIT)
install-control: build/idisp-ctl
	install -d -m 0755 $(ROOT)/bin $(DESTDIR)/usr/sbin
	install -Dm 0644 packaging/idisp-ctl.bash $(DESTDIR)/usr/share/bash-completion/completions/idisp-ctl
	install -m 0644 runtime/idisp-functions.sh $(ROOT)/bin/.functions.new
	install -m 0755 build/idisp-ctl $(ROOT)/bin/.ctl.new
	mv -fT $(ROOT)/bin/.functions.new $(ROOT)/bin/idisp-functions.sh
	mv -fT $(ROOT)/bin/.ctl.new $(ROOT)/bin/idisp-ctl
	ln -sfnT $(HOME_DIR)/bin/idisp-ctl $(DESTDIR)/usr/sbin/idisp-ctl
dist:
	bash scripts/package.sh
clean:
	@echo 'Build files are retained. Remove the build directory explicitly when no process uses it.'
