#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantesd-test.sh -- runs tests/vigilantesd_test.py, verify_test.py and llm_test.py; the host smoke test too when the real documents of
# this host are in ../fixture-host (outside the repository).
#
# Usage: sh tests/vigilantesd-test.sh       (as the collaudo user)
QUI=$(cd "$(dirname "$0")/.." && pwd)
[ -d "$QUI/../fixture-host" ] && export VIGILANTES_FIXTURES="$QUI/../fixture-host"
python3 "$QUI/tests/vigilantesd_test.py" -v || rc=1
python3 "$QUI/tests/verify_test.py" -v || rc=1
python3 "$QUI/tests/llm_test.py" -v || rc=1
exit ${rc:-0}
