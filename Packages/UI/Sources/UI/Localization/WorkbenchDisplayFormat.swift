import Foundation

@MainActor enum WorkbenchDisplayFormat {
    static func percent(_ value: Int, language: UILanguageStore?) -> String {
        workflowText(language, "common.format.percent", arguments: ["value": String(value)])
    }

    static func labelValue(_ label: String, _ value: String, language: UILanguageStore?) -> String {
        workflowText(language, "common.format.labelValue", arguments: ["label": label, "value": value])
    }

    static func points(_ value: Int, language: UILanguageStore?) -> String {
        workflowText(language, "common.format.points", arguments: ["value": String(value)])
    }

    static func seconds(_ value: Double, decimals: Int, language: UILanguageStore?) -> String {
        workflowText(language, "common.format.seconds", arguments: ["value": String(format: "%.*f", decimals, value)])
    }
}
