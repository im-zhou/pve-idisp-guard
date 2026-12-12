#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Compiled only into idisp-ctl-test; never installed.
set -euo pipefail
printf '%s\0' "$@" > "${IDISP_TEST_DISPATCH_FILE:?}"
