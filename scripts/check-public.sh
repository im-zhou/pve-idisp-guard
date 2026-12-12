#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
if git ls-files | grep -E '\.(py|pyc|ko|log|pem|key)$|(^|/)(state|evidence|private|outputs)/'; then echo 'Private or generated files in public source' >&2; exit 1; fi
if git grep -n -I -E '192\.168\.[0-9]+\.[0-9]+|C:[/\\]Users|PVE_PASSWORD|BEGIN .*PRIVATE KEY' -- . ':!scripts/check-public.sh'; then echo 'Host-specific or sensitive data found' >&2; exit 1; fi
echo 'Public source checks passed'
