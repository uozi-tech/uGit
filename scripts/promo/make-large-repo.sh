#!/bin/sh
# 生成宣传片「4 万次提交」镜头用的大仓库：git fast-import 一次灌进 N 个提交（几秒钟）。
# 虚构作者、@example.com 邮箱、提交时间从 ANCHOR 往前每 20 分钟一个。已存在且提交数对得上就跳过。
# 用法：make-large-repo.sh <目标目录> [提交数=40000] [ANCHOR_EPOCH]
set -eu
DEST=${1:?目标目录}
COUNT=${2:-40000}
ANCHOR=${3:-$(( $(date +%s) / 3600 * 3600 ))}
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1 LC_ALL=C HOME="${TMPDIR:-/tmp}"

if [ -d "$DEST/.git" ] && [ "$(git -C "$DEST" rev-list --count HEAD 2>/dev/null || echo 0)" = "$COUNT" ]; then
  echo "$COUNT commits (cached)"; exit 0
fi
rm -rf "$DEST"; mkdir -p "$DEST"; cd "$DEST"
git init --quiet --initial-branch=main .

awk -v n="$COUNT" -v anchor="$ANCHOR" 'BEGIN {
  split("林晓|Mia Chen|王一舟|Alex Park|周宁|Sam Lee", names, "|")
  split("lin.xiao|mia|yizhou|alex|zhou.ning|sam", mails, "|")
  split("feat(core)|fix(sync)|perf(index)|refactor(store)|docs|test(search)|chore(deps)|style(ui)", kinds, "|")
  split("增量构建缓存|空字符串的边界条件|批量写入合并成一次事务|日志降噪|冷启动耗时|分页加载|快捷键冲突|错误提示文案|空状态插图|离线队列重试|索引重建|内存峰值|并发写锁|时区换算", topics, "|")
  split("Core|Sync|Search|Editor|Store|Render|Net|Settings|Export|Import|Theme|Widgets", areas, "|")
  for (i = 1; i <= n; i++) {
    a = (i * 7) % 6 + 1; k = (i * 5) % 8 + 1; t = (i * 3) % 14 + 1; r = (i * 11) % 12 + 1
    ts = anchor - (n - i) * 1200 - 86400
    msg = kinds[k] ": " topics[t]
    file = "Sources/" areas[r] "/" areas[r] "Module" (i % 9) ".swift"
    content = "// " areas[r] " module " (i % 9) "\nlet revision = " i "\n"
    printf "commit refs/heads/main\nmark :%d\n", i
    printf "author %s <%s@example.com> %d +0800\n", names[a], mails[a], ts
    printf "committer %s <%s@example.com> %d +0800\n", names[a], mails[a], ts
    printf "data %d\n%s\n", length(msg) + 0, msg
    if (i > 1) printf "from :%d\n", i - 1
    printf "M 644 inline %s\ndata %d\n%s\n", file, length(content), content
  }
}' | git fast-import --quiet
git reset --quiet --hard
echo "$(git rev-list --count HEAD) commits"
