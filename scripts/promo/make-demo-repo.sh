#!/bin/sh
# 生成宣传片用的演示仓库：虚构项目「Lumen」（Markdown 笔记 App），虚构作者，@example.com 邮箱，
# remote 指向保留域名 git.example.com（托管请求全走 HostingStub 桩，不联网）。
# 可重复：同一个 ANCHOR（默认「现在」取整到小时）生成同样的历史；提交时间相对 ANCHOR 倒推，
# 界面上的「x 小时前 / x 天前」因此稳定。
#
# 用法：make-demo-repo.sh <目标目录> [ANCHOR_EPOCH]
# 只用隔离的 git 配置（不读 ~/.gitconfig、不签名、不跑 hooks），不联网。
set -eu
DEST=${1:?目标目录}
ANCHOR=${2:-$(( $(date +%s) / 3600 * 3600 ))}
rm -rf "$DEST"; mkdir -p "$DEST"; cd "$DEST"

export HOME="$DEST/.demo-home" XDG_CONFIG_HOME="$DEST/.demo-home/.config"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1 LC_ALL=C
mkdir -p "$HOME"
git init --quiet --initial-branch=main .
echo ".demo-home/" > .git/info/exclude

AUTHORS="林晓|lin.xiao@example.com
Mia Chen|mia@example.com
王一舟|yizhou@example.com
Alex Park|alex@example.com"

N=0
# commit <几小时前> <作者序号 1-4> <说明>
commit() {
  ago=$1; who=$(printf '%s\n' "$AUTHORS" | sed -n "${2}p"); shift 2
  ts=$(( ANCHOR - ago * 3600 ))
  export GIT_AUTHOR_NAME="${who%%|*}" GIT_AUTHOR_EMAIL="${who#*|}"
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
  export GIT_AUTHOR_DATE="$ts +0800" GIT_COMMITTER_DATE="$ts +0800"
  git add --all
  git commit --quiet --no-verify --no-gpg-sign --allow-empty -m "$1" ${2:+-m "$2"}
  N=$((N+1))
}
w() { mkdir -p "$(dirname "$1")"; cat > "$1"; }

w README.md <<'M'
# Lumen

一个本地优先的 Markdown 笔记 App（演示用虚构项目）。
M
w Sources/Lumen/Note.swift <<'M'
import Foundation

struct Note: Identifiable, Codable {
    let id: UUID
    var title: String
    var body: String
    var updatedAt: Date
}
M
commit 720 1 "chore: 初始化项目结构"

w Sources/Lumen/NoteStore.swift <<'M'
import Foundation

final class NoteStore {
    private(set) var notes: [Note] = []

    func add(_ note: Note) {
        notes.append(note)
    }

    func remove(id: UUID) {
        notes.removeAll { $0.id == id }
    }
}
M
commit 700 2 "feat: 笔记的增删"

w Sources/Lumen/Editor/MarkdownRenderer.swift <<'M'
import Foundation

enum MarkdownRenderer {
    static func render(_ source: String) -> AttributedString {
        (try? AttributedString(markdown: source)) ?? AttributedString(source)
    }
}
M
commit 650 3 "feat(editor): Markdown 预览"
commit 600 1 "docs: README 补充构建说明"
echo "- 本地优先，离线可用" >> README.md; commit 560 4 "docs: 补充特性列表"

w Sources/Lumen/Search/SearchIndex.swift <<'M'
import Foundation

/// 倒排索引：词 → 笔记 id。
final class SearchIndex {
    private var postings: [String: Set<UUID>] = [:]

    func index(_ note: Note) {
        for token in tokenize(note.title + " " + note.body) {
            postings[token, default: []].insert(note.id)
        }
    }

    func search(_ query: String) -> Set<UUID> {
        tokenize(query).map { postings[$0] ?? [] }.reduce(nil) { $0.map { $0.intersection($1) } ?? $1 } ?? []
    }

    private func tokenize(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}
M
commit 520 2 "feat(search): 全文搜索倒排索引"
commit 500 3 "test(search): 中英混排分词用例"
git tag -a v1.0.0 -m "Lumen 1.0"

# 功能分支：同步引擎
git switch --quiet -c feature/sync-engine
w Sources/Lumen/Sync/SyncEngine.swift <<'M'
import Foundation

/// 增量同步：只上传 updatedAt 晚于上次同步的笔记。
actor SyncEngine {
    private var lastSync: Date = .distantPast

    func changes(in store: [Note]) -> [Note] {
        store.filter { $0.updatedAt > lastSync }
    }

    func markSynced(at date: Date) {
        lastSync = date
    }
}
M
commit 470 4 "feat(sync): 增量同步引擎雏形"
commit 450 4 "feat(sync): 冲突时保留两份副本"
git switch --quiet main
commit 440 1 "fix: 启动时空库崩溃"
w Sources/Lumen/Editor/Shortcuts.swift <<'M'
enum Shortcut: String, CaseIterable {
    case bold = "⌘B"
    case italic = "⌘I"
    case link = "⌘K"
}
M
commit 420 3 "feat(editor): 常用快捷键"
GIT_MERGE_AUTOEDIT=no git merge --quiet --no-ff --no-edit feature/sync-engine -m "Merge branch 'feature/sync-engine'"
commit 400 4 "chore(sync): 同步日志降噪"

for i in 1 2 3 4 5 6 7 8; do
  echo "// tweak $i" >> Sources/Lumen/Editor/MarkdownRenderer.swift
  commit $((380 - i*20)) $(( (i % 4) + 1 )) "$(sed -n "${i}p" <<'L'
perf(editor): 长文档预览改为增量渲染
fix(editor): 代码块里的 Tab 被吞
style: 统一缩进
feat(editor): 表格语法支持
fix(search): 删除笔记后索引残留
refactor(store): 存储层拆出协议
feat: 笔记置顶
i18n: 补全英文文案
L
)"
done
git tag -a v1.1.0 -m "Lumen 1.1"

git switch --quiet -c feature/markdown-tables
echo "// tables" >> Sources/Lumen/Editor/MarkdownRenderer.swift
commit 150 2 "feat(editor): 表格列对齐"
git switch --quiet main
git switch --quiet -c fix/sync-timezone
commit 120 4 "fix(sync): 跨时区的 updatedAt 比较"
git switch --quiet main

# 最近一次提交：改动最「好看」的 diff，宣传镜头默认选中它。
w Sources/Lumen/Search/SearchIndex.swift <<'M'
import Foundation

/// 倒排索引：词 → 笔记 id。支持前缀匹配与按更新时间排序。
final class SearchIndex {
    private var postings: [String: Set<UUID>] = [:]
    private var updatedAt: [UUID: Date] = [:]

    func index(_ note: Note) {
        updatedAt[note.id] = note.updatedAt
        for token in tokenize(note.title + " " + note.body) {
            postings[token, default: []].insert(note.id)
        }
    }

    /// 每个词都允许前缀匹配：「syn」能搜到「sync」。
    func search(_ query: String) -> [UUID] {
        let sets = tokenize(query).map { prefix in
            postings.filter { $0.key.hasPrefix(prefix) }.values.reduce(into: Set<UUID>()) { $0.formUnion($1) }
        }
        guard var result = sets.first else { return [] }
        for set in sets.dropFirst() { result.formIntersection(set) }
        return result.sorted { (updatedAt[$0] ?? .distantPast) > (updatedAt[$1] ?? .distantPast) }
    }

    private func tokenize(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}
M
commit 2 1 "feat(search): 前缀匹配，结果按更新时间排序" "搜索框边打边出结果：每个词都按前缀匹配，多个词取交集，最近改过的笔记排在前面。"

# 远端：保留域名；origin/main 指在当前 HEAD，宣传片里提交之后显示「领先 1」。
git remote add origin https://git.example.com/lumen/lumen.git
git update-ref refs/remotes/origin/main HEAD
git branch --quiet --set-upstream-to=origin/main main
git update-ref refs/remotes/origin/feature/markdown-tables feature/markdown-tables
# 本仓库的提交身份（App 走隔离的 git，不读 ~/.gitconfig）。
git config user.name "林晓"
git config user.email lin.xiao@example.com
git config commit.gpgsign false

# 两个工作树（Worktree 页）：放在仓库旁边。
WT="$(dirname "$DEST")/lumen-worktrees"
rm -rf "$WT"
git worktree add --quiet "$WT/markdown-tables" feature/markdown-tables
git worktree add --quiet "$WT/sync-timezone" fix/sync-timezone

# 工作区未提交的改动：「agent 刚改完」的三个文件。NoteStore 里一处是调试残留（不该提交），
# 一处是真正的功能；按行暂存镜头只收下后者。
w Sources/Lumen/NoteStore.swift <<'M'
import Foundation

final class NoteStore {
    private(set) var notes: [Note] = []

    func add(_ note: Note) {
        print("[debug] add \(note.id)")
        notes.append(note)
    }

    func remove(id: UUID) {
        notes.removeAll { $0.id == id }
    }
}

extension NoteStore {
    /// 置顶的笔记排在最前，其余按更新时间倒序。
    var sorted: [Note] {
        notes.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
    }
}
M
w Sources/Lumen/Note.swift <<'M'
import Foundation

struct Note: Identifiable, Codable {
    let id: UUID
    var title: String
    var body: String
    var updatedAt: Date
    var isPinned = false
}
M
echo "- 笔记可以置顶，列表按更新时间排序" >> README.md
echo "$N commits; HEAD $(git rev-parse --short HEAD)"
