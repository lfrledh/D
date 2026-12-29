import Foundation

public enum ProjectStoreError: DIssuePresenting, LocalizedError, Sendable, Equatable {
    case invalidProject(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case unsupportedSchema(Int)
    case unsafePath(String)
    case alreadyExists(String)
    case missingJob
    case missingAsset
    case missingDocument
    case invalidImage(String)
    case invalidTransition
    case externalModification
    case io(String, presentationCode: String? = nil, arguments: [String: String] = [:])

    public var errorDescription: String? {
        switch self {
        case .invalidProject(let reason, _, _): "无法读取这个项目：\(reason)"
        case .unsupportedSchema(let version): "此项目使用尚不支持的格式版本 \(version)，请使用兼容版本打开。"
        case .unsafePath(let path): "文件路径不安全或包含符号链接：\(path)"
        case .alreadyExists(let path): "目标已存在，未覆盖任何文件：\(path)"
        case .missingJob: "项目中找不到该任务。"
        case .missingAsset: "项目中找不到该作品。"
        case .missingDocument: "项目中找不到该探索文档。"
        case .invalidImage(let path): "图片无法完整解码，未登记为作品：\(path)"
        case .invalidTransition: "任务已经结束，不能重新改变其运行状态。"
        case .externalModification: "项目清单已被其他程序修改；现有文件已保留，请重新打开后检查。"
        case .io(let reason, _, _): "无法访问或保存项目文件：\(reason)。请检查磁盘连接、可用空间和访问权限。"
        }
    }
    public var presentation: DIssue {
        switch self {
        case .invalidProject(_, let code, let arguments): return .init(localizedDescription, code: code ?? "project.failure.invalidProject", arguments: arguments)
        case .io(_, let code, let arguments): return .init(localizedDescription, code: code ?? "project.failure.io", arguments: arguments)
        case .unsupportedSchema(let version): return .init(localizedDescription, code: "project.failure.unsupportedSchema", arguments: ["version": String(version)])
        case .unsafePath(let path): return .init(localizedDescription, code: "project.failure.unsafePath", arguments: ["path": path])
        case .alreadyExists(let path): return .init(localizedDescription, code: "project.failure.alreadyExists", arguments: ["path": path])
        case .invalidImage(let path): return .init(localizedDescription, code: "project.failure.invalidImage", arguments: ["path": path])
        case .missingJob: return .init(localizedDescription, code: "project.failure.missingJob")
        case .missingAsset: return .init(localizedDescription, code: "project.failure.missingAsset")
        case .missingDocument: return .init(localizedDescription, code: "project.failure.missingDocument")
        case .invalidTransition: return .init(localizedDescription, code: "project.failure.invalidTransition")
        case .externalModification: return .init(localizedDescription, code: "files.error.projectChanged")
        }
    }

}
