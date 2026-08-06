import SwiftUI

/// "Find Metadata", with the sites behind it.
///
/// Organize runs every source by itself and always did; the button was the
/// deliberate path and it opened a pick-a-service screen. That screen listed
/// two names in hardcoded Swift, so a scraper definition dropped into
/// `scrapers/` could load and still be unreachable — which is exactly the
/// wrong shape for a system whose whole point is that sites live in data.
///
/// The menu is built from the registry instead: whatever can be searched is
/// listed, in run order. Scrape All is the same chain Organize uses.
struct FindMetadataMenu<Content: View>: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let project: DVDProject
    @ViewBuilder var label: () -> Content

    var body: some View {
        Menu {
            Button {
                viewModel.scrapeAllMetadata(for: project)
            } label: {
                Label("Scrape All", systemImage: "sparkles")
            }
            .help("Search every source in order, without opening a browser")

            let services = viewModel.metadataServices
            if !services.isEmpty {
                Divider()
                // Which of these have already answered. Without it the menu
                // looks identical whether a project has been scraped by every
                // site or by none, so the only way to find out was to run one
                // and watch — on a page already showing a cast list that some
                // source obviously provided.
                let done = Set(services.filter {
                    ProjectMetadataService.hasContribution(from: $0, projectFolder: project.folderURL)
                })
                ForEach(services, id: \.self) { service in
                    Button {
                        viewModel.findMetadata(project, using: service)
                    } label: {
                        Label("Scrape \(service)",
                              systemImage: done.contains(service) ? "checkmark" : "magnifyingglass")
                    }
                    .help(done.contains(service)
                          ? "\(service) has already written to this project — scraping again replaces what it said"
                          : "Nothing from \(service) yet")
                }
            }
            Divider()
            Button {
                // No site named: the browser shows its own chooser, which is
                // still the right answer when you want to look at both.
                viewModel.metadataBrowserService = nil
                viewModel.activeMetadataBrowser = project
            } label: {
                Label("Open Browser…", systemImage: "safari")
            }
        } label: {
            label()
        }
    }
}
