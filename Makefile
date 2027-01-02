# SPDX-License-Identifier: GPL-2.0-only
CC ?= cc
CFLAGS ?= -O2 -g
CPPFLAGS ?=
LDFLAGS ?=
JSON_C_CFLAGS ?=
JSON_C_LIBS ?= -ljson-c
WARNINGS = -std=c11 -Wall -Wextra -Werror -Wformat=2 -Wstrict-prototypes
USER = src/userspace
HOME_DIR = /opt/pve-idisp-guard
ROOT = $(DESTDIR)$(HOME_DIR)
UNIT = pve-idisp-recover@.service
DESTDIR ?=
.PHONY: all userspace check check-integration install install-control clean dist
all: userspace
userspace: build/idisp-daemon build/idisp-ctl
DAEMONS = build/idisp-daemon build/idisp-daemon-test
CONTROLS = build/idisp-ctl build/idisp-ctl-test
PROGRAMS = $(DAEMONS) $(CONTROLS) build/test-policy
$(DAEMONS) $(CONTROLS): VERSION $(USER)/qmp.c
$(DAEMONS) $(CONTROLS): override CPPFLAGS += -DIDISP_VERSION='"$(file <VERSION)"'
$(DAEMONS): $(USER)/daemon.c $(USER)/policy.c
$(CONTROLS): $(USER)/ctl.c
build/idisp-ctl-test: tests/test-cli.sh
build/idisp-ctl-test: override CPPFLAGS += -DIDISP_FUNCTIONS_PATH='"$(CURDIR)/tests/test-cli.sh"'
build/idisp-ctl-test build/idisp-daemon-test build/test-policy: override CPPFLAGS += -DIDISP_TESTING
build/test-policy: tests/test-policy.c $(USER)/policy.c
build/test-codec: tests/test-codec.c src/driver/pair_codec.h
build/test-display: tests/test-display.c src/driver/pair_display.c src/driver/pair_display.h
build/test-codec build/test-display: | build
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) $< $(LDFLAGS) -o $@
build/qmp-fixture: tests/qmp-fixture.c
build:
	mkdir -p build
export TMPDIR := $(CURDIR)/build
$(PROGRAMS): $(USER)/common.c $(USER)/guard.h
$(PROGRAMS) build/qmp-fixture: | build
	$(CC) $(CPPFLAGS) $(JSON_C_CFLAGS) $(CFLAGS) $(WARNINGS) -I$(USER) -ffunction-sections $(filter %.c,$^) $(LDFLAGS) -Wl,--gc-sections $(JSON_C_LIBS) -o $@
check: userspace build/test-codec build/test-display build/test-policy build/idisp-ctl-test
	./build/test-codec
	./build/test-display
	./build/test-policy
	@for script in runtime/*.sh scripts/*.sh tests/*.sh packaging/*.bash packaging/dkms.conf.in; do bash -n "$$script" || exit 1; done
	@test -z "$$(find . -path './.git' -prune -o -path './build' -prune -o -name '*.py' -print -quit)" || { echo 'Unexpected Python source' >&2; exit 1; }
	bash tests/test-runtime.sh
	bash tests/test-hardware.sh
	bash tests/test-vm-config.sh
	bash tests/test-pci.sh
	bash tests/test-cli.sh
	bash tests/test-state.sh
	bash tests/test-dkms.sh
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
	install -d -m 0700 $(ROOT)/driver $(ROOT)/driver/boot $(ROOT)/driver/tmp $(ROOT)/driver/snapshots
	install -d -m 0755 $(DESTDIR)/usr/share/bash-completion/completions
	install -m 0644 packaging/idisp-ctl.bash $(ROOT)/bin/idisp-ctl.bash
	ln -sfnT $(HOME_DIR)/bin/idisp-ctl.bash $(DESTDIR)/usr/share/bash-completion/completions/idisp-ctl
	install -m 0644 runtime/idisp-functions.sh $(ROOT)/bin/.functions.new
	install -m 0755 build/idisp-ctl $(ROOT)/bin/.ctl.new
	mv -fT $(ROOT)/bin/.functions.new $(ROOT)/bin/idisp-functions.sh
	mv -fT $(ROOT)/bin/.ctl.new $(ROOT)/bin/idisp-ctl
	ln -sfnT $(HOME_DIR)/bin/idisp-ctl $(DESTDIR)/usr/sbin/idisp-ctl
dist:
	bash scripts/package.sh
clean:
	@echo 'Build files are retained. Remove the build directory explicitly when no process uses it.'
