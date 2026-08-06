import SwiftUI

/// What to re-do on a project that is already organized.
///
/// The first Organize is one press and no questions — that is the whole point
/// of the button. The second one isn't the same act: three of its four steps
/// have already produced their answer, one of them costs a full disc pass to
/// produce it again, and one of them THROWS AWAY the scene plan somebody
/// marked by hand. So the second press asks.
struct OrganizeRerunSheet: View {
    let project: DVDProject
    /// Whether re-detecting would overwrite boundaries that already exist —
    /// the difference between a wasted disc pass and losing real work.
    let hasScenePlan: Bool
    let onRun: (OrganizePlan) -> Void
    @State private var steps = OrganizePlan.rerunDefault.steps ?? []
    @State private var confirmScenes = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Re-run Organize on \(project.title)")
                    .font(.headline)
                Text("This folder is already organized, so nothing here is needed — "
                     + "pick only what you want done again.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                ForEach(ConversionViewModel.OrganizeStep.allCases) { step in
                    row(step)
                }
            }
            .padding(14)
            Divider()
            footer
        }
        .frame(width: 500)
    }

    private func row(_ step: ConversionViewModel.OrganizeStep) -> some View {
        Toggle(isOn: Binding(
            get: { steps.contains(step) },
            set: { on in
                if on { steps.insert(step) } else { steps.remove(step) }
            })) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: step.icon)
                    .foregroundStyle(destructive(step) ? Color.orange : Color.accentColor)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(step.title)
                    Text(note(step))
                        .font(.caption)
                        .foregroundStyle(destructive(step) ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(unavailable(step))
    }

    /// The step that destroys work rather than merely repeating it.
    private func destructive(_ step: ConversionViewModel.OrganizeStep) -> Bool {
        step == .scenes && hasScenePlan
    }

    /// Nothing to do it to.
    private func unavailable(_ step: ConversionViewModel.OrganizeStep) -> Bool {
        switch step {
        case .scan, .scenes: return project.source == nil && project.discs.isEmpty
        default: return false
        }
    }

    private func note(_ step: ConversionViewModel.OrganizeStep) -> String {
        switch step {
        case .tidy:
            return "Move anything loose into Source/Scenes/Screens and sweep the junk."
        case .scan:
            return project.scan == nil
                ? "No scan on file — reads the disc's titles, a few minutes."
                : "Already scanned. Reading it again takes minutes and a disc's titles don't change."
        case .metadata:
            return "Search again and refresh metadata.md and the artwork. "
                 + "An existing metadata.md is appended to, never rewritten."
        case .scenes:
            return hasScenePlan
                ? "Overwrites the scene plan in rip-choices.json — hand-marked boundaries and "
                + "pinned performers are replaced by a fresh guess."
                : "Decode the chapter frames and work out where the scenes start."
        }
    }

    private var footer: some View {
        HStack {
            Text(steps.isEmpty ? "Nothing selected" : "\(steps.count) step(s)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Re-run") {
                // The one step that can lose work asks twice. Everything else
                // costs time, and time is what the picker is already about.
                if destructive(.scenes), steps.contains(.scenes) {
                    confirmScenes = true
                } else {
                    dismiss()
                    onRun(OrganizePlan(steps: steps))
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(steps.isEmpty)
        }
        .padding(14)
        .confirmationDialog("Replace the existing scene plan?",
                            isPresented: $confirmScenes) {
            Button("Detect Scenes Again", role: .destructive) {
                dismiss()
                onRun(OrganizePlan(steps: steps))
            }
            Button("Keep the Scene Plan", role: .cancel) {
                steps.remove(.scenes)
            }
        } message: {
            Text("Detecting scenes writes over rip-choices.json for \(project.title). "
                 + "Any boundary you moved and any performer you pinned is replaced by "
                 + "whatever the detector finds this time.")
        }
    }
}
