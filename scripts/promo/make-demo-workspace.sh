#!/bin/sh
# 生成整个演示工作区：<假家目录>/Developer/ 下的 lumen（主演示仓库，含两个工作树）、lumen-monorepo
# （4 万次提交，速度镜头）和几个陪衬仓库（⌘K 列表）。渲染时假家目录设成宿主进程的 CFFIXED_USER_HOME，
# 界面上路径显示为 ~/Developer/…，宿主 App 的偏好 / Application Support 也落在这里，不碰用户的。
# 输出：冒号分隔的陪衬仓库路径（PROMO_EXTRA_REPOS）。
# 用法：make-demo-workspace.sh <假家目录> [ANCHOR_EPOCH]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
FAKE_HOME=${1:?假家目录}
ANCHOR=${2:-$(( $(date +%s) / 3600 * 3600 ))}
DEV="$FAKE_HOME/Developer"
mkdir -p "$DEV"
"$HERE/make-demo-repo.sh" "$DEV/lumen" "$ANCHOR" >/dev/null
"$HERE/make-large-repo.sh" "$DEV/lumen-monorepo" "${PROMO_LARGE_COMMITS:-40000}" "$ANCHOR" >/dev/null
for name in lumen-server lumen-ios design-tokens release-notes; do
  d="$DEV/$name"; rm -rf "$d"; mkdir -p "$d"
  ( cd "$d"
    export HOME="$d/.demo-home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 LC_ALL=C
    git init --quiet --initial-branch=main .
    echo ".demo-home/" > .git/info/exclude
    echo "# $name" > README.md
    git add README.md
    GIT_AUTHOR_NAME="Mia Chen" GIT_AUTHOR_EMAIL=mia@example.com GIT_COMMITTER_NAME="Mia Chen" GIT_COMMITTER_EMAIL=mia@example.com \
    GIT_AUTHOR_DATE="$ANCHOR +0800" GIT_COMMITTER_DATE="$ANCHOR +0800" \
      git commit --quiet --no-verify --no-gpg-sign -m "chore: 初始化" )
done
printf '%s' "$DEV/lumen-monorepo:$DEV/lumen-server:$DEV/lumen-ios:$DEV/design-tokens:$DEV/release-notes"
