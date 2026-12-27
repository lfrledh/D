import AppKit
import SwiftUI

/// Application-only navigation preference, never a project or frozen request field.
package struct WorkflowCanvasNavigationPreferences: Codable, Equatable {
    package var version = 1
    package var wheelSpeed = 1.0
    package static let speedRange = 0.25...4.0
    package var isValid: Bool { version == 1 && wheelSpeed.isFinite && Self.speedRange.contains(wheelSpeed) }
    package var resolvedSpeed: CGFloat { isValid ? CGFloat(wheelSpeed) : 1 }
    package init(version: Int = 1, wheelSpeed: Double = 1.0) {
        self.version = version
        self.wheelSpeed = wheelSpeed
    }
}

/// A finite set of presentation commands. Owners below invoke their existing actions.
package enum WorkflowKeyboardCommand: String, Codable, CaseIterable {
    case search, tags, leftTools, rightTools, activity, preview, pointer, hand, undo, redo, showAll, runCheck
    package var titleKey: String { "workspace.shortcut." + rawValue }
    package var defaultKey: String {
        switch self {
        case .search: "f"; case .tags: "t"; case .leftTools: "l"; case .rightTools: "r"
        case .activity: "a"; case .preview: "v"; case .pointer: "p"; case .hand: "h"
        case .undo: "z"; case .redo: "y"; case .showAll: "0"; case .runCheck: "g"
        }
    }
}

package struct WorkflowKeyBinding: Codable, Equatable, Hashable {
    package var key: String
    package var command = true
    package var option = true
    package var shift = false
    package var control = false
    package var display: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + key.uppercased()
    }
    package var valid: Bool {
        key.count == 1 && key.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
            && (command || control)
    }
    package var reserved: Bool {
        // System text editing, application File/Settings and send shortcuts keep ownership.
        command && !control && !option && ["a", "c", "v", "x", "z", "q", "w", "h", "m", "n", "o", "s", "e", "f"].contains(key)
    }
    package init(key: String, command: Bool = true, option: Bool = true, shift: Bool = false, control: Bool = false) {
        self.key = key.lowercased(); self.command = command; self.option = option; self.shift = shift; self.control = control
    }
    package init?(_ event: NSEvent) {
        guard let value = event.charactersIgnoringModifiers?.lowercased(), value.count == 1 else { return nil }
        self.init(key: value, command: event.modifierFlags.contains(.command), option: event.modifierFlags.contains(.option),
                  shift: event.modifierFlags.contains(.shift), control: event.modifierFlags.contains(.control))
    }
    package func matches(_ press: KeyPress) -> Bool {
        // Option may transform KeyPress.character; the synchronous native event retains the base key.
        let base = NSApp.currentEvent.flatMap { $0.type == .keyDown ? $0.charactersIgnoringModifiers?.lowercased() : nil }
            ?? press.key.character.lowercased()
        return key == base && command == press.modifiers.contains(.command)
            && option == press.modifiers.contains(.option) && shift == press.modifiers.contains(.shift)
            && control == press.modifiers.contains(.control)
    }
}

package struct WorkflowKeyboardPreferences: Codable, Equatable {
    package var overrides: [WorkflowKeyboardCommand: WorkflowKeyBinding] = [:]
    package func binding(_ command: WorkflowKeyboardCommand) -> WorkflowKeyBinding { overrides[command] ?? .init(key: command.defaultKey) }
    package var isValid: Bool {
        let values = WorkflowKeyboardCommand.allCases.map(binding)
        return values.allSatisfy { $0.valid && !$0.reserved } && Set(values).count == values.count
    }
    package func conflict(_ value: WorkflowKeyBinding, for command: WorkflowKeyboardCommand) -> WorkflowKeyboardCommand? {
        WorkflowKeyboardCommand.allCases.first { $0 != command && binding($0) == value }
    }
    package init(overrides: [WorkflowKeyboardCommand: WorkflowKeyBinding] = [:]) {
        self.overrides = overrides
    }
}
