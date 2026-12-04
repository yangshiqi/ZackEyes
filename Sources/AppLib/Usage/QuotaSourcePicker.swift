import SwiftUI

struct QuotaSourcePicker: View {
    @ObservedObject var viewModel: NotchViewModel
    let local: UsageTracker.Snapshot

    private var caption: String {
        if case .host(let id) = viewModel.quotaSource(for: local),
            let status = viewModel.remoteHosts.first(where: { $0.id == id })
        {
            return status.host.name
        }
        return "Local"
    }

    var body: some View {
        if !viewModel.isDemoActive && !viewModel.remoteHosts.isEmpty {
            HStack(spacing: 4) {
                Menu {
                    Picker("Quota source", selection: $viewModel.selectedQuotaSource) {
                        Text("Automatic").tag(QuotaSource.automatic)
                        Text("Local").tag(QuotaSource.local)
                        ForEach(viewModel.remoteHosts) { status in
                            Text(status.host.name).tag(QuotaSource.host(status.id))
                        }
                    }
                } label: {
                    Label(caption, systemImage: "gauge.with.dots.needle.50percent")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Quota source: \(caption)")
                Spacer(minLength: 0)
            }
        }
    }
}
