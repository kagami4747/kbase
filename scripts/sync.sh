#!/bin/bash
# KBase 同步脚本：只把 frontmatter 里写了 `publish: true` 的笔记提交并推送到 GitHub。
# 仓库是公开的，凡是被 git 跟踪的文件都会公开，所以这里用白名单而不是 `git add -A`。
#
#   scripts/sync.sh             提交并推送
#   scripts/sync.sh --dry-run   只列出将发布/移除的文件和死链警告，不改动 git
set -u
export LC_ALL=C   # 按字节比较：UTF-8 locale 下 macOS 的 sort -u/comm 会把不同中文行误判为相同
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1

cd "$(dirname "$0")/.." || exit 1
git rev-parse --git-dir >/dev/null 2>&1 || { echo "not a git repo"; exit 1; }
git config core.quotepath false

LOG="$HOME/Library/Logs/kbase-sync.log"
log() { echo "[$(date '+%F %T')] $*"; }
[ "$DRY" = 0 ] && exec >>"$LOG" 2>&1

# 防止并发（launchd 与手动同时运行）
LOCK="/tmp/kbase-sync.lock"
if ! mkdir "$LOCK" 2>/dev/null; then log "already running, skip"; exit 0; fi
trap 'rmdir "$LOCK"' EXIT

TMP="$(mktemp -d)"; trap 'rmdir "$LOCK"; rm -rf "$TMP"' EXIT

is_published() { # frontmatter（文件首个 --- 块）内含 publish: true
  awk '{sub(/\r$/,"")}
       NR==1 && $0!="---" {exit}
       NR>1 && $0=="---" {exit}
       NR>1 && /^publish:[ \t]*true[ \t]*$/ {f=1}
       END {exit !f}' "$1"
}

# 1) 已发布笔记
: >"$TMP/md"
while IFS= read -r -d '' f; do
  is_published "$f" && printf '%s\0' "${f#./}" >>"$TMP/md"
done < <(find . -type f -name '*.md' ! -path './.*' ! -path './scripts/*' -print0)

# 2) 被已发布笔记按文件名提到的非 md 附件（yaml/sql/图片等）
: >"$TMP/att"
while IFS= read -r -d '' f; do
  b="$(basename "$f")"; stem="${b%.*}"   # 笔记里常省略扩展名，按"含扩展名"或"不含扩展名"都算引用
  xargs -0 grep -lF -- "$stem" <"$TMP/md" >/dev/null 2>&1 && printf '%s\0' "${f#./}" >>"$TMP/att"
done < <(find . -type f ! -name '*.md' ! -name '.DS_Store' ! -path './.*' ! -path './scripts/*' -print0)

cat "$TMP/md" "$TMP/att" | tr '\0' '\n' | sort -u >"$TMP/allowed"

# 3) 已跟踪的内容文件里，不再属于白名单的 → 移出索引（基础设施文件除外）
git ls-files | grep -v -e '^\.gitignore$' -e '^\.github/' -e '^\.quartz/' -e '^scripts/' | sort -u >"$TMP/tracked"
comm -13 "$TMP/allowed" "$TMP/tracked" >"$TMP/remove"
comm -23 "$TMP/allowed" "$TMP/tracked" >"$TMP/add_new"

# 4) 死链检查：已发布笔记里的 [[目标]] 必须也已发布
grep -E '\.md$' "$TMP/allowed" | while IFS= read -r p; do b="${p##*/}"; echo "${b%.md}"; done >"$TMP/names"
tr '\0' '\n' <"$TMP/md" | while IFS= read -r f; do
  grep -oE '\[\[[^]]+\]\]' "$f" 2>/dev/null | sed -E 's/^\[\[//; s/\]\]$//; s/\|.*$//; s/#.*$//; s/\\$//' | sort -u | while IFS= read -r t; do
    [ -z "$t" ] && continue
    case "$t" in *.png|*.jpg|*.jpeg|*.gif|*.svg|*.pdf) continue;; esac
    tn="$(basename "$t")"; tn="${tn%.md}"
    grep -Fxq -- "$tn" "$TMP/names" || echo "  死链: $f -> [[$t]]"
  done
done | sort -u >"$TMP/deadlinks"

log "已发布笔记 $(tr -cd '\0' <"$TMP/md" | wc -c | tr -d ' ') 篇；新增 $(wc -l <"$TMP/add_new" | tr -d ' ') 个；移除 $(wc -l <"$TMP/remove" | tr -d ' ') 个"
[ -s "$TMP/deadlinks" ] && { log "警告：以下链接指向未发布笔记"; cat "$TMP/deadlinks"; }

if [ "$DRY" = 1 ]; then
  echo "--- 将发布（白名单）"; cat "$TMP/allowed"
  echo "--- 将从仓库移除"; cat "$TMP/remove"
  exit 0
fi

# 5) 暂存：基础设施 + 白名单；移除不再公开的
git add -- .gitignore .github .quartz scripts 2>/dev/null
[ -s "$TMP/remove" ] && tr '\n' '\0' <"$TMP/remove" | git rm --cached -q -f --pathspec-from-file=- --pathspec-file-nul
[ -s "$TMP/allowed" ] && tr '\n' '\0' <"$TMP/allowed" | git add --pathspec-from-file=- --pathspec-file-nul

git diff --cached --quiet && { log "无改动"; exit 0; }
git commit -q -m "sync: $(date '+%F %T')" || { log "commit 失败"; exit 1; }
if git remote get-url origin >/dev/null 2>&1; then
  git push -q origin HEAD 2>&1 && log "已推送" || { log "push 失败（检查认证/网络）"; exit 1; }
else
  log "已提交，未配置 origin，跳过推送"
fi
