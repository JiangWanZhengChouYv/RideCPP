import SwiftUI
import AppKit
import EditorCore
import BuildKit

/// Settings window, split into editor / build / formatting pages.
struct SettingsView: View {
    /// Localised name for a model tier.
    private func tierLabel(_ tier: OllamaClient.Tier) -> String {
        switch tier {
        case .fast: return L10n.t("model.tier.fast")
        case .balanced: return L10n.t("model.tier.balanced")
        case .quality: return L10n.t("model.tier.quality")
        }
    }

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var state: AppState
    @State private var isInstallingRiverGPT = false
    @State private var riverGPTFraction: Double?
    @State private var riverGPTStatus = ""
    @State private var isInstallingRiverGPTLight = false
    @State private var riverGPTLightFraction: Double?
    @State private var riverGPTLightStatus = ""
    @State private var riverGPTUpdate: RiverGPTModelVersion?
    @State private var riverGPTLightUpdate: RiverGPTModelVersion?
    @State private var riverGPTUpdateStatus = ""
    @State private var riverGPTLightUpdateStatus = ""
    @State private var isCheckingRiverGPT = false
    @State private var isCheckingRiverGPTLight = false

    var body: some View {
        TabView {
            editorTab
                .tabItem { Label(L10n.t("settings.tab.editor"), systemImage: "textformat") }
            buildTab
                .tabItem { Label(L10n.t("settings.tab.build"), systemImage: "hammer") }
            formattingTab
                .tabItem { Label(L10n.t("settings.tab.format"), systemImage: "text.alignleft") }
            predictionTab
                .tabItem { Label(L10n.t("settings.tab.prediction"), systemImage: "wand.and.stars") }
            PluginsPane()
                .tabItem { Label(L10n.t("settings.tab.plugins"), systemImage: "puzzlepiece.extension") }
            generalTab
                .tabItem { Label(L10n.t("settings.tab.general"), systemImage: "gearshape") }
        }
        .padding(16)
        .frame(width: 560, height: 420)
    }

    private var editorTab: some View {
        Form {
            Section(L10n.t("settings.tab.editor")) {
                HStack {
                    Text(L10n.t("settings.fontSize"))
                    Slider(value: $settings.fontSize, in: 9...24, step: 1)
                    Text("\(Int(settings.fontSize)) pt")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                Picker(L10n.t("settings.indentWidth"), selection: $settings.indentWidth) {
                    ForEach([2, 3, 4, 8], id: \.self) { width in
                        Text("\(width)").tag(width)
                    }
                }
                Toggle(L10n.t("settings.indentWithTabs"), isOn: $settings.indentWithTabs)
                Toggle(L10n.t("settings.autoPair"), isOn: $settings.autoPair)
                Toggle(L10n.t("settings.autoIndent"), isOn: $settings.autoIndent)
                Toggle(L10n.t("settings.autoComplete"), isOn: $settings.autoComplete)
                Toggle(L10n.t("settings.showLineNumbers"), isOn: $settings.showLineNumbers)
            }
        }
        .formStyle(.grouped)
    }

    /// Inline predictions: the local model, and what to do when it is absent.
    private var predictionTab: some View {
        Form {
            Section {
                Toggle(L10n.t("settings.prediction.toggle"), isOn: $settings.inlineModelEnabled)
                Text(L10n.t("settings.prediction.toggle.detail"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if settings.inlineModelEnabled {
                Section {
                    modelStatus
                }
                Section(header: Text(L10n.t("settings.prediction.rivergpt.title"))) {
                    Text(L10n.t("settings.prediction.rivergpt.detail"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if state.isRiverGPTInstalled {
                        Label(L10n.t("settings.prediction.rivergpt.installed"),
                              systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        updateControls(variant: .standard)
                        if settings.inlineModel != RiverGPTModelInstaller.Variant.standard.importName {
                            Button(L10n.t("settings.prediction.rivergpt.use")) {
                                settings.inlineModel = RiverGPTModelInstaller.Variant.standard.importName
                            }
                        }
                    } else {
                        recoveryControl(.standard)
                    }
                    if isInstallingRiverGPT {
                        if let fraction = riverGPTFraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                        }
                        Text(riverGPTStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !riverGPTStatus.isEmpty {
                        Text(riverGPTStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section(header: Text(L10n.t("settings.prediction.rivergpt05.title"))) {
                    Text(L10n.t("settings.prediction.rivergpt05.detail"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if state.isRiverGPTLightInstalled {
                        Label(L10n.t("settings.prediction.rivergpt.installed"),
                              systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        updateControls(variant: .light)
                        if settings.inlineModel != RiverGPTModelInstaller.Variant.light.importName {
                            Button(L10n.t("settings.prediction.rivergpt.use")) {
                                settings.inlineModel = RiverGPTModelInstaller.Variant.light.importName
                            }
                        }
                    } else {
                        recoveryControl(.light)
                    }
                    if isInstallingRiverGPTLight {
                        if let fraction = riverGPTLightFraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                        }
                        Text(riverGPTLightStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !riverGPTLightStatus.isEmpty {
                        Text(riverGPTLightStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { state.refreshOllamaAvailability() }
    }

    @ViewBuilder
    private func recoveryControl(_ variant: ModelAssets.Variant) -> some View {
        if state.checkingAssets {
            ProgressView()
        } else if let error = state.assetErrors[variant.importName] {
            Text(error).foregroundStyle(.red)
        } else if state.ollamaAvailability == nil || state.ollamaAvailability == .notRunning ||
                    state.ollamaAvailability == .notInstalled {
            Text(L10n.t("assets.unknown"))
        } else {
            let local = state.localAssets[variant.importName] != nil
            Button(L10n.t(local ? "assets.reimport" : "settings.prediction.rivergpt.install")) {
                startRiverGPTInstall(variant: variant)
            }
            .disabled(isInstallingRiverGPT || isInstallingRiverGPTLight)
        }
    }

    @ViewBuilder
    private var modelStatus: some View {
        switch state.ollamaAvailability {
        case .ready(let active):
            // Every installed model is offered, coder models first. Only FIM-trained
            // ones produce usable continuations, but hiding the rest made the list look
            // broken when nothing coder-shaped was installed.
            Picker(L10n.t("settings.prediction.model"), selection: Binding(
                get: { settings.inlineModel.isEmpty ? active : settings.inlineModel },
                set: { settings.inlineModel = $0 }
            )) {
                ForEach(state.availableInlineModels.isEmpty ? [active] : state.availableInlineModels,
                        id: \.self) { model in
                    // The size is what the choice is actually about: 0.5b for speed,
                    // 1.5b to balance, 3b when the machine can afford it.
                    if let tier = OllamaClient.tier(for: model) {
                        Text("\(model) — \(tierLabel(tier))").tag(model)
                    } else {
                        Text(model).tag(model)
                    }
                }
            }
            Text(L10n.t("settings.prediction.modelHint"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !isCoderModel(settings.inlineModel.isEmpty ? active : settings.inlineModel) {
                Text(L10n.t("settings.prediction.notCoder"))
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(L10n.t("settings.prediction.refreshModels")) { state.refreshOllamaAvailability() }
        case .modelMissing:
            Text(L10n.t("settings.prediction.noModel"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .notRunning:
            Label(L10n.t("settings.prediction.notRunning"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text(L10n.t("settings.prediction.notRunning.detail"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(L10n.t("settings.prediction.recheck")) { state.refreshOllamaAvailability() }
        case .notInstalled, .none:
            Label(L10n.t("settings.prediction.notInstalled"), systemImage: "info.circle")
                .foregroundStyle(.secondary)
            Text(L10n.t("settings.prediction.notInstalled.detail"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L10n.t("settings.prediction.getOllama")) {
                    if let url = URL(string: "https://ollama.com/download") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button(L10n.t("settings.prediction.recheck")) { state.refreshOllamaAvailability() }
            }
        }
    }

    /// Version line plus "check for updates" / "update to vN".
    @ViewBuilder
    private func updateControls(variant: RiverGPTModelInstaller.Variant) -> some View {
        let light = variant == .light
        let installed = state.localAssets[variant.importName]?.label
            ?? (light ? settings.riverGPTLightVersionLabel : settings.riverGPTVersionLabel)
        if let error = state.assetErrors[variant.importName] { Text(error).foregroundStyle(.red) }
        let update = light ? riverGPTLightUpdate : riverGPTUpdate
        let status = light ? riverGPTLightUpdateStatus : riverGPTUpdateStatus
        let checking = light ? isCheckingRiverGPTLight : isCheckingRiverGPT
        Text(L10n.t("settings.prediction.rivergpt.version", installed))
            .font(.caption)
            .foregroundStyle(.secondary)
        if let update {
            Button(L10n.t("settings.prediction.rivergpt.update", update.label)) {
                startRiverGPTInstall(variant: variant, version: update)
            }
            .disabled(checking || (light ? isInstallingRiverGPTLight : isInstallingRiverGPT))
        } else {
            Button(L10n.t("settings.prediction.rivergpt.checkUpdate")) {
                checkRiverGPTUpdate(variant: variant)
            }
            .disabled(checking || (light ? isInstallingRiverGPTLight : isInstallingRiverGPT))
        }
        if !status.isEmpty {
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func checkRiverGPTUpdate(variant: RiverGPTModelInstaller.Variant) {
        let light = variant == .light
        if light {
            isCheckingRiverGPTLight = true
            riverGPTLightUpdateStatus = ""
        } else {
            isCheckingRiverGPT = true
            riverGPTUpdateStatus = ""
        }
        state.checkRiverGPTUpdate(variant: variant) { update in
            if light {
                isCheckingRiverGPTLight = false
                riverGPTLightUpdate = update
                if update == nil {
                    riverGPTLightUpdateStatus = L10n.t("settings.prediction.rivergpt.upToDate",
                                                       settings.riverGPTLightVersionLabel)
                }
            } else {
                isCheckingRiverGPT = false
                riverGPTUpdate = update
                if update == nil {
                    riverGPTUpdateStatus = L10n.t("settings.prediction.rivergpt.upToDate",
                                                  settings.riverGPTVersionLabel)
                }
            }
        }
    }

    private func startRiverGPTInstall(variant: RiverGPTModelInstaller.Variant,
                                      version: RiverGPTModelVersion? = nil) {
        let light = variant == .light
        if light {
            isInstallingRiverGPTLight = true
            riverGPTLightFraction = nil
            riverGPTLightStatus = ""
        } else {
            isInstallingRiverGPT = true
            riverGPTFraction = nil
            riverGPTStatus = ""
        }
        state.installRiverGPTModel(variant: variant, version: version, progress: { fraction, status in
            if light {
                riverGPTLightFraction = fraction
                riverGPTLightStatus = status
            } else {
                riverGPTFraction = fraction
                riverGPTStatus = status
            }
        }, completion: { result in
            if light {
                isInstallingRiverGPTLight = false
            } else {
                isInstallingRiverGPT = false
            }
            let message: String
            switch result {
            case .success:
                message = L10n.t("settings.prediction.rivergpt.installed")
                if light {
                    riverGPTLightUpdate = nil
                    riverGPTLightUpdateStatus = ""
                } else {
                    riverGPTUpdate = nil
                    riverGPTUpdateStatus = ""
                }
            case .failure(let error):
                message = error.localizedDescription
            }
            if light {
                riverGPTLightStatus = message
            } else {
                riverGPTStatus = message
            }
        })
    }

    private var buildTab: some View {
        Form {
            Section(L10n.t("settings.compiler")) {
                Picker(L10n.t("settings.compiler.path"), selection: $settings.compilerPath) {
                    ForEach(settings.availableCompilers) { compiler in
                        Text(compiler.menuTitle).tag(compiler.path)
                    }
                    if !settings.availableCompilers.contains(where: { $0.path == settings.compilerPath }) {
                        Text(settings.compilerPath).tag(settings.compilerPath)
                    }
                }
                HStack {
                    Text(settings.compilerPath)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(L10n.t("settings.compiler.custom")) {
                        chooseCompiler()
                    }
                }
            }
            Section(L10n.t("settings.tab.build")) {
                Picker(L10n.t("settings.standard"), selection: $settings.standard) {
                    ForEach(SettingsStore.standards, id: \.self) { standard in
                        Text(standard).tag(standard)
                    }
                }
                Picker(L10n.t("settings.optimization"), selection: $settings.optimization) {
                    ForEach(SettingsStore.optimizations, id: \.self) { level in
                        Text(level).tag(level)
                    }
                }
                TextField(L10n.t("settings.extraFlags"), text: $settings.extraFlags)
                    .textFieldStyle(.roundedBorder)
                Text(L10n.t("settings.extraFlags.hint"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                TextField(L10n.t("settings.runArguments"), text: $settings.runArguments)
                    .textFieldStyle(.roundedBorder)
            }
        }
        .formStyle(.grouped)
    }

    private var formattingTab: some View {
        Form {
            Section(L10n.t("settings.tab.format")) {
                HStack {
                    Text(L10n.t("settings.clangFormat.path"))
                    Spacer()
                    Text(settings.clangFormatExecutable ?? L10n.t("settings.clangFormat.missing"))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Picker(L10n.t("settings.clangFormat.style"), selection: $settings.clangFormatStyle) {
                    ForEach(SettingsStore.clangFormatStyles, id: \.self) { style in
                        Text(style).tag(style)
                    }
                }
                Text(L10n.t("settings.clangFormat.hint"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var generalTab: some View {
        Form {
            Section(L10n.t("settings.tab.general")) {
                Text(L10n.t("settings.general.hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button(L10n.t("settings.restoreDefaults")) {
                    settings.restoreDefaults()
                }
            }
        }
        .formStyle(.grouped)
    }

    private func chooseCompiler() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/usr/bin")
        if panel.runModal() == .OK, let url = panel.url {
            settings.compilerPath = url.path
        }
    }
}
