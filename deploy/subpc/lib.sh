# shellcheck shell=bash
# サブPC本番（#240）のスクリプトが共有する置き場・通知・commit status。
# 直接実行せず、deploy.sh・notify-failure.sh・migrate-from-vps.sh から source する。
#
# 置き場（CLIP_HIVE_BASE。既定 ~/srv/clip-hive）:
#   repo/              GitHub の clone。deploy.sh 自身はここから動く（タグの取得元も兼ねる）
#   releases/<タグ>/   タグごとの展開・ビルド結果。直近3つを残す
#   current            稼働中のリリースへの symlink（clip-hive.service の WorkingDirectory）
#   shared/.env        本番の環境変数（chmod 600。Git に入れない。雛形は deploy/subpc/env.example）
#   shared/storage/    動画ファイル（STORAGE_LOCAL_DIR）。**リリースの外に置く**ので入れ替えで消えない
#   state/deployed     最後に成功したタグ
#   state/failed/<タグ>  失敗したタグの印。あるタグは自動では再ビルドしない（--retry で外す）

CLIP_HIVE_BASE="${CLIP_HIVE_BASE:-$HOME/srv/clip-hive}"
REPO_DIR="$CLIP_HIVE_BASE/repo"
RELEASES_DIR="$CLIP_HIVE_BASE/releases"
CURRENT_LINK="$CLIP_HIVE_BASE/current"
SHARED_DIR="$CLIP_HIVE_BASE/shared"
ENV_FILE="$SHARED_DIR/.env"
STATE_DIR="$CLIP_HIVE_BASE/state"
GITHUB_REPO="guchi-apps/clip-hive"
STATUS_CONTEXT="clip-hive/subpc-deploy"

log() { printf '[clip-hive] %s\n' "$*"; }

# .env を読み込んで export する。値に空白があっても壊れないよう、1行ずつ KEY=VALUE として扱う
# （シェルとして source すると、$ や引用符を含むパスワードが展開されてしまう）。
load_env() {
  local file="${1:-$ENV_FILE}" line key value
  [[ -f "$file" ]] || { log "環境変数ファイルがありません: $file"; return 1; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    value="${line#*=}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    export "$key=$value"
  done <"$file"
}

# GitHub の commit status を付ける（成否を GitHub・issue-deck から見えるようにする）。
# 失敗してもデプロイ自体は止めない（通知は結果の記録であって成否そのものではない）。
set_commit_status() {
  local sha="$1" state="$2" description="$3"
  [[ -n "$sha" ]] || return 0
  command -v gh >/dev/null 2>&1 || { log "gh が無いため commit status を付けられません"; return 0; }
  gh api -X POST "repos/$GITHUB_REPO/statuses/$sha" \
    -f state="$state" -f context="$STATUS_CONTEXT" -f description="${description:0:140}" \
    >/dev/null 2>&1 || log "commit status を付けられませんでした（$state）"
}

# Signaly へ通知する。SIGNALY_WEBHOOK_URL（shared/.env）が無ければ何もしない。
# 本文の形は他アプリの .github/scripts/signaly-notify.sh と同じ（title・color・fields・message）。
notify_signaly() {
  local status="$1" title="$2" message="${3:-}"
  local url="${SIGNALY_WEBHOOK_URL:-}"
  if [[ -z "$url" ]]; then
    log "SIGNALY_WEBHOOK_URL が未設定のため通知を省略します"
    return 0
  fi
  local payload
  payload="$(STATUS="$status" TITLE="$title" MESSAGE="$message" python3 -I -c '
import json, os
ok = os.environ["STATUS"] == "success"
p = {
    "title": ("✅ " if ok else "❌ ") + "[clip-hive] " + os.environ["TITLE"],
    "color": "#57f287" if ok else "#ed4245",
    "fields": [{"name": "Host", "value": "subpc", "inline": True}],
}
if os.environ["MESSAGE"]:
    p["message"] = os.environ["MESSAGE"][:1500]
print(json.dumps(p))
')"
  # curl の stderr は出さない（接続失敗のメッセージに webhook のホスト名が載るため）
  curl -fsS -o /dev/null --max-time 10 --retry 2 --retry-delay 2 \
    -H "Content-Type: application/json" -d "$payload" "$url" 2>/dev/null \
    || log "Signaly への通知に失敗しました"
}
