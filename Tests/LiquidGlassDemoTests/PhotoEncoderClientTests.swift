import Foundation
import Testing
@testable import LiquidGlassDemo

/// Guards the stdio contract with the encoder host. `read(upToCount:)` blocks
/// until it fills the requested count, so a short reply must be read with
/// `availableData`; that regression is what this test pins down.
@Suite struct PhotoEncoderClientTests {
    @Test func statusRoundTripsOverThePipe() async throws {
        let client = PhotoEncoderClient()
        guard client.isAvailable else { return }  // no backend checkout to talk to
        defer { client.shutdown() }

        let response = try await client.send(.status) { _, _ in }

        #expect(response.event == "status")
        #expect(response.loaded == false)
        #expect(response.dimensions == 2048)
    }

    /// The host loads the encoder before answering an embed, so a `loaded` line
    /// can arrive first. Reading it as the answer leaves the real vector in the
    /// pipe and the *next* query then receives this one's vector.
    @Test func embedSkipsALoadedLineAndReturnsItsOwnVector() async throws {
        let script = try StubHost.make(
            replies: [
                #"{"event":"loaded","dimensions":2048,"resident_bytes":123}"#,
                #"{"event":"vector","dimensions":2048,"vector":[1.5,2.5]}"#,
            ]
        )
        defer { StubHost.remove(script) }
        let client = PhotoEncoderClient(command: ["/bin/zsh", script.path])
        defer { client.shutdown() }

        let response = try await client.send(.embed("约会")) { _, _ in }

        #expect(response.event == "vector")
        #expect(response.vector == [1.5, 2.5])
    }

    @Test func backendFieldIsParsedFromStatusAndLifecycleEvents() async throws {
        let script = try StubHost.make(
            replies: [
                #"{"event":"status","loaded":true,"dimensions":2048,"resident_bytes":1320,"backend":"mlx-text-6bit"}"#,
            ]
        )
        defer { StubHost.remove(script) }
        let client = PhotoEncoderClient(command: ["/bin/zsh", script.path])
        defer { client.shutdown() }

        let response = try await client.send(.status) { _, _ in }

        #expect(response.loaded == true)
        #expect(response.residentBytes == 1320)
        #expect(response.backend == "mlx-text-6bit")
    }
    @Test func aSilentHostTimesOutAndTheNextSearchRestartsIt() async throws {
        let script = try StubHost.make(replies: [#"{"event":"status","loaded":false}"#], firstRequestHangs: true)
        defer { StubHost.remove(script) }
        let client = PhotoEncoderClient(command: ["/bin/zsh", script.path], requestTimeout: 0.2)
        defer { client.shutdown() }
        do {
            _ = try await client.send(.status) { _, _ in }
            Issue.record("A silent host must time out")
        } catch {
            #expect(error.localizedDescription.contains("timed out"))
        }
        let response = try await client.send(.status) { _, _ in }
        #expect(response.event == "status")
    }

    @Test func cancellationStopsTheOldReadWithoutConsumingTheNextReply() async throws {
        let script = try StubHost.make(replies: [#"{"event":"status","loaded":false}"#], firstRequestHangs: true)
        defer { StubHost.remove(script) }
        let client = PhotoEncoderClient(command: ["/bin/zsh", script.path], requestTimeout: 5)
        defer { client.shutdown() }
        let request = Task { try await client.send(.status) { _, _ in } }
        try await StubHost.waitUntilStarted(script)
        request.cancel()
        do {
            _ = try await request.value
            Issue.record("The cancelled request must finish with cancellation")
        } catch { #expect(error is CancellationError) }
        let response = try await client.send(.status) { _, _ in }
        #expect(response.event == "status")
    }

    @Test func quittingDoesNotWaitForASilentHost() async throws {
        let script = try StubHost.make(replies: [], firstRequestHangs: true)
        defer { StubHost.remove(script) }
        let client = PhotoEncoderClient(command: ["/bin/zsh", script.path], requestTimeout: 5)
        let request = Task { try await client.send(.status) { _, _ in } }
        try await StubHost.waitUntilStarted(script)
        let start = Date()
        client.shutdown()
        #expect(Date().timeIntervalSince(start) < 1)
        do {
            _ = try await request.value
            Issue.record("Shutdown must release an active request")
        } catch { }
    }

}

/// A tiny stand-in for the encoder host: echoes canned replies to each request.
enum StubHost {
    struct Script {
        let directory: URL
        let path: String
    }

    static func make(replies: [String], firstRequestHangs: Bool = false) throws -> Script {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-search-stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("stub-host.sh")
        let marker = directory.appendingPathComponent("started").path
        let hang = firstRequestHangs
            ? ["if [[ ! -f '\(marker)' ]]; then", "  : > '\(marker)'", "  read -r ignored", "fi"] : []
        let body = (["#!/bin/zsh", "while read -r line; do"] + hang +
                    replies.flatMap { ["  print -r -- '\($0)'"] } +
                    ["done", ""]).joined(separator: "\n")
        try body.write(to: URL(fileURLWithPath: path.path), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: path.path)
        return Script(directory: directory, path: path.path)
    }

    static func waitUntilStarted(_ script: Script) async throws {
        let marker = script.directory.appendingPathComponent("started").path
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: marker) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw PhotoEncoderClient.Failure(message: "Stub host did not start")
    }

    static func remove(_ script: Script) {
        try? FileManager.default.removeItem(at: script.directory)
    }
}

@Suite @MainActor struct PhotoEncoderStoreTests {
    @Test func modelDescriptionReflectsQuantizedMLXBackend() async throws {
        let script = try makeCommandDispatchingHost()
        defer { StubHost.remove(script) }
        let store = PhotoEncoderStore(
            client: PhotoEncoderClient(command: ["/bin/zsh", script.path]),
            idleTimeout: .seconds(60)
        )
        defer { store.shutdown() }

        #expect(store.modelDescription == "Qwen3-VL-Embedding-2B · 2048 dimensions")
        let ready = await store.prepare()
        #expect(ready)
        #expect(store.backend == "mlx-text-6bit")
        #expect(store.modelDescription == "Qwen3-VL-Embedding-2B · 6-bit text (MLX) · 2048 dimensions")
    }

    @Test func idleAutoOffloadReleasesModelWhenIdleAndHonorsToggle() async throws {
        let defaults = UserDefaults.standard
        let hadPrevious = defaults.object(forKey: Prefs.offloadEncoderWhenIdle) != nil
        let previousValue = defaults.bool(forKey: Prefs.offloadEncoderWhenIdle)
        defer {
            if hadPrevious {
                defaults.set(previousValue, forKey: Prefs.offloadEncoderWhenIdle)
            } else {
                defaults.removeObject(forKey: Prefs.offloadEncoderWhenIdle)
            }
        }

        let script = try makeCommandDispatchingHost()
        defer { StubHost.remove(script) }
        let store = PhotoEncoderStore(
            client: PhotoEncoderClient(command: ["/bin/zsh", script.path]),
            idleTimeout: .milliseconds(80)
        )
        defer { store.shutdown() }

        store.offloadsWhenIdle = false
        #expect(await store.prepare())
        #expect(store.isReady)
        try await Task.sleep(for: .milliseconds(160))
        #expect(store.isReady)

        store.offloadsWhenIdle = true
        _ = await store.embed("lake")
        #expect(store.isReady)
        try await Task.sleep(for: .milliseconds(180))
        #expect(store.state == .offloaded)
    }

    @Test func decodesBase64Float32VectorAndCachesRepeatQueriesUntilOffload() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-search-b64-stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let countFile = directory.appendingPathComponent("embed-count.txt")
        let expected: [Float] = [0.25, -0.5, 0.75, 0.125]
        let b64 = expected.withUnsafeBytes { Data($0).base64EncodedString() }
        let scriptPath = directory.appendingPathComponent("stub-b64-host.sh")
        let body = """
        #!/bin/zsh
        while read -r line; do
          case "$line" in
            *'"load"'*)
              print -r -- '{"event":"loaded","dimensions":4,"reused":false,"resident_bytes":1024,"backend":"mlx-text-4bit"}'
              ;;
            *'"offload"'*)
              print -r -- '{"event":"offloaded","dimensions":4,"resident_bytes":0,"backend":"mlx-text-4bit"}'
              ;;
            *'"embed"'*)
              print -r -- "hit" >> "\(countFile.path)"
              print -r -- '{"event":"vector","dimensions":4,"vector_f32_b64":"\(b64)"}'
              ;;
          esac
        done
        """
        try body.write(to: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath.path)

        let store = PhotoEncoderStore(
            client: PhotoEncoderClient(command: ["/bin/zsh", scriptPath.path]),
            idleTimeout: .seconds(60)
        )
        defer { store.shutdown() }

        #expect(await store.prepare())
        let first = await store.embed("coffee")
        let second = await store.embed("coffee")
        #expect(first == expected)
        #expect(second == expected)
        let hitsBeforeOffload = (try? String(contentsOf: countFile, encoding: .utf8))?
            .split(separator: "\n").count ?? 0
        #expect(hitsBeforeOffload == 1)

        await store.offload()
        #expect(await store.prepare())
        let afterOffload = await store.embed("coffee")
        #expect(afterOffload == expected)
        let hitsAfterOffload = (try? String(contentsOf: countFile, encoding: .utf8))?
            .split(separator: "\n").count ?? 0
        #expect(hitsAfterOffload == 2)
    }

    private func makeCommandDispatchingHost() throws -> StubHost.Script {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-search-store-stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("stub-store-host.sh")
        let body = """
        #!/bin/zsh
        while read -r line; do
          case "$line" in
            *'"load"'*)
              print -r -- '{"event":"loaded","dimensions":2048,"reused":false,"resident_bytes":1320000000,"backend":"mlx-text-6bit"}'
              ;;
            *'"offload"'*)
              print -r -- '{"event":"offloaded","dimensions":2048,"resident_bytes":0,"backend":"mlx-text-6bit"}'
              ;;
            *'"embed"'*)
              print -r -- '{"event":"vector","dimensions":2048,"vector":[1.0,0.0]}'
              ;;
            *'"status"'*)
              print -r -- '{"event":"status","loaded":true,"dimensions":2048,"resident_bytes":1320000000,"backend":"mlx-text-6bit"}'
              ;;
          esac
        done
        """
        try body.write(to: URL(fileURLWithPath: path.path), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        return StubHost.Script(directory: directory, path: path.path)
    }
}
