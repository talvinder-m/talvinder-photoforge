import SwiftUI
import PFClassify
import PFCore
import AppKit
import PFDatabase
import PFPhotosBridge

enum GridFilter: Equatable {
    case onThisMac, favorites, screenshots, blurry, iCloudOnly, sharedAlbums
    case category(PhotoCategory)
    case folder(String)
    case album(Int64)
    case tag(String)
    case sensitive
    case videos
}

enum GridSort: String, CaseIterable, Identifiable {
    case newest = "Newest First", oldest = "Oldest First", name = "Name", sharpest = "Sharpest", largest = "Largest"
    var id: String { rawValue }
}

enum GridGrouping: String, CaseIterable, Identifiable {
    case month = "Month", year = "Year", name = "Name", none = "None"
    var id: String { rawValue }
}

/// One dated section of the grid (e.g. "March 2024") with its own grid of photos.
struct GridSection: Identifiable {
    let id: String
    let title: String
    let items: [AssetRow]
}

/// What the grid shows, computed off the main thread.
struct GridData: Sendable {
    var rows: [AssetRow] = []
    var sections: [GridSection] = []
    var version = 0
}

struct GridKey: Equatable {
    var filter: GridFilter
    var sort: GridSort
    var grouping: GridGrouping
    var searchHits: Set<Int64>?
    var dataVersion: Int
}

/// Everything a cell's menu can do, supplied by the grid.
struct GridActions {
    var filter: GridFilter
    var title: String
    var rename: ([Int64]) -> Void
    var newAlbum: ([Int64]) -> Void
    var slideshowFrom: (AssetRow) -> Void
    var queueForRemoval: ([Int64]) -> Void
    var tag: ([Int64]) -> Void
    var copy: ([Int64]) -> Void
    var quickLook: (AssetRow) -> Void = { _ in }
    var export: ([Int64]) -> Void
    var move: ([Int64]) -> Void = { _ in }
    var batch: ([Int64]) -> Void = { _ in }
    var makeAlbum: (_ title: String, _ ids: [Int64]) -> Void
    var isSmartAlbum = false
}

struct PhotoGridView: View {
    @Environment(AppModel.self) private var model
    let filter: GridFilter
    @AppStorage("grid.sort") private var sort: GridSort = .newest
    @AppStorage("grid.grouping") private var grouping: GridGrouping = .month
    @AppStorage("grid.tileSize") private var tileSize: Double = 140
    @AppStorage("grid.showPreview") private var showPreview = true
    @AppStorage("preview.showFaces") private var previewFaces = false
    @State private var sel = GridSelection()
    @State private var data = GridData()
    @State private var loaded = false
    @State private var search = ""
    @State private var searchHits: Set<Int64>? = nil
    @State private var renameRequest: RenameRequest?
    @State private var newAlbum: NewAlbumRequest?
    @State private var tagRequest: TagRequest?
    @FocusState private var gridFocused: Bool
    @State private var quickLook: AssetRow?
    @State private var batchRequest: BatchRequest?

    private var title: String {
        switch filter {
        case .onThisMac: "All Photos"
        case .favorites: "Favorites"
        case .screenshots: "Screenshots"
        case .blurry: "Blurry Photos"
        case .iCloudOnly: "iCloud Photos"
        case .sharedAlbums: "Shared Albums"
        case .category(let c): c.title
        case .folder(let id): model.folderIndex[id]?.title ?? "Folder"
        case .album(let id): model.albums.first { $0.id == id }?.title ?? "Album"
        case .tag(let t): t
        case .sensitive: model.reviewName
        case .videos: "Videos"
        }
    }

    private var key: GridKey {
        GridKey(filter: filter, sort: sort, grouping: grouping, searchHits: searchHits, dataVersion: model.dataVersion)
    }

    /// Filters, sorts and groups on a background thread.
    private func recompute() async {
        let assets = model.visibleAssets
        var memberIDs: Set<Int64>? = nil, keys: Set<String>? = nil
        switch filter {
        case .album(let id): memberIDs = model.albumAssetIDs(id)
        case .category(let c): memberIDs = model.categoryMembers[c] ?? []
        case .tag(let t): memberIDs = model.userTags[t] ?? []
        case .sensitive: memberIDs = model.sensitiveIDs
        case .folder(let id): keys = Set(model.folderIndex[id]?.assetKeys ?? [])
        default: break
        }
        let f = filter, so = sort, gr = grouping, hits = searchHits, version = data.version &+ 1
        let result = await Offload.run {
            Self.compute(assets, filter: f, memberIDs: memberIDs, keys: keys, hits: hits, sort: so, grouping: gr, version: version)
        }
        guard !Task.isCancelled else { return }
        data = result
        loaded = true
        sel.setItems(result.rows)
        sel.frames.removeAll()
        // Keep the preview pointing at the current copy of the focused item (e.g. after a rename).
        if let f = sel.focused { sel.focused = model.assetsByID[f.id] ?? sel.focused }
    }

    /// Selected items in grid order.
    private var selectedIDs: [Int64] { sel.order.filter { sel.ids.contains($0) } }

    nonisolated static func compute(_ all: [AssetRow], filter: GridFilter, memberIDs: Set<Int64>?, keys: Set<String>?,
                                    hits: Set<Int64>?, sort: GridSort, grouping: GridGrouping, version: Int) -> GridData {
        // Albums and folders show photos and videos; photo views show photos; Videos shows videos.
        var rows: [AssetRow]
        switch filter {
        case .videos: rows = all.filter(\.isVideo)
        case .album, .folder, .tag: rows = all.filter { $0.mediaType == "image" || $0.isVideo }
        default: rows = all.filter { $0.mediaType == "image" }
        }
        switch filter {
        case .videos: break
        case .album, .category, .tag, .sensitive: if let ids = memberIDs { rows = rows.filter { ids.contains($0.id) } }
        case .folder: if let k = keys { rows = rows.filter { k.contains($0.localIdentifier) } }
        case .onThisMac: rows = rows.filter { !$0.isICloudOnly && !$0.isShared }
        case .favorites: rows = rows.filter(\.favorite)
        case .screenshots: rows = rows.filter { $0.subtypeMask & 4 != 0 }
        // Low sharpness; screenshots are flat by nature, so they're excluded.
        case .blurry: rows = rows.filter { ($0.sharpness ?? 1) < 0.25 && $0.subtypeMask & 4 == 0 }
        case .iCloudOnly: rows = rows.filter { $0.isICloudOnly && !$0.isShared }
        case .sharedAlbums: rows = rows.filter(\.isShared)
        }
        if let hits { rows = rows.filter { hits.contains($0.id) } }
        switch sort {
        case .newest: rows.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        case .oldest: rows.sort { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
        case .sharpest: rows.sort { ($0.sharpness ?? 0) > ($1.sharpness ?? 0) }
        case .largest: rows.sort { $0.pixelWidth * $0.pixelHeight > $1.pixelWidth * $1.pixelHeight }
        case .name:
            let names = rows.map(\.displayName)
            let order = names.indices.sorted { names[$0].localizedStandardCompare(names[$1]) == .orderedAscending }
            rows = order.map { rows[$0] }
        }
        return GridData(rows: rows, sections: sections(rows, sort: sort, grouping: grouping), version: version)
    }

    nonisolated static func sections(_ rows: [AssetRow], sort: GridSort, grouping: GridGrouping) -> [GridSection] {
        // Group by name: one section per name stem ("Farm Visit 001", "Farm Visit 002" → "Farm Visit").
        if grouping == .name {
            let groups = Dictionary(grouping: rows) { BatchRename.nameStem($0.displayName) }
            return groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { k in
                GridSection(id: "name:\(k)", title: k,
                            items: groups[k]!.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending })
            }
        }
        // Date sections only make sense when sorted by date.
        guard grouping != .none, sort == .newest || sort == .oldest else {
            return [GridSection(id: "all", title: "", items: rows)]
        }
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.setLocalizedDateFormatFromTemplate(grouping == .month ? "MMMM yyyy" : "yyyy")
        var out: [GridSection] = []
        var currentKey: Int?
        var bucket: [AssetRow] = []
        var bucketTitle = ""
        for r in rows {
            let key: Int
            if let d = r.creationDate {
                let c = cal.dateComponents([.year, .month], from: d)
                key = grouping == .month ? c.year! * 100 + c.month! : c.year! * 100
            } else {
                key = -1
            }
            if key != currentKey {
                if let k = currentKey { out.append(GridSection(id: "\(k)", title: bucketTitle, items: bucket)) }
                currentKey = key; bucket = []
                // Format the title once per section, not once per photo.
                bucketTitle = r.creationDate.map { fmt.string(from: $0) } ?? "No Date"
            }
            bucket.append(r)
        }
        if let k = currentKey { out.append(GridSection(id: "\(k)", title: bucketTitle, items: bucket)) }
        return out
    }

    private var actions: GridActions {
        let rows = data.rows
        return GridActions(
            filter: filter, title: title,
            rename: { ids in renameRequest = RenameRequest(assetIDs: ids) },
            newAlbum: { ids in newAlbum = NewAlbumRequest(isFolder: false, assetIDs: ids) },
            slideshowFrom: { row in model.startSlideshow(rows, title: title, startAt: row.id, includeSensitive: filter == .sensitive) },
            queueForRemoval: { ids in queue(ids) },
            tag: { ids in tagRequest = TagRequest(assetIDs: ids) },
            copy: { ids in Task { await model.copyToPasteboard(ids) } },
            quickLook: { row in withAnimation(.easeOut(duration: 0.12)) { quickLook = row } },
            export: { ids in Task { await model.exportWithPanel(ids) } },
            move: { ids in Task { await model.moveToFolderWithPanel(ids) } },
            batch: { ids in batchRequest = BatchRequest(assetIDs: ids) },
            makeAlbum: { t, ids in newAlbum = NewAlbumRequest(isFolder: false, assetIDs: ids, initialTitle: t) },
            isSmartAlbum: { if case .album(let id) = filter { return model.albums.first { $0.id == id }?.isSmart ?? false }; return false }())
    }

    var body: some View {
        let rows = data.rows
        Group {
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                ContentUnavailableView(emptyTitle, systemImage: filter == .iCloudOnly ? "icloud" : "photo",
                                       description: Text(emptyHint))
            } else {
                GridContent(data: data, tileSize: tileSize, showNames: grouping == .name || sort == .name,
                            sel: sel, actions: actions)
                    .equatable()
                    .focusable()
                    .focused($gridFocused)
                    .focusEffectDisabled()
                    .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
                        let dir: GridSelection.Direction = switch press.key {
                        case .leftArrow: .left
                        case .rightArrow: .right
                        case .upArrow: .up
                        default: .down
                        }
                        sel.move(dir, extend: press.modifiers.contains(.shift))
                        return .handled
                    }
                    .onKeyPress(.escape) { sel.clear(); return .handled }
                    .onKeyPress(.space) {
                        // Space: preview the focused photo (or the first one) full size.
                        guard let f = sel.focused ?? sel.order.first.flatMap({ sel.rowsByID[$0] }) else { return .ignored }
                        withAnimation(.easeOut(duration: 0.12)) { quickLook = f }
                        return .handled
                    }
                    .onKeyPress(.return) {
                        guard let f = sel.focused else { return .ignored }
                        if f.isVideo { model.playRequest = f } else { model.editingAsset = f }
                        return .handled
                    }
                    .onKeyPress(keys: [.delete, .deleteForward]) { _ in
                        let ids = selectedIDs
                        guard !ids.isEmpty else { return .ignored }
                        queue(ids)
                        model.banner = "\(ids.count) item\(ids.count == 1 ? "" : "s") moved to the Removal Queue (nothing is deleted yet)."
                        return .handled
                    }
                    .onCommand(#selector(NSText.selectAll(_:))) { sel.selectAll() }
                    .onCommand(#selector(NSText.copy(_:))) {
                        let ids = selectedIDs
                        if !ids.isEmpty { Task { await model.copyToPasteboard(ids) } }
                    }
                    .onChange(of: sel.focusRequest) { gridFocused = true }
                    .onAppear { gridFocused = true }
            }
        }
        .overlay { QuickPreview(sel: sel, current: $quickLook) }
        .navigationTitle(title)
        .navigationSubtitle(sel.ids.count > 1 ? "\(sel.ids.count.formatted()) selected of \(rows.count.formatted())"
                            : "\(rows.count.formatted()) \(filter == .videos ? "videos" : "items")")
        .sheet(item: $renameRequest) { r in RenameSheet(request: r).environment(model) }
        .sheet(item: $newAlbum) { r in NewAlbumSheet(request: r).environment(model) }
        .sheet(item: $tagRequest) { r in TagSheet(request: r).environment(model) }
        .sheet(item: $batchRequest) { r in BatchEditSheet(request: r).environment(model) }
        .sheet(item: Binding(get: { model.createRequest }, set: { model.createRequest = $0 })) { r in CreateSheet(request: r).environment(model) }
        .sheet(item: Binding(get: { model.animateRequest }, set: { model.animateRequest = $0 })) { r in AnimateSheet(request: r).environment(model) }
        .sheet(item: Binding(get: { model.posterSetRequest }, set: { model.posterSetRequest = $0 })) { r in PosterSetSheet(request: r).environment(model) }
        .inspector(isPresented: $showPreview) {
            PreviewPane(asset: sel.focused)
                .inspectorColumnWidth(min: 260, ideal: 340, max: 620)
        }
        .toolbar {
            ToolbarItemGroup {
                Picker("Group", selection: $grouping) { ForEach(GridGrouping.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.menu).help("Group into sections by month, year or name")
                Picker("Sort", selection: $sort) { ForEach(GridSort.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.menu)
                Slider(value: $tileSize, in: 80...320) { Text("Thumbnail size") }.frame(width: 110)
                    .help("Thumbnail size")
                Button {
                    let chosen = sel.ids.count > 1 ? rows.filter { sel.ids.contains($0.id) } : rows
                    model.startSlideshow(chosen, title: sel.ids.count > 1 ? "\(sel.ids.count) selected photos" : title,
                                         startAt: sel.ids.count == 1 ? sel.ids.first : nil, includeSensitive: filter == .sensitive)
                } label: { Label("Slideshow", systemImage: "play.rectangle") }
                .help(sel.ids.count > 1 ? "Play the selected photos as a slideshow" : "Play these photos as a slideshow")
                .disabled(rows.isEmpty)
                Button { renameRequest = RenameRequest(assetIDs: sel.ids.isEmpty ? rows.map(\.id) : rows.filter { sel.ids.contains($0.id) }.map(\.id)) } label: {
                    Label("Rename", systemImage: "character.cursor.ibeam")
                }
                .help(sel.ids.isEmpty ? "Rename everything shown here" : "Rename the selected items")
                .disabled(rows.isEmpty)
                if !sel.ids.isEmpty {
                    let ids = rows.filter { sel.ids.contains($0.id) }.map(\.id)
                    AddToAlbumMenu(ids: ids) { newAlbum = NewAlbumRequest(isFolder: false, assetIDs: ids) }
                        .help("Put the selected items in an album")
                    Button { batchRequest = BatchRequest(assetIDs: ids) } label: { Label("Edit Selected", systemImage: "wand.and.stars") }
                        .help("Apply edits to all the selected photos: enhance, background, shape and size")
                    if filter != .sensitive { CreateMenu(ids: ids) }
                    Button { tagRequest = TagRequest(assetIDs: ids) } label: { Label("Tag", systemImage: "tag") }
                        .help("Tag the selected items")
                    if filter == .sensitive {
                        Button { Task { await model.markSensitive(ids, false) } } label: { Label("Not \(model.reviewName)", systemImage: "checkmark.circle") }
                            .help("These were flagged by mistake. Take them out (PhotoForge remembers).")
                        Button { Task { await model.moveToFolderWithPanel(ids) } } label: { Label("Move to Folder", systemImage: "folder.badge.minus") }
                            .help("Copy the originals to a folder, then remove them from the library")
                    }
                    Button { Task { await model.exportWithPanel(ids) } } label: { Label(filter == .sensitive ? "Copy to Folder" : "Export", systemImage: "square.and.arrow.up") }
                        .keyboardShortcut("e", modifiers: [.command, .shift])
                        .help("Copy the original files to a folder (⇧⌘E). You can also drag them to Finder, or ⌘C then ⌘V in Finder.")
                    Button { queue(Array(sel.ids)) } label: { Label("Queue for Removal", systemImage: "tray.and.arrow.down") }
                        .help("Add the selected photos to the Removal Queue (nothing is deleted yet)")
                }
                if let f = sel.focused, !f.isVideo, filter != .sensitive {
                    // The same actions as under the preview, here so they never depend on that pane.
                    Button { model.editingAsset = f } label: { Label("Edit", systemImage: "slider.horizontal.3") }
                        .help("Edit the photo you clicked (Return)")
                    Button { model.requestUpscale(f) } label: { Label("Upscale", systemImage: "arrow.up.left.and.arrow.down.right") }
                        .help("Upscale the photo you clicked to 2K with AI")
                    Button { previewFaces.toggle(); if previewFaces { showPreview = true } } label: {
                        Label("Tag Faces", systemImage: previewFaces ? "person.crop.square.fill" : "person.crop.square")
                    }
                    .help(previewFaces ? "Hide the face boxes in the preview" : "Show the faces in the preview, so you can say who they are")
                    Button { model.posterSetRequest = PosterSetRequest(assetID: f.id) } label: { Label("Posters", systemImage: "rectangle.3.group") }
                        .help("Turn the photo you clicked into three illustrated posters")
                }
                Button { showPreview.toggle() } label: { Label("Preview", systemImage: "sidebar.right") }
                    .help(showPreview ? "Hide the preview pane" : "Show the preview pane")
            }
        }
        .onChange(of: filter) { sel.ids = []; sel.focused = nil; quickLook = nil }
        .task(id: key) { await recompute() }
        .searchable(text: $search, placement: .toolbar, prompt: "Search text in photos, file names")
        .task(id: search) {
            let q = search.trimmingCharacters(in: .whitespaces)
            guard q.count >= 2 else { searchHits = nil; return }
            try? await Task.sleep(for: .milliseconds(250))          // debounce typing
            if Task.isCancelled { return }
            searchHits = await model.searchText(q)
        }
    }

    private func queue(_ ids: [Int64]) {
        Task {
            try? model.db?.queueForRemoval(ids, reason: "Chosen by you", groupID: nil)
            sel.ids = []
            await model.reloadQueue()
        }
    }

    private var emptyTitle: String {
        switch filter {
        case .blurry: "No blurry photos found"
        case .iCloudOnly: "No iCloud-only photos"
        case .sharedAlbums: "No shared-album photos"
        case .category(let c): searchHits == nil ? "No \(c.title.lowercased()) yet" : "No matches"
        case .folder: searchHits == nil ? "This folder is empty" : "No matches"
        case .album(let id): model.albums.first { $0.id == id }?.isSmart == true ? "Nothing matches this smart album yet" : "This album is empty"
        case .tag: "Nothing has this tag"
        case .sensitive: model.reviewAvailable ? "Nothing here" : "The detector isn't included in this build"
        default: "No photos here yet"
        }
    }
    private var emptyHint: String {
        switch filter {
        case .blurry: "Run Analyze Photos from the Dashboard to measure sharpness."
        case .screenshots: "Screenshots from your library appear here."
        case .iCloudOnly: "Photos that are stored in iCloud but not downloaded to this Mac appear here."
        case .sharedAlbums: "Photos from iCloud Shared Albums appear here."
        case .category: searchHits == nil ? "Run Analyze Photos from the Dashboard to sort photos into categories." : "Try other words."
        case .sensitive: "Photos are checked during Analyze Photos. Anything found appears here for you to review, copy, move or delete."
        default: "Photos appear as PhotoForge reads your library."
        }
    }
}

/// The scrolling grid. Rebuilt only when the photos, tile size or name labels change —
/// never on a click.
struct GridContent: View, Equatable {
    let data: GridData
    let tileSize: Double
    let showNames: Bool
    let sel: GridSelection
    let actions: GridActions

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.data.version == b.data.version && a.tileSize == b.tileSize && a.showNames == b.showNames && a.sel === b.sel
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: tileSize, maximum: tileSize * 1.5), spacing: 8)],
                          spacing: 8, pinnedViews: [.sectionHeaders]) {
                    ForEach(data.sections) { sec in
                        Section {
                            ForEach(sec.items) { row in
                                GridCell(row: row, tileSize: tileSize, showNames: showNames, sel: sel, actions: actions)
                                    .id(row.id)
                            }
                        } header: {
                            if !sec.title.isEmpty {
                                SectionHeader(title: sec.title, count: sec.items.count) {
                                    actions.makeAlbum(sec.title, sec.items.map(\.id))
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 24)
                .background(GridBackground(sel: sel))
                .overlay(RubberBandOverlay(sel: sel))
                .coordinateSpace(name: GridSpace.name)
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .background(ScrollDriver(sel: sel, proxy: proxy))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _ in sel.frames.removeAll() }
        }
    }
}

struct GridCell: View {
    @Environment(AppModel.self) private var model
    @State private var dragStart: CGPoint?
    let row: AssetRow
    let tileSize: Double
    let showNames: Bool
    let sel: GridSelection
    let actions: GridActions

    var body: some View {
        let isSelected = sel.ids.contains(row.id)
        AssetThumbnail(localIdentifier: row.localIdentifier, side: tileSize * 2)
            .aspectRatio(1, contentMode: .fit)                          // square cell, exactly the column width
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 3)
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 4) {
                    if row.favorite { Image(systemName: "heart.fill") }
                    if row.isICloudOnly { Image(systemName: "icloud") }
                    if row.isShared { Image(systemName: "person.2.fill") }
                }
                .font(.caption).foregroundStyle(.white).shadow(radius: 2).padding(5)
            }
            .overlay(alignment: .bottomTrailing) {
                if row.isVideo {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                        Text(MediaFiles.duration(row.duration))
                    }
                    .font(.caption2.bold()).foregroundStyle(.white).shadow(radius: 2).padding(5)
                }
            }
            .overlay(alignment: .topLeading) {
                if showNames || row.title != nil {
                    Text(row.displayName).font(.caption2).lineLimit(1).padding(.horizontal, 4).padding(.vertical, 2)
                        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 3)).foregroundStyle(.white).padding(4)
                }
            }
            .contentShape(Rectangle())
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(GridSpace.name)) } action: { sel.frames[row.id] = $0 }
            // One click handler (no waiting to see if a double-click follows), so ⌘ and ⇧ are read
            // the moment you click.
            .onTapGesture {
                let event = NSApp.currentEvent
                if (event?.clickCount ?? 1) >= 2 {
                    if row.isVideo { model.playRequest = row } else { model.editingAsset = row }
                } else {
                    sel.click(row, modifiers: event?.modifierFlags ?? NSEvent.modifierFlags)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { v in
                        guard dragStart != v.startLocation else { return }
                        dragStart = v.startLocation
                        // Drag the selection if this photo is in it, otherwise just this photo.
                        if !sel.ids.contains(row.id) { sel.click(row, modifiers: []) }
                        let rows = sel.order.filter { sel.ids.contains($0) }.compactMap { sel.rowsByID[$0] }
                        GridDragController.shared.begin(rows.isEmpty ? [row] : rows, model: model)
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .contextMenu { menu }
    }

    @ViewBuilder private var menu: some View {
        let ids = sel.ids.contains(row.id) ? Array(sel.ids) : [row.id]
        Button("Quick Look (Space)") { sel.click(row, modifiers: []); actions.quickLook(row) }
        Button(ids.count > 1 ? "Apply Edits to \(ids.count) Photos…" : "Apply Edits…") { actions.batch(ids) }
        if row.isVideo { Button("Play") { model.playRequest = row } } else { Button("Edit…") { model.editingAsset = row } }
        Button(ids.count > 1 ? "Copy \(ids.count) Items" : "Copy") { actions.copy(ids) }
        Button(ids.count > 1 ? "Copy \(ids.count) Items to Folder…" : "Copy to Folder…") { actions.export(ids) }
        Button(ids.count > 1 ? "Move \(ids.count) Items to Folder…" : "Move to Folder…") { actions.move(ids) }
            .disabled(!model.canDelete)
        if model.sensitiveEnabled {
            if actions.filter == .sensitive {
                Button("Not \(model.reviewName)") { Task { await model.markSensitive(ids, false) } }
            } else if ids.allSatisfy({ !model.sensitiveIDs.contains($0) }) {
                Button("Add to \(model.reviewName)") { Task { await model.markSensitive(ids, true) } }
            }
        }
        Divider()
        Button(ids.count > 1 ? "Rename \(ids.count) Items…" : "Rename…") { actions.rename(ids) }
        AddToAlbumMenu(ids: ids) { actions.newAlbum(ids) }
        Menu("Tags") {
            Button("Add or Remove Tags…") { actions.tag(ids) }
            let names = model.tagNames
            if !names.isEmpty { Divider() }
            ForEach(names.prefix(15), id: \.self) { t in
                let all = ids.allSatisfy { model.userTags[t]?.contains($0) == true }
                Button { Task { all ? await model.removeTag(t, from: ids) : await model.addTag(t, to: ids) } } label: {
                    if all { Label(t, systemImage: "checkmark") } else { Text(t) }
                }
            }
        }
        if case .album(let aid) = actions.filter, !actions.isSmartAlbum {
            Button("Remove from Album") { model.removeFromAlbum(aid, ids) }
        }
        Divider()
        Button("Play Slideshow from Here") { actions.slideshowFrom(row) }
        if !row.isVideo && actions.filter != .sensitive {
            Menu("Animate") {
                Button("3D Motion…") { model.animateRequest = AnimateRequest(kind: .motion, assetIDs: [row.id]) }
                Button("Living Photo…") { model.animateRequest = AnimateRequest(kind: .living, assetIDs: [row.id]) }
                Button("Morph…") { model.animateRequest = AnimateRequest(kind: .morph, assetIDs: ids) }.disabled(ids.count < 2)
            }
        }
        if ids.count > 1 && actions.filter != .sensitive {
            Menu("Create") {
                ForEach(CreateKind.allCases) { k in
                    Button(k.rawValue + "…") { model.createRequest = CreateRequest(kind: k, assetIDs: ids) }
                }
            }
        }
        if !row.isVideo && actions.filter != .sensitive {
            Button("Poster Set…") { model.posterSetRequest = PosterSetRequest(assetID: row.id) }
        }
        Button("Upscale to 2K…") { model.requestUpscale(row) }
        Divider()
        Button("Add to Removal Queue") { actions.queueForRemoval(ids) }
        Button("Exclude from Duplicate Scans") { Task { await model.excludeFromScans(ids) } }
        if case .category(let c) = actions.filter {
            Divider()
            let article = "aeio".contains(c.singular.prefix(1).lowercased()) ? "an" : "a"
            Button("Not \(article) \(c.singular)\(ids.count > 1 ? " (\(ids.count) photos)" : "")") {
                Task { await model.setCategory(c, assetIDs: ids, included: false) }
            }
        }
        Menu("Add to Category") {
            ForEach(PhotoCategory.allCases) { c in
                Button(c.title) { Task { await model.setCategory(c, assetIDs: ids, included: true) } }
            }
        }
    }
}

struct SectionHeader: View {
    let title: String
    let count: Int
    var makeAlbum: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title3.bold())
            Text("\(count.formatted())").font(.callout).foregroundStyle(.secondary)
            Spacer()
            if let makeAlbum {
                Button(action: makeAlbum) { Label("Make Album", systemImage: "rectangle.stack.badge.plus") }
                    .buttonStyle(.borderless).font(.callout)
                    .help("Put these \(count) items in a new album called “\(title)”")
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(.bar)
    }
}

/// A thumbnail that always fills exactly the space it's given and never overflows it.
/// (Size it from outside with `.frame` or `.aspectRatio`.)
struct AssetThumbnail: View {
    @Environment(AppModel.self) private var model
    let localIdentifier: String
    let side: Double
    var contentMode: ContentMode = .fill
    @State private var image: NSImage?
    @State private var tried = false

    var body: some View {
        Rectangle()
            .fill(.quaternary.opacity(0.45))
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: contentMode)
                } else if tried {
                    Image(systemName: "photo").font(.title2).foregroundStyle(.tertiary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .clipped()
            .task(id: "\(localIdentifier)@\(Int(side))") {
                if let cached = ThumbnailCache.shared.get(localIdentifier, side) { image = cached; return }
                // A few at a time, newest request first: cells scrolled past are skipped.
                await ThumbnailGate.shared.acquire()
                if Task.isCancelled { await ThumbnailGate.shared.release(); return }
                let img = await model.thumbnail(for: localIdentifier, side: side)
                await ThumbnailGate.shared.release()
                if let img { ThumbnailCache.shared.set(img, localIdentifier, side) }
                image = img
                tried = true
            }
    }
}

/// Limits how many thumbnails load at once, so fast scrolling can't swamp the CPU.
/// Waiting requests are served newest-first (what's on screen now).
actor ThumbnailGate {
    static let shared = ThumbnailGate(limit: max(2, min(6, ProcessInfo.processInfo.activeProcessorCount)))
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if let next = waiters.popLast() { next.resume() } else { running -= 1 }
    }
}

final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()
    init() { cache.countLimit = 2500; cache.totalCostLimit = 300_000_000 }
    func get(_ id: String, _ side: Double) -> NSImage? { cache.object(forKey: "\(id)@\(Int(side))" as NSString) }
    private var lastSide: [String: Int] = [:]
    private let lock = NSLock()
    /// Any cached thumbnail of an item (for drag images).
    func anyImage(_ id: String) -> NSImage? {
        lock.lock(); let side = lastSide[id]; lock.unlock()
        return side.flatMap { cache.object(forKey: "\(id)@\($0)" as NSString) }
    }
    func set(_ img: NSImage, _ id: String, _ side: Double) {
        let cost = Int(img.size.width * img.size.height * 4)
        cache.setObject(img, forKey: "\(id)@\(Int(side))" as NSString, cost: cost)
        lock.lock(); lastSide[id] = Int(side); lock.unlock()
    }
    func removeAll() { cache.removeAllObjects() }
    func configure(megabytes: Int) { cache.totalCostLimit = megabytes * 1_000_000 }
}

/// Right-hand preview pane: the picture on top (pinch to zoom), details below, and the actions pinned at the bottom
/// so they are always in the same place and never scroll away.
struct PreviewPane: View {
    @Environment(AppModel.self) private var model
    let asset: AssetRow?
    @AppStorage("preview.showFaces") private var showFaces = false
    @State private var name = ""
    @State private var renaming = false
    @State private var zoom = ZoomModel()
    @State private var searchedFaces: Set<Int64> = []
    @State private var findingFaces = false

    var body: some View {
        if let a = asset {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        header(a)
                        picture(a)
                        PreviewDetails(asset: a)
                    }
                    .padding()
                }
                if !a.isVideo {
                    Divider()
                    PreviewActionBar(asset: a, showFaces: $showFaces, findingFaces: findingFaces)
                }
            }
            .onChange(of: a.id) { renaming = false; zoom.reset() }
            .onChange(of: showFaces) { zoom.reset() }
            .task(id: showFaces ? a.id : -1) { await findFacesIfNeeded(a) }
        } else {
            ContentUnavailableView("No selection", systemImage: "photo",
                                   description: Text("Click a photo to preview it here. Double-click to edit. ⌘-click to select several."))
        }
    }

    @ViewBuilder private func header(_ a: AssetRow) -> some View {
        HStack {
            if renaming {
                TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                    .onSubmit {
                        renaming = false
                        Task { await model.rename([a.id], to: [BatchRename.clean(name)], renameFiles: model.isManagedLibrary, writeToPhotos: false) }
                    }
            } else {
                Text(a.displayName).font(.headline).lineLimit(2).textSelection(.enabled)
                Spacer()
                Button { name = BatchRename.stripExtension(a.displayName); renaming = true } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Rename")
            }
        }
    }

    @ViewBuilder private func picture(_ a: AssetRow) -> some View {
        if a.isVideo {
            AssetThumbnail(localIdentifier: a.localIdentifier, side: 900, contentMode: .fit)
                .aspectRatio(CGFloat(max(a.pixelWidth, 16)) / CGFloat(max(a.pixelHeight, 9)), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay { Image(systemName: "play.circle.fill").font(.system(size: 44)).foregroundStyle(.white).shadow(radius: 4) }
                .onTapGesture { model.playRequest = a }
            Button { model.playRequest = a } label: { Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
        } else {
            ZoomableView(zoom: zoom, panByDrag: !showFaces) {
                FaceTaggingImage(asset: a, showFaces: showFaces, side: zoom.isZoomed ? 3000 : 1200)
                    .onTapGesture(count: 2) { model.editingAsset = a }
            }
            .aspectRatio(CGFloat(max(a.pixelWidth, 1)) / CGFloat(max(a.pixelHeight, 1)), contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            if zoom.isZoomed {
                Text(showFaces ? "Zoomed. Drag with two fingers to move around." : "Zoomed. Drag to move around, or press Fit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// "Show & tag faces" on a photo that was never scanned: look for faces right now.
    private func findFacesIfNeeded(_ a: AssetRow) async {
        guard showFaces, !a.isVideo, !searchedFaces.contains(a.id), model.faces(in: a.id).isEmpty else { return }
        searchedFaces.insert(a.id)
        findingFaces = true
        defer { findingFaces = false }
        let n = await model.findFaces(in: a)
        if n == 0 && model.faces(in: a.id).isEmpty { model.banner = "No faces found in this photo. Drag a box around a face to add it." }
    }
}

/// Edit / Upscale / Tag faces / Posters, pinned under the preview.
struct PreviewActionBar: View {
    @Environment(AppModel.self) private var model
    let asset: AssetRow
    @Binding var showFaces: Bool
    var findingFaces = false

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button { model.editingAsset = asset } label: { Label("Edit", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .help("Open the editor (or double-click the photo)")
                Button { model.requestUpscale(asset) } label: { Label("Upscale", systemImage: "arrow.up.left.and.arrow.down.right").frame(maxWidth: .infinity) }
                    .help("Upscale to 2K with AI")
            }
            HStack(spacing: 6) {
                Toggle(isOn: $showFaces) {
                    HStack(spacing: 4) {
                        if findingFaces { ProgressView().controlSize(.small) } else { Image(systemName: "person.crop.square") }
                        Text(showFaces ? "Hide faces" : "Tag faces")
                    }
                    .frame(maxWidth: .infinity)
                }
                .toggleStyle(.button)
                .help("Show the faces in this photo. Click one to say who it is, or drag a box around a face that was missed.")
                Button { model.posterSetRequest = PosterSetRequest(assetID: asset.id) } label: { Label("Posters", systemImage: "rectangle.3.group").frame(maxWidth: .infinity) }
                    .help("Turn this photo into three illustrated posters")
            }
        }
        .padding(10)
        .background(.bar)
    }
}

/// The facts under the preview. Kept separate so typing a new name or zooming doesn't redo them.
struct PreviewDetails: View {
    @Environment(AppModel.self) private var model
    let asset: AssetRow

    var body: some View {
        let a = asset
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            InfoRow("Date", a.creationDate?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown")
            InfoRow("Size", "\(a.pixelWidth) × \(a.pixelHeight)  (\(String(format: "%.1f", Double(a.pixelWidth * a.pixelHeight) / 1e6)) MP)")
            InfoRow("Type", a.isVideo ? "Video · \(MediaFiles.duration(a.duration))" : a.subtypeMask & 4 != 0 ? "Screenshot" : a.subtypeMask & 8 != 0 ? "Live Photo" : "Photo")
            if let f = a.originalFilename, f != a.displayName { InfoRow("File", f) }
            InfoRow("Favorite", a.favorite ? "Yes" : "No")
            InfoRow("Stored", a.storageLabel)
            if let s = a.sharpness { InfoRow("Sharpness", PreviewPane.pct(s)) }
            if let e = a.exposure { InfoRow("Exposure", PreviewPane.pct(e)) }
            if let n = a.noise { InfoRow("Low noise", PreviewPane.pct(n)) }
            if a.burstIdentifier != nil { InfoRow("Burst", "Part of a burst") }
        }
        .font(.callout)
        CategoryChips(asset: a)
        AssetTagsRow(asset: a)
        let people = model.people(in: a.id)
        if !people.isEmpty {
            Divider()
            Text("People").font(.headline)
            ForEach(people) { p in Label(p.title, systemImage: "person.crop.circle") }
        }
        let inAlbums = model.albumsContaining(a.id)
        if !inAlbums.isEmpty {
            Divider()
            Text("Albums").font(.headline)
            ForEach(inAlbums) { al in
                Button { model.selection = .album(al.id) } label: { Label(al.title, systemImage: "rectangle.stack") }.buttonStyle(.link)
            }
        }
    }
}

extension PreviewPane {
    static func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
}

/// Kept for callers elsewhere (duplicates, people).
typealias InspectorView = PreviewPane

struct InfoRow: View {
    let label: String, value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }
    var body: some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}

extension AssetRow {
    var isICloudOnly: Bool { availability == "cloud_only" }
    var isShared: Bool { assetSource == "shared" }
    var storageLabel: String {
        if isShared { return "iCloud Shared Album" }
        switch availability {
        case "cloud_only": return "iCloud only (not downloaded)"
        case "local": return "On this Mac"
        default: return "—"
        }
    }
}


/// Categories this photo is in, with the reason for each, and a way to correct them.
struct CategoryChips: View {
    @Environment(AppModel.self) private var model
    let asset: AssetRow
    @State private var details: [(category: String, confidence: Double, reason: String, source: String)] = []

    var body: some View {
        let inCats = PhotoCategory.allCases.filter { model.categoryMembers[$0]?.contains(asset.id) == true }
        VStack(alignment: .leading, spacing: 6) {
            if !inCats.isEmpty {
                Divider()
                Text("Categories").font(.headline)
                ForEach(inCats) { c in
                    let d = details.first { $0.category == c.rawValue && ($0.source == "user" || $0.confidence >= 0.5) }
                    HStack(alignment: .top) {
                        Image(systemName: c.symbol).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(c.title).font(.callout)
                            if let d { Text(d.reason).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button { Task { await model.setCategory(c, assetIDs: [asset.id], included: false) } } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.borderless).help("Not \(c.singular) — remove from \(c.title)")
                    }
                }
            }
        }
        .task(id: "\(asset.id)-\(inCats.count)") { details = model.categoryDetails(asset.id) }
    }
}

/// Tags on one item in the preview pane: remove with ×, add by typing.
struct AssetTagsRow: View {
    @Environment(AppModel.self) private var model
    let asset: AssetRow
    @State private var text = ""

    var body: some View {
        let tags = model.tags(of: asset.id)
        VStack(alignment: .leading, spacing: 6) {
            Text("Tags").font(.headline)
            if !tags.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(tags, id: \.self) { t in
                        HStack(spacing: 3) {
                            Button(t) { model.selection = .tag(t) }.buttonStyle(.plain)
                            Button { Task { await model.removeTag(t, from: [asset.id]) } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove this tag")
                        }
                        .font(.callout).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                }
            }
            TextField("Add a tag", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    let t = text; text = ""
                    Task { await model.addTag(t, to: [asset.id]) }
                }
        }
    }
}
