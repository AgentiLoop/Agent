import SwiftUI
import AgentTools

/// Sheet for creating a new main tab with a specific LLM provider and model,
/// or (`switching`) for changing the selected tab's model — also while it is running.
struct NewMainTabSheet: View {
    @Environment(\.colorSchemeContrast) private var contrast
    private var captionStyle: HierarchicalShapeStyle { contrast == .increased ? .primary : .secondary }
    @Bindable var viewModel: AgentViewModel
    @Environment(\.dismiss) private var dismiss
    /// True when switching the selected tab's model instead of creating a tab.
    let switching: Bool

    @State private var provider: APIProvider
    @State private var selectedModelId: String = ""
    /// Checkbox state is remembered across sheets and launches.
    @AppStorage("newTabAvatar") private var avatar = false
    @AppStorage("newTabAutoPilot") private var autoPilot = false

    init(viewModel: AgentViewModel, switching: Bool = false) {
        self.viewModel = viewModel
        self.switching = switching
        // Ensure we never start with foundationModel - it's not a selectable provider
        let startProvider = switching ? Self.currentConfig(viewModel).provider : viewModel.selectedProvider
        let initialProvider = APIProvider.selectableProviders.contains(startProvider)
            ? startProvider
            : .ollama
        self._provider = State(initialValue: initialProvider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(switching ? "Switch Model" : "New LLM Tab")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            // Provider picker
            VStack(alignment: .leading, spacing: 4) {
                Text("Provider").font(.caption).foregroundStyle(captionStyle)
                    .accessibilityHidden(true)
                Picker("Provider", selection: $provider) {
                    ForEach(APIProvider.selectableProviders, id: \.self) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Provider")
                .onChange(of: provider) { _, newProvider in
                    ensureModelsLoaded(for: newProvider)
                    selectedModelId = defaultModelId(for: newProvider)
                }
            }

            // Model picker (adapts per provider)
            VStack(alignment: .leading, spacing: 4) {
                Text("Model").font(.caption).foregroundStyle(captionStyle)
                    .accessibilityHidden(true)
                modelPicker
            }

            // Avatar tab: talking face in a right pane
            if !switching {
                Toggle("Avatar", isOn: $avatar)
                    .help("Show a talking avatar in a right pane that speaks replies and listens")
                Toggle("Default to Auto-Pilot (/auto)", isOn: $autoPilot)
                    .help("Every task typed in this tab starts an /auto session")
            } else {
                Text("Takes effect on the next turn, even if a task is running.")
                    .font(.caption).foregroundStyle(captionStyle)
            }

            // Validation message
            if !canCreate {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(contrast == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.red))
                    .accessibilityLabel("Error: \(validationMessage)")
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(switching ? "Switch" : "Create Tab") {
                    if switching {
                        viewModel.switchModel(provider: provider, model: selectedModelId)
                        announceForAccessibility("Switched to \(selectedModelId)")
                        dismiss()
                        return
                    }
                    // Tab label uses the raw model ID so it matches whatever case the LLM provider
                    // publishes (e.g., "glm-5.1", "mistral-large-latest") — no formatting applied.
                    let config = LLMConfig(provider: provider, model: selectedModelId, displayName: selectedModelId)
                    viewModel.createMainTab(config: config, avatar: avatar, autoPilot: autoPilot)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canCreate)
            }
        }
        .padding(20)
        .frame(minWidth: 360)
        .onAppear {
            ensureModelsLoaded(for: provider)
            selectedModelId = defaultModelId(for: provider)
        }
    }

    // MARK: - Model Picker

    @ViewBuilder
    private var modelPicker: some View {
        switch provider {
        case .claude:
            Picker("Model", selection: $selectedModelId) {
                ForEach(viewModel.availableClaudeModels) { model in
                    Text(model.formattedDisplayName).tag(model.id)
                }
            }
            .labelsHidden()
            .accessibilityLabel("Model")

        case .ollama:
            ollamaModelPicker(models: viewModel.ollamaModels, fetch: { viewModel.fetchModelsIfNeeded(for: .ollama, force: true) })

        case .localOllama:
            ollamaModelPicker(models: viewModel.localOllamaModels, fetch: { viewModel.fetchModelsIfNeeded(for: .localOllama, force: true) })

        case .bigModel:
            // No /models endpoint — free-form id.
            TextField("Model (e.g. glm-4.7)", text: $selectedModelId)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Model")

        case .foundationModel:
            HStack {
                Text("Apple Intelligence")
                    .foregroundStyle(captionStyle)
                Spacer()
            }

        default:
            modelPickerWithFetch(
                models: viewModel.modelLists[provider],
                fallbackBinding: $selectedModelId,
                isFetching: viewModel.fetchingModels.contains(provider),
                fetch: { [provider] in viewModel.fetchModelsIfNeeded(for: provider, force: true) }
            )
        }
    }

    @ViewBuilder
    private func modelPickerWithFetch(
        models: [AgentViewModel.OpenAIModelInfo],
        fallbackBinding: Binding<String>,
        isFetching: Bool,
        fetch: @escaping () -> Void
    ) -> some View {
        HStack {
            if models.isEmpty {
                TextField("Model name", text: fallbackBinding)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Model")
            } else {
                Picker("Model", selection: $selectedModelId) {
                    ForEach(models) { model in
                        HStack(spacing: 4) {
                            Text(model.name)
                            if viewModel.showsVisionBadge(provider: provider, modelId: model.id) {
                                Image(systemName: "eye")
                                    .foregroundStyle(.blue)
                                    .font(.caption2)
                                    .accessibilityLabel("Vision")
                            }
                        }.tag(model.id)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Model")
            }
            Button(action: fetch) {
                if isFetching {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isFetching)
            .help("Refresh Models")
            .accessibilityLabel(isFetching ? "Fetching Models" : "Refresh Models")
        }
    }

    @ViewBuilder
    private func ollamaModelPicker(models: [AgentViewModel.OllamaModelInfo], fetch: @escaping () -> Void) -> some View {
        HStack {
            if models.isEmpty {
                TextField("Model name", text: $selectedModelId)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Model")
            } else {
                Picker("Model", selection: $selectedModelId) {
                    ForEach(models) { model in
                        HStack(spacing: 4) {
                            Text(model.name)
                            if model.supportsVision {
                                Image(systemName: "eye")
                                    .foregroundStyle(.blue)
                                    .font(.caption2)
                                    .accessibilityLabel("Vision")
                            }
                        }.tag(model.id)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Model")
            }
            Button(action: fetch) {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Refresh Ollama Models")
            .accessibilityLabel("Refresh Ollama Models")
        }
    }

    // MARK: - Helpers

    private var canCreate: Bool {
        // Apple Intelligence always has a valid model
        if provider == .foundationModel { return true }
        return !selectedModelId.isEmpty
    }

    private var validationMessage: String {
        if selectedModelId.isEmpty {
            return "Select a model to continue"
        }
        return ""
    }

    /// The model the user last picked for this provider, falling back to the registry default.
    private func defaultModelId(for provider: APIProvider) -> String {
        if switching {
            let config = Self.currentConfig(viewModel)
            if config.provider == provider, !config.model.isEmpty { return config.model }
        }
        let current = viewModel.models[provider]
        return current.isEmpty ? provider.config.model : current
    }

    /// Provider/model the selected tab (or Main) is using right now.
    private static func currentConfig(_ viewModel: AgentViewModel) -> (provider: APIProvider, model: String) {
        if let tab = viewModel.selectedTab { return viewModel.resolvedLLMConfig(for: tab) }
        return (viewModel.mainTabProvider, viewModel.globalModelForProvider(viewModel.mainTabProvider))
    }

    private func ensureModelsLoaded(for provider: APIProvider) {
        viewModel.fetchModelsIfNeeded(for: provider)
    }
}
