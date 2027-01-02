import AgentKit
import SwiftUI

/// A model picker for one provider: the list the provider itself gives (`ModelCatalog`), read again each time
/// Settings shows it, with the last list shown at once. Choosing the default stores nothing, so a later default
/// applies; choosing another stores its ID under `key`, where the routers read it.
struct ModelPicker: View {
    let source: ModelCatalog.Source
    /// The UserDefaults key the router reads.
    let key: String
    /// The router's default model.
    let fallback: String
    var width: CGFloat = 230
    /// Called after a choice.
    var changed: () -> Void = {}

    @State private var options: [ModelCatalog.Option] = []
    @State private var current = ""
    @State private var loading = false
    @State private var problem: String?

    var body: some View {
        HStack(spacing: 6) {
            // `set: choose` crashes Xcode 26.6's compiler (Swift 6.3.3).
            Picker("", selection: Binding(get: { current }, set: { choose($0) })) {
                ForEach(options) { option in
                    Text(option.id == fallback ? "\(option.name) (default)" : option.name).tag(option.id)
                }
            }
            .labelsHidden()
            .frame(width: width)
            .disabled(options.isEmpty)
            .help(options.first(where: { $0.id == current })?.note ?? current)
            Button {
                Task { await refresh(quietly: false) }
            } label: {
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: problem == nil ? "arrow.clockwise" : "exclamationmark.triangle")
                        .foregroundStyle(problem == nil ? Theme.ink2 : Theme.accentText)
                }
            }
            .buttonStyle(.borderless)
            .help(problem ?? "Get the latest models")
        }
        .onAppear {
            load()
            Task { await refresh(quietly: true) }
        }
    }

    private func load() {
        current = UserDefaults.standard.string(forKey: key) ?? fallback
        var list = ModelCatalog.choices(source, current: current)
        if !list.contains(where: { $0.id == fallback }) {
            list.insert(ModelCatalog.Option(id: fallback, name: fallback), at: 0)
        }
        options = list
    }

    private func choose(_ id: String) {
        current = id
        UserDefaults.standard.set(id == fallback ? nil : id, forKey: key)
        RouterDiagnostics.lastError = nil
        changed()
    }

    /// Reads the provider's list. Quietly: only when it can (a key, or Murmur Cloud), and a failure shows only as the
    /// button's warning sign.
    private func refresh(quietly: Bool) async {
        if quietly && !canAsk { return }
        loading = true
        defer { loading = false }
        do {
            try await ModelCatalog.refresh(source)
            problem = nil
            load()
        } catch {
            problem = error.localizedDescription
        }
    }

    private var canAsk: Bool {
        switch source {
        case .cloud: true
        case .sarvam: RouterChoice.sarvam.hasKey
        case .anthropic: RouterChoice.anthropic.hasKey
        case .openai: RouterChoice.openai.hasKey
        }
    }
}
