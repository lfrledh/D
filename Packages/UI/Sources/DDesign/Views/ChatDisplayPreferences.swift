import AppKit
import Foundation
import Observation
import SwiftUI

private struct PreferenceField: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(intValue: Int) { return nil }
    init(stringValue: String) { self.stringValue = stringValue }
}

/// Local presentation choices. They are never part of a chat request or project record.
package struct ChatDisplayPreferences: Codable, Equatable {
    package enum Theme: String, Codable, CaseIterable {
        case system, light, dark
    }

    package enum SendShortcut: String, Codable, CaseIterable {
        case commandReturn, `return`
    }

    package static let storageKey = "d.chat.displayPreferences.v1"
    package static let defaultTextPointSize = 14
    package static let defaultTranscriptWidth = 760

    package var endSound: Bool? = nil
    package var theme: Theme = .system
    package var textPointSize = ChatDisplayPreferences.defaultTextPointSize
    package var transcriptWidth = ChatDisplayPreferences.defaultTranscriptWidth
    package var wrapsCode = false
    package var sendShortcut: SendShortcut = .return
    package var appearance: WorkbenchAppearance? = nil
    package var canvasNavigation: WorkflowCanvasNavigationPreferences? = nil
    package var workflowKeyboard: WorkflowKeyboardPreferences? = nil

    package init() { appearance = resolvedAppearance }

    private enum CodingKeys: String, CodingKey {
        case endSound, theme, textPointSize, transcriptWidth, wrapsCode, sendShortcut, appearance, canvasNavigation, workflowKeyboard
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try decoder.container(keyedBy: PreferenceField.self).allKeys.count == values.allKeys.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Unsupported appearance field"))
        }
        endSound = try values.decodeIfPresent(Bool.self, forKey: .endSound)
        theme = try values.decode(Theme.self, forKey: .theme)
        textPointSize = try values.decode(Int.self, forKey: .textPointSize)
        transcriptWidth = try values.decode(Int.self, forKey: .transcriptWidth)
        wrapsCode = try values.decode(Bool.self, forKey: .wrapsCode)
        sendShortcut = try values.decode(SendShortcut.self, forKey: .sendShortcut)
        canvasNavigation = try values.decodeIfPresent(WorkflowCanvasNavigationPreferences.self, forKey: .canvasNavigation)
        workflowKeyboard = try values.decodeIfPresent(WorkflowKeyboardPreferences.self, forKey: .workflowKeyboard)
        appearance = try values.decodeIfPresent(WorkbenchAppearance.self, forKey: .appearance)
    }

    package var resolvedAppearance: WorkbenchAppearance {
        var value = appearance ?? WorkbenchAppearance()
        if value.local == nil { value.local = WorkbenchLocalAppearance() }
        return value
    }

    /// Publish the same effective choice to native surfaces and the settings picker.
    /// Resolving appearance never rewrites the stored palette.
    fileprivate var resolvedForDisplay: Self {
        var value = self
        value.appearance = resolvedAppearance
        return value
    }

    package var preferredColorScheme: ColorScheme? {
        switch theme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    package var isValid: Bool {
        (12...28).contains(textPointSize) && (480...1100).contains(transcriptWidth)
            && (appearance?.isValid ?? true) && (canvasNavigation?.isValid ?? true) && (workflowKeyboard?.isValid ?? true)
    }
}

/// An invalid stored record remains untouched until the user explicitly resets it.
@MainActor @Observable
package final class ChatDisplayPreferencesState {
    // A window with an explicit theme cannot tell us which scheme the system
    // currently uses. Observe the application, independently of window overrides.
    package var resolvedColorScheme: ColorScheme {
        preferences.preferredColorScheme ?? SystemAppearance.shared.scheme
    }

    @MainActor @Observable fileprivate final class SystemAppearance {
        static let shared = SystemAppearance()
        private(set) var scheme: ColorScheme
        @ObservationIgnored private var observation: NSKeyValueObservation?

        private init() {
            let application = NSApplication.shared
            scheme = Self.currentScheme()
            observation = application.observe(\.effectiveAppearance) { [weak self] _, _ in
                Task { @MainActor in
                    self?.scheme = Self.currentScheme()
                }
            }
        }

        private static func currentScheme() -> ColorScheme {
            NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        }
    }

    private static let seedConsumedKey = "D.Appearance.initialSeedConsumed"
    private let settings: UserDefaults?
    package let appearanceDirectory: URL?
    @ObservationIgnored package let backgroundTextures = WorkbenchBackgroundTextures()
    @ObservationIgnored private let commitAppearance: (UserDefaults) -> Bool
    private var wallpaperRequest = UUID()
    package private(set) var wallpaperPreparing = false
    package private(set) var wallpaperIssue = false
    package private(set) var preferences = ChatDisplayPreferences()
    package private(set) var hasInvalidStoredRecord = false

    package init(settings: UserDefaults? = nil, appearanceDirectory: URL? = nil,
         commitAppearance: @escaping (UserDefaults) -> Bool = { $0.synchronize() }) {
        self.settings = settings
        self.commitAppearance = commitAppearance
        self.appearanceDirectory = appearanceDirectory
        guard let settings, let stored = settings.object(forKey: ChatDisplayPreferences.storageKey) else {
            // A prepared review can seed this one new instance. Never overwrite a
            // persisted record, follow a link, or borrow another instance's suite.
            if let directory = appearanceDirectory {
                let seed = directory.appendingPathComponent("initial-preferences.json")
                if settings?.bool(forKey: Self.seedConsumedKey) != true,
                   FileManager.default.fileExists(atPath: seed.path) {
                    guard seed.resolvingSymlinksInPath().standardizedFileURL == seed.standardizedFileURL,
                          let size = try? seed.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32768,
                          let data = try? Data(contentsOf: seed),
                          let decoded = try? JSONDecoder().decode(ChatDisplayPreferences.self, from: data), decoded.isValid else {
                        hasInvalidStoredRecord = true; return
                    }
                    preferences = decoded.resolvedForDisplay
                    settings?.set(data, forKey: ChatDisplayPreferences.storageKey)
                    settings?.set(true, forKey: Self.seedConsumedKey)
                    return
                }
            }
            return
        }
        guard let data = stored as? Data,
              let decoded = try? JSONDecoder().decode(ChatDisplayPreferences.self, from: data),
              decoded.isValid else {
            hasInvalidStoredRecord = true
            return
        }
        preferences = decoded.resolvedForDisplay
        if !settings.bool(forKey: Self.returnMigrationKey), decoded.sendShortcut == .commandReturn {
            // Patch only the shortcut. Unsupported keys were rejected above. Keep legacy appearance fields.
            guard var raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            raw["sendShortcut"] = ChatDisplayPreferences.SendShortcut.return.rawValue
            guard let migrated = try? JSONSerialization.data(withJSONObject: raw) else { return }
            settings.set(migrated, forKey: ChatDisplayPreferences.storageKey)
            preferences.sendShortcut = .return
        }
        settings.set(true, forKey: Self.returnMigrationKey)
    }

    private static let returnMigrationKey = ChatDisplayPreferences.storageKey + ".returnMigrated"

    /// Returns false for an invalid candidate or while a damaged record is protected.
    @discardableResult
    package func update(_ candidate: ChatDisplayPreferences) -> Bool {
        guard !hasInvalidStoredRecord, candidate.isValid else { return false }
        if let settings, let stored = settings.object(forKey: ChatDisplayPreferences.storageKey) {
            guard let data = stored as? Data,
                  let decoded = try? JSONDecoder().decode(ChatDisplayPreferences.self, from: data),
                  decoded.isValid else {
                hasInvalidStoredRecord = true
                return false
            }
        }
        guard let data = try? JSONEncoder().encode(candidate) else { return false }
        settings?.set(true, forKey: Self.returnMigrationKey)
        settings?.set(data, forKey: ChatDisplayPreferences.storageKey)
        if preferences.appearance?.local?.wallpaper != candidate.appearance?.local?.wallpaper {
            backgroundTextures.clear()
        }
        preferences = candidate.resolvedForDisplay
        return true
    }

    package func cancelWallpaperPreparation() {
        wallpaperRequest = UUID(); wallpaperPreparing = false
    }

    package func markWallpaperUnavailable() { wallpaperIssue = true }

    package func wallpaperURL() -> URL? {
        guard let name = preferences.appearance?.local?.wallpaper else { return nil }
        return try? ownedWallpaperURL(name, createDirectory: false)
    }

    private func ownedWallpaperURL(_ name: String, createDirectory: Bool) throws -> URL {
        guard WorkbenchLocalAppearance.isOwnedName(name), let directory = appearanceDirectory,
              directory.isFileURL,
              directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw WorkbenchWallpaperError.unavailable
        }
        if createDirectory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let url = directory.appendingPathComponent(name)
        guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path else {
            throw WorkbenchWallpaperError.unavailable
        }
        return url
    }

    /// The panel grants access to this one source. A serial decoder prepares an
    /// owned sRGB preview; stale completions have no write or cleanup authority.
    package func importWallpaper(_ source: URL) async {
        cancelWallpaperPreparation()
        let ticket = wallpaperRequest
        let initial = preferences
        let stored = settings?.object(forKey: ChatDisplayPreferences.storageKey) as? Data
        wallpaperPreparing = true; wallpaperIssue = false
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() }
            if wallpaperRequest == ticket { wallpaperPreparing = false } }
        do {
            let bytes = try await WorkbenchWallpaperDecoder.shared.prepare(source)
            try Task.checkCancellation()
            guard ticket == wallpaperRequest, preferences == initial,
                  (settings?.object(forKey: ChatDisplayPreferences.storageKey) as? Data) == stored,
                  !hasInvalidStoredRecord else { throw WorkbenchWallpaperError.changedOwner }
            let name = UUID().uuidString + ".png"
            let destination = try ownedWallpaperURL(name, createDirectory: true)
            try WorkbenchWallpaperPublication.publish(bytes, to: destination)
            var candidate = preferences
            var appearance = candidate.resolvedAppearance
            var local = appearance.local ?? WorkbenchLocalAppearance()
            let previous = local.wallpaper
            local.wallpaper = name; appearance.local = local; candidate.appearance = appearance
            let prepared = backgroundTextures.entry
            guard update(candidate) else {
                try? FileManager.default.removeItem(at: destination)
                throw WorkbenchWallpaperError.saveFailed
            }
            if let settings, !commitAppearance(settings) {
                // Restore the previous choice in memory and preferences. If even
                // rollback cannot flush, retain both copies for safe recovery.
                if let stored { settings.set(stored, forKey: ChatDisplayPreferences.storageKey) }
                else { settings.removeObject(forKey: ChatDisplayPreferences.storageKey) }
                preferences = initial
                if let prepared { backgroundTextures.store(prepared, generation: backgroundTextures.generation) }
                if commitAppearance(settings) { try? FileManager.default.removeItem(at: destination) }
                throw WorkbenchWallpaperError.saveFailed
            }
            removeRetiredWallpaper(previous)
        } catch {
            if ticket == wallpaperRequest { wallpaperIssue = true }
        }
    }

    @discardableResult package func restoreSolidCanvas() -> Bool {
        cancelWallpaperPreparation()
        let previous = preferences.appearance?.local?.wallpaper
        let initial = preferences
        let stored = settings?.data(forKey: ChatDisplayPreferences.storageKey)
        var candidate = preferences
        var appearance = candidate.resolvedAppearance
        var local = appearance.local ?? WorkbenchLocalAppearance()
        local.wallpaper = nil; appearance.local = local; candidate.appearance = appearance
        let prepared = backgroundTextures.entry
        guard update(candidate) else { return false }
        // Keep the old copy if the preference flush is not confirmed.
        if let settings, !commitAppearance(settings) {
            if let stored { settings.set(stored, forKey: ChatDisplayPreferences.storageKey) }
            else { settings.removeObject(forKey: ChatDisplayPreferences.storageKey) }
            preferences = initial
            if let prepared { backgroundTextures.store(prepared, generation: backgroundTextures.generation) }
            _ = commitAppearance(settings)
            wallpaperIssue = true; return false
        }
        wallpaperIssue = false; removeRetiredWallpaper(previous)
        return true
    }

    private func removeRetiredWallpaper(_ name: String?) {
        guard let name, name != preferences.appearance?.local?.wallpaper,
              let url = try? ownedWallpaperURL(name, createDirectory: false) else { return }
        // Exact prior owned file only. Never scan or delete unknown files.
        try? FileManager.default.removeItem(at: url)
    }

    package func reset() {
        cancelWallpaperPreparation()
        settings?.removeObject(forKey: ChatDisplayPreferences.storageKey)
        backgroundTextures.clear()
        preferences = ChatDisplayPreferences()
        hasInvalidStoredRecord = false
    }
}

private struct ChatDisplayPreferencesKey: EnvironmentKey {
    static let defaultValue = ChatDisplayPreferences()
}

extension EnvironmentValues {
    package var chatDisplayPreferences: ChatDisplayPreferences {
        get { self[ChatDisplayPreferencesKey.self] }
        set { self[ChatDisplayPreferencesKey.self] = newValue }
    }
}
