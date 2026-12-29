#!/bin/sh
# 界面画廊（make gallery）用的演示工作区：<假家目录>/Developer/ 下是宣传片同款的 lumen（脏工作区、两个工作树）
# 和一串陪衬仓库（欢迎页 / ⌘K 列表），<假家目录>/Scenarios/<场景>/lumen 是同一份历史派生出的各种仓库状态。
# 渲染时假家目录设成宿主进程的 CFFIXED_USER_HOME，界面上路径显示为 ~/…，不带出本机用户名。
#
# 场景（UICatalogStage.Scenario 按目录名找）：
#   clean     工作区干净，两条储藏
#   merge     合并停在冲突上：README 冲突、CHANGELOG 已暂存、另有一处未暂存
#   rebase    变基停在 1/2 的冲突上
#   detached  分离头指针（HEAD~3），工作区干净
#   empty     刚 git init、还没有提交，有一个未跟踪文件
#   agents    工作区干净；AI 工具开的工作树（.claude/worktrees/agent-…）有两个独有提交和未提交的改动，
#             另一个工作树放在别处（列表上显示路径）
#
# 用法：make-workspace.sh <假家目录> [ANCHOR_EPOCH]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
FAKE_HOME=${1:?假家目录}
ANCHOR=${2:-$(( $(date +%s) / 3600 * 3600 ))}
DEMO="$HERE/../promo/make-demo-repo.sh"
DEV="$FAKE_HOME/Developer"
SCN="$FAKE_HOME/Scenarios"
rm -rf "$DEV" "$SCN"
mkdir -p "$DEV" "$SCN"

# 只用隔离的 git 配置（不读 ~/.gitconfig、不签名、不跑 hooks）。
isolate() {
  export HOME="$1/.demo-home" XDG_CONFIG_HOME="$1/.demo-home/.config"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1 LC_ALL=C
  export GIT_AUTHOR_NAME="林晓" GIT_AUTHOR_EMAIL=lin.xiao@example.com
  export GIT_COMMITTER_NAME="林晓" GIT_COMMITTER_EMAIL=lin.xiao@example.com
  export GIT_AUTHOR_DATE="$ANCHOR +0800" GIT_COMMITTER_DATE="$ANCHOR +0800"
  export GIT_MERGE_AUTOEDIT=no GIT_EDITOR=true
}
commit() { git commit --quiet --no-verify --no-gpg-sign -m "$1"; }
# 替换文件第一行（BSD / GNU sed 通用写法）。
first_line() { printf '%s\n' "$2" > "$1.new"; tail -n +2 "$1" >> "$1.new"; mv "$1.new" "$1"; }

"$DEMO" "$DEV/lumen" "$ANCHOR" >/dev/null
for name in lumen-server lumen-ios design-tokens release-notes lumen-web docs-site infra; do
  d="$DEV/$name"; mkdir -p "$d"
  ( cd "$d"; isolate "$d"
    git init --quiet --initial-branch=main .
    echo ".demo-home/" > .git/info/exclude
    echo "# $name" > README.md
    git add README.md; commit "chore: 初始化" )
done

scenario() {
  dir="$SCN/$1/lumen"
  mkdir -p "$SCN/$1"
  "$DEMO" "$dir" "$ANCHOR" >/dev/null
  cd "$dir"; isolate "$dir"
  # 宣传片的脏工作区与工作树都不要：场景只关心各自的状态。
  git reset --quiet --hard
  git clean -fdq
  for wt in $(git worktree list --porcelain | sed -n 's/^worktree //p' | tail -n +2); do git worktree remove --force "$wt"; done
}

( scenario clean
  echo "- 草稿：导出为 PDF" >> README.md
  git stash push --quiet -m "WIP: 导出 PDF 的草稿"
  echo "// 试验：编辑器行高" >> Sources/Lumen/Editor/MarkdownRenderer.swift
  git stash push --quiet -m "试验行高" )

( scenario merge
  git checkout --quiet -b docs/readme-wording
  first_line README.md "# Lumen · 本地优先的 Markdown 笔记"
  mkdir -p docs; printf '# 更新日志\n\n- 1.2：置顶笔记\n' > docs/CHANGELOG.md
  git add --all; commit "docs: README 标题与更新日志"
  git checkout --quiet main
  first_line README.md "# Lumen Notes"
  git add --all; commit "docs: README 改用英文标题"
  git merge --quiet docs/readme-wording >/dev/null 2>&1 || true
  echo "    // TODO: 合并后再整理" >> Sources/Lumen/Note.swift )

( scenario rebase
  git checkout --quiet -b feature/readme-intro
  first_line README.md "# Lumen —— 写给自己的笔记"
  git add --all; commit "docs: 改写 README 开头"
  echo "- 支持 iCloud 同步" >> README.md
  git add --all; commit "docs: 补充同步说明"
  git checkout --quiet main
  first_line README.md "# Lumen（预览版）"
  git add --all; commit "docs: 标注预览版"
  git checkout --quiet feature/readme-intro
  git rebase main >/dev/null 2>&1 || true )

( scenario detached
  git checkout --quiet --detach HEAD~3 )

( scenario agents
  echo ".claude/" >> .git/info/exclude
  wt=".claude/worktrees/agent-ad9f1a2b011a3fca5"
  git worktree add --quiet -b worktree-agent-ad9f1a2b011a3fca5 "$wt" HEAD~2
  ( cd "$wt"
    echo "- 导出 PDF 时保留表格对齐" >> README.md
    git add --all; commit "fix(export): 导出 PDF 时表格列宽按内容计算"
    echo "// 列宽缓存" >> Sources/Lumen/Editor/MarkdownRenderer.swift
    git add --all; commit "perf(editor): 缓存表格列宽，长文档滚动不再重算"
    echo "// TODO: 空表格" >> Sources/Lumen/Note.swift
    git add Sources/Lumen/Note.swift
    echo "// 列宽上限" >> Sources/Lumen/Editor/MarkdownRenderer.swift
    printf '# 导出备忘\n' > EXPORT.md )
  git worktree add --quiet -b spike/search-index "$SCN/agents/elsewhere/search-index" )

( d="$SCN/empty/notes"; mkdir -p "$d"; cd "$d"; isolate "$d"
  git init --quiet --initial-branch=main .
  echo ".demo-home/" > .git/info/exclude
  git config user.name "林晓"; git config user.email lin.xiao@example.com
  printf '# 读书笔记\n\n- 《设计中的设计》\n' > README.md )

echo "workspace ready: $FAKE_HOME"
