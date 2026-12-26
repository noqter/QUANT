import SwiftUI
import AppKit

enum MacLocation: String, CaseIterable {
    case tools = "Tools", favorites = "Favorites", recent = "Recent", library = "Library", settings = "Settings"
    var symbol: String {
        switch self {
        case .tools: "square.grid.2x2"
        case .favorites: "star"
        case .recent: "clock.arrow.circlepath"
        case .library: "rectangle.stack"
        case .settings: "gearshape"
        }
    }
}

@MainActor final class MacWorkspace: ObservableObject {
    @Published var location = MacLocation.tools
    @Published var selected: MacTool?
    @Published var firstVisible: String?
    @Published var query = "" { didSet { if query != oldValue { firstVisible = nil } } }
    @Published var filter = "all" { didSet { if filter != oldValue { firstVisible = nil } } }
    @Published var favorites: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "favoriteToolIDs") ?? [])
    @Published var recent: [String] = UserDefaults.standard.stringArray(forKey: "recentToolIDs") ?? []
    @Published var error: String?
    @Published var focusSearch = 0
    @Published var glass = UserDefaults.standard.bool(forKey: "liquidGlass") {
        didSet { UserDefaults.standard.set(glass, forKey: "liquidGlass") }
    }
    func showsGlass(reduceTransparency: Bool) -> Bool { glass && !reduceTransparency }
    @Published var appearance = UserDefaults.standard.string(forKey: "appearance") ?? "Dark" {
        didSet { UserDefaults.standard.set(appearance, forKey: "appearance") }
    }
    @Published var compact = UserDefaults.standard.bool(forKey: "compactMode") {
        didSet { UserDefaults.standard.set(compact, forKey: "compactMode") }
    }
    var mini: Bool { compact && selected == nil && [.tools, .favorites, .recent].contains(location) }
    var scheme: ColorScheme? { appearance == "System" ? nil : (appearance == "Light" ? .light : .dark) }
    var catalog: [MacTool] { (try? MacCatalog.bundled.get().tools) ?? [] }
    var visible: [MacTool] {
        let page: [MacTool]
        switch location {
        case .favorites: page = catalog.filter { favorites.contains($0.id) }
        case .recent:
            let tools = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
            page = recent.compactMap { tools[$0] }
        default: page = catalog
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = page.filter { filter == "all" || $0.category == filter }
        guard !trimmed.isEmpty else { return filtered }
        // Return opens the first result. Don't let a broad match in another
        // tool's tags outrank a complete title typed or pasted into Search.
        // Stable ordering retains the original Recent order within each tier.
        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return filtered.compactMap { tool -> (MacTool, Int)? in
            guard tool.matches(words) else { return nil }
            if tool.title.localizedCaseInsensitiveCompare(words) == .orderedSame { return (tool, 0) }
            if tool.id.localizedCaseInsensitiveCompare(words) == .orderedSame { return (tool, 1) }
            if let range = tool.title.localizedStandardRange(of: words) {
                return (tool, range.lowerBound == tool.title.startIndex ? 2 : 3)
            }
            return (tool, 4)
        }.sorted { $0.1 < $1.1 }.map { $0.0 }
    }
    func select(_ tool: MacTool) {
        focusSearch = 0
        recent.removeAll { $0 == tool.id }
        recent.insert(tool.id, at: 0)
        recent = Array(recent.prefix(24))
        UserDefaults.standard.set(recent, forKey: "recentToolIDs")
        selected = tool
    }
    func clearRecent() {
        recent = []
        UserDefaults.standard.removeObject(forKey: "recentToolIDs")
    }
    func toggle(_ tool: MacTool) {
        if favorites.remove(tool.id) == nil { favorites.insert(tool.id) }
        UserDefaults.standard.set(favorites.sorted(), forKey: "favoriteToolIDs")
    }
    func go(_ destination: MacLocation) {
        focusSearch = 0
        firstVisible = nil
        query = ""
        filter = "all"
        selected = nil
        location = destination
    }
    func search() {
        if selected != nil || location != .tools { go(.tools) }
        focusSearch += 1
    }
    func showOutput() {
        do {
            try FileManager.default.createDirectory(at: Q.outputDirectory, withIntermediateDirectories: true)
            if !NSWorkspace.shared.open(Q.outputDirectory) { error = "Could not open the output folder." }
        } catch { self.error = error.localizedDescription }
    }
}

struct MacRootView: View {
    @ObservedObject var model: MacWorkspace
    @Environment(\.colorScheme) var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selection
    private var glass: Bool { model.showsGlass(reduceTransparency: reduceTransparency) }
    private var floating: Bool {
        if #available(macOS 27, *) { return false }
        return glass
    }
    private var classicTint: Color {
        scheme == .dark ? Color(red: 0.31, green: 0.88, blue: 0.66) : Color(red: 0.0, green: 0.46, blue: 0.33)
    }
    private static let mark = Bundle.main.resourceURL.flatMap { NSImage(contentsOf: $0.appendingPathComponent("ui/mark.png")) }

    var body: some View {
        HStack(spacing: 0) {
            if !model.mini {
                sidebar
                    .frame(width: glass ? 194 : 184)
                    .background {
                        let foundation = scheme == .dark ? Color(white: 0.063) : Color(white: 0.956)
                        let shape = RoundedRectangle(cornerRadius: floating ? 20 : 0, style: .continuous)
                        shape.fill(glass ? Color(nsColor: .windowBackgroundColor).opacity(contrast == .increased ? 0.88 : 0.27) : foundation)
                            .navigationGlass(floating ? 20 : 0)
                            .ignoresSafeArea(.container, edges: floating ? [] : .vertical)
                    }
                    .padding(.leading, floating ? 8 : 0).padding(.vertical, floating ? 8 : 0)
                    .overlay(alignment: .trailing) {
                        if !floating {
                            Rectangle().fill(Color(nsColor: .separatorColor))
                                .frame(width: 0.5).ignoresSafeArea(.container, edges: .vertical)
                        }
                    }
            }
            // The traffic lights live over the sidebar. Only the compact
            // browser needs to leave room for them above its controls.
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea(.container, edges: glass && !model.mini ? .top : [])
                .background {
                    (glass ? Color(nsColor: .windowBackgroundColor).opacity(contrast == .increased ? 1 : 0.87) : MacCanvas.classic(scheme))
                        .ignoresSafeArea()
                }
        }
        .environment(\.quantGlass, glass)
        .modifier(MacWindowSurface(glass: glass))
        .frame(minWidth: model.mini ? 365 : 865, maxWidth: model.mini ? 480 : .infinity,
               minHeight: model.mini ? 390 : 575, maxHeight: .infinity)
        .alert("QUANT", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .tint(glass ? Color.accentColor : classicTint)
        .preferredColorScheme(model.scheme)
    }

    @ViewBuilder var detail: some View {
        if case let .failure(error) = MacCatalog.bundled {
            ContentUnavailableView("Cannot read the catalog", systemImage: "exclamationmark.triangle",
                                   description: Text(error.localizedDescription))
        } else if let tool = model.selected {
            MacToolDetail(tool: tool, favorite: model.favorites.contains(tool.id),
                          back: { model.selected = nil }, toggle: { model.toggle(tool) }).id(tool.id)
        } else {
            switch model.location {
            case .settings: MacPreferences(model: model)
            case .library: MacLibrary(model: model)
            default: MacBrowser(model: model)
            }
        }
    }

    private func destination(_ item: MacLocation) -> some View {
        MacSideButton(title: item.rawValue, symbol: item.symbol, active: model.location == item,
                      selection: selection, count: item == .favorites && !model.favorites.isEmpty ? model.favorites.count : nil) {
            model.go(item)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: glass ? 3 : 5) {
            HStack(spacing: 9) {
                if let logo = Self.mark {
                    Image(nsImage: logo).renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 24, height: 24).accessibilityHidden(true)
                }
                Text("QUANT").font(.system(size: 19, weight: .heavy))
            }
            .foregroundStyle(Color.primary)
            .padding(.leading, 10).frame(height: 52).padding(.bottom, 8)
            ForEach([MacLocation.tools, .favorites, .recent, .library], id: \.self) { item in
                destination(item)
            }
            MacSideButton(title: "Output", symbol: "folder", active: false, selection: selection, external: true) {
                model.showOutput()
            }
            .help("Open the output folder in Finder")
            Spacer()
            destination(.settings)
            Divider().padding(.horizontal, 8).padding(.vertical, 8)
            HStack(spacing: 7) {
                Image(systemName: "apple.logo").font(.system(size: 12)).accessibilityHidden(true)
                Text("macOS Alpha 3.3").font(.caption.weight(.medium)).lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 11).padding(.bottom, 9)
            .help("Independent port of QUANT 1.24.1 for Apple silicon")
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .animation(glass && !reduceMotion ? .snappy(duration: 0.23) : nil, value: model.location)
    }
}

private struct MacSideButton: View {
    let title: String
    let symbol: String
    var active: Bool
    let selection: Namespace.ID
    var count: Int? = nil
    var external: Bool = false
    var action: () -> Void
    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.controlActiveState) private var state
    private var selectedTint: Color {
        state == .inactive ? .primary : .accentColor
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: glass ? 11 : 9, style: .continuous)
        let ink = active && !glass ? Color(white: scheme == .dark ? 0.08 : 1) : Color.primary
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 19)
                    .font(.system(size: 15, weight: active ? .semibold : .regular))
                    .foregroundStyle(glass && contrast != .increased ? selectedTint : ink)
                    .accessibilityHidden(true)
                Text(title).fontWeight(active ? .semibold : .regular).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 0)
                if let count {
                    Text(String(count)).font(.caption.weight(.medium).monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 2).fixedSize()
                        .background(ink.opacity(0.09), in: Capsule())
                }
                if external { Image(systemName: "arrow.up.right").font(.caption).opacity(0.72) }
            }
            .font(.system(size: 14))
            .padding(.horizontal, 9).frame(height: glass ? 35 : 39).contentShape(Rectangle())
            .foregroundStyle(ink)
            .background {
                if active {
                    shape.fill(glass ? selectedTint.opacity(state == .inactive ? 0.11 : 0.18) : Color.primary.opacity(0.96))
                        .overlay {
                            if glass && (contrast == .increased || differentiate) {
                                shape.strokeBorder(Color.primary.opacity(0.65), lineWidth: 1.5)
                            }
                        }
                        .matchedGeometryEffect(id: "selection", in: selection)
                } else if hovered { shape.fill(Color.primary.opacity(0.075)) }
            }
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct MacBrowser: View {
    @ObservedObject var model: MacWorkspace
    @FocusState private var searching: Bool
    @Environment(\.colorScheme) var scheme
    @Environment(\.quantGlass) private var glass
    private let filters = ["all", "online", "media", "images", "other"]
    private var inset: CGFloat { model.mini ? 14 : 24 }

    private var jumpMenu: some View {
        Menu {
            ForEach(MacLocation.allCases, id: \.self) { item in
                Button { model.go(item) } label: { Label(item.rawValue, systemImage: item.symbol) }
            }
            Divider()
            Button { model.showOutput() } label: { Label("Open output folder", systemImage: "folder") }
            if model.location == .recent && !model.recent.isEmpty {
                Button("Clear recent tools") { model.clearRecent() }
            }
        } label: {
            HStack(spacing: 5) {
                Text(model.location.rawValue).font(.system(size: 16, weight: .bold))
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Navigate from " + model.location.rawValue)
    }

    var body: some View {
        let visible = model.visible
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header(visible.count)
                categories
                    .padding(.bottom, model.mini ? 6 : 9)
            }
            .padding(.horizontal, inset)
            .background { MacBarBackground() }

            if visible.isEmpty {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: model.compact ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 288, maximum: 520), spacing: glass ? 12 : 10)],
                              spacing: model.compact ? 2 : glass ? 12 : 9) {
                        ForEach(visible) { tool in
                            MacToolCard(tool: tool, compact: model.compact, favorite: model.favorites.contains(tool.id),
                                        open: { model.select(tool) }, toggle: { model.toggle(tool) })
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, inset).padding(.top, model.mini ? 4 : 9).padding(.bottom, 16)
                }
                .scrollPosition(id: $model.firstVisible, anchor: .top)
                .id(model.filter + model.location.rawValue + model.query)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: model.focusSearch) {
            let request = model.focusSearch
            guard request > 0 else { return }
            // From Settings, Library or a tool, the field is still joining
            // the responder chain during onAppear. Wait for the view update.
            await Task.yield()
            guard !Task.isCancelled, model.focusSearch == request else { return }
            searching = true
        }
    }

    private func header(_ count: Int) -> some View {
        HStack(spacing: model.mini ? 7 : 10) {
            if model.mini { jumpMenu }
            else { Text(model.location.rawValue).font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader) }
            Text(String(count))
                .font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                .monospacedDigit().fixedSize()
                .padding(.horizontal, model.mini ? 0 : 7).padding(.vertical, 3)
                .background(Color.primary.opacity(model.mini ? 0 : 0.065), in: Capsule())
                .accessibilityLabel(count == 1 ? "1 tool" : "\(count) tools")
            Spacer(minLength: 0)
            if !model.mini && model.location == .recent && !model.recent.isEmpty {
                Button("Clear") { model.clearRecent() }.buttonStyle(.plain)
                    .help("Clear recent tools")
            }
            MacSearchField(prompt: "Search tools", query: $model.query, focus: $searching, shortcut: !model.mini) {
                if let first = model.visible.first { model.select(first) }
            }
            .frame(width: model.mini ? 137 : 222)
            Button { model.compact.toggle() } label: {
                Image(systemName: model.compact ? "square.grid.2x2" : "list.bullet")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 34, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(MacBarButtonStyle()).help(model.compact ? "Grid view" : "Compact list")
            .accessibilityLabel(model.compact ? "Grid view" : "Compact list")
        }
        .frame(height: model.mini ? 52 : 64)
    }

    @ViewBuilder private var categories: some View {
        if glass {
            Picker("Category", selection: $model.filter) {
                ForEach(filters, id: \.self) { category in
                    Text(category.capitalized).tag(category)
                }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(model.mini ? .regular : .large)
            .accessibilityLabel("Category")
        } else {
            HStack(spacing: 2) {
                ForEach(filters, id: \.self) { category in
                    let selected = model.filter == category
                    Button { model.filter = category } label: {
                        Text(category.capitalized)
                            .font(.system(size: model.mini ? 12 : 13.5, weight: .semibold))
                            .foregroundStyle(selected ? Color(white: scheme == .dark ? 0.08 : 1) : Color.primary.opacity(0.72))
                            .frame(maxWidth: .infinity).frame(height: 31)
                            .background(selected ? Color.primary.opacity(0.98) : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(4).background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
        }
    }
    private var empty: some View {
        let blank = model.query.isEmpty && model.filter == "all"
        return ContentUnavailableView {
            if blank && model.location == .favorites {
                Label("No favorites yet", systemImage: "star")
            } else if blank && model.location == .recent {
                Label("No recent tools", systemImage: "clock")
            } else { Label("No matching tools", systemImage: "magnifyingglass") }
        } description: {
            if blank && model.location == .favorites { Text("Select the star on any tool to keep it here.") }
            else if blank && model.location == .recent { Text("Tools appear here as you use them.") }
            else { Text("Try a different name or category.") }
        } actions: {
            Button("Show all tools") { model.go(.tools) }
        }
    }
}

struct MacToolIcon: View {
    let tool: MacTool
    var size: CGFloat = 36
    @Environment(\.colorScheme) var scheme
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let tint = scheme == .dark ? tool.tint : tool.tint.mix(with: .black, by: contrast == .increased ? 0.55 : 0.37)
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        Group {
            if let icon = ToolArtwork.icon(tool.id) {
                Image(nsImage: icon).renderingMode(.template).resizable().scaledToFit()
            } else { Image(systemName: "square.grid.2x2").resizable().scaledToFit() }
        }
        .foregroundStyle(tint).frame(width: size * 0.56, height: size * 0.56)
        .frame(width: size, height: size).background(tint.opacity(glass ? 0.145 : 0.13), in: shape)
        .accessibilityHidden(true)
    }
}

struct MacFavoriteButton: View {
    let active: Bool
    var toggle: () -> Void
    var inBar = false
    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let gold = scheme == .dark ? Color.yellow : Color(red: 0.72, green: 0.43, blue: 0.015)
        let size: CGFloat = inBar ? 34 : 32
        let title = active ? "Remove from Favorites" : "Add to Favorites"
        Button(action: toggle) {
            Image(systemName: active ? "star.fill" : "star")
                .font(.system(size: inBar ? 15 : 14, weight: .medium))
                .foregroundStyle(active ? gold : Color.primary.opacity(hovered || inBar || contrast == .increased ? 1 : 0.52))
                .symbolEffect(.bounce, options: .nonRepeating, value: active && !reduceMotion)
                .frame(width: size, height: size).contentShape(Rectangle())
                .background(Color.primary.opacity(hovered ? 0.075 : 0), in: Circle())
        }
        .buttonStyle(.plain)
        .background {
            if inBar { Circle().fill(.primary.opacity(0.045)).navigationGlass(17, interactive: true) }
        }
        .help(title).accessibilityLabel(title)
        .onHover { hovered = $0 }
    }
}

private struct MacToolCard: View {
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tool: MacTool
    let compact: Bool
    let favorite: Bool
    var open: () -> Void
    var toggle: () -> Void
    @State private var hovered = false

    private var surface: Color {
        if !glass { return Color.primary.opacity(hovered ? 0.077 : (compact ? 0.013 : 0.034)) }
        if compact { return Color.primary.opacity(hovered ? 0.07 : 0) }
        if scheme == .dark { return .white.opacity(hovered ? 0.115 : 0.065) }
        return .white.opacity(hovered ? 1 : 0.82)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 10 : glass ? 16 : 12, style: .continuous)
        HStack(spacing: 1) {
            Button(action: open) {
                HStack(spacing: compact ? 10 : 12) {
                    MacToolIcon(tool: tool, size: compact ? 28 : glass ? 38 : 36)
                    if compact {
                        Text(tool.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).layoutPriority(1)
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tool.title).font(.system(size: 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.9)
                            Text(tool.sub).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, compact ? 8 : 13).frame(height: compact ? 43 : glass ? 73 : 67)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(tool.title + " · " + tool.sub)
            MacFavoriteButton(active: favorite, toggle: toggle).padding(.trailing, 7)
        }
        .background(surface, in: shape)
        .overlay {
            if contrast == .increased || !compact {
                shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.5 : hovered ? 0.21 : glass ? 0.06 : 0.115))
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .contextMenu {
            Button("Open " + tool.title, action: open)
            Button(favorite ? "Remove from Favorites" : "Add to Favorites", action: toggle)
        }
    }
}
