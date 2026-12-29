import Foundation

// 从 tolo（Apache-2.0，pr_check_logs.go）移植：失败的检查的日志，和重跑失败的任务。文字沿用它的。

/// 要看哪个检查。知道编号就直接用，否则从链接或 PR 最新提交的检查里找。
public struct PullRequestCheckRequest: Sendable, Decodable {
    public var runId: String?
    public var jobId: String?
    public var checkName: String?
    public var detailsUrl: String?

    public init(runId: String? = nil, jobId: String? = nil, checkName: String? = nil, detailsUrl: String? = nil) {
        (self.runId, self.jobId, self.checkName, self.detailsUrl) = (runId, jobId, checkName, detailsUrl)
    }
}

public struct PullRequestCheckLog: Sendable, Encodable {
    /// 拿不到日志不算出错，`reason` 说明原因。
    public var available = false
    public var provider: String
    public var checkName: String
    public var jobId = ""
    public var runId = ""
    public var log = ""
    public var truncated = false
    public var lineCount = 0
    public var reason = ""
    public var detailsUrl: String
}

public struct PullRequestRerun: Sendable, Encodable {
    public var ok = false
    public var supported = true
    public var provider: String
    public var runId = ""
    public var message = ""
}

enum CheckLogText {
    static let lineLimit = 150

    /// 去掉终端控制符，只留最后 150 行。
    static func tail(_ raw: String) -> (text: String, lines: Int, truncated: Bool) {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacing(#/\u{1B}\[[0-9;?]*[ -\/]*[@-~]/#, with: "")
        guard !text.trimmed.isEmpty else { return ("", 0, false) }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        while lines.last?.isEmpty == true { lines.removeLast() }
        let kept = lines.suffix(lineLimit)
        return (kept.joined(separator: "\n"), kept.count, kept.count < lines.count)
    }
}

extension PullRequestWorkbench {
    public func checkLog(number: Int, _ request: PullRequestCheckRequest) async throws -> PullRequestCheckLog {
        var result = PullRequestCheckLog(provider: host.rawValue, checkName: request.checkName ?? "", detailsUrl: request.detailsUrl ?? "")
        result.runId = request.runId?.trimmed ?? ""
        result.jobId = request.jobId?.trimmed ?? ""
        switch host {
        case .github: await gitHubLog(number, &result)
        case .gitlab: await gitLabLog(number, &result)
        case .gitea: await giteaLog(number, &result)
        }
        result.detailsUrl = result.detailsUrl.webLink
        return result
    }

    /// 读到就填进 `result`，返回平台的错误。
    private func fetchLog(_ path: String, _ result: inout PullRequestCheckLog) async -> String? {
        do {
            let reply = try await transport.send(PullRequestCall(method: "GET", url: base + path, body: nil, cache: .logTail))
            guard (200..<300).contains(reply.status) else { return "Log endpoint returned HTTP \(reply.status)" }
            let tail = CheckLogText.tail(String(decoding: reply.body, as: UTF8.self))
            (result.available, result.log, result.lineCount, result.truncated) = (true, tail.text, tail.lines, tail.truncated || reply.truncated)
            return nil
        } catch {
            return (error as? PullRequestFailure)?.message ?? "Cancelled"
        }
    }

    /// 说了名字就按名字找，没说就取第一个失败的。
    private func matches(_ name: String, failing: Bool, _ wanted: String) -> Bool {
        wanted.isEmpty ? failing : name.trimmed.lowercased() == wanted.trimmed.lowercased()
    }

    private func gitHubLog(_ number: Int, _ result: inout PullRequestCheckLog) async {
        if result.runId.isEmpty || result.jobId.isEmpty {
            let ids = CheckLink.gitHub(result.detailsUrl.trimmed)
            if result.runId.isEmpty { result.runId = ids.run }
            if result.jobId.isEmpty { result.jobId = ids.job }
        }
        if result.runId.isEmpty, result.jobId.isEmpty, number > 0 {
            for run in (try? await gitHubCheckRuns(number)) ?? [] where matches(run.name, failing: run.isFailing, result.checkName) {
                let ids = CheckLink.gitHub(run.link)
                result.runId = ids.run
                result.jobId = !ids.job.isEmpty ? ids.job : run.id > 0 && run.link.contains("/actions/runs/") ? String(run.id) : ""
                if result.detailsUrl.isEmpty { result.detailsUrl = run.link }
                if result.checkName.isEmpty { result.checkName = run.name }
                break
            }
        }
        guard isAuthenticated else {
            result.reason = "GitHub authentication is required to fetch Actions job logs."
            return
        }
        if !result.jobId.isEmpty, await fetchLog("\(repository)/actions/jobs/\(result.jobId.pathEscaped)/logs", &result) == nil { return }
        // 只知道是哪次运行，或者任务号读不到：取这次运行里失败的任务。
        if !result.runId.isEmpty, let jobs = try? await get("\(repository)/actions/runs/\(result.runId.pathEscaped)/jobs?per_page=100")["jobs"].array {
            for job in jobs where job["id"].int > 0 && String(job["id"].int) != result.jobId
                && CheckRules.run(status: job["status"].string, conclusion: job["conclusion"].string, state: "") == "failing" {
                guard await fetchLog("\(repository)/actions/jobs/\(job["id"].int)/logs", &result) == nil else { continue }
                result.jobId = String(job["id"].int)
                if result.checkName.isEmpty { result.checkName = job["name"].string }
                return
            }
        }
        result.reason = "Logs are hosted by an external check provider or unavailable via GitHub Actions API."
    }

    private struct CheckRun {
        var id: Int
        var name: String
        var link: String
        var isFailing: Bool
    }

    private func gitHubCheckRuns(_ number: Int) async throws -> [CheckRun] {
        let sha = try await inspect(number).target.headSha
        guard !sha.isEmpty else { return [] }
        return try await get("\(repository)/commits/\(sha.pathEscaped)/check-runs?per_page=100")["check_runs"].array.map {
            CheckRun(id: $0["id"].int, name: $0["name"].string, link: ($0["details_url"].string.isEmpty ? $0["html_url"] : $0["details_url"]).string,
                     isFailing: CheckRules.run(status: $0["status"].string, conclusion: $0["conclusion"].string, state: "") == "failing")
        }
    }

    private func gitLabLog(_ number: Int, _ result: inout PullRequestCheckLog) async {
        result.runId = "" // 只有 GitHub 用。
        if result.jobId.isEmpty { result.jobId = CheckLink.gitLabJob(result.detailsUrl) }
        if result.jobId.isEmpty, number > 0, let pipeline = try? await inspect(number).pipelineID, pipeline > 0,
           let jobs = try? await gitLabJobs(pipeline) {
            if let job = jobs.first(where: { matches($0["name"].string, failing: CheckRules.gitLabJob($0["status"].string) == "failing", result.checkName) }) {
                result.jobId = String(job["id"].int)
                if result.detailsUrl.isEmpty { result.detailsUrl = job["web_url"].string }
                if result.checkName.isEmpty { result.checkName = job["name"].string }
            }
        }
        guard !result.jobId.isEmpty else {
            result.reason = "Could not resolve a GitLab pipeline job ID for this check."
            return
        }
        if let failure = await fetchLog("\(repository)/jobs/\(result.jobId.pathEscaped)/trace", &result) {
            result.reason = "Failed to fetch GitLab job trace: \(failure)"
        }
    }

    private func gitLabJobs(_ pipeline: Int) async throws -> [JSON] {
        try await get("\(repository)/pipelines/\(pipeline)/jobs?per_page=100").array
    }

    /// 各版本 Gitea 的接口不一样，也可能没开；试一次，不行就说明。
    private func giteaLog(_ number: Int, _ result: inout PullRequestCheckLog) async {
        if isAuthenticated, number > 0, let tasks = try? await get("\(repository)/actions/tasks")["workflow_runs"].array {
            for task in tasks where task["id"].int > 0 && (result.checkName.isEmpty || matches(task["name"].string, failing: true, result.checkName)) {
                guard await fetchLog("\(repository)/actions/jobs/\(task["id"].int)/logs", &result) == nil, !result.log.isEmpty else { continue }
                result.jobId = String(task["id"].int)
                return
            }
        }
        (result.available, result.runId, result.jobId) = (false, "", "")
        result.reason = "This Gitea instance or external status check does not expose job logs via API. Open the check link in your browser to inspect full logs."
    }

    // MARK: 重跑

    public func rerunFailedChecks(number: Int, runId: String) async throws -> PullRequestRerun {
        var result = PullRequestRerun(provider: host.rawValue)
        switch host {
        case .gitea:
            result.supported = false
            result.message = "Gitea does not expose a standard API to rerun failed workflow jobs."
        case .github: await rerunGitHub(number, runId.trimmed, &result)
        case .gitlab: try await rerunGitLab(number, &result)
        }
        return result
    }

    private func rerunGitHub(_ number: Int, _ runId: String, _ result: inout PullRequestRerun) async {
        var runs = runId.isEmpty ? [] : [runId]
        if runs.isEmpty, number > 0 {
            for run in (try? await gitHubCheckRuns(number)) ?? [] where run.isFailing {
                let id = CheckLink.gitHub(run.link).run
                if !id.isEmpty, !runs.contains(id) { runs.append(id) }
            }
        }
        guard let first = runs.first else {
            result.message = "No failed GitHub Actions workflow runs were found for this pull request."
            return
        }
        result.runId = first
        var succeeded = 0, failure = "Failed to rerun GitHub Actions jobs."
        for id in runs where isAuthenticated {
            do {
                try await request("POST", "\(repository)/actions/runs/\(id.pathEscaped)/rerun-failed-jobs", [:])
                succeeded += 1
            } catch { failure = (error as? PullRequestFailure)?.message ?? failure }
        }
        result.ok = succeeded > 0
        result.message = succeeded > 0 ? "Requested rerun of failed jobs for \(succeeded) workflow run(s)." : failure
    }

    private func rerunGitLab(_ number: Int, _ result: inout PullRequestRerun) async throws {
        guard number > 0 else {
            result.message = "Pull request number is required."
            return
        }
        let pipeline = try await inspect(number).pipelineID
        guard pipeline > 0 else {
            result.message = "No GitLab pipeline is attached to this merge request."
            return
        }
        let jobs = try await gitLabJobs(pipeline)
        result.runId = String(pipeline)
        var retried = 0, failure = "No failed GitLab jobs could be retried."
        for job in jobs where CheckRules.gitLabJob(job["status"].string) == "failing" {
            do {
                try await request("POST", "\(repository)/jobs/\(job["id"].int)/retry", [:])
                retried += 1
            } catch { failure = (error as? PullRequestFailure)?.message ?? failure }
        }
        if retried > 0 {
            (result.ok, result.message) = (true, "Requested retry for \(retried) failed GitLab job(s).")
        } else if (try? await request("POST", "\(repository)/pipelines/\(pipeline)/retry", [:])) != nil {
            (result.ok, result.message) = (true, "Requested retry of the GitLab merge request pipeline.")
        } else {
            result.message = failure
        }
    }
}
