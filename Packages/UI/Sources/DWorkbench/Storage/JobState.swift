import DInference
import Foundation

public enum JobState: String, Codable, Sendable, CaseIterable {
    case queued, preparing, generating, cancelling, releasing, saving
    case completed, cancelled, failed, interrupted

    public var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed, .interrupted: true
        default: false
        }
    }

    public var title: String {
        switch self {
        case .queued: "排队中"
        case .preparing: "准备模型"
        case .generating: "生成中"
        case .cancelling: "正在取消"
        case .releasing: "释放计算资源"
        case .saving: "保存作品"
        case .completed: "已完成"
        case .cancelled: "已取消"
        case .failed: "失败"
        case .interrupted: "已中断"
        }
    }
}
