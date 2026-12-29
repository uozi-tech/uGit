import AgentProviders
import CloudKit
import CoreData
import Foundation
import SwiftData

/// 一次性开发工具：把共享 provider store 的 CloudKit schema 建到 **Development** 环境（计划 §9 Q12）。
///
/// CloudKit 的 Development 环境靠「第一次写入」即时生成 record type；三个 app 都钉在 Production，
/// 从来没人写过 Development，所以容器的 schema 是空的，也就没有东西能部署到 Production。
/// `initializeCloudKitSchema` 按托管对象模型写一条样例记录再删掉，把每个字段（包括可选字段）都建出来。
///
/// 只经 `make cloudkit-schema` 用：那个构建用 Apple Development 签名、entitlement 换成
/// `icloud-container-environment = Development`，带 `-UGitInitializeCloudKitSchema` 启动，跑完即退出。
/// store 放临时目录，不碰用户真实的 `providers.store`。
enum CloudKitSchemaInitializer {
    static let launchArgument = "-UGitInitializeCloudKitSchema"
    /// 只跑诊断（账号状态、建 / 取 zone、写一条探针记录），不建 schema。
    static let diagnoseArgument = "-UGitDiagnoseCloudKit"

    static func shouldRun(arguments: [String]) -> Bool {
        arguments.contains(launchArgument)
    }

    /// SwiftData 模型对应的 Core Data 模型（`initializeCloudKitSchema` 只在 `NSPersistentCloudKitContainer` 上有）。
    static func managedObjectModel() -> NSManagedObjectModel? {
        NSManagedObjectModel.makeManagedObjectModel(for: [LLMProvider.self])
    }

    /// 建 schema；成功返回生成的 record type 名（`CD_` 前缀）。
    static func run(containerID: String = ProviderStoreContainer.sharedCloudKitContainerID) throws -> [String] {
        guard let model = managedObjectModel() else {
            throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "无法从 SwiftData 模型生成 NSManagedObjectModel"])
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("uGit-cloudkit-schema-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let container = NSPersistentCloudKitContainer(name: ProviderStoreContainer.configurationName, managedObjectModel: model)
        let description = NSPersistentStoreDescription(url: directory.appendingPathComponent(ProviderStoreContainer.storeFileName))
        description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: containerID)
        description.shouldAddStoreAsynchronously = false
        container.persistentStoreDescriptions = [description]

        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }

        do {
            try container.initializeCloudKitSchema(options: [])
        } catch {
            throw DiagnosedError(underlying: error, details: diagnose(containerID: containerID))
        }
        return model.entities.compactMap(\.name).map { "CD_\($0)" }.sorted()
    }

    /// 失败时附上的诊断：账号状态、建 / 取 Core Data 用的 zone、列出全部 zone，各自的服务端原始说明
    /// （`initializeCloudKitSchema` 的错误只有 "Server Rejected Request"，HTTP 状态在 userInfo 里）。
    /// 不写记录：Development 环境会把探针的 record type 收进 schema，进而被部署到 Production。
    struct DiagnosedError: Error, CustomStringConvertible {
        let underlying: Error
        let details: String
        var description: String { "\(underlying)\n--- 诊断 ---\n\(details)" }
    }

    static func diagnose(containerID: String) -> String {
        let container = CKContainer(identifier: containerID)
        let done = DispatchSemaphore(value: 0)
        let lines = DiagnosticLines()
        container.accountStatus { status, error in
            lines.add("accountStatus=\(status.rawValue) error=\(String(describing: error))")
            done.signal()
        }
        done.wait()
        let zone = CKRecordZone(zoneName: "com.apple.coredata.cloudkit.zone")
        let operation = CKModifyRecordZonesOperation(recordZonesToSave: [zone], recordZoneIDsToDelete: nil)
        operation.modifyRecordZonesResultBlock = { result in
            switch result {
            case .success:
                lines.add("modifyRecordZones: ok")
            case .failure(let error):
                lines.add("modifyRecordZones: \((error as NSError).userInfo)")
                for (_, partial) in (error as? CKError)?.partialErrorsByItemID ?? [:] {
                    lines.add("partial: \((partial as NSError).userInfo)")
                }
            }
            done.signal()
        }
        container.privateCloudDatabase.add(operation)
        done.wait()
        let fetch = CKFetchRecordZonesOperation(recordZoneIDs: [zone.zoneID])
        fetch.fetchRecordZonesResultBlock = { result in
            switch result {
            case .success: lines.add("fetchRecordZones: ok")
            case .failure(let error):
                lines.add("fetchRecordZones: \((error as NSError).userInfo)")
                for (_, partial) in (error as? CKError)?.partialErrorsByItemID ?? [:] {
                    lines.add("partial: \((partial as NSError).userInfo)")
                }
            }
            done.signal()
        }
        container.privateCloudDatabase.add(fetch)
        done.wait()
        container.privateCloudDatabase.fetchAllRecordZones { zones, error in
            lines.add("fetchAllRecordZones: \(zones?.map(\.zoneID.zoneName) ?? []) error=\(String(describing: (error as NSError?)?.userInfo["CKHTTPStatus"] ?? error as Any))")
            done.signal()
        }
        done.wait()
        return lines.text
    }
}

/// 诊断输出收集器：CloudKit 回调跑在别的队列上，用锁保护。
private nonisolated final class DiagnosticLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    var text: String {
        lock.withLock { lines.joined(separator: "\n") }
    }
}
