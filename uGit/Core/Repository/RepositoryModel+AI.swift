import CommitMessageKit
import Foundation
import Observation

/// 「生成提交信息」的状态（每个打开的仓库一份）。
@Observable
final class CommitMessageAssist {
    enum State: Equatable {
        case idle
        case generating
        case failed(String)
    }

    var state: State = .idle
    @ObservationIgnored var task: Task<Void, Never>?

    var isGenerating: Bool { state == .generating }

    var errorMessage: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    func cancel() {
        task?.cancel()
        task = nil
        if state == .generating { state = .idle }
    }
}

extension RepositoryModel {
    /// 生成提交信息并回填编辑区（可编辑）。编辑区已有内容时先确认是否替换。
    func requestGeneratedCommitMessage() {
        guard !commitAssist.isGenerating else { return }
        if changes.draft.isEmpty || changes.draft.loadedFromHead || changes.draft.loadedFromMerge {
            generateCommitMessage()
        } else {
            confirmation = RepositoryConfirmation(
                title: String(localized: "用 AI 生成的内容替换当前提交说明？"),
                message: String(localized: "当前编辑区里的标题与详细说明会被生成结果覆盖。"),
                confirmTitle: String(localized: "生成并替换"),
                action: { [weak self] in self?.generateCommitMessage() }
            )
        }
    }

    func generateCommitMessage() {
        guard let ai else {
            commitAssist.state = .failed(AIConfigurationError.noProvider.description)
            return
        }
        let configuration: AIConfiguration
        do {
            configuration = try ai.configuration()
        } catch {
            commitAssist.state = .failed(error.description)
            return
        }
        let prompt = ai.commitPrompt
        let amend = changes.draft.amend
        let generator = commitMessageGenerator
        let client = client
        let root = root
        commitAssist.task?.cancel()
        commitAssist.state = .generating
        let assist = commitAssist
        assist.task = Task { [weak self] in
            do {
                let diff = try await CommitMessageGenerator.stagedDiff(client: client, repository: root, amend: amend)
                let message = try await generator.generate(diff: diff, configuration: configuration, customPrompt: prompt)
                try Task.checkCancellation()
                guard let self else { return }
                self.changes.draft.fillGenerated(summary: message.title, body: message.description ?? "")
                assist.state = .idle
            } catch is CancellationError {
                if assist.state == .generating { assist.state = .idle }
            } catch let error as CommitMessageGenerationError {
                assist.state = .failed(error.description)
            } catch {
                assist.state = .failed(GitErrorPresentation.message(for: error))
            }
            assist.task = nil
        }
    }
}
