import Testing
import Foundation
@testable import LiquidGlassDemo

@Suite struct SettingsSectionTests {
    @Test func everySectionHasIconTitleAndSubtitle() {
        #expect(SettingsSection.allCases.count == 7)
        for section in SettingsSection.allCases {
            #expect(!section.icon.isEmpty)
            #expect(!section.title.isEmpty)
            #expect(!section.subtitle.isEmpty)
        }
    }

    /// The cog/⌘, always lands on General: closing the modal resets the section,
    /// so only an explicit deep link (the card's Customize) opens another page.
    @MainActor
    @Test func closingSettingsResetsToGeneral() {
        let ui = UIState()
        ui.settingsSection = .accessibility
        ui.showSettings = true
        ui.showSettings = false
        #expect(ui.settingsSection == .general)
    }
}

@Suite struct ModelProviderSettingsTests {
    @MainActor
    @Test func defaultsToLocalQwen27BWithOvernightSchedule() {
        let settings = ModelProviderSettings(configuration: .default)
        #expect(settings.activeProvider?.id == "qwen-local-35b-a3b")
        #expect(settings.activeProvider?.model == "qwen3.5-35b-a3b-uncensored")
        #expect(settings.activeProvider?.requiresTailscale == false)
        #expect(settings.activeProvider?.isOnDemandLocalModel == true)
        #expect(settings.configuration.reprocessExisting == false)
        #expect(settings.configuration.resolvedIndexingSchedule.overnightOnly == true)
        #expect(settings.configuration.resolvedIndexingSchedule.windowLabel == "02:00–07:00")
    }

    @MainActor
    @Test func addingProviderDoesNotReplaceExistingProvider() {
        let settings = ModelProviderSettings(configuration: .default)
        settings.beginAddingProvider()
        #expect(settings.configuration.providers.count == 1)
        #expect(settings.configuration.activeProviderID == "qwen-local-35b-a3b")
        #expect(settings.draftProvider?.id != "qwen-local-35b-a3b")
        settings.cancelEditing()
        #expect(settings.configuration.providers.count == 1)
    }

    @MainActor
    @Test func editingUsesDetachedDraftUntilSaved() {
        let settings = ModelProviderSettings(configuration: .default)
        settings.beginEditingProvider(.localQwen27B)
        settings.draftProvider?.name = "Changed Draft"
        #expect(settings.configuration.providers[0].name == "Local Qwen3.5 35B-A3B")
    }

    @Test func providerConfigurationRoundTripsSnakeCaseFile() throws {
        let data = try JSONEncoder().encode(ModelProviderFile.default)
        let decoded = try JSONDecoder().decode(ModelProviderFile.self, from: data)
        #expect(decoded == .default)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("active_provider_id"))
        #expect(json.contains("base_url"))
        #expect(json.contains("indexing_schedule"))
    }
}
