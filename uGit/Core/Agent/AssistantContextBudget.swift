import AgentKit
import AgentRuntime
import Foundation

/// 一次请求里工具结果的总量上限（出站副本上做，内存里的会话与聊天记录保留全文）。
///
/// AgentKit 的 `AgentContextCompressor` 只折叠**更早轮次**的消息，当前这一轮整段原样保留；而一轮最多 16 步、
/// 每步的工具结果最多 4 万字符（`GitAgentTools.outputLimit`）。连续看几个大 diff，请求体就按每步 4 万字节线性涨：
/// 实测 15 次 `git_diff` 后第 16 次请求 60 万字节（约 20 万 token），整轮累计发送 483 万字节——多数模型的上下文
/// 直接撑爆，没撑爆的也在为同一批旧 diff 反复付费。
///
/// 做法：一次请求里工具结果合计超过 `limit` 时，从最早的开始折叠成「开头 `foldedHead` 个字符 + 一句说明」，
/// 直到降到 `target` 以下。
/// - 最后一条 assistant 消息之后的结果（模型还没读过的这一批）不动；
/// - 只改内容，不删消息：`tool_use` ↔ `tool_result` 的配对不受影响；
/// - 没超限时原样返回；折叠是确定性的（同一条结果每次折成同样的内容），所以已经折过的那段前缀在后续请求里不变，
///   模型服务的 prompt cache 照常命中。
/// - `target` 通常留得下最近两条最大的结果（2 × 4 万字符）：对比两个 diff 这类用法还能同时看到全文；
///   折叠后的开头累积多了，会退到只留最新一条。
nonisolated enum AssistantContextBudget {
    /// 一次请求里工具结果合计的字节上限（约 4 万 token）。
    static let limit = 120_000
    /// 超限后折到这个量以下。
    static let target = 90_000
    /// 折叠后保留的开头字符数。
    static let foldedHead = 1_500

    static func fit(_ messages: [AgentMessage], limit: Int = limit, target: Int = target,
                    foldedHead: Int = foldedHead) -> [AgentMessage] {
        var total = 0
        for case .toolResult(_, let content, _) in messages { total += content.utf8.count }
        guard total > limit else { return messages }

        // 最后一条 assistant 消息之后的结果是这一步刚拿到的，模型还没读过。
        let unread = (messages.lastIndex { if case .assistant = $0 { true } else { false } } ?? -1) + 1
        var fitted = messages
        for index in 0..<unread where total > target {
            guard case .toolResult(let id, let content, let isError) = fitted[index] else { continue }
            let folded = fold(content, head: foldedHead)
            guard folded.utf8.count < content.utf8.count else { continue }
            total -= content.utf8.count - folded.utf8.count
            fitted[index] = .toolResult(toolCallID: id, content: folded, isError: isError)
        }
        return fitted
    }

    static func fold(_ content: String, head: Int) -> String {
        guard content.utf8.count > head,
              let end = content.index(content.startIndex, offsetBy: head, limitedBy: content.endIndex),
              end < content.endIndex else { return content }
        return String(content[..<end]) + "\n…（这条较早的工具输出已折叠，原 \(content.utf8.count) 字节；需要细节时缩小范围重新调用工具）"
    }
}

/// 把 `AssistantContextBudget` 套在模型服务外面：每次请求发出前压一遍工具结果。
nonisolated struct BudgetedLLMProvider: AgentLLMProvider {
    let base: any AgentLLMProvider

    func stream(_ request: AgentChatRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        base.stream(fitted(request))
    }

    func chat(_ request: AgentChatRequest) async throws -> AgentChatResponse {
        try await base.chat(fitted(request))
    }

    private func fitted(_ request: AgentChatRequest) -> AgentChatRequest {
        var request = request
        request.messages = AssistantContextBudget.fit(request.messages)
        return request
    }
}
