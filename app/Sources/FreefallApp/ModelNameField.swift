import SwiftUI

/// Editing a model name must not commit a partial name or opt out of the
/// automatic first pick. Each Settings or onboarding window owns its draft.
struct ModelNameDraft {
    private var provider = ""
    private var original = ""
    private var edit: String?

    func pending(in state: AppState) -> String? {
        provider == state.provider && original == state.model ? edit : nil
    }

    mutating func update(_ value: String, in state: AppState) {
        provider = state.provider
        original = state.model
        edit = value == original ? nil : value
    }

    mutating func apply(to state: AppState) {
        // Recheck at activation. Another window may have picked a different
        // model, or Return may have applied it just before Continue.
        guard let value = pending(in: state) else { return }
        self = ModelNameDraft()
        state.model = value
        state.applyBrainSettings()
    }
}

struct ModelNameField: View {
    @ObservedObject var state: AppState
    @Binding var draft: ModelNameDraft
    var onboarding = false

    var body: some View {
        let hint = onboarding ? "Press Return, Apply or Continue to save the model name." : "Press Return or Apply to save the model name."
        VStack(alignment: .trailing, spacing: 5) {
            TextField("Model", text: Binding(
                get: { draft.pending(in: state) ?? state.model },
                set: { draft.update($0, in: state) }))
                .font(onboarding ? .system(.body, design: .monospaced) : T.mono)
                .textFieldStyle(.roundedBorder)
                .onSubmit { draft.apply(to: state) }
                .accessibilityLabel("Model name")
                .help(hint)
            if draft.pending(in: state) != nil {
                HStack(spacing: 10) {
                    Button("Revert") { draft = ModelNameDraft() }
                        .buttonStyle(LinkButton())
                        .accessibilityLabel("Revert model name")
                        .accessibilityHint("Restores the saved name without changing the running model.")
                    Button("Apply") { draft.apply(to: state) }
                        .buttonStyle(SecondaryButton())
                        .accessibilityLabel("Apply model name")
                        .accessibilityHint("Saves this name and applies the model settings.")
                }
            }
        }
        .frame(width: onboarding ? 220 : 130)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model name for \(state.provider)")
        .accessibilityHint(hint)
    }
}
