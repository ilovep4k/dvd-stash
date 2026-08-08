import SwiftUI

// What IAFD holds on one person, as scraped.
//
// A sheet rather than a stored page, on purpose: none of this is used to name
// a file or decide a rip, so it does not need a home in the project folder.
// The two things that ARE load-bearing — the face and the person link — were
// already saved on the way in.
struct PerformerPageView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ConversionViewModel.self) private var viewModel
    let person: ScrapedPerson

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                if let src = person.headshot, let url = URL(string: src) {
                    AsyncImage(url: url) { image in
                        image.resizable().aspectRatio(contentMode: .fill).libraryBlur(width: 72)
                    } placeholder: {
                        Image(systemName: "person.fill").foregroundStyle(.tertiary)
                    }
                    .frame(width: 72, height: 72)
                    .background(.quaternary)
                    .clipShape(Circle())
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(person.name).font(.system(size: 20, weight: .semibold))
                    Text("\(person.credits.count) credited title\(person.credits.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !person.facts.isEmpty {
                        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                            ForEach(person.facts, id: \.label) { fact in
                                GridRow {
                                    Text(fact.label).foregroundStyle(.secondary)
                                    Text(fact.value).textSelection(.enabled)
                                }
                            }
                        }
                    }
                    if !person.credits.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Filmography").font(.caption).foregroundStyle(.secondary)
                            ForEach(Array(person.credits.enumerated()), id: \.offset) { _, credit in
                                HStack(spacing: 8) {
                                    Text(credit.title).lineLimit(1)
                                    if let year = credit.year {
                                        Text(String(year))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 8)
                                    if let notes = credit.notes {
                                        Text(notes)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                    // The one thing that makes this more than
                                    // a reading page: which of these you own.
                                    if owned(credit.title) {
                                        Image(systemName: "opticaldisc.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.green)
                                            .help("In your library")
                                    }
                                }
                                .padding(.vertical, 1)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if let src = credit.url, let url = URL(string: src) {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 520, idealWidth: 680, minHeight: 420, idealHeight: 720)
    }

    /// Loose title match against the library. Folder names carry punctuation
    /// and spacing IAFD doesn't, so both sides are reduced to letters and
    /// digits before comparing.
    private func owned(_ title: String) -> Bool {
        let key = Self.normalize(title)
        guard !key.isEmpty else { return false }
        return viewModel.projects.contains { Self.normalize($0.title) == key }
    }

    static func normalize(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}
