import XCTest
import CryptoKit
@testable import BuildKit

final class RiverGPTModelTests: XCTestCase {

    func testSourcesPreferModelScopeThenHuggingFace() {
        let sources = RiverGPTModelInstaller.sources
        XCTAssertEqual(sources.count, 2)
        XCTAssertEqual(sources[0].name, "ModelScope")
        XCTAssertEqual(sources[0].url.host, "modelscope.cn")
        XCTAssertEqual(sources[1].name, "Hugging Face")
        XCTAssertEqual(sources[1].url.host, "huggingface.co")
        XCTAssertTrue(sources[0].url.lastPathComponent.hasSuffix(".gguf"))
        XCTAssertEqual(sources[0].url.lastPathComponent, sources[1].url.lastPathComponent)
    }

    func testModelIdentity() {
        XCTAssertEqual(RiverGPTModelInstaller.ollamaName, "rivergpt-coder:1.5b")
        XCTAssertEqual(RiverGPTModelInstaller.fileName, "rivergpt-coder-1.5b-Q4_K_M.gguf")
        XCTAssertEqual(RiverGPTModelInstaller.byteSize, 986_048_544)
        XCTAssertEqual(RiverGPTModelInstaller.sha256.count, 64)
    }

    func testParsesVersionManifest() {
        let json = """
        {"version": 4, "label": "v4", "file": "rivergpt-coder-1.5b-Q4_K_M.gguf",
         "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
         "bytes": 900000000, "notes": "跨行补全"}
        """
        let version = RiverGPTModelInstaller.parseVersion(Data(json.utf8))
        XCTAssertEqual(version?.version, 4)
        XCTAssertEqual(version?.label, "v4")
        XCTAssertEqual(version?.bytes, 900_000_000)
        XCTAssertEqual(version?.notes, "跨行补全")
    }

    func testRejectsAManifestWithoutIntegrityFields() {
        XCTAssertNil(RiverGPTModelInstaller.parseVersion(Data(#"{"version": 4}"#.utf8)))
        XCTAssertNil(RiverGPTModelInstaller.parseVersion(Data(
            #"{"version": 4, "file": "x.gguf", "sha256": "short", "bytes": 1}"#.utf8)))
        XCTAssertNil(RiverGPTModelInstaller.parseVersion(Data(
            #"{"version": 0, "file": "x.gguf", "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "bytes": 1}"#.utf8)))
    }

    func testVersionedInstallerUsesTheManifestIdentity() {
        let version = RiverGPTModelVersion(
            version: 5, label: "v5", file: "rivergpt-coder-1.5b-v5.gguf",
            sha256: String(repeating: "b", count: 64), bytes: 123)
        let installer = RiverGPTModelInstaller(version: version)
        XCTAssertEqual(installer.fileName, "rivergpt-coder-1.5b-v5.gguf")
        XCTAssertEqual(installer.sha256, String(repeating: "b", count: 64))
        XCTAssertEqual(installer.byteSize, 123)
        XCTAssertEqual(installer.destinationURL.lastPathComponent,
                       "rivergpt-coder-1.5b-v5.gguf")
        XCTAssertEqual(installer.variant, .standard)
    }

    func testPersistentDirectoryAndSafeManifest() {
        XCTAssertTrue(RiverGPTModelInstaller.destinationDirectory.path.contains("/Application Support/"))
        let hash = String(repeating: "a", count: 64)
        let data = Data(#"{"version":5,"file":"../escape.gguf","sha256":"\#(hash)","bytes":5}"#.utf8)
        XCTAssertNil(RiverGPTModelInstaller.parseVersion(data))
    }

    private func identity(_ file: String, _ data: Data, number: Int = 2) -> RiverGPTModelVersion {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return RiverGPTModelVersion(version: number, label: "v\(number)", file: file,
                                    sha256: digest, bytes: Int64(data.count))
    }

    func testMigrationAndRecoveryAcrossCacheCleanup() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("中文 测试-" + UUID().uuidString)
        defer { try? manager.removeItem(at: base) }
        let store = ModelAssets(root: base.appendingPathComponent("Application Support"),
                                legacy: base.appendingPathComponent("Caches"))
        try manager.createDirectory(at: store.legacy, withIntermediateDirectories: true)
        for variant in [ModelAssets.Variant.standard, .light] {
            let data = Data(variant.fileName.utf8)
            let version = identity(variant.fileName, data)
            let source = store.legacy.appendingPathComponent(version.file)
            try data.write(to: source)
            XCTAssertEqual(try store.recover(variant, history: [version]), version)
            XCTAssertEqual(try Data(contentsOf: source), data)
            XCTAssertEqual(try store.recover(variant), version)
            let newer = identity(version.file, Data("next".utf8), number: 5)
            XCTAssertThrowsError(try store.stage(source, version: newer))
            try Data("next".utf8).write(to: source)
            _ = try store.stage(source, version: newer)
            // An interrupted or failed import never promotes a staged candidate.
            XCTAssertEqual(try store.recover(variant), version)
            try store.commit(newer, for: variant)
            try data.write(to: source)
            XCTAssertEqual(try store.recover(variant, history: [version]), newer)
            XCTAssertThrowsError(try store.commit(version, for: variant))
        }
        try manager.removeItem(at: store.legacy)
        for variant in [ModelAssets.Variant.standard, .light] {
            let recovered = try XCTUnwrap(store.recover(variant))
            XCTAssertEqual(try Data(contentsOf: store.location(recovered)), Data("next".utf8))
        }
    }

    func testDamagedLegacyAndBlockedDestinationKeepSource() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let blocked = base.appendingPathComponent("blocked")
        let version = identity("test.gguf", Data("good".utf8))
        let source = base.appendingPathComponent(version.file)
        let store = ModelAssets(root: blocked, legacy: base)
        try Data("oops".utf8).write(to: source)
        XCTAssertNil(try store.recover(.standard, history: [version]))
        try Data("good".utf8).write(to: source)
        try Data().write(to: blocked)
        XCTAssertThrowsError(try store.recover(.standard, history: [version]))
        XCTAssertEqual(try Data(contentsOf: source), Data("good".utf8))
    }

    func testLightVariant() {
        let light = RiverGPTModelInstaller.Variant.light
        XCTAssertEqual(light.ollamaName, "rivergpt-coder:0.5b")
        XCTAssertEqual(light.fileName, "rivergpt-coder-0.5b-Q4_K_M.gguf")
        XCTAssertEqual(light.byteSize, 397_808_064)
        XCTAssertEqual(light.sources[0].url.host, "modelscope.cn")
        XCTAssertEqual(light.sources[1].url.host, "huggingface.co")
    }

    func testOllamaModelfile() {
        let text = OllamaCLI.modelfile(
            from: URL(fileURLWithPath: "/tmp/model.gguf"),
            parameters: ["temperature": "0", "num_ctx": "2048"]
        )
        XCTAssertTrue(text.contains("FROM ./model.gguf"))
        XCTAssertTrue(text.contains("PARAMETER num_ctx 2048"))
        XCTAssertTrue(text.contains("PARAMETER temperature 0"))
    }

    func testCancelledInstallDoesNotStartTransfer() {
        let installer = RiverGPTModelInstaller(sources: [])
        let done = expectation(description: "cancelled")
        installer.onProgress = { _, _ in XCTFail("cancelled installer should remain idle") }
        installer.onCompletion = { result in
            guard case .failure(RiverGPTModelInstaller.Failure.cancelled) = result else {
                return XCTFail("expected cancellation")
            }
            done.fulfill()
        }
        installer.cancel()
        installer.start()
        withExtendedLifetime(installer) { wait(for: [done], timeout: 2) }
    }
}
