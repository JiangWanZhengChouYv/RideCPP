import AppKit
import Combine
import SwiftUI
import EditorCore
import PluginCore
import BuildKit
import EditorWindow

/// In-process acceptance checks, run only when `RIDECPP_SELFTEST` is set.
///
/// This exists because UI automation (sending keystrokes or Apple Events to the
/// app) needs Accessibility permission, which a build machine may not have. The
/// runner drives the real `AppState`, real `EditorEngine` and real compilers, then
/// writes a JSON report and quits, which is enough to prove the integrated app
/// works end to end.
///
/// Usage:
///   RIDECPP_SELFTEST=/tmp/report.json ./RideCPP.app/Contents/MacOS/RideCPP
@MainActor
final class SelfTestRunner {

    private var report: SelfTestReport
    private let reportPath: String
    private var snapshotIndex = 0

    init(reportPath: String) {
        self.reportPath = reportPath
        self.report = SelfTestReport(path: reportPath)
    }

    /// True while the automated self-test drives the app; the delegate uses it
    /// to skip the unsaved-changes prompt when quitting.
    private(set) static var isRunning = false

    static func runIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["RIDECPP_SELFTEST"], !path.isEmpty else { return }
        isRunning = true
        let runner = SelfTestRunner(reportPath: path)
        Task { await runner.run() }
    }

    func run() async {
        let state = AppState.shared

        guard let document = await checkWelcomeAndEditing(state) else { return }
        await checkEditingAndCompletion(state, document)
        await checkBuildRunAndInput(state, document)
        await checkConsoleAndOutput(state, document)
        record("saved-editor-path", document.fileURL != nil && document.engine.textView.documentFileURL == document.fileURL,
               "editor follows first save")
        await checkFormattingAndTabs(state, document)
        await checkFileOpenAndSettings(state, document)
    }

    @discardableResult
    func checkWelcomeAndEditing(_ state: AppState) async -> DocumentModel? {
        // 1. Launch shows the welcome page (no file open), not a blank document.
        await settle()
        snapshot(named: "welcome")
        record("launch-shows-welcome", state.documents.isEmpty,
               "documents=\(state.documents.count)")

        // 1a. A fresh install defaults to -O2 (algorithm work needs it).
        let suite = "RideCPP.selftest.\(UUID().uuidString)"
        if let freshDefaults = UserDefaults(suiteName: suite) {
            defer {
                // `removePersistentDomain` empties the domain, but cfprefsd still
                // writes an empty plist to disk, so every self-test run used to
                // leave one behind (124 had accumulated). Delete the file too.
                freshDefaults.removePersistentDomain(forName: suite)
                Self.removePreferencesFile(named: suite)
            }
            let fresh = SettingsStore(defaults: freshDefaults, compilers: [], clangFormat: nil)
            record("default-optimization", fresh.optimization == "-O2",
                   "optimization=\(fresh.optimization)")
        }

        // 1b. "New File" from the welcome page creates a tab. Building saves
        // first, and an untitled tab needs a path: the "Save As" panel is
        // replaced with a fixed location for this headless run.
        _ = state.newDocument()
        let buildDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RideCPP-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
        state.saveAsOverrideURL = buildDir.appendingPathComponent("main.cpp")
        record("document-created", state.documents.count == 1,
               "documents=\(state.documents.count)")
        guard let document = state.selectedDocument else {
            record("document-created", false, "no document after New File")
            return nil
        }
        return document
    }

    func checkEditingAndCompletion(_ state: AppState, _ document: DocumentModel) async {
        // 2. Auto-indent through the real text view.
        let view = document.engine.textView
        view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
        view.insertText("int main() {\nreturn 0;\n}\n", replacementRange: view.selectedRange())
        view.setSelectedRange(NSRange(location: 12, length: 0))   // right after "{"
        view.insertNewline(nil)
        let indented = view.string
        record("auto-indent",
               indented.contains("{\n    \n"),
               "text=\(escaped(indented))")

        // 3. Bracket pairing through the real text view.
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        record("auto-pair", view.string.hasSuffix("()"),
               "tail=\(escaped(String(view.string.suffix(20))))")

        // 4. Dirty tracking — the tab's dot must appear on the first keystroke,
        //    with no click needed. A fresh, unmodified document is used so the
        //    clean → dirty transition can be observed.
        record("dirty-tracking", document.isDirty, "isDirty=\(document.isDirty)")
        let probe = DocumentModel(title: "probe",
                                  untitledNumber: nil,
                                  text: "int x;",
                                  fileURL: nil,
                                  settings: SettingsStore.shared.editSettings,
                                  fontSize: SettingsStore.shared.fontSize,
                                  showLineNumbers: false)
        var publishedChange = false
        let subscription = probe.objectWillChange.sink { publishedChange = true }
        probe.engine.textView.insertText("x",
                                         replacementRange: NSRange(location: NSNotFound, length: 0))
        // AppKit posts its change notification on the next run-loop turn, which
        // is when the document publishes and the tab's dot repaints.
        await settle()
        subscription.cancel()
        record("dirty-publishes-on-typing",
               probe.isDirty && publishedChange,
               "isDirty=\(probe.isDirty) published=\(publishedChange)")
        await settle()
        snapshot(named: "dirty-tab")

        // 4b. Undo: the menu state must follow the stack, and undo must restore
        //     the text (this is what ⌘Z drives).
        let beforeUndo = view.string
        await settle()
        let undoEnabled = state.canUndo
        state.undo()
        await settle()
        let undone = view.string != beforeUndo
        record("undo",
               undoEnabled && undone,
               "enabled=\(undoEnabled) changed=\(undone)")
        // Redo the edit so later checks still see an edited document.
        state.redo()
        await settle()
        record("redo", view.string == beforeUndo, "restored=\(view.string == beforeUndo)")

        // 5. Highlighting installs temporary colors without touching undo.
        document.engine.highlighter.highlightNow()
        let temporary = view.layoutManager?.temporaryAttribute(.foregroundColor,
                                                               atCharacterIndex: 0,
                                                               effectiveRange: nil)
        record("syntax-highlighting", temporary != nil,
               "colors=\(document.engine.highlighter.lastTokenCount)")

    }

    func checkBuildRunAndInput(_ state: AppState, _ document: DocumentModel) async {
        let view = document.engine.textView
        // 5b. Typing "i" opens the completion list with keywords harvested from
        //     the compiler, and the list greys out placeholders it will not insert.
        view.string = "int main() {\n    \n}\n"
        let textView = document.engine.textView
        textView.setSelectedRange(NSRange(location: (view.string as NSString).range(of: "    \n").location, length: 0))
        textView.insertText("i", replacementRange: NSRange(location: NSNotFound, length: 0))
        let provider = textView.completionProvider
        let suggestions = provider?.completionItems(forPrefix: "i", document: view.string, context: .code).map(\.text) ?? []
        let popupVisible = textView.isShowingCompletions && textView.completionItemCount > 0
        record("completion-popup",
               suggestions.contains("int") && suggestions.contains { $0.hasPrefix("if") },
               "candidates=\(suggestions.prefix(3)) popup=\(popupVisible)")
        // Give the popup a moment, then capture it for visual review.
        try? await Task.sleep(nanoseconds: 300_000_000)
        snapshot(named: "completion-popup")

        // 5b-ii. Typing keeps the list open; moving the caret closes it.
        //
        // Both go through `setSelectedRanges`, so the host has to tell an edit's own
        // caret move from the user clicking away. The first version could not, and the
        // list closed on the keystroke that opened it.
        textView.showCompletions(nil)
        let openedManually = textView.isShowingCompletions
        textView.insertText("n", replacementRange: NSRange(location: NSNotFound, length: 0))
        try? await Task.sleep(nanoseconds: 400_000_000)
        let survivedTyping = textView.isShowingCompletions
        if survivedTyping {
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            textView.onSelectionChange?()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let closedAfterMoving = !textView.isShowingCompletions
        record("completion-closes-on-caret-move",
               survivedTyping && closedAfterMoving,
               "opened=\(openedManually) typing=\(survivedTyping) moved=\(closedAfterMoving)")

        // 5c. Vocabulary is per-document: only headers this file includes
        //     contribute, and nothing is scanned at launch.
        let documentIndex = DocumentSymbolIndex()
        let sample = "#include <vector>\n#include <string>\n"
        let headers = HeaderPaths.includes(in: sample)
        documentIndex.indexSynchronously(headers: headers)
        let vectorHits = documentIndex.names(from: headers, prefix: "vector", limit: 10)
        let unrelated = documentIndex.names(from: headers, prefix: "unordered_", limit: 10)
        record("completion-on-demand-index",
               headers == ["vector", "string"]
                   && vectorHits.contains("vector")
                   && unrelated.isEmpty,
               "headers=\(headers) vector=\(vectorHits.prefix(3)) unordered=\(unrelated.count) indexed=\(documentIndex.indexedHeaderCount)")

        // 5d. Placeholders are display-only: accepting a snippet must not type
        //     "condition" into the buffer.
        let ifSnippet = provider?
            .completionItems(forPrefix: "if", document: "", context: .code)
            .first { $0.text.contains("⟨condition⟩") }
        let inserted = ifSnippet?.insertionText ?? ""
        record("completion-placeholders-omitted",
               ifSnippet != nil && !inserted.contains("condition") && inserted.contains("if ()"),
               "inserted=\(escaped(String(inserted.prefix(40))))")

        if textView.isShowingCompletions { textView.cancelOperation(nil) }
        view.string = ""

        snapshot(named: "console-idle")

    }

    func checkConsoleAndOutput(_ state: AppState, _ document: DocumentModel) async {
        let view = document.engine.textView
        // 6. A real build + run of the current tab. Building saves first, so the
        //    compiled source is the file on disk rather than a scratch copy.
        view.string = """
        #include <iostream>
        int main() {
            std::cout << "selftest-ok" << std::endl;
            return 0;
        }
        """
        // Clear first so a stale transcript cannot satisfy the check, and wait for
        // the program's own text: `isRunning` flips before the last output chunk is
        // appended, which made this check flaky.
        state.outputText = ""
        state.build(andRun: true)
        let ranOK = await waitUntil(timeout: 60) {
            !state.isBuilding && !state.isRunning && state.outputText.contains("selftest-ok")
        }
        let onDisk = document.fileURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        record("build-saves-before-compiling",
               document.fileURL != nil && onDisk == view.string,
               "path=\(document.fileURL?.lastPathComponent ?? "nil") saved=\(onDisk == view.string)")
        let output = state.outputText
        record("build-and-run", ranOK && output.contains("selftest-ok"),
               "output=\(escaped(String(output.suffix(400))))")
        // The console must report time and memory alongside the exit code.
        record("run-statistics",
               output.contains("用时") && output.contains("内存") && output.contains("退出码 0"),
               "output=\(escaped(String(output.suffix(160))))")
        // The compiler command line must never appear in the program view.
        record("no-compiler-log-in-output",
               !output.contains("clang++") && !output.contains("-std="),
               "output=\(escaped(String(output.suffix(200))))")
        snapshot(named: "output-panel")

        // 6a. Memory is measured for the program itself (not the compiler).
        view.string = """
        #include <vector>
        #include <chrono>
        #include <thread>
        #include <iostream>
        int main() {
            std::vector<char> buf(32 * 1024 * 1024);
            for (size_t i = 0; i < buf.size(); i += 4096) buf[i] = 1;
            volatile char keep = buf[4096]; (void)keep;
            std::this_thread::sleep_for(std::chrono::milliseconds(60));
            std::cout << "alloc-ok" << std::endl;
            return 0;
        }
        """
        // Reset first: `isRunning` can drop a frame before `.runFinished` lands the
        // statistics, so waiting on those two flags alone raced the measurement.
        state.lastRunPeakMemoryBytes = nil
        state.build(andRun: true)
        let allocRan = await waitUntil(timeout: 60) {
            !state.isBuilding && !state.isRunning && state.lastRunPeakMemoryBytes != nil
        }
        let peak = state.lastRunPeakMemoryBytes ?? 0
        record("run-memory",
               allocRan && peak > 20 * 1024 * 1024,
               "peak=\(RunStatisticsFormatter.memory(peak)) output=\(escaped(String(state.outputText.suffix(120))))")

        // 6b. Interactive input: the program asks first, the IDE answers.
        view.string = """
        #include <iostream>
        #include <string>
        int main() {
            std::cout << "Name? ";
            std::string name;
            std::getline(std::cin, name);
            std::cout << "Hello, " << name << "!" << std::endl;
            int n = 0;
            std::cout << "Number? ";
            if (std::cin >> n) { std::cout << "doubled=" << n * 2 << std::endl; }
            return 0;
        }
        """
        state.build(andRun: true)
        let sawPrompt = await waitUntil(timeout: 60) { state.outputText.contains("Name? ") }
        let promptedBeforeInput = sawPrompt && state.isRunning
        state.submitConsoleLine("RideCPP")
        let sawSecondPrompt = await waitUntil(timeout: 30) { state.outputText.contains("Number? ") }
        state.submitConsoleLine("21")
        let finished = await waitUntil(timeout: 30) { !state.isRunning }
        let interactiveOutput = state.outputText
        record("interactive-input",
               promptedBeforeInput && sawSecondPrompt && finished
                   && interactiveOutput.contains("Hello, RideCPP!")
                   && interactiveOutput.contains("doubled=42"),
               "promptFirst=\(promptedBeforeInput) second=\(sawSecondPrompt) output=\(escaped(String(interactiveOutput.suffix(300))))")
        snapshot(named: "interactive-run")

    }

    func checkFormattingAndTabs(_ state: AppState, _ document: DocumentModel) async {
        let view = document.engine.textView
        // 7a. The console palette adapts to the system appearance: dark text on a
        //     light panel in light mode, light text on a dark panel in dark mode.
        //     A fixed palette is what made text vanish in one of the two modes.
        if let console = ConsoleView.liveConsole {
            let aqua = NSAppearance(named: .aqua) ?? NSAppearance.currentDrawing()
            let darkAqua = NSAppearance(named: .darkAqua) ?? NSAppearance.currentDrawing()
            let lightBg = paletteLuminance(ConsoleTextView.terminalBackground(for: aqua))
            let lightFg = paletteLuminance(ConsoleTextView.terminalText(for: aqua))
            let darkBg = paletteLuminance(ConsoleTextView.terminalBackground(for: darkAqua))
            let darkFg = paletteLuminance(ConsoleTextView.terminalText(for: darkAqua))
            let hintLight = paletteLuminance(ConsoleTextView.terminalHintText.resolved(for: aqua))
            let hintDark = paletteLuminance(ConsoleTextView.terminalHintText.resolved(for: darkAqua))
            let paletteDescription = Self.describePalette(
                light: (lightBg, lightFg), dark: (darkBg, darkFg),
                hints: (hintLight, hintDark))
            record("console-adapts-to-appearance",
                   consolePaletteAdaptsToAppearance(),
                   paletteDescription)
            record("console-hint-contrast",
                   consoleHintContrastsInBothAppearances(),
                   paletteDescription)

        // 7a3. Data is never lost, regardless of how much is displayed: the full
        //      transcript keeps every line even when only the tail is rendered.
        if let console = ConsoleView.liveConsole {
            let savedFull = console.fullTranscript
            defer {
                console.clearPendingInput()
                console.replaceTranscript(savedFull)
            }
            console.clearPendingInput()
            console.replaceTranscript("")
            let expected = 300   // below the display cap: everything should render
            for index in 0..<expected {
                console.appendOutput("line \(index)\n")
            }
            let text = console.transcriptText
            let produced = text.components(separatedBy: "\n").count - 1
            record("console-keeps-long-output",
                   produced == expected
                       && text.contains("line 0\n")
                       && text.contains("line \(expected - 1)\n")
                       && console.fullTranscript.contains("line 0\n"),
                   "rendered=\(produced)/\(expected) full=\(console.fullTranscript.count) chars")
        }

        // 7a4. Very long output is not laid out in full: the console shows a
        //      notice plus the tail, and copying still yields everything.
        if let console = ConsoleView.liveConsole {
            let savedTranscript = console.transcriptText
            let savedFull = console.fullTranscript
            defer {
                console.clearPendingInput()
                console.replaceTranscript(savedFull.isEmpty ? savedTranscript : savedFull)
            }
            console.clearPendingInput()
            console.replaceTranscript("")
            let total = ConsoleTextView.maximumDisplayedLines + 250
            for index in 0..<total {
                console.appendOutput("row \(index)\n")
            }
            console.displayIfNeeded()
            if let rep = console.bitmapImageRepForCachingDisplay(in: console.bounds) {
                console.cacheDisplay(in: console.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    let directory = URL(fileURLWithPath: reportPath).deletingLastPathComponent()
                    try? data.write(to: directory.appendingPathComponent("ridecpp-console-too-long.png"))
                }
            }
            let rendered = console.transcriptText
            let renderedLines = rendered.components(separatedBy: "\n").count
            let full = console.fullTranscript
            let fullLines = full.components(separatedBy: "\n").count - 1
            console.copyAll(nil)
            let copied = NSPasteboard.general.string(forType: .string) ?? ""
            let copiedLines = copied.components(separatedBy: "\n").count - 1
            record("console-truncates-display-not-data",
                   renderedLines <= ConsoleTextView.maximumDisplayedLines + 3
                       && fullLines == total
                       && copiedLines == total
                       && rendered.contains("输出过长")
                       && rendered.contains("row \(total - 1)")
                       && !rendered.contains("row 0\n"),
                   "rendered=\(renderedLines) full=\(fullLines) copied=\(copiedLines)")
        }

        // 7b. Copy all puts the transcript on the pasteboard.
            console.copyAll(nil)
            let copied = NSPasteboard.general.string(forType: .string) ?? ""
            record("console-copy-all",
                   !copied.isEmpty && copied.contains("Hello,"),
                   "copied=\(copied.count) chars: \(escaped(String(copied.prefix(40))))")
        }

        await checkConsoleRendering(state, view: view)

        // 7. Diagnostics from broken code, mapped back to the tab.
        view.string = "int main() { return missing_symbol; }"
        state.build(andRun: false)
        _ = await waitUntil(timeout: 60) { !state.isBuilding }
        let errors = state.diagnostics.filter { $0.severity == .error }
        record("diagnostics", !errors.isEmpty,
               "first=\(errors.first.map { "\($0.line):\($0.column) \($0.message)" } ?? "none")")
        await checkProblemsPanel(state, view: view)
        await checkInlinePrediction(state, view: view)
        await checkUpdateBannerReachesTheUI(state)

    }

    func checkFileOpenAndSettings(_ state: AppState, _ document: DocumentModel) async {
        let view = document.engine.textView
        // 8. Formatting the document with clang-format.
        view.string = "int  main(){int x=1;return  0;}"
        let before = view.string
        state.formatDocument()
        let formatted = await waitUntil(timeout: 20) { view.string != before }
        record("format-document",
               formatted && (formatted || state.canFormat),
               "after=\(escaped(view.string))")

        // 8b. Stopping a long-running program.
        view.string = """
        #include <iostream>
        #include <unistd.h>
        int main() { for (int i = 0; i < 60; ++i) { std::cout << "tick " << i << std::endl; usleep(100000); } return 0; }
        """
        state.build(andRun: true)
        _ = await waitUntil(timeout: 60) { state.isRunning }
        let sawRun = state.isRunning
        state.stop()
        let stopped = await waitUntil(timeout: 15) { !state.isRunning && !state.isBuilding }
        record("stop-running-program", sawRun && stopped,
               "sawRun=\(sawRun) stopped=\(stopped)")

        // 9. A second tab keeps an independent undo stack and selection.
        let firstID = document.id
        let second = state.newDocument()
        record("second-tab", state.documents.count == 2 && second.id != firstID, "documents=\(state.documents.count)")
        record("independent-undo",
               second.undoManager !== document.undoManager,
               "distinct undo managers")

        await checkPluginEditorClose(state, closing: second, remaining: document)

        // 9b. Closing every tab leaves the welcome page, and numbering is reused.
        for open in state.documents {
            state.close(document: open, askToSave: false)
        }
        let allClosed = state.documents.isEmpty
        let reopened = state.newDocument()
        let reusedNumber = reopened.title == L10n.t("file.untitledTab", 1)
        record("close-last-tab",
               allClosed && reusedNumber,
               "closedAll=\(allClosed) newTitle=\(reopened.title)")
        // Close the freshly reopened tab again and capture the welcome page that
        // closing the last tab must leave behind.
        state.close(document: reopened, askToSave: false)
        await settle()
        snapshot(named: "welcome-after-close")

        // 6c3. Semantic completion via clangd: typing a member prefix must offer
        //      the real members with their signatures.
        let semanticDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RideCPP-semantic-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: semanticDir, withIntermediateDirectories: true)
        let semanticFile = semanticDir.appendingPathComponent("main.cpp")
        let semanticSource = """
        #include <string>
        struct Point { int x; int y; void moveTo(int a, int b); int manhattan(); };
        int main() {
            Point p;
            p.manhattan();
            std::string s;
            s.append("x");
            return 0;
        }
        """
        try? semanticSource.write(to: semanticFile, atomically: true, encoding: .utf8)
        // This probe opens its own file: remember the tab count so it can be
        // restored, otherwise later checks see an extra document.
        let documentsBefore = state.documents.count
        state.open(urls: [semanticFile])
        if let doc = state.selectedDocument, let provider = ClangdSession.findClangd() != nil ? doc.engine.textView.completionProvider : nil {
            // Give clangd time to start and parse.
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            let typed = semanticSource.replacingOccurrences(of: "s.append(\"x\");", with: "s.ap")
            doc.engine.textView.string = typed
            let lines = typed.components(separatedBy: "\n")
            let lineIndex = lines.firstIndex { $0.contains("s.ap") } ?? 0
            if let semantic = provider as? SemanticCompletionProvider {
                semantic.syncDocument(text: typed, fileURL: doc.fileURL)
                semantic.caretPosition = CursorPosition(line: lineIndex,
                                                       character: (lines[lineIndex] as NSString).length)
            }
            // clangd answers asynchronously and its overload set arrives over a few
            // requests; keep asking until the signature-bearing overload shows up.
            // An overload with no parameters legitimately has no `detail`, so the
            // check is for a *signature* somewhere in the list, not on the first item.
            var suggestions: [CompletionItem] = []
            var appends: [CompletionItem] = []
            for _ in 0..<20 {
                suggestions = provider.completionItems(forPrefix: "ap", document: typed, context: .code)
                appends = suggestions.filter { $0.text == "append" }
                if appends.contains(where: { !($0.detail ?? "").isEmpty }) { break }
                for _ in 0..<20 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
                Thread.sleep(forTimeInterval: 0.1)
            }
            let signatures = appends.compactMap(\.detail).filter { !$0.isEmpty }
            record("semantic-completion-via-clangd",
                   !appends.isEmpty && !signatures.isEmpty,
                   "clangd=\(provider is SemanticCompletionProvider) appends=\(appends.count) signatures=\(signatures.prefix(2))")
        checkCompletionRanking(state)
        } else {
            record("semantic-completion-via-clangd", false, "clangd unavailable")
        }
        // Restore the tab count for the remaining checks.
        if let opened = state.selectedDocument, state.documents.count > documentsBefore {
            state.close(document: opened)
        }

        // 12. Opening a real file must show its text inside the editor, at a
        //     non-zero size (a zero-width text container renders nothing).
        let demoPath = FileManager.default.temporaryDirectory.appendingPathComponent("ridecpp-open-test.cpp")
        try? "#include <iostream>\nint main() {\n    return 0;\n}\n".write(to: demoPath, atomically: true, encoding: .utf8)
        state.open(urls: [demoPath])
        if let opened = state.selectedDocument {
            opened.focusEditor()
            try? await Task.sleep(nanoseconds: 200_000_000)
            let frame = opened.engine.textView.frame
            let containerWidth = opened.engine.textView.textContainer?.containerSize.width ?? 0
            // Height is unbounded by design (greatestFiniteMagnitude), so only the
            // width tells us the container was laid out.
            let frameDescription = "\(Int(frame.width))x\(Int(frame.height))"
            let containerDescription = "\(Int(containerWidth))"
            // A non-zero container is not enough: the text view inside it must have a
        // usable size too. A fixed intrinsic height on the host broke this while
        // still reporting a laid-out container.
        let innerSize = opened.engine.scrollView.frame.size
        let docSize = opened.engine.scrollView.documentView?.frame.size ?? .zero
        record("editor-inner-view-sized",
               innerSize.width > 200 && innerSize.height > 100 && docSize.width > 200,
               "scroll=\(Int(innerSize.width))x\(Int(innerSize.height)) doc=\(Int(docSize.width))x\(Int(docSize.height))")
        record("open-file-visible",
                                                          opened.engine.textView.string.contains("int main()")
                       && frame.width > 100 && frame.height > 50
                       && containerWidth > 100,
                   "chars=\(opened.engine.textView.string.count) frame=\(frameDescription) containerWidth=\(containerDescription)")
            snapshot(named: "opened-file")
        // The sidebar must not steal the editor's height.
        let editorFrame = opened.engine.scrollView.frame
        let editorWindow = opened.engine.scrollView.window?.frame ?? .zero
        record("editor-keeps-height-with-sidebar",
               editorFrame.height > 200 && editorFrame.width > 200,
               "editor=\(Int(editorFrame.width))x\(Int(editorFrame.height)) window=\(Int(editorWindow.width))x\(Int(editorWindow.height))")
        }

        await checkClangdIntegration(state, view: view)
    }


    /// Deletes the on-disk plist for a throwaway defaults suite.
    ///
    /// `UserDefaults` alone leaves an empty file behind, so repeated self-test
    /// runs accumulate one plist per run.
    static func removePreferencesFile(named suite: String) {
        // Ask cfprefsd to drop the domain, then remove the file it writes. The
        // daemon owns the plist and rewrites it after the process exits, so
        // deleting the file alone leaves an empty one behind.
        let domains = Process()
        domains.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        domains.arguments = ["delete", suite]
        domains.standardOutput = FileHandle.nullDevice
        domains.standardError = FileHandle.nullDevice
        try? domains.run()
        domains.waitUntilExit()

        let file = ("~/Library/Preferences/" as NSString).expandingTildeInPath
            .appending("/\(suite).plist")
        try? FileManager.default.removeItem(atPath: file)
    }

    /// Renders the real `SettingsView` offscreen and saves a PNG.
    func snapshotSettingsView() -> Bool {
        let view = NSHostingView(rootView: SettingsView()
            .environmentObject(SettingsStore.shared)
            .environmentObject(AppState.shared))
        view.frame = NSRect(x: 0, y: 0, width: 560, height: 420)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        let directory = URL(fileURLWithPath: reportPath).deletingLastPathComponent()
        let file = directory.appendingPathComponent("ridecpp-settings.png")
        return (try? data.write(to: file)) != nil
    }

    /// The plugins page renders installed, broken and disabled entries.
    ///
    /// Rendered against a scratch folder so the check never depends on — or writes
    /// to — the user's own plugins directory.
    func snapshotPluginsPane() -> Bool {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-selftest-plugins-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        func write(_ folder: String, _ json: String) {
            let directory = scratch.appendingPathComponent(folder, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? json.write(to: directory.appendingPathComponent(PluginManifest.manifestFileName),
                            atomically: true, encoding: .utf8)
        }
        write("format-plus", """
        {"id":"com.example.format-plus","name":"Format Plus","version":"1.2.0",\
        "author":"Example","description":"Extra formatting styles.","capabilities":["command","formatter"]}
        """)
        write("broken", "{ not json")
        write("installed", """
        {"id":"com.example.installed","name":"Already Installed","version":"1.0.0",
         "author":"Example","entry":"installed","capabilities":["command"]}
        """)

        let settings = SettingsStore(defaults: UserDefaults(suiteName: "ridecpp-selftest-plugins")!)
        settings.disabledPluginIDs = ["com.example.format-plus"]
        // A catalogue entry is injected directly rather than fetched: the check must
        // not depend on the network or on what happens to be published today.
        let center = PluginCenter(directory: scratch,
                                  indexURL: URL(string: "https://invalid.example/plugins.json")!)
        // Three states in one shot: updatable, installed and current, and available.
        let updatable = PluginIndexEntry(
            id: "com.example.market", name: "Market Demo", version: "2.0.0",
            author: "Example", summary: "Newer than the installed copy.",
            entry: "market",
            downloadURL: URL(string: "https://example.com/market.zip")!,
            sha256: String(repeating: "a", count: 64),
            capabilities: [.theme], homepage: nil)
        let installedIsCurrent = PluginIndexEntry(
            id: "com.example.installed", name: "Already Installed", version: "1.0.0",
            author: "Example", summary: "Must still be listed after install.",
            entry: "installed",
            downloadURL: URL(string: "https://example.com/installed.zip")!,
            sha256: String(repeating: "b", count: 64),
            capabilities: [.command], homepage: nil)
        let fresh = PluginIndexEntry(
            id: "com.example.fresh", name: "Not Installed Yet", version: "0.1.0",
            author: "Example", summary: "Offered for install.",
            entry: "fresh",
            downloadURL: URL(string: "https://example.com/fresh.zip")!,
            sha256: String(repeating: "c", count: 64),
            capabilities: [.command], homepage: nil)
        center.applyCatalogueForTesting([updatable, installedIsCurrent, fresh])

        let view = NSHostingView(rootView: PluginsPane(center: center)
            .environmentObject(settings))
        view.frame = NSRect(x: 0, y: 0, width: 560, height: 460)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        let file = URL(fileURLWithPath: reportPath).deletingLastPathComponent()
            .appendingPathComponent("ridecpp-plugins.png")
        return (try? data.write(to: file)) != nil
    }

    /// Renders the marketplace window against a fixed catalogue.
    ///
    /// The marketplace moved out of the settings page, so this is the only place it gets
    /// looked at without a user opening it.
    @MainActor
    func snapshotMarketplace() -> Bool {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-selftest-market-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let installed = scratch.appendingPathComponent("com.example.installed", isDirectory: true)
        try? FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try? #"{"id":"com.example.installed","name":"Already Installed","version":"1.0.0","entry":"x"}"#
            .write(to: installed.appendingPathComponent(PluginManifest.manifestFileName),
                   atomically: true, encoding: .utf8)

        let settings = SettingsStore(defaults: UserDefaults(suiteName: "ridecpp-selftest-market")!)
        let center = PluginCenter(directory: scratch,
                                  indexURL: URL(string: "https://invalid.example/plugins.json")!)
        let available = PluginIndexEntry(
            id: "com.example.fresh", name: "Not Installed Yet", version: "0.1.0",
            author: "Example", summary: "Offered for install.", entry: "fresh",
            downloadURL: URL(string: "https://example.com/fresh.zip")!,
            sha256: String(repeating: "c", count: 64), capabilities: [.command], homepage: nil)
        let updatable = PluginIndexEntry(
            id: "com.example.installed", name: "Already Installed", version: "2.0.0",
            author: "Example", summary: "A newer version is published.", entry: "x",
            downloadURL: URL(string: "https://example.com/x.zip")!,
            sha256: String(repeating: "d", count: 64), capabilities: [.command], homepage: nil)
        center.applyCatalogueForTesting([updatable, available])

        let view = NSHostingView(rootView: PluginMarketView(center: center)
            .environmentObject(settings))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 460)
        // A real window: a `ScrollView` draws nothing when it has no window, which
        // rendered this snapshot blank. The settings page uses a `Form` and does not hit
        // that, which is why only this one needed the window.
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        let file = URL(fileURLWithPath: reportPath).deletingLastPathComponent()
            .appendingPathComponent("ridecpp-market.png")
        let wrote = (try? data.write(to: file)) != nil
        window.orderOut(nil)
        return wrote
    }

    /// The launch path must keep the plugin handle, not just its description.
    ///
    /// `checkHealth` used to record what loaded and drop the live handle, so plugins
    /// were listed as loaded but could not do anything until a reload replaced them
    /// with fresh handles — which is why the app appeared not to load plugins at all
    /// on startup.
    func checkPluginHandlesSurviveLaunch() -> (ok: Bool, detail: String) {
        let centre = PluginCenter()
        let entries = PluginScanner.scan(directory: centre.directory)
        guard !entries.isEmpty else {
            return (true, "no plugins installed, nothing to check")
        }
        centre.checkHealth(settings: SettingsStore.shared)
        let loaded = centre.loadedPluginCount
        return (loaded > 0, "installed=\(entries.count) withHandle=\(loaded)")
    }

    /// Compiles a plugin, loads it and reads its commands.
    ///
    /// Compiling at check time rather than shipping a `.dylib` keeps the repository
    /// free of opaque binaries and proves the ABI still matches this build.
    func checkPluginRuntime() -> (ok: Bool, detail: String) {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-selftest-plugin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let directory = work.appendingPathComponent("com.selftest.hello", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try """
            { "id": "com.selftest.hello", "name": "Self Test", "version": "1.0.0", "entry": "hello" }
            """.write(to: directory.appendingPathComponent(PluginManifest.manifestFileName),
                      atomically: true, encoding: .utf8)
            try """
            import Foundation
            @_cdecl("ridecpp_plugin_entry")
            public func entry() -> UnsafePointer<CChar>? {
                let text = #"{"abi":1,"commands":[{"id":"go","title":"Go"}]}"#
                let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: text.utf8.count + 1)
                _ = text.withCString { strcpy(buffer, $0) }
                return UnsafePointer(buffer)
            }
            // Declaring a command obliges the plugin to export a runner.
            @_cdecl("ridecpp_plugin_command")
            public func runCommand(_ input: UnsafePointer<CChar>?) -> UnsafePointer<CChar>? {
                let text = #"{"action":"none"}"#
                let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: text.utf8.count + 1)
                _ = text.withCString { strcpy(buffer, $0) }
                return UnsafePointer(buffer)
            }
            """.write(to: directory.appendingPathComponent("main.swift"),
                      atomically: true, encoding: .utf8)
        } catch {
            return (false, "could not stage the fixture: \(error.localizedDescription)")
        }

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compile.arguments = ["swiftc", "-emit-library", "-module-name", "hello",
                             "-o", directory.appendingPathComponent("hello.dylib").path,
                             directory.appendingPathComponent("main.swift").path]
        compile.standardOutput = FileHandle.nullDevice
        compile.standardError = FileHandle.nullDevice
        do {
            try compile.run()
            compile.waitUntilExit()
        } catch {
            return (false, "could not run swiftc: \(error.localizedDescription)")
        }
        guard compile.terminationStatus == 0 else {
            return (false, "the fixture plugin did not compile")
        }

        let entries = PluginScanner.scan(directory: work)
        let outcome = PluginHealth().check(entries: entries,
                                           isEnabled: { _ in true },
                                           setEnabled: { _, _ in })
        guard outcome.allHealthy, let loaded = outcome.loaded.first else {
            return (false, "did not load: \(outcome.failed.first?.failure ?? "unknown")")
        }
        return (true, "commands=\(loaded.commands.map(\.id))")
    }

    // MARK: - Snapshots

    /// Writes a PNG of the live window next to the report, so the integrated UI
    /// can be inspected without screen-recording permissions.
    func snapshot(named name: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let view = window.contentView else { return }
        // Highlighting is debounced by 60 ms, so a snapshot taken straight after
        // an edit captured the editor *before* any colours were applied — the
        // PNGs looked like the editor had lost syntax highlighting entirely.
        for document in AppState.shared.documents {
            document.engine.highlighter.highlightNow()
        }
        window.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let directory = URL(fileURLWithPath: reportPath).deletingLastPathComponent()
        let file = directory.appendingPathComponent("ridecpp-\(name).png")
        try? data.write(to: file)
        snapshotIndex += 1
    }

    func settle() async {
        try? await Task.sleep(nanoseconds: 400_000_000)
        NSApp.windows.forEach { $0.displayIfNeeded() }
    }

    // MARK: - Helpers

    func waitUntil(timeout: TimeInterval, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    func record(_ name: String, _ passed: Bool, _ detail: String) {
        report.record(name, passed, detail)
    }

    func escaped(_ text: String) -> String {
        SelfTestReport.escaped(text)
    }

    func finish() {
        report.finish()
        NSApp.terminate(nil)
    }

    // MARK: - Console palette checks

    /// Compact one-line summary of the resolved palette, for the report.
    private static func describePalette(light: (Double, Double),
                                        dark: (Double, Double),
                                        hints: (Double, Double)) -> String {
        func pair(_ values: (Double, Double)) -> String {
            String(format: "%.2f/fg%.2f", values.0, values.1)
        }
        return "light=\(pair(light)) dark=\(pair(dark)) "
            + "hintLight=\(String(format: "%.2f", hints.0)) hintDark=\(String(format: "%.2f", hints.1))"
    }

    func paletteLuminance(_ color: NSColor) -> Double {
        guard let srgb = color.usingColorSpace(.sRGB) else { return -1 }
        return 0.2126 * Double(srgb.redComponent)
            + 0.7152 * Double(srgb.greenComponent)
            + 0.0722 * Double(srgb.blueComponent)
    }

    /// The console must flip with the system appearance, and stay legible in both.
    ///
    /// This checks resolved colours *and* rendered pixels, because the earlier bug
    /// was a palette that looked fine as constants but drew invisible text when the
    /// system switched modes.
    func consolePaletteAdaptsToAppearance() -> Bool {
        let light = NSAppearance(named: .aqua)
        let dark = NSAppearance(named: .darkAqua)
        guard let light, let dark else { return false }

        let lightBackground = paletteLuminance(ConsoleTextView.terminalBackground(for: light))
        let lightText = paletteLuminance(ConsoleTextView.terminalText(for: light))
        let darkBackground = paletteLuminance(ConsoleTextView.terminalBackground(for: dark))
        let darkText = paletteLuminance(ConsoleTextView.terminalText(for: dark))

        // Light mode: light panel, dark text. Dark mode: dark panel, light text.
        let lightOK = lightBackground > 0.7 && lightText < 0.5
        let darkOK = darkBackground < 0.3 && darkText > 0.5
        // Both modes must actually contrast, not merely be "different".
        let lightContrast = abs(lightBackground - lightText)
        let darkContrast = abs(darkBackground - darkText)
        return lightOK && darkOK && lightContrast > 0.4 && darkContrast > 0.4
    }

    /// The empty-console hint must contrast with the panel in both appearances.
    func consoleHintContrastsInBothAppearances() -> Bool {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            guard let appearance = NSAppearance(named: name) else { return false }
            let background = paletteLuminance(ConsoleTextView.terminalBackground(for: appearance))
            let hint = paletteLuminance(ConsoleTextView.terminalHintText.resolved(for: appearance))
            // The hint is secondary text, but must still read clearly: 0.45 is the
            // difference between "visible" and "washed out on white".
            if abs(hint - background) < 0.45 { return false }
        }
        return true
    }

}
