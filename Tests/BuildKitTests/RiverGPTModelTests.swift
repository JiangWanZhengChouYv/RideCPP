import XCTest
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

    /// Ollama's Modelfile `FROM` line is written without quoting, so the cache
    /// path must not contain spaces.
    func testDestinationPathHasNoSpaces() {
        XCTAssertFalse(RiverGPTModelInstaller().destinationURL.path.contains(" "))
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
        XCTAssertTrue(text.contains("FROM /tmp/model.gguf"))
        XCTAssertTrue(text.contains("PARAMETER num_ctx 2048"))
        XCTAssertTrue(text.contains("PARAMETER temperature 0"))
    }
}
