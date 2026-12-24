#!/bin/bash
# 把本地 glass-redesign 的干净代码快照同步到公开仓库 origin（ZhangJiShun/TokenGlass 的 main 分支）；
# 私有仓库 private 保留完整历史，公开仓库只收当前代码树（不含上游提交历史，也不含内部审查归档目录）。
# 加 --release 时再打安装包、发一个带安装包的发布页版本；
# 朋友的 App 每小时查这个发布页，查到更高的版本就在面板上提示（见 Updater.swift 的 updateRepo / releaseTag）。
#
# 用法：
#   scripts/publish-public.sh              只同步干净源码快照（快进推送，不强推）
#   scripts/publish-public.sh --auto       需要发版时用这个（只在用户说「发版」时运行）：这一批改动影响 App 的话，
#                                          自动把 releaseTag 的末位加 1、提交、备份到私有仓库，再打包并发布；
#                                          只改了文档 / 测试 / 脚本就只同步源码，不发版
#   scripts/publish-public.sh --auto --now 同上，但忽略「每天最多发一次」
#   scripts/publish-public.sh --release    同步源码 + 打包 + 发布页（标签 = Updater.swift 的 releaseTag）；不自动加版本号
#   scripts/publish-public.sh --dry-run    只检查、只打印要做什么，什么都不推
#
# 前提：当前在 glass-redesign；私有仓库 private 已经备份到同一个提交（先备份、再公开）。
# 公开之前会拦住：密钥特征、个人邮箱、不是匿名邮箱的新提交、.env / 证书文件。
set -euo pipefail
cd "$(dirname "$0")/.."

BRANCH=glass-redesign
PUBLIC_BRANCH=main
PUBLIC_REPO=ZhangJiShun/TokenGlass
PRIVATE_REPO=ZhangJiShun/tokei-glass
# 仅留在私有仓的历史内部审查归档，不推到公开仓
PUBLIC_EXCLUDES=(docs/features-2026-10 docs/review-2026-10)
PUB_NAME="Jason"
PUB_EMAIL="31171841+ZhangJiShun@users.noreply.github.com"

RELEASE=0
DRY=0
AUTO=0
NOW=0
for arg in "$@"; do
    case "$arg" in
        --release) RELEASE=1 ;;
        --auto) AUTO=1 ;;
        --now) NOW=1 ;;
        --dry-run) DRY=1 ;;
        *) echo "未知参数: ${arg}（可用 --auto / --now / --release / --dry-run）" >&2; exit 2 ;;
    esac
done
die() { echo "停止: $*" >&2; exit 1; }

# ---------- 1. 前提 ----------
[ "$(git rev-parse --abbrev-ref HEAD)" = "$BRANCH" ] || die "当前不在 ${BRANCH} 分支"
case "$(git remote get-url origin)" in
    "https://github.com/${PUBLIC_REPO}"|"https://github.com/${PUBLIC_REPO}.git") ;;
    *) die "origin 不是 ${PUBLIC_REPO}" ;;
esac

# 读取远端公开分支（如果新仓库还是空的，则返回空串）
fetch_public_tip() {
    if git ls-remote --exit-code --heads origin "$PUBLIC_BRANCH" >/dev/null 2>&1; then
        git fetch -q origin "$PUBLIC_BRANCH"
        git rev-parse FETCH_HEAD
    else
        echo ""
    fi
}

# 从公开分支最近一次提交说明里提取对应的私有仓源提交号（Source-Commit: <sha>）
source_commit_of() {
    local pub_sha="$1"
    [ -n "$pub_sha" ] || return 0
    git log -1 --format=%B "$pub_sha" | sed -nE 's/^Source-Commit: ([0-9a-f]{40})$/\1/p' | tail -n 1
}

# ---------- 1.5 --auto：这一批改动影响 App 吗？影响就自动加发布序号并备份 ----------
UPDATER=Tokei/Sources/Tokei/Updater.swift
APP_PATHS=(Tokei/Sources Tokei/Package.swift Tokei/package.sh Tokei/AppIcon.icns \
           LICENSE THIRD_PARTY_NOTICES.md Tokei/Sources/CZstd/LICENSE \
           collector scripts/build-collector.sh pricing.json pricing_overrides.json doubaowork-quota.js scripts/sync-claude-sessions)
if [ "$AUTO" = 1 ]; then
    CUR_TAG="$(sed -nE 's/.*static let releaseTag = "(v[^"]+)".*/\1/p' "$UPDATER" | head -n 1)"
    [[ "$CUR_TAG" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "读不到 Updater.swift 里的 releaseTag"
    NEXT_TAG="v${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"
    LAST_TAG="$(gh api "repos/${PUBLIC_REPO}/releases/latest" --jq .tag_name 2>/dev/null || true)"
    LAST_PUB_SHA=""
    LAST_SRC_SHA=""
    if [ -n "$LAST_TAG" ]; then
        LAST_PUB_SHA="$(gh api "repos/${PUBLIC_REPO}/commits/${LAST_TAG}" --jq .sha 2>/dev/null || true)"
        if [ -n "$LAST_PUB_SHA" ]; then
            git fetch -q origin "$LAST_PUB_SHA" 2>/dev/null || true
            if git cat-file -e "${LAST_PUB_SHA}^{commit}" 2>/dev/null; then
                LAST_SRC_SHA="$(source_commit_of "$LAST_PUB_SHA")"
            fi
        fi
    fi
    NEED=1
    DIFF_BASE="${LAST_SRC_SHA:-$LAST_PUB_SHA}"
    if [ -n "$DIFF_BASE" ] && git cat-file -e "${DIFF_BASE}^{commit}" 2>/dev/null; then
        # 注意 git diff --quiet：没有差别返回 0（支持无共同祖先的跨树对比）
        if git diff --quiet "$DIFF_BASE" HEAD -- "${APP_PATHS[@]}"; then NEED=0; fi
    fi
    # 每天最多发一次：今天（本机日期）已经发过就先攒着，等下一次改完再一起发；--now 可忽略
    if [ "$NEED" = 1 ] && [ "$NOW" != 1 ] && [ -n "$LAST_TAG" ]; then
        PUBLISHED_AT="$(gh api "repos/${PUBLIC_REPO}/releases/latest" --jq .published_at 2>/dev/null || true)"
        if [ -n "$PUBLISHED_AT" ]; then
            LAST_DAY="$(date -r "$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$PUBLISHED_AT" +%s)" +%F)"
            if [ "$LAST_DAY" = "$(date +%F)" ]; then
                NEED=2
            fi
        fi
    fi
    if [ "$NEED" = 0 ]; then
        echo "上次发版（${LAST_TAG}）之后没有影响 App 的改动：只同步源码，不发版"
    elif [ "$NEED" = 2 ]; then
        echo "今天已经发过版（${LAST_TAG}）：这批改动先攒着，只同步源码，下一次改完（隔天起）一起发版；急着发就加 --now"
    else
        RELEASE=1
        if gh release view "$CUR_TAG" --repo "$PUBLIC_REPO" >/dev/null 2>&1; then
            [ "$DRY" = 1 ] && { echo "（--dry-run）会把 releaseTag 从 ${CUR_TAG} 改成 ${NEXT_TAG} 并提交"; } || {
                git diff --quiet -- "$UPDATER" || die "${UPDATER} 有未提交的改动，先处理再发版"
                sed -i '' "s/static let releaseTag = \"${CUR_TAG}\"/static let releaseTag = \"${NEXT_TAG}\"/" "$UPDATER"
                git commit -q -m "发版 ${NEXT_TAG}" -- "$UPDATER"
                git push -q private "$BRANCH"
            }
        fi
    fi
fi

HEAD_SHA="$(git rev-parse HEAD)"
PRIVATE_SHA="$(git ls-remote private "refs/heads/${BRANCH}" | cut -f1)"
[ "$PRIVATE_SHA" = "$HEAD_SHA" ] || die "私有仓库还没备份到当前提交（先推 private 再公开）"
[ "$(gh api "repos/${PRIVATE_REPO}" --jq .visibility)" = "private" ] || die "${PRIVATE_REPO} 不是私有仓库"
[ "$(gh api "repos/${PUBLIC_REPO}" --jq .visibility)" = "public" ] || die "${PUBLIC_REPO} 不是公开仓库，确认过目标再改脚本"

# ---------- 2. 构造干净公开快照树 & 公开前安全检查 ----------
WORK="$(mktemp -d /private/tmp/tokei-publish.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

PUB_INDEX="$WORK/public.index"
GIT_INDEX_FILE="$PUB_INDEX" git read-tree "$HEAD_SHA"
GIT_INDEX_FILE="$PUB_INDEX" git rm -rf --cached --quiet --ignore-unmatch "${PUBLIC_EXCLUDES[@]}"
PUB_TREE="$(GIT_INDEX_FILE="$PUB_INDEX" git write-tree)"

REMOTE_PUB="$(fetch_public_tip)"
BASE_SRC="$(source_commit_of "$REMOTE_PUB")"
if [ -n "$BASE_SRC" ] && git cat-file -e "${BASE_SRC}^{commit}" 2>/dev/null; then
    NEW_COMMITS="$(git rev-list "${BASE_SRC}..${HEAD_SHA}")"
else
    # 首次发布：只校验非上游历史的本地提交（干净快照本身不含历史，仍对整棵树扫敏感信息）
    UPSTREAM_TIP="efce938073467f3fec10393ed31e7327fd25ae12"
    if git cat-file -e "${UPSTREAM_TIP}^{commit}" 2>/dev/null; then
        NEW_COMMITS="$(git rev-list "${UPSTREAM_TIP}..${HEAD_SHA}")"
    else
        NEW_COMMITS="$(git rev-list -n 50 "$HEAD_SHA")"
    fi
fi
NEW_COUNT="$(printf '%s' "$NEW_COMMITS" | grep -c . || true)"
echo "将从 ${NEW_COUNT} 个本地提交生成干净公开快照（不含上游历史，排除 ${PUBLIC_EXCLUDES[*]}）"

if [ "$NEW_COUNT" -gt 0 ]; then
    # 只放行 GitHub 匿名邮箱；其他邮箱要写进本机 .git/info/publish-allowed-emails（每行一个，不入库、不公开）才放行
    ALLOWED_FILE="$(git rev-parse --git-path info/publish-allowed-emails)"
    BAD_EMAIL=""
    while read -r sha author_email committer_email; do
        ok=1
        for e in "$author_email" "$committer_email"; do
            case "$e" in
                *@users.noreply.github.com|noreply@github.com|noreply@anthropic.com) ;;
                *) if [ -f "$ALLOWED_FILE" ] && grep -qxF "$e" "$ALLOWED_FILE"; then :; else ok=0; fi ;;
            esac
        done
        [ "$ok" = 1 ] || BAD_EMAIL="${BAD_EMAIL}${sha} ${author_email} ${committer_email}"$'\n'
    done < <(printf '%s\n' "$NEW_COMMITS" | xargs -n1 git log -1 --format='%h %ae %ce')
    [ -z "$BAD_EMAIL" ] || die "新提交里有未放行的邮箱，会泄露:
${BAD_EMAIL}（确认可以公开的话，写进 ${ALLOWED_FILE}）"
    SECRET_HITS="$(printf '%s\n' "$NEW_COMMITS" | xargs git log --no-walk -p \
        -G'((^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|BEGIN (RSA |OPENSSH |EC )?PRIVATE KEY|BEGIN (DSA) PRIVATE KEY)' \
        --format='%h' -- . ':!tests' ':!scripts/publish-public.sh' ':!scripts/hooks/pre-commit' 2>/dev/null | grep -E '^[0-9a-f]{7,}$' || true)"
    [ -z "$SECRET_HITS" ] || die "新提交里有疑似密钥: ${SECRET_HITS}"
fi

# 检查整棵公开快照树（而不是私有工作区）
TREE_FILES="$(git ls-tree -r --name-only "$PUB_TREE")"
FILE_HITS="$(printf '%s\n' "$TREE_FILES" | grep -E '(^|/)\.env($|\.)|\.p12$|\.pem$|\.mobileprovision$' || true)"
[ -z "$FILE_HITS" ] || die "公开快照里有证书 / 环境变量文件: ${FILE_HITS}"
MAIL_HITS="$(git grep -n -I -i -E '[A-Za-z0-9._%+-]+@(gmail|qq|163|126|outlook|icloud|hotmail)\.com' "$PUB_TREE" -- . ':!tests' ':!Tokei/Sources/TokeiUpdateSecurity' || true)"
[ -z "$MAIL_HITS" ] || die "公开快照里有个人邮箱:
${MAIL_HITS}"
TREE_SECRET_HITS="$(git grep -n -I -E '((^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|BEGIN (RSA |OPENSSH |EC )?PRIVATE KEY|BEGIN (DSA) PRIVATE KEY)' "$PUB_TREE" -- . ':!tests' ':!scripts/publish-public.sh' ':!scripts/hooks/pre-commit' || true)"
[ -z "$TREE_SECRET_HITS" ] || die "公开快照里有疑似密钥:
${TREE_SECRET_HITS}"
LOCAL_HOME_PREFIX="/Users/$(id -un)"
PATH_HITS="$({ git grep -c -I -F "$LOCAL_HOME_PREFIX" "$PUB_TREE" -- . ':!tests' ':!scripts/publish-public.sh' 2>/dev/null || true; } | wc -l | tr -d ' ')"
[ "$PATH_HITS" = "0" ] || echo "提示: 公开快照里仍有 ${PATH_HITS} 个文件写着本机用户名路径 ${LOCAL_HOME_PREFIX}"

# ---------- 3. 要发布的版本号 ----------
TAG="$(sed -nE 's/.*static let releaseTag = "(v[^"]+)".*/\1/p' "$UPDATER" | head -n 1)"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "读不到 Updater.swift 里的 releaseTag"
if [ "$RELEASE" = 1 ]; then
    if [ "$AUTO" != 1 ] && gh release view "$TAG" --repo "$PUBLIC_REPO" >/dev/null 2>&1; then
        die "发布页 ${TAG} 已经存在：先把 Updater.swift 里的 releaseTag 加 1、提交、备份，再发版"
    fi
    echo "将发布: ${TAG}（带 Apple 芯片安装包）"
else
    LATEST_ASSETS="$(gh release view --repo "$PUBLIC_REPO" --json assets --jq '.assets[].name' 2>/dev/null || true)"
    printf '%s\n' "$LATEST_ASSETS" | grep -qx 'tokei-collector.pyz' \
        || die "最新发布页还没有 tokei-collector.pyz，只推源码会让安装说明下载失败：加 --release 一起发版"
fi

if [ "$DRY" = 1 ]; then
    echo "（--dry-run）检查通过：公开树 ${PUB_TREE:0:12}，目标 ${PUBLIC_REPO}@${PUBLIC_BRANCH}，没有推送任何东西。"
    exit 0
fi

# ---------- 4. 生成干净提交并快进推送到公开仓 ----------
REMOTE_TREE=""
[ -z "$REMOTE_PUB" ] || REMOTE_TREE="$(git rev-parse "${REMOTE_PUB}^{tree}")"
if [ -n "$REMOTE_PUB" ] && [ "$REMOTE_TREE" = "$PUB_TREE" ]; then
    PUB_COMMIT="$REMOTE_PUB"
    echo "公开仓库内容已是最新，跳过重复提交"
else
    COMMIT_MSG="TokenGlass ${TAG}"$'\n\n'"Source-Commit: ${HEAD_SHA}"
    if [ -z "$REMOTE_PUB" ]; then
        PUB_COMMIT="$(GIT_AUTHOR_NAME="$PUB_NAME" GIT_AUTHOR_EMAIL="$PUB_EMAIL" \
                      GIT_COMMITTER_NAME="$PUB_NAME" GIT_COMMITTER_EMAIL="$PUB_EMAIL" \
                      git commit-tree "$PUB_TREE" -m "$COMMIT_MSG")"
    else
        PUB_COMMIT="$(GIT_AUTHOR_NAME="$PUB_NAME" GIT_AUTHOR_EMAIL="$PUB_EMAIL" \
                      GIT_COMMITTER_NAME="$PUB_NAME" GIT_COMMITTER_EMAIL="$PUB_EMAIL" \
                      git commit-tree "$PUB_TREE" -p "$REMOTE_PUB" -m "$COMMIT_MSG")"
    fi
    git push origin "${PUB_COMMIT}:refs/heads/${PUBLIC_BRANCH}"
    [ "$(git ls-remote origin "refs/heads/${PUBLIC_BRANCH}" | cut -f1)" = "$PUB_COMMIT" ] || die "推送后远端提交和本地不一致"
fi
echo "源码已同步到 https://github.com/${PUBLIC_REPO}/tree/${PUBLIC_BRANCH}"
[ "$RELEASE" = 1 ] || exit 0

# ---------- 5. 打包：从干净公开快照导出，在不含用户名的目录里编译，避免用户名写进二进制 ----------
mkdir -p "$WORK/src"
git archive "$PUB_TREE" | tar -x -C "$WORK/src"
(cd "$WORK/src/Tokei" && TOKEI_UPDATE_REPO="$PUBLIC_REPO" TOKEI_LOCAL_BUILD=1 TOKEI_ARCHS=arm64 \
    TOKEI_CODESIGN_IDENTITY=- TOKEI_APP_DIR="$WORK/app" ./package.sh > "$WORK/build.log" 2>&1) \
    || { tail -20 "$WORK/build.log" >&2; die "打包失败"; }
DMG_SRC="$WORK/src/Tokei/TokenGlass.dmg"
[ -f "$DMG_SRC" ] || die "没有生成 DMG（${DMG_SRC}）"
APP_OUT="$WORK/app/TokenGlass.app"
[ -d "$APP_OUT" ] || die "没有生成 ${APP_OUT}"

# 扫个人信息：用户名、中文实名、个人邮箱、本机证书名。
# 仅放行公开仓库地址 ZhangJiShun/TokenGlass，以及 LICENSE / THIRD_PARTY_NOTICES.md 中的版权署名 Copyright (c) 2026 ZhangJiShun。
LEAKS="$(python3 - "$APP_OUT" <<'PY'
import os, re, sys
app_root = sys.argv[1]
pat_general = re.compile(rb"(?i)(jason|zhangjishun(?!/tokenglass)|\xe5\xbc\xa0\xe7\xba\xaa\xe9\xa1\xba|[a-z0-9._%+-]+@(gmail|qq|163|126|outlook|icloud|hotmail|foxmail)\.com|moleGUI)")
pat_license = re.compile(rb"(?i)(jason|\xe5\xbc\xa0\xe7\xba\xaa\xe9\xa1\xba|[a-z0-9._%+-]+@(gmail|qq|163|126|outlook|icloud|hotmail|foxmail)\.com|moleGUI)")
license_files = {"Contents/Resources/LICENSE", "Contents/Resources/THIRD_PARTY_NOTICES.md"}
for root, _, files in os.walk(app_root):
    for name in files:
        path = os.path.join(root, name)
        if os.path.islink(path):
            continue
        rel = os.path.relpath(path, app_root)
        pat = pat_license if rel in license_files else pat_general
        m = pat.search(open(path, "rb").read())
        if m:
            print(f"{rel}: {m.group(0)[:40]!r}")
PY
)"
[ -z "$LEAKS" ] || die "安装包里发现个人信息，已中止（没有发布）:
${LEAKS}"
DMG="$WORK/TokenGlass-${TAG}-arm64.dmg"
cp "$DMG_SRC" "$DMG"

# ---------- 6. 发布页 ----------
PREV="$(gh release list --repo "$PUBLIC_REPO" --limit 1 --json tagName --jq '.[0].tagName' 2>/dev/null || true)"
PREV_SRC=""
if [ -n "$PREV" ]; then
    PREV_PUB="$(gh api "repos/${PUBLIC_REPO}/commits/${PREV}" --jq .sha 2>/dev/null || true)"
    if [ -n "$PREV_PUB" ]; then
        git fetch -q origin "$PREV_PUB" 2>/dev/null || true
        if git cat-file -e "${PREV_PUB}^{commit}" 2>/dev/null; then
            PREV_SRC="$(source_commit_of "$PREV_PUB")"
        fi
    fi
fi
if [ -n "$PREV_SRC" ] && git cat-file -e "${PREV_SRC}^{commit}" 2>/dev/null; then
    CHANGES="$(git log "${PREV_SRC}..HEAD" --no-merges --format='- %s' -- "${APP_PATHS[@]}" | grep -v -E '^- 发版 ' || true)"
else
    CHANGES="- TokenGlass（有数）首个独立开源版本：彻底重写全部上游代码并采用 MIT 协议发布"
fi
[ -n "$CHANGES" ] || CHANGES="- 其他改进和修复"
{
    echo "## 这个版本改了什么"
    echo "$CHANGES"
    echo
    echo "## 怎么装"
    echo "下载下面的 .dmg，把 TokenGlass 拖进「应用程序」。第一次打开如果被拦，到「系统设置 → 隐私与安全性」点「仍要打开」。只支持 Apple 芯片的 Mac。"
} > "$WORK/notes.md"

# 单文件采集器随发布页一起放：其他设备开同步时从 releases/latest/download/ 下载它
COLLECTOR_PYZ="$APP_OUT/Contents/Resources/tokei-collector.pyz"
[ -f "$COLLECTOR_PYZ" ] || die "安装包里没有 tokei-collector.pyz"
gh release create "$TAG" "$DMG" "$COLLECTOR_PYZ" --repo "$PUBLIC_REPO" --target "$PUBLIC_BRANCH" \
    --title "TokenGlass ${TAG}" --notes-file "$WORK/notes.md" --latest
LATEST="$(gh api "repos/${PUBLIC_REPO}/releases/latest" --jq .tag_name)"
[ "$LATEST" = "$TAG" ] || die "发布后最新版本是 ${LATEST}，不是 ${TAG}"
echo "已发布: https://github.com/${PUBLIC_REPO}/releases/tag/${TAG}"
