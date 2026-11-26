#!/usr/bin/env bash
#
# rm-coauthor.sh — 一键清除 git 提交历史中的 Co-Authored-By（默认 Claude），
#                  并强制刷新 GitHub Contributors 侧边栏索引。
#
# 方法参考: https://vilstia.org/posts/技术文章/从-commit-历史里赶走-claude/
#   1) 诊断      : 扫描所有 commit message 找出带 trailer 的 commit
#   2) 改写历史  : git filter-repo --message-callback 优先
#                  (filter-repo 的表达式文件正则是"整个 message"语义, 不带 MULTILINE,
#                   而 --message-callback 里可用 python re.MULTILINE, 与 sed 逐行删除等价;
#                   filter-repo 缺失时自动 pip 安装, 再失败回退 git filter-branch + sed)
#   3) 强推      : git push --force-with-lease=<分支>:<旧SHA>
#                  (lease 基准在改写前记录; filter-repo 会删掉 refs/remotes, 默认 lease 会退化)
#   4) 刷新索引  : gh API: 临时分支切为默认 → 默认分支 rename 两次 → 切回
#                  (文章验证: rename 默认分支能触发 GitHub 侧边栏统计索引重建)
#
# 用法 (在目标 git 仓库根目录或任意子目录下运行):
#   ./rm-coauthor.sh                       # 完整流程 (改写 + 强推 + 刷新)
#   ./rm-coauthor.sh --dry-run             # 只诊断, 不做任何改动
#   ./rm-coauthor.sh --all                 # 删除所有 Co-Authored-By 行 (不只 Claude)
#   ./rm-coauthor.sh --pattern '<regex>'   # 自定义正则 (按 message 行匹配, MULTILINE 语义)
#   ./rm-coauthor.sh --no-push             # 只改写本地历史, 不推送
#   ./rm-coauthor.sh --no-refresh          # 改写并推送, 但跳过 GitHub 侧边栏刷新
#   ./rm-coauthor.sh --all-branches        # 强推所有本地分支 (默认只推当前分支)
#
# 安全设计:
#   - 全程无网络操作前会创建 git bundle 全量备份 (含 refs 清单), 打印回滚方法
#   - 强推一律 --force-with-lease, 远程有他人新提交时拒绝覆盖
#   - 只删 commit message 里的 trailer 行, 不改 author/committer; 未命中的 commit SHA 不变
#   - 交互式确认 (非 TTY 时自动继续, 方便 CI 中用 --dry-run 预检)
#   - 工作区检查只看已跟踪文件, 脚本本身放在仓库里 (未跟踪) 不会自阻塞

set -euo pipefail

# ---------------- 默认值 ----------------
PATTERN='^Co-Authored-By:.*Claude'
DRY_RUN=0
PUSH=1
REFRESH=1
ALL_BRANCHES=0
FORCE_FALLBACK="${RM_COAUTHER_FORCE_FALLBACK:-0}"   # 测试钩子: =1 时强制走 filter-branch

info() { printf '\033[1;34m[rm-coauthor] %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m[rm-coauthor] ✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[rm-coauthor] ⚠ %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[rm-coauthor] ✗ %s\033[0m\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法: ./rm-coauthor.sh [选项]
  --dry-run             只诊断, 列出受影响的 commit, 不做任何改动
  --all                 删除所有 Co-Authored-By 行 (默认只删 Claude)
  --pattern <regex>     自定义正则, 按 message 行匹配 (^ 即行首), 如 '^Co-Authored-By:.*GPT'
  --no-push             只改写本地历史, 不 force push
  --no-refresh          改写并推送, 但跳过 GitHub 侧边栏刷新
  --all-branches        强推所有本地分支 (默认只推当前分支)
  -h, --help            显示本帮助
EOF
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)        DRY_RUN=1 ;;
    --all)            PATTERN='^Co-Authored-By:.*' ;;
    --pattern)        shift; PATTERN="${1:---pattern 需要一个正则参数}" ;;
    --no-push)        PUSH=0 ;;
    --no-refresh)     REFRESH=0 ;;
    --all-branches)   ALL_BRANCHES=1 ;;
    -h|--help)        usage 0 ;;
    *)                die "未知参数: $1 (用 --help 查看用法)" ;;
  esac
  shift
done

# ---------------- 预检查 ----------------
ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || die "当前目录不是 git 仓库, 请先进入目标仓库"
cd "$ROOT"

BRANCH=$(git symbolic-ref --short -q HEAD) || die "处于 detached HEAD, 请先 checkout 到分支再运行"

# 只检查已跟踪文件: 改写历史时的 checkout/reset 会销毁已跟踪文件的未提交改动,
# 而未跟踪文件 (包括本脚本自身放在仓库里) 不受影响, 不应阻塞执行
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  die "工作区有未提交的已跟踪文件改动 (会被历史改写销毁): 先 commit/stash 后重试 (未跟踪文件不受影响)"
fi

ORIGIN_URL=""
if { [ "$PUSH" -eq 1 ] || [ "$REFRESH" -eq 1 ]; } && [ "$DRY_RUN" -eq 0 ]; then
  ORIGIN_URL=$(git remote get-url origin 2>/dev/null) \
    || die "没有 origin 远端 (只想本地改写请加 --no-push --no-refresh)"
fi

# 正则有效性验证: 与实际消费方同引擎 (grep -E 用于诊断/验证, sed -E 用于 filter-branch 兜底;
# filter-repo 路径用 python re, 是 ERE 的超集, 此处不单独验证)
rc=0
grep -qE -- "$PATTERN" </dev/null 2>/dev/null || rc=$?
[ "$rc" -le 1 ] || die "正则无效 (grep ERE 无法编译): $PATTERN"
case "$PATTERN" in
  *\\n*|*$'\n'*) die "正则不能跨行 (pattern 里出现换行), 请写成行内匹配, 如 '^Co-Authored-By:.*Claude'" ;;
esac
SEDED_PATTERN=${PATTERN//\//\\/}   # sed 地址分隔符是 /, 转义 pattern 里出现的 /
sed -nE "s/$SEDED_PATTERN/&/" </dev/null >/dev/null 2>&1 \
  || die "正则无效 (sed 无法编译): $PATTERN"

# 列出 message 命中正则的本地分支 commit (去重, 不含 refs/remotes — 它们与本地分支同对象, 会重复计数)
show_affected() {
  local shas sha body meta
  shas=$(git rev-list $(git for-each-ref --format='%(refname)' refs/heads/)) || return 0
  for sha in $shas; do
    body=$(git log -1 --format='%B' "$sha")
    meta=$(git log -1 --format='%H %s' "$sha")
    if printf '%s\n' "$body" | grep -qE -- "$PATTERN"; then
      printf '%s\n' "$meta"
    fi
  done
}

# ---------------- 诊断 ----------------
info "诊断中: 匹配 commit message 行正则: $PATTERN"
AFFECTED="$(show_affected)"
COUNT=0
[ -n "$AFFECTED" ] && COUNT=$(printf '%s\n' "$AFFECTED" | wc -l | tr -d ' ')

if [ "$COUNT" -eq 0 ]; then
  ok "没有发现匹配的 commit, 无需处理。"
  exit 0
fi

info "发现 $COUNT 个受影响 commit:"
printf '%s\n' "$AFFECTED" | head -50 | sed 's/^/    /'
[ "$COUNT" -gt 50 ] && echo "    ... (仅显示前 50 个)"

if [ "$DRY_RUN" -eq 1 ]; then
  ok "dry-run 结束, 未做任何改动。"
  echo
  warn "正式执行: $0"
  exit 0
fi

# ---------------- 确认 ----------------
if [ -t 0 ]; then
  if [ "$PUSH" -eq 1 ]; then
    read -r -p "[rm-coauthor] 将改写历史并 force push 到 origin, 继续? [y/N] " ans
  else
    read -r -p "[rm-coauthor] 将改写本地历史 (不推送), 继续? [y/N] " ans
  fi
  case "$ans" in
    y|Y|yes|YES) ;;
    *) info "已取消, 未做任何改动。"; exit 0 ;;
  esac
fi

# ---------------- 备份 ----------------
info "创建备份..."
BACKUP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/rm-coauthor-backup.XXXXXX")
git bundle create "$BACKUP_DIR/repo.bundle" --all >/dev/null
git for-each-ref --format='%(refname) %(objectname)' | sort > "$BACKUP_DIR/refs-before.txt"
git rev-parse HEAD > "$BACKUP_DIR/head.txt"
OLD_HEAD=$(cat "$BACKUP_DIR/head.txt")
# 记录所有远端 (filter-repo 会删掉 remote 配置和 refs/remotes, 之后恢复)
# git remote -v 是 tab 分隔且 url 后带 "(fetch)", 整行匹配 fetch 行, 取前两段
git remote -v | awk '$3 ~ /\(fetch\)/ || $0 ~ / \(fetch\)$/ {n=split($0, a, /[ \t]+/); print a[1]" "a[2]}' \
  > "$BACKUP_DIR/remotes.txt"

# 记录 origin 各分支的旧 SHA — 改写后用 --force-with-lease=<branch>:<oldsha> 保住 lease 检查
# (没有任何 remote-tracking ref 时为空文件; origin/HEAD 也一并排除)
git for-each-ref --format='%(refname:short) %(objectname)' refs/remotes/origin/ \
  | sed 's|^origin/||; /^HEAD$/d' > "$BACKUP_DIR/origin-shas.txt"
ok "备份完成: $BACKUP_DIR"
echo "    回滚: git clone '$BACKUP_DIR/repo.bundle' <任意目录>  即得到改写前的完整仓库"

# ---------------- 改写历史 ----------------
info "开始改写历史..."

filter_repo_cmd() {
  if command -v git-filter-repo >/dev/null 2>&1; then
    echo "git-filter-repo"
  elif git filter-repo --version >/dev/null 2>&1; then
    echo "git filter-repo"
  else
    echo ""
  fi
}

FR_CMD=$(filter_repo_cmd)
[ "$FORCE_FALLBACK" = "1" ] && FR_CMD=""   # 测试钩子: 强制走 filter-branch 兜底
if [ "$FORCE_FALLBACK" != "1" ] && [ -z "$FR_CMD" ]; then
  info "未找到 git-filter-repo, 尝试自动安装..."
  pip3 install --quiet --user git-filter-repo >/dev/null 2>&1 \
    || python3 -m pip install --quiet --user git-filter-repo >/dev/null 2>&1 \
    || pipx install git-filter-repo >/dev/null 2>&1 \
    || true
  # 用户级 pip 安装目录进 PATH
  for d in "$HOME/Library/Python/"*/bin "$HOME/.local/bin"; do
    [ -x "$d/git-filter-repo" ] && export PATH="$d:$PATH" && break
  done
  FR_CMD=$(filter_repo_cmd)
fi

if [ -n "$FR_CMD" ]; then
  info "使用 git filter-repo 改写 (只重写命中的 commit/tag, 其余 SHA 不变)"
  FR_PATTERN="$PATTERN" "$FR_CMD" --force --message-callback 'import re as _re;_pat = _re.compile(os.environ["FR_PATTERN"].encode(), _re.MULTILINE);return _pat.sub(b"", message)'
else
  warn "git-filter-repo 不可用 (且安装失败), 回退到 git filter-branch (较慢; 注意不处理 tag message)"
  # sed 逐行处理: FB_PATTERN 作为地址正则, 命中行整行删除
  # 只改本地分支 (不改 refs/remotes, 保住 force-with-lease 的 lease 基准)
  FB_PATTERN="$SEDED_PATTERN" FILTER_BRANCH_SQUELCH_WARNING=1 \
    git filter-branch -f --msg-filter 'sed -E "/$FB_PATTERN/d"' -- \
    $(git for-each-ref --format='%(refname)' refs/heads/) >/dev/null
  # 清理 filter-branch 的 refs/original 备份
  git for-each-ref --format='%(refname)' refs/original/ |
    while IFS= read -r refname; do git update-ref -d "$refname"; done
fi

git reflog expire --expire=now --all
git gc --prune=now --quiet
ok "本地改写完成"

# 恢复远端配置
if [ -s "$BACKUP_DIR/remotes.txt" ]; then
  while read -r name url; do
    git remote remove "$name" >/dev/null 2>&1 || true
    git remote add "$name" "$url"
  done < "$BACKUP_DIR/remotes.txt"
  ok "远端配置已恢复 ($(wc -l < "$BACKUP_DIR/remotes.txt" | tr -d ' ') 个)"
fi

# ---------------- 验证 ----------------
info "验证改写结果..."
REMAIN="$(show_affected)"
if [ -n "$REMAIN" ]; then
  N=$(printf '%s\n' "$REMAIN" | wc -l | tr -d ' ')
  die "改写后仍有 $N 个命中 commit, 已中止 (未推送)。前几条:
$(printf '%s' "$REMAIN" | head -3)"
fi
ok "历史已干净: 所有 commit/tag message 中不再匹配该正则"
NEW_HEAD=$(git rev-parse HEAD)
info "HEAD: ${OLD_HEAD:0:8} → ${NEW_HEAD:0:8} (仅命中 commit 的 SHA 变化)"

# ---------------- 推送 ----------------
# lease 基准: 优先用改写前记录的 origin 分支 SHA (filter-repo 会把 refs/remotes 删掉,
# 默认 force-with-lease 会退化为直连远程查询; 显式 lease 在任何情况下都有效)
lease_ref() {
  awk -v b="$1" '$1==b{print $2}' "$BACKUP_DIR/origin-shas.txt" 2>/dev/null || true
}

push_lease() {
  local b=$1 oldsha
  oldsha=$(lease_ref "$b")
  if [ -n "$oldsha" ]; then
    git push --force-with-lease="$b:$oldsha" origin "$b"
  else
    # 分支原本不在 origin 上: 无 lease 可言, 普通 force
    git push --force origin "$b"
  fi
}

if [ "$PUSH" -eq 1 ]; then
  info "force push (lease 基于改写前记录的 origin 分支 SHA)..."
  if [ "$ALL_BRANCHES" -eq 1 ]; then
    git for-each-ref --format='%(refname:short)' refs/heads/ |
      while IFS= read -r b; do
        info "  强推分支: $b"
        push_lease "$b"
      done
  else
    info "  强推分支: $BRANCH"
    push_lease "$BRANCH"
  fi
  ok "推送完成"
  # 同步 remote-tracking refs (filter-branch 兜底路径不会改它们, 留下旧历史会让 git log --all 误报)
  git fetch origin --prune --quiet
  if [ "$ALL_BRANCHES" -eq 0 ]; then
    RESIDUAL=$(git log $(git for-each-ref --format='%(refname)' refs/remotes/origin/ refs/tags/) --format='%B%x00%H %s%x00' 2>/dev/null |
      while IFS= read -r -d '' body && IFS= read -r -d '' meta; do
        if printf '%s\n' "$body" | grep -qE -- "$PATTERN"; then printf '%s\n' "$meta"; fi
      done)
    if [ -n "$RESIDUAL" ]; then
      RN=$(printf '%s\n' "$RESIDUAL" | sort -u | wc -l | tr -d ' ')
      warn "origin 上仍有 $RN 个 commit 含目标 trailer (未推送的分支/tag 还指向旧历史):"
      printf '%s\n' "$RESIDUAL" | sort -u | head -10 | sed 's/^/    /'
      echo "    如需一并清理: 重跑 '$0 --all-branches' 并 git push --force-with-lease origin --tags"
    fi
  fi
else
  info "--no-push: 跳过推送 (本地改写已完成)"
fi

# ---------------- 刷新 GitHub 侧边栏 ----------------
print_manual_refresh() {
  cat <<'EOF'
手动刷新 GitHub Contributors 侧边栏 (文章验证: rename 默认分支最有效):
  1. 仓库 Settings → Branches → Default branch: 先切到一个临时分支
     (GitHub 不允许直接 rename 当前默认分支, 必须先切走; 临时分支可基于当前 HEAD 随便建)
  2. Branches 列表: 把默认分支改名为 <原名>-tmp, 确认后再改回原名
  3. Default branch 切回原分支
  4. 删除临时分支
  5. Ctrl+Shift+R 硬刷新仓库主页, 确认侧边栏 Claude 头像已消失
EOF
}

refresh_github() {
  # 用 gh API 复刻文章的"rename 默认分支"操作, 触发贡献者索引重建
  info "刷新 GitHub 贡献者索引 (切临时分支为默认 + 默认分支 rename 两次 + 切回)..."
  local repo default sha
  repo=$(gh repo view --json nameWithOwner -q .nameWithOwner) || return 1
  default=$(gh api "repos/$repo" --jq .default_branch) || return 1
  [ "$default" != "$BRANCH" ] && warn "远端默认分支($default)与本地分支($BRANCH)不同, 刷新将基于远端默认分支"
  sha=$(gh api "repos/$repo/git/ref/refs/heads/$default" --jq .object.sha) || return 1

  gh api -X POST   "repos/$repo/git/refs" -f "ref=refs/heads/$TMPB" -f "sha=$sha"
  gh api -X PATCH  "repos/$repo" -f "default_branch=$TMPB"
  gh api -X POST   "repos/$repo/git/refs" -f "ref=refs/heads/$REN" -f "sha=$sha"
  gh api -X DELETE "repos/$repo/git/refs/heads/$default"
  gh api -X POST   "repos/$repo/git/refs" -f "ref=refs/heads/$default" -f "sha=$sha"
  gh api -X DELETE "repos/$repo/git/refs/heads/$REN"
  gh api -X PATCH  "repos/$repo" -f "default_branch=$default"
  gh api -X DELETE "repos/$repo/git/refs/heads/$TMPB"
  return 0
}

if [ "$REFRESH" -eq 1 ] && [ "$PUSH" -eq 1 ]; then
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    TMPB="gh-refresh-$(date +%s)"
    REN="${BRANCH}--gh-refresh-$(date +%s)"
    if refresh_github; then
      ok "GitHub 侧操作完成"
      warn "侧边栏索引可能需要几分钟才生效, 请硬刷新 (Ctrl+Shift+R) 仓库主页确认"
    else
      warn "自动刷新失败, 尝试恢复仓库设置..."
      repo=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null) || repo=""
      if [ -n "$repo" ]; then
        gh api -X DELETE "repos/$repo/git/refs/heads/$TMPB" >/dev/null 2>&1 || true
        gh api -X DELETE "repos/$repo/git/refs/heads/$REN"  >/dev/null 2>&1 || true
        gh api -X PATCH  "repos/$repo" -f "default_branch=$BRANCH" >/dev/null 2>&1 || true
      fi
      die "刷新失败, 已尽力恢复 (删除临时分支/改名分支, 切回默认分支)。请到仓库 Settings 核对后手动完成:

$(print_manual_refresh)"
    fi
  else
    warn "gh CLI 不可用或未登录, 无法自动刷新侧边栏。推送已完成, 请手动操作:"
    print_manual_refresh
  fi
elif [ "$REFRESH" -eq 1 ]; then
  warn "--no-push: 跳过侧边栏刷新 (强推新历史后, 重跑本脚本或手动执行 rename 流程)"
fi

# ---------------- 收尾 ----------------
echo
info "全部完成 🎉"
echo
echo "  备份目录:  $BACKUP_DIR"
echo "  目标分支:  $BRANCH  (${OLD_HEAD:0:8} → ${NEW_HEAD:0:8})"
echo
warn "后续注意:"
echo " - 旧 SHA 全部失效, 引用旧 commit 的外部链接/PR/issue 会断"
echo " - 已 fork 的仓库不会自动同步, 需通知 fork 者重新 clone"
echo " - 侧边栏若数小时后仍显示旧头像, 参考文章再试 Private↔Public 切换"
