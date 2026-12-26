import SwiftUI

struct MacToolDetail: View {
    let tool: MacTool
    let favorite: Bool
    var back: () -> Void
    var toggle: () -> Void
    @Environment(\.quantGlass) private var glass

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // These panels explain their limits inline, next to the relevant action.
                    if let info = tool.info, !["restore", "display", "clicker"].contains(tool.id) {
                        Label(info, systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    panel.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: 930, alignment: .leading)
                .padding(.horizontal, 24).padding(.top, glass ? 14 : 22).padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: back) {
                Image(systemName: "chevron.left").font(.body.weight(.semibold))
                    .frame(width: 34, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(MacBarButtonStyle())
            .help("Back to tools (⌘[)")
            .accessibilityLabel("Back to tools")
            MacToolIcon(tool: tool, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(tool.title).font(.system(size: 19, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text(tool.sub).font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            MacFavoriteButton(active: favorite, toggle: toggle, inBar: true)
        }
        .padding(.horizontal, 22)
        .frame(minHeight: 68)
        .background { MacBarBackground() }
    }

    @ViewBuilder private var panel: some View {
        let id = tool.id
        switch tool.panel {
        case .media: MediaPanel(id: id)
        case .images: PicturePanel(id: id)
        case .text: TextPanel(id: id)
        case .colors: ColorPanel(id: id)
        case .utilities: UtilityPanel(id: id)
        case .paper: PaperPanel(id: id)
        case .files: FilesPanel(id: id)
        case .screen: ScreenPanel(id: id)
        case .recording: CapturePanel(id: id)
        case .mic: MicPanel(id: id)
        case .online: DownloadPanel(id: id)
        case .phone: PhonePanel(id: id)
        case .bridge: BridgePanel(id: id)
        case .system: SystemPanel(id: id)
        case .mixer: MixerPanel(id: id)
        case .recovery: RecoveryPanel(id: id)
        case .privacy: PrivacyPanel(id: id)
        case nil: ContentUnavailableView("Unavailable on macOS", systemImage: "wrench.and.screwdriver")
        }
    }
}
