#!/usr/bin/env bash
# unit が失敗したときに Signaly へ知らせる（clip-hive-notify-failure@.service から呼ばれる。#240）。
# 本番アプリ（clip-hive.service）が落ち続けたときと、deploy.sh が報告前に異常終了したときに使う。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/subpc/lib.sh
. "$SCRIPT_DIR/lib.sh"

unit="${1:?unit 名を指定してください}"
load_env || true

# 直近のログを本文に添える（秘密を含む行はアプリ・deploy.sh とも出さない作り）。
recent="$(journalctl --user -u "$unit" -n 15 --no-pager -o cat 2>/dev/null || true)"
notify_signaly failure "$unit が失敗しました" "$recent"
