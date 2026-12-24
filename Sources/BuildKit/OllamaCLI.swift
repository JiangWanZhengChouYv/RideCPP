import Foundation

/// Creates an Ollama model from a local GGUF through the `ollama` CLI.
///
/// The HTTP create endpoint only accepts a model name in `from`; a local GGUF
/// path is rejected as an invalid model name. The CLI reads a Modelfile and
/// imports the file, which is the path that actually works.
public enum OllamaCLI {

    public enum Failure: LocalizedError {
        case binaryNotFound
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .binaryNotFound:
                return "Could not find the ollama command."
            case .failed(let output):
                return output.isEmpty ? "ollama create failed." : output
            }
        }
    }

    public static func modelfile(from gguf: URL,
                                 parameters: [String: String] = [
                                    "temperature": "0",
                                    "top_p": "1",
                                    "num_ctx": "2048"
                                 ]) -> String {
        var lines = ["FROM ./\(gguf.lastPathComponent)"]
        for key in parameters.keys.sorted() {
            lines.append("PARAMETER \(key) \(parameters[key] ?? "")")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func createModel(name: String,
                                   from gguf: URL,
                                   parameters: [String: String] = [
                                      "temperature": "0",
                                      "top_p": "1",
                                      "num_ctx": "2048"
                                   ],
                                   completion: @escaping (Result<Void, Error>) -> Void) {
        guard let binary = binaryURL() else {
            completion(.failure(Failure.binaryNotFound))
            return
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RideCPP-Ollama-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let modelfileURL = directory.appendingPathComponent("Modelfile")
            let model = directory.appendingPathComponent("asset.gguf")
            do {
                try FileManager.default.linkItem(at: gguf, to: model)
            } catch {
                try FileManager.default.copyItem(at: gguf, to: model)
            }
            try modelfile(from: model, parameters: parameters)
                .write(to: modelfileURL, atomically: true, encoding: .utf8)

            let process = Process()
            process.currentDirectoryURL = directory
            process.executableURL = binary
            process.arguments = ["create", name, "-f", modelfileURL.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            // Drain the pipe while the command runs; waiting until exit first
            // can deadlock when the progress output fills the pipe buffer.
            DispatchQueue.global(qos: .utility).async {
                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    let output = String(decoding: data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    try? FileManager.default.removeItem(at: directory)
                    DispatchQueue.main.async {
                        if process.terminationStatus == 0 {
                            completion(.success(()))
                        } else {
                            completion(.failure(Failure.failed(output)))
                        }
                    }
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    DispatchQueue.main.async { completion(.failure(error)) }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            completion(.failure(error))
        }
    }

    private static func binaryURL() -> URL? {
        let candidates = [
            "/usr/local/bin/ollama",
            "/opt/homebrew/bin/ollama",
            "/Applications/Ollama.app/Contents/Resources/ollama"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let searchPath = ProcessInfo.processInfo.environment["PATH"] {
            for directory in searchPath.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("ollama")
                if FileManager.default.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }
}
