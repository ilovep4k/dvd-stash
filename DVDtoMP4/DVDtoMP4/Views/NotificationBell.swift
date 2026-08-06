import SwiftUI

// The bell in the toolbar, and the one panel behind it.
//
// The badge counts OPEN CONDITIONS, not events. An event badge that clears
// itself by being looked at trains you to look without reading; a condition
// badge only goes down when the library actually got better, which is the
// number worth glancing at.
struct NotificationBell: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @State private var showing = false

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            Image(systemName: viewModel.notices.isEmpty ? "bell" : "bell.badge.fill")
                .symbolRenderingMode(.hierarchical)
        }
        .overlay(alignment: .topTrailing) {
            if !viewModel.notices.isEmpty {
                Text("\(min(viewModel.notices.count, 99))")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Color.red, in: Capsule())
                    .offset(x: 8, y: -6)
                    .allowsHitTesting(false)
            }
        }
        .help(viewModel.notices.isEmpty
              ? "Nothing needs attention"
              : "\(viewModel.notices.count) project(s) need attention")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            NotificationPanel()
                .frame(width: 420, height: 520)
        }
    }
}

struct NotificationPanel: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.attention

    enum Tab: String, CaseIterable, Identifiable {
        case attention = "Needs Attention"
        case recent = "Recent"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { t in
                    Text(t == .attention && !viewModel.notices.isEmpty
                         ? "\(t.rawValue) (\(viewModel.notices.count))"
                         : t.rawValue)
                        .tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    switch tab {
                    case .attention: attentionRows
                    case .recent: recentRows
                    }
                }
                .padding(10)
            }
        }
    }

    // MARK: - Needs attention

    @ViewBuilder
    private var attentionRows: some View {
        let notices = viewModel.notices
        if notices.isEmpty {
            empty("Nothing needs attention",
                  "Every project is organized, has metadata and a scene breakdown, "
                  + "and nothing ripped is missing its MP4.")
        } else {
            // Grouped by what's wrong, so the panel reads as a to-do list of
            // KINDS of work rather than 200 unrelated rows.
            ForEach(NoticeKind.allCases.sorted { $0.rank < $1.rank }, id: \.self) { kind in
                let group = notices.filter { $0.kind == kind }
                if !group.isEmpty {
                    HStack(spacing: 6) {
                        Label(kind.title, systemImage: kind.symbol)
                            .font(.caption.weight(.semibold))
                        Text("\(group.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.top, 4)
                    Text(kind.advice)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    ForEach(group.prefix(12)) { notice in
                        row(notice.projectTitle, subtitle: nil, folder: notice.folder)
                    }
                    if group.count > 12 {
                        // Never a silent cut: say what isn't shown.
                        Text("+ \(group.count - 12) more")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 4)
                    }
                }
            }
        }
    }

    // MARK: - Recent

    @ViewBuilder
    private var recentRows: some View {
        let recent = NoticeBuilder.recent(viewModel.projects)
        if recent.isEmpty {
            empty("Nothing yet", "Projects appear here as they are worked on.")
        } else {
            ForEach(recent, id: \.id) { project in
                row(project.title,
                    subtitle: project.dateModified.map { Self.stamp.localizedString(for: $0, relativeTo: Date()) },
                    folder: project.folderURL)
            }
        }
    }

    private static let stamp: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    // MARK: - Pieces

    private func row(_ title: String, subtitle: String?, folder: URL) -> some View {
        Button {
            // Deep-link: the whole point of the panel is getting to the thing.
            if let project = viewModel.projects.first(where: { $0.folderURL == folder }) {
                viewModel.sidebarSelection = .project(project.id)
                dismiss()
            }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout).lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 5).padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }

    private func empty(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout.weight(.medium))
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }
}
