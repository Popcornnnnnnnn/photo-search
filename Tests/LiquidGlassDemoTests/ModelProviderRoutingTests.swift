import Foundation
import Testing
@testable import LiquidGlassDemo

@Suite struct ModelProviderRoutingTests {
    @Test func chatGPTProfileRoundTripsWithoutCredentialsAndReportsEffectiveFallback() throws {
        let profile = ModelProviderProfile.chatGPT(accountID: "oaiapp_test", model: "account-model")
        var config = ModelProviderFile.default
        config.providers.append(profile)
        config.fallbackProviderID = profile.id
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(ModelProviderFile.self, from: data)
        #expect(decoded.activeProviderID == ModelProviderProfile.localQwen27B.id)
        #expect(decoded.providers.last?.chatgptAccountID == "oaiapp_test")
        #expect(!String(decoding: data, as: UTF8.self).contains("access_token"))
        let status = PhotoWorkerStatus.Snapshot(
            payload: .init(status: "running", requestedProviderId: config.activeProviderID, providerId: profile.id),
            activity: .indexing, updated: Date())
        #expect(decoded.effectiveProvider(worker: status)?.kind == .chatgpt)
    }
    @Test func pythonStatusFieldsDecodeIntoTheEffectiveProvider() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = Data(#"{"status":"running","requested_provider_id":"qwen-4090","provider_id":"qwen-local-35b-a3b","fallback_reason":"connection refused"}"#.utf8)
        let payload = try decoder.decode(PhotoWorkerStatus.Payload.self, from: data)
        #expect(payload.requestedProviderId == "qwen-4090")
        #expect(payload.providerId == "qwen-local-35b-a3b")
        #expect(payload.fallbackReason == "connection refused")
        let config = ModelProviderFile(
            activeProviderID: ModelProviderProfile.qwen4090.id,
            reprocessExisting: false,
            providers: [.qwen4090, .localQwen27B],
            fallbackProviderID: "qwen-local-35b-a3b"
        )
        let snapshot = PhotoWorkerStatus.Snapshot(payload: payload, activity: .indexing, updated: Date())
        #expect(config.effectiveProvider(worker: snapshot)?.model == "qwen3.5-35b-a3b-uncensored")
    }

    @Test func oldConfigurationStillDecodesWithoutFallbackOrSchedule() throws {
        let data = try JSONEncoder().encode(ModelProviderFile.default)
        let config = try JSONDecoder().decode(ModelProviderFile.self, from: data)
        #expect(config.fallbackProviderID == nil)
        #expect(config.effectiveProvider(worker: nil)?.id == ModelProviderProfile.localQwen27B.id)
        #expect(config.resolvedIndexingSchedule == .default)
    }

    @Test func onlyFreshMatchingWorkerMayReportTheFallbackAsActive() {
        let config = ModelProviderFile(
            activeProviderID: ModelProviderProfile.qwen4090.id,
            reprocessExisting: false,
            providers: [.qwen4090, .localQwen27B],
            fallbackProviderID: ModelProviderProfile.localQwen27B.id
        )
        var worker = PhotoWorkerStatus.Snapshot(
            payload: .init(status: "running", requestedProviderId: config.activeProviderID,
                           providerId: config.fallbackProviderID),
            activity: .indexing, updated: Date())
        #expect(config.effectiveProvider(worker: worker)?.id == config.fallbackProviderID)
        worker.activity = .stale
        #expect(config.effectiveProvider(worker: worker)?.id == config.activeProviderID)
        worker.activity = .paused
        #expect(config.effectiveProvider(worker: worker)?.id == config.activeProviderID)
        worker.activity = .indexing
        worker.payload.requestedProviderId = "old-selection"
        #expect(config.effectiveProvider(worker: worker)?.id == config.activeProviderID)
    }
}
