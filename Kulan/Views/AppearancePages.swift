import SwiftUI
import PhotosUI
import CoreImage
import CoreImage.CIFilterBuiltins

// The Appearance system (user's reference set, 2026-07-24): a root page with a live
// preview, quick theme cards and four doors — Chat Wallpaper, Chat Color, App Icon,
// Night Mode — each its own page. Wallpaper/color picks here apply to ALL chats
// (a chat's own pick still wins); a full-screen preview with Blurred + "Apply For
// All Chats" sits between choosing and committing a wallpaper.

// MARK: - Night Mode (the old mode cards, now their own page)

struct NightModePage: View {
    @AppStorage("appearance") private var appearanceRaw = AppAppearance.system.rawValue

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                HStack(spacing: 14) {
                    ForEach(AppAppearance.allCases) { modeCard($0) }
                }
                Text("System follows your device setting.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(20)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Night Mode")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(AppAppearance(rawValue: appearanceRaw)?.colorScheme ?? nil)
    }

    private func modeCard(_ mode: AppAppearance) -> some View {
        let isSel = mode.rawValue == appearanceRaw
        return Button {
            withAnimation(.easeInOut(duration: 0.25)) { appearanceRaw = mode.rawValue }
        } label: {
            VStack(spacing: 8) {
                thumb(mode)
                    .frame(height: 74)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(isSel ? Color.fariinAction : Color.primary.opacity(0.08),
                                          lineWidth: isSel ? 2 : 1)
                    )
                Text(mode.label)
                    .font(.footnote.weight(isSel ? .semibold : .regular))
                    .foregroundStyle(isSel ? Color.fariinAction : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func thumb(_ mode: AppAppearance) -> some View {
        switch mode {
        case .light: miniChat(dark: false)
        case .dark:  miniChat(dark: true)
        case .system:
            ZStack {
                miniChat(dark: false)
                miniChat(dark: true).clipShape(AppearanceDiagonalHalf())
            }
        }
    }

    private func miniChat(dark: Bool) -> some View {
        VStack(spacing: 7) {
            Capsule().fill(dark ? Color(white: 0.24) : Color.white)
                .frame(width: 52, height: 13)
                .frame(maxWidth: .infinity, alignment: .leading)
            Capsule().fill(Theme.defaultBubble(dark))
                .frame(width: 52, height: 13)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(dark ? Color(white: 0.09) : Color(white: 0.93))
    }
}

struct AppearanceDiagonalHalf: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.width * 0.62, y: 0))
        p.addLine(to: CGPoint(x: rect.width, y: 0))
        p.addLine(to: CGPoint(x: rect.width, y: rect.height))
        p.addLine(to: CGPoint(x: rect.width * 0.38, y: rect.height))
        p.closeSubpath()
        return p
    }
}

// MARK: - Set Wallpaper (page: Choose from Photos + Presets grid)

/// ⛔ THE "⋯" RESET MENU ON SET WALLPAPER AND CHAT COLOR — owner, 2026-09-27: "top right add a
/// button like three dots; a context menu with Reset Wallpaper or Reset Chat Color; there is no way
/// to put things back to default". The reference's settings page has the same four resets:
///   · Reset Wallpaper — the Settings wallpaper back to none; chats with their own keep it;
///   · Reset All Wallpapers — that, and every chat's own wallpaper;
///   · Reset Chat Color — the Settings colour back to Auto; chats with their own keep it;
///   · Reset All Chat Colors — that, and every chat's own colour (the custom library stays).
/// The two "All" resets ask first.
/// ⛔ ONE PAGE, ITS OWN TWO — owner, 2026-09-29: "both pages show the same four; make it only":
/// Set Wallpaper → Reset Wallpaper · Reset Wallpaper and Chat Color; Chat Color → Reset Chat Color ·
/// Reset Chat Color and Wallpaper. The single reset is this page's Settings value (chats with their
/// own keep it, as before); the pair resets both Settings values and asks first.
struct AppearanceResetMenu: ViewModifier {
    enum Page { case wallpaper, chatColor }
    let page: Page
    @State private var confirmBoth = false

    private func resetWallpaper() { WallpaperStore.shared.applyToAllChats(.none) }
    private func resetColor() { ChatColorStore.shared.applyToAllChats(nil) }

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        switch page {
                        case .wallpaper:
                            Button { resetWallpaper() } label: {
                                Label("Reset Wallpaper", systemImage: "photo")
                            }
                            Button(role: .destructive) { confirmBoth = true } label: {
                                Label("Reset Wallpaper and Bubble Color", systemImage: "arrow.counterclockwise")
                            }
                        case .chatColor:
                            Button { resetColor() } label: {
                                Label("Reset Bubble Color", systemImage: "paintpalette")
                            }
                            Button(role: .destructive) { confirmBoth = true } label: {
                                Label("Reset Chat Color and Wallpaper", systemImage: "arrow.counterclockwise")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("Reset options")
                }
            }
            // An alert, not a confirmationDialog: on iOS 26 the dialog drops its Cancel (see the note
            // on the Devices page's sign-out alerts).
            .alert(page == .wallpaper ? "Reset wallpaper and chat color?" : "Reset chat color and wallpaper?",
                   isPresented: $confirmBoth) {
                Button("Reset", role: .destructive) { resetWallpaper(); resetColor() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Chats go back to no wallpaper and the Auto color. Chats with their own keep it.")
            }
    }
}

struct ChatWallpaperPage: View {
    @Environment(\.colorScheme) private var scheme
    private var store: WallpaperStore { .shared }
    @State private var photoItem: PhotosPickerItem?
    @State private var previewing: ChatWallpaper?   // full-screen preview before applying
    /// The photo just picked from Photos — the ONLY one that opens with pinch/drag framing. Tapping
    /// a photo already in the grid opens it in the swipeable set, as it is (owner, 2026-09-29).
    @State private var justPickedPhoto: String?

    private var dark: Bool { scheme == .dark }
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        let _ = store.version
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(spacing: 0) {
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        row("Choose from Photos")
                    }
                    .buttonStyle(.plain)
                    Divider().padding(.leading, 16)
                    // A dedicated Wallpaper COLOR page (solid background colour) — distinct from
                    // the bubble Chat Color (user request).
                    NavigationLink { WallpaperColorPage() } label: { row("Wallpaper Color") }
                        .buttonStyle(.plain)
                }
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                Text("Presets").font(.title3.weight(.bold)).padding(.horizontal, 4)
                LazyVGrid(columns: cols, spacing: 10) {
                    presetTile(.none) {
                        Theme.bg(dark)
                    }
                    // Your own imported photos come FIRST (user request), newest first.
                    ForEach(store.libraryIds, id: \.self) { pid in
                        presetTile(.photo(pid)) {
                            LibraryWallpaperThumb(id: pid)
                        }
                        .contextMenu {
                            Button(role: .destructive) { store.deleteFromLibrary(pid) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                    // Moving wallpapers (owner 2026-11-06: "add the animated ones here too"), with the
                    // sparkle mark the chat's own picker gives them. Only the one in use moves.
                    ForEach(AnimatedWallpapers.listed) { a in
                        presetTile(.animated(a.id)) {
                            AnimatedWallpaperView(wallpaper: a, dark: dark, preview: true,
                                                  animates: current == .animated(a.id))
                                .overlay(alignment: .topLeading) {
                                    Image("ic_wallpaper").renderingMode(.template)   // the wallpaper icon, not a sparkle (owner 2026-11-07)
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(.white)
                                        .padding(5)
                                        .background(Circle().fill(.black.opacity(0.35)))
                                        .padding(8)
                                }
                        }
                        .accessibilityLabel("\(a.name), animated")
                    }
                    // The built-in themes. There used to be a SECOND row above this one listing the
                    // same six as "built-in photo wallpapers", from when a preset was a JPEG and a
                    // gradient was a fallback palette. They are one thing now and rendered by one
                    // view, so the second row would have been these six tiles drawn twice.
                    // `.preset(id)` is still resolved everywhere — chats have it stored.
                    ForEach(ChatWallpapers.listed) { g in
                        presetTile(.gradient(g.id)) {
                            GradientWallpaperView(g: g, dark: dark)
                        }
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Set Wallpaper")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(AppearanceResetMenu(page: .wallpaper))   // the resets live in the "⋯" menu (2026-09-27)
        // Pushed page, so the shell's tab bar has no business here — the same miss as the archive
        // page, caught in the same screenshot batch (owner 2026-08-19).
        .toolbar(.hidden, for: .tabBar)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   // 2026-09-24 audit: the heavy half off the main thread (see prepareForLibrary).
                   let prepared = await Task.detached(priority: .userInitiated, operation: {
                       UIImage(data: data).flatMap { WallpaperStore.prepareForLibrary($0) }
                   }).value,
                   let id = await MainActor.run(body: { store.addPrepared(prepared) }) {
                    await MainActor.run { justPickedPhoto = id; previewing = .photo(id); photoItem = nil }
                } else {
                    // Audit 2026-09-24: a photo that failed to load left the selection set, so
                    // picking the same photo again changed nothing and the picker looked dead.
                    await MainActor.run { photoItem = nil }
                }
            }
        }
        // ⛔ A SHEET, NOT A FULL-SCREEN COVER — owner, 2026-09-23: "when i want to select wallpaper
        // now is opening full page plz make it sheet". See `WallpaperPreviewScreen` for the header
        // that came with it.
        .sheet(item: $previewing, onDismiss: {
            // ⛔ NOT KEPT UNLESS APPLIED — owner, 2026-09-29: "I pick a photo, tap ✕ before Apply,
            // and it is already in my presets". Picking adds it to the library so the preview can
            // draw it; closing without Apply takes it back out. Applied as is, it is the default
            // now and stays; applied with framing/blur, `apply()` already replaced it with the
            // baked copy, so this id is gone and nothing is touched.
            // Only a photo this pick newly added and nothing stored uses: picking a photo already
            // in the library returns that one, which other chats or the default may still show.
            if let id = justPickedPhoto, current != .photo(id) {
                store.discardUnkept(id)
            }
            justPickedPhoto = nil
        }) { w in
            // ⛔ owner, 2026-09-29: "an already-chosen photo wallpaper moves and zooms when I swipe;
            // framing is for the first time only; swipe should slide through all the wallpapers".
            // A photo just picked previews ALONE with pinch/drag framing. Every tile in the grid,
            // photos included, pages through the whole grid as it is.
            if case .photo(let id) = w, id == justPickedPhoto {
                WallpaperPreviewScreen(wallpaper: w)
            } else {
                WallpaperPreviewScreen(wallpaper: w,
                                       siblings: store.libraryIds.map { ChatWallpaper.photo($0) }
                                           + AnimatedWallpapers.listed.map { ChatWallpaper.animated($0.id) }
                                           + ChatWallpapers.listed.map { ChatWallpaper.gradient($0.id) })
            }
        }
    }

    private var current: ChatWallpaper {
        ChatWallpaper(stored: UserDefaults.standard.string(forKey: WallpaperStore.defaultKey))
    }

    private func row(_ title: String) -> some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(.primary)
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    private func presetTile<C: View>(_ w: ChatWallpaper, @ViewBuilder content: () -> C) -> some View {
        Button { previewing = w } label: {
            content()
                // An animated wallpaper takes no touches; this gives every tile its tap area.
                .overlay(Color.white.opacity(0.001))
                .frame(height: 150)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    if current == w {
                        Image(systemName: "checkmark")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.5), radius: 3)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// ChatWallpaper needs Identifiable for fullScreenCover(item:).
extension ChatWallpaper: Identifiable {
    var id: String { stored }
}

// MARK: - Wallpaper Color page (a solid-colour background, distinct from bubble colour)

struct WallpaperColorPage: View {
    @State private var previewing: ChatWallpaper?
    private var store: WallpaperStore { .shared }
    // Same grid as the Set Wallpaper page (user spec): colours are wallpapers, so they preview as
    // full tiles rather than little circles — you see the actual background you're choosing.
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    private var current: ChatWallpaper {
        ChatWallpaper(stored: UserDefaults.standard.string(forKey: WallpaperStore.defaultKey))
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: cols, spacing: 10) {
                ForEach(WallpaperColors.all, id: \.self) { hex in
                    Button { previewing = .color(hex) } label: {
                        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                        Color(hex: hex)
                            .frame(height: 150)
                            .frame(maxWidth: .infinity)
                            .clipShape(shape)
                            .overlay(shape.strokeBorder(.primary.opacity(0.10), lineWidth: 1))
                            .overlay {
                                if current == .color(hex) {
                                    Image(systemName: "checkmark").font(.system(size: 26, weight: .semibold))
                                        .foregroundStyle(hexIsDark(hex) ? .white : .black)
                                        .shadow(color: .black.opacity(hexIsDark(hex) ? 0.5 : 0), radius: 3)
                                }
                            }
                            .contentShape(shape)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Wallpaper Color")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        // A sheet here too, for the same 2026-09-23 report — the two pages present the identical
        // screen and it must not open two different ways.
        .sheet(item: $previewing) { w in
            WallpaperPreviewScreen(wallpaper: w, siblings: WallpaperColors.all.map { ChatWallpaper.color($0) })
        }
    }

    private func hexIsDark(_ hex: UInt) -> Bool {
        let r = Double((hex >> 16) & 0xFF), g = Double((hex >> 8) & 0xFF), b = Double(hex & 0xFF)
        return (0.299*r + 0.587*g + 0.114*b) < 140
    }
}

// MARK: - Full-screen wallpaper preview (Blurred + Apply For All Chats)

struct WallpaperPreviewScreen: View {
    /// ⛔ SWIPE BETWEEN WALLPAPERS — owner, 2026-09-27, with the reference app's preview beside ours:
    /// "add the feature: swipe wallpapers". Theirs opens on the tapped tile and pages sideways
    /// through the rest of the set it came from, with "Swipe to preview more wallpapers." as the
    /// first bubble, and the tick applies whichever one is showing. `siblings` is that set (empty
    /// for a photo, which pinches and drags instead of paging).
    let siblings: [ChatWallpaper]
    @State private var index: Int
    /// Opened on something outside the set (a photo just picked): that one, alone.
    private var inSet: Bool { siblings.contains(first) }
    private var wallpaper: ChatWallpaper { inSet && siblings.indices.contains(index) ? siblings[index] : first }
    private let first: ChatWallpaper

    init(wallpaper: ChatWallpaper, siblings: [ChatWallpaper] = []) {
        self.first = wallpaper
        self.siblings = siblings
        _index = State(initialValue: siblings.firstIndex(of: wallpaper) ?? 0)
    }
    // Photos page too now (owner, 2026-09-29): only a photo previewed ALONE (just picked) is framed.
    private var pages: Bool { inSet && siblings.count > 1 }
    /// Pinch/drag framing and the Blurred choice: a freshly picked photo only, never one in the set.
    private var photoEditable: Bool { isPhoto && !inSet }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @State private var blurred = false
    /// The top-right button's pick: nil = the phone's own appearance.
    @State private var previewDark: Bool?
    @AppStorage(WallpaperDim.key) private var wallpaperDim: Double = 0
    // Pinch-to-zoom / pan on a chosen photo, baked into the saved wallpaper on Apply.
    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var basePan: CGSize = .zero
    @State private var canvas: CGSize = .zero   // full-screen size = what gets baked
    private var store: WallpaperStore { .shared }
    private var dark: Bool { previewDark ?? (scheme == .dark) }

    private var isPhoto: Bool { if case .photo = wallpaper { return true }; return false }
    private var photoImg: UIImage? {
        if case .photo(let id) = wallpaper { return store.libraryImage(id) }
        return nil
    }
    private var transformed: Bool { zoom != 1 || pan != .zero }

    // Keep the photo covering the whole screen while panning: clamp so no blank edge shows.
    private func clampedPan(_ proposed: CGSize, zoom z: CGFloat) -> CGSize {
        guard let img = photoImg, canvas.width > 0, img.size.width > 0, img.size.height > 0 else { return proposed }
        let fill = max(canvas.width / img.size.width, canvas.height / img.size.height)
        let s = fill * z
        let maxX = max(0, (img.size.width * s - canvas.width) / 2)
        let maxY = max(0, (img.size.height * s - canvas.height) / 2)
        return CGSize(width: min(maxX, max(-maxX, proposed.width)),
                      height: min(maxY, max(-maxY, proposed.height)))
    }

    var body: some View {
        ZStack {
            Group {
                if pages {
                    TabView(selection: $index) {
                        ForEach(siblings.indices, id: \.self) { i in
                            background(for: siblings[i]).ignoresSafeArea().tag(i)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                } else {
                    background(for: wallpaper)
                }
            }
            .ignoresSafeArea()
                // The dimness the slider sets, the same amount the chats lay over it.
                .overlay(Color.black.opacity(min(WallpaperDim.max, wallpaperDim)).ignoresSafeArea().allowsHitTesting(false))
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { canvas = proxy.size }
                            .onChange(of: proxy.size) { _, s in canvas = s }
                    }
                    .ignoresSafeArea()
                )

            VStack {
                // ⛔ A REAL HEADER ROW, NOT A ✕ FLOATING ON THE PICTURE — owner, 2026-09-23, with
                // his reference beside ours. Theirs is a sheet with a titled bar: ✕ on the left, the
                // word centred, and the wallpaper starting below it.
                //
                // ⚠️ THE TITLE IS CENTRED BY A `ZStack`, NOT BY `Spacer`s AROUND IT. A centred
                // `HStack` puts the title in the middle of what is LEFT after the ✕, which is
                // off-centre by half a button and is visible against a sheet's own rounded frame.
                // The ✕ is laid over a full-width centred label instead, so the word sits on the
                // screen's centre line whatever else shares the row.
                ZStack {
                    Text("Preview")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    HStack {
                        // ⛔ 44pt LIQUID GLASS — owner, 2026-09-27: "make the X Apple's native liquid
                        // glass, 44 size". It was a 32pt material disc.
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .liquidGlass(Circle(), interactive: true)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close")
                        Spacer()
                        // ⛔ ONE BUTTON, DARK ↔ LIGHT — owner, 2026-09-29, replacing the brightness
                        // slider (build 796: "low and high is not working, change it completely; one
                        // button: tap, dark mode; tap again, light mode"). It shows this wallpaper
                        // the way the chat draws it in the other appearance; nothing is saved.
                        Button { previewDark = !dark } label: {
                            Image(systemName: dark ? "sun.max.fill" : "moon.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .liquidGlass(Circle(), interactive: true)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(dark ? "Show in light mode" : "Show in dark mode")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)

                // ⛔ BRIGHTNESS, UNDER THE SUN BUTTON (owner 2026-11-07, his drawing): a vertical slider,
                // up = as the wallpaper is, down = darker. Saved at once for every chat's wallpaper.
                HStack {
                    Spacer()
                    Slider(value: Binding(get: { 1 - wallpaperDim / WallpaperDim.max },
                                          set: { wallpaperDim = (1 - $0) * WallpaperDim.max }),
                           in: 0...1)
                        .tint(.white)
                        .frame(width: 150)
                        .rotationEffect(.degrees(-90))
                        .frame(width: 44, height: 150)
                        .padding(.vertical, 10)
                        .liquidGlass(Capsule(), interactive: true)
                        .accessibilityLabel("Wallpaper brightness")
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Spacer()

                // Mock bubbles riding low, like the reference.
                VStack(spacing: 8) {
                    HStack { mockBubble(pages ? "Swipe to preview more wallpapers." : "This is how the wallpaper looks",
                                        mine: false); Spacer(minLength: 40) }
                    HStack { Spacer(minLength: 40); mockBubble("Nice, applying it", mine: true) }
                }
                .padding(.horizontal, 14)

                if photoEditable {
                    Text("Pinch to zoom · drag to reposition")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 12)

                    Button { withAnimation(.easeInOut(duration: 0.25)) { blurred.toggle() } } label: {
                        HStack(spacing: 8) {
                            Image(systemName: blurred ? "checkmark.circle.fill" : "circle")
                            Text("Blurred")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                }

                Button { apply() } label: {
                    Text("Apply For All Chats")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity).frame(height: 52)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 12)
            }
        }
        // The button's appearance reaches the bubbles, the glass and the text too, not only the
        // wallpaper. `dark` is read above this line, from the phone's own `scheme`.
        .environment(\.colorScheme, dark ? .dark : .light)
        // ⚠️ `.statusBarHidden()` IS GONE WITH THE FULL-SCREEN COVER, and the report it was added for
        // goes with it. It existed because a cover reaches the physical top of the screen and the
        // clock landed on the ✕. A sheet starts below the status bar, so there is nothing to
        // overlap — and hiding the clock from inside a sheet would blank it for the page behind as
        // well, which is a worse bug than the one it was fixing.
    }

    @ViewBuilder private func background(for wallpaper: ChatWallpaper) -> some View {
        switch wallpaper {
        case .none:
            Theme.bg(dark)
        case .gradient(let id):
            if let g = ChatWallpapers.gradient(id) {
                GradientWallpaperView(g: g, dark: dark)
            } else { Theme.bg(dark) }
        case .photo(let id):
            if let img = store.libraryImage(id) {
                Color.clear
                    .overlay {
                        Image(uiImage: img).resizable().scaledToFill()
                            .scaleEffect(zoom)          // pinch (anchored at center, matches baking math)
                            .offset(pan)                // drag to reposition
                            .blur(radius: blurred ? 10 : 0)
                    }
                    .clipped()
                    .overlay(dark ? Color.black.opacity(0.28) : Color.white.opacity(0.14))
                    .contentShape(Rectangle())
                    .gesture(
                        SimultaneousGesture(
                            MagnifyGesture()
                                .onChanged { v in zoom = min(5, max(1, baseZoom * v.magnification)) }
                                .onEnded { _ in baseZoom = zoom; pan = clampedPan(pan, zoom: zoom); basePan = pan },
                            DragGesture()
                                .onChanged { v in
                                    pan = clampedPan(CGSize(width: basePan.width + v.translation.width,
                                                            height: basePan.height + v.translation.height), zoom: zoom)
                                }
                                .onEnded { _ in basePan = pan }
                        ),
                        // Framing only for a photo just picked; in the set the pager owns the swipe.
                        including: photoEditable ? .all : .subviews
                    )
            } else { Theme.bg(dark) }
        case .color(let hex):
            Color(hex: hex)
        case .animated(let id):
            if let a = AnimatedWallpapers.find(id) {
                AnimatedWallpaperView(wallpaper: a, dark: dark, preview: true)
            } else { Theme.bg(dark) }
        case .preset(let id):
            if let g = WallpaperPreset(id: id).theme {
                GradientWallpaperView(g: g, dark: dark, blur: blurred ? 10 : 0)
            } else { Theme.bg(dark) }
        }
    }

    private func mockBubble(_ text: String, mine: Bool) -> some View {
        Text(text)
            .font(.system(size: 15))
            .foregroundStyle(mine ? .white : .primary)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background {
                if mine { myBubbleSurface } else {
                    RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.regularMaterial)
                }
            }
    }

    /// ⛔ THE GRADIENT IS THE SCREEN'S, THE BUBBLE SHOWS ITS SLICE — owner, 2026-09-29, the preview's
    /// "Nice, applying it" drawn red-to-purple inside one small bubble: "not showing the real chat
    /// colour". A chat paints a gradient chat colour across the whole screen and each bubble shows
    /// the part behind it (`BubbleSurfaceView.positionGradient`), so a bubble near the bottom is
    /// the bottom colour. This does the same: the gradient is laid over the full screen at the
    /// chat's own angle, offset to where this bubble sits, and clipped to it.
    @ViewBuilder private var myBubbleSurface: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if let c = ChatColorStore.shared.globalChosenColor ?? wallpaper.pairedColor, c.isGradient {
            GeometryReader { g in
                let f = g.frame(in: .global)
                let screen = AppWindow.bounds
                let a = (ChatColorSpec.angleDegrees(forStops: c.colors) - 180) / 180 * Double.pi
                let v = CGPoint(x: sin(a), y: -cos(a))
                let k = 0.5 / max(abs(v.x), abs(v.y))
                LinearGradient(colors: c.colors.map { Color(hex: $0) },
                               startPoint: UnitPoint(x: 0.5 + v.x * k, y: 0.5 + v.y * k),
                               endPoint: UnitPoint(x: 0.5 - v.x * k, y: 0.5 - v.y * k))
                    .frame(width: screen.width, height: screen.height)
                    .offset(x: -f.minX, y: -f.minY)
            }
            .clipShape(shape)
            // ⛔ PAINT ONLY — owner, 2026-09-29, three reports: "the ✕, the dark/light button and
            // swiping wallpapers do not work". The gradient above is SCREEN-SIZED and offset to the
            // screen's origin; `clipShape` clips what is drawn, not what is hit, so this bubble's
            // background caught every touch over the whole preview. It sits in the VStack after the
            // header and over the pager, so the ✕, the button and the swipe were all dead, while
            // Apply (laid out after the bubbles) still worked, and only with a gradient chat colour.
            .allowsHitTesting(false)
        } else {
            shape.fill(myBubbleFill)
        }
    }

    /// ⛔ THE COLOUR THE CHATS WILL ACTUALLY GET — owner, 2026-09-29: "I selected Auto, but when I
    /// change wallpaper the colour is not live on this page, always blue". Same order as
    /// `ChatColorStore.globalColor` after Apply: a colour chosen in Settings, else the showing
    /// wallpaper's paired colour, else the app's blue.
    private var myBubbleFill: AnyShapeStyle {
        if let c = ChatColorStore.shared.globalChosenColor ?? wallpaper.pairedColor { return c.fill }
        return AnyShapeStyle(Theme.defaultBubble(dark))
    }

    private func apply() {
        var final = wallpaper
        // Photo: bake the current framing (pinch-zoom + pan) AND the optional blur into one real
        // library image, so every chat renders it for free and there's exactly ONE tile.
        if case .photo(let id) = wallpaper, let img = store.libraryImage(id), (transformed || blurred) {
            // Start from the visible crop (or the whole image if no zoom/pan), then blur if chosen.
            let cropped = transformed
                ? (Self.renderCrop(img, canvas: canvas, scale: displayScale, zoom: zoom, pan: pan) ?? img)
                : img
            let finalImg = blurred ? (Self.gaussianBlur(cropped, radius: 10) ?? cropped) : cropped
            if let bakedId = store.addToLibrary(finalImg) {
                if bakedId != id { store.discardUnkept(id) }   // no duplicate tile, never one in use
                final = .photo(bakedId)
            }
        }
        // owner 2026-11-06: from Settings it reaches EVERY chat on this phone, so a chat's old pick
        // (or a per-chat Reset's stored "none") is cleared. A group's admin-set wallpaper stays.
        store.applyToAllChats(final, clearingChatPicks: true)
        dismiss()
    }

    // Render exactly what the user sees full-screen: scaledToFill base, then their pinch-zoom and
    // pan, drawn into a screen-sized (and -aspect) image so it applies 1:1 with no re-cropping.
    static func renderCrop(_ img: UIImage, canvas: CGSize, scale: CGFloat, zoom: CGFloat, pan: CGSize) -> UIImage? {
        let iw = img.size.width, ih = img.size.height
        guard iw > 0, ih > 0, canvas.width > 0, canvas.height > 0 else { return nil }
        let fill = max(canvas.width / iw, canvas.height / ih)
        let s = fill * zoom
        let drawW = iw * s, drawH = ih * s
        let x = (canvas.width - drawW) / 2 + pan.width
        let y = (canvas.height - drawH) / 2 + pan.height
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = max(1, scale)
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: canvas, format: fmt).image { _ in
            img.draw(in: CGRect(x: x, y: y, width: drawW, height: drawH))
        }
    }

    static func gaussianBlur(_ image: UIImage, radius: CGFloat) -> UIImage? {
        guard let input = CIImage(image: image) else { return nil }
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = input.clampedToExtent()
        filter.radius = Float(radius)
        guard let out = filter.outputImage?.cropped(to: input.extent),
              let cg = CIContext().createCGImage(out, from: input.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Chat Color (page: preview + circle grid, applies to all chats)

struct ChatColorPage: View {
    @Environment(\.colorScheme) private var scheme
    private var colorStore: ChatColorStore { .shared }
    @State private var showCustom = false
    private var dark: Bool { scheme == .dark }
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 16), count: 5)

    /// The colour chosen here; nil = Auto (2026-09-27, see `ChatColorStore.autoColor`).
    private var selected: ChatColorSpec? { colorStore.globalChosenColor }

    var body: some View {
        let _ = colorStore.version
        let _ = WallpaperStore.shared.version   // Auto follows the Settings wallpaper
        ScrollView {
            VStack(spacing: 18) {
                // Live preview on the current all-chats wallpaper.
                VStack(spacing: 8) {
                    HStack { previewBubble("Here's a preview of the chat color.", mine: false); Spacer(minLength: 36) }
                    HStack { Spacer(minLength: 36); previewBubble("The color is visible to only you.", mine: true) }
                }
                .padding(16)
                .frame(maxWidth: .infinity)
                .background(previewBackground)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                LazyVGrid(columns: cols, spacing: 16) {
                    // "Auto" = no colour chosen: the Settings wallpaper's paired colour, else the app
                    // default blue. Filled with what it gives right now, as the reference's is.
                    circleButton(nil) {
                        Circle().fill(colorStore.globalAutoColor.map { AnyShapeStyle($0.fill) }
                                      ?? AnyShapeStyle(Theme.defaultBubble(dark)))
                            .overlay(Text("Auto").font(.system(size: 13, weight: .medium)).foregroundStyle(.white))
                    }
                    ForEach(ChatColors.presets) { p in
                        circleButton(p) { Circle().fill(p.fill) }
                    }
                    ForEach(colorStore.customColors) { p in
                        circleButton(p) { Circle().fill(p.fill) }
                            .contextMenu {
                                Button(role: .destructive) { colorStore.removeCustom(p) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                    Button { showCustom = true } label: {
                        Circle().fill(Color(.systemGray5))
                            .overlay(Image(systemName: "plus").font(.system(size: 20, weight: .medium)).foregroundStyle(.primary))
                    }
                    .buttonStyle(.plain)
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
            .padding(16)
        }
        .modifier(AppearanceResetMenu(page: .chatColor))   // the resets live in the "⋯" menu (2026-09-27)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Bubble Color")   // was "Chat Color" (owner 2026-11-07)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showCustom) {
            CustomColorView(cid: "__default__") { spec in
                colorStore.addCustom(spec)
                pick(spec)
            }
        }
    }

    @ViewBuilder private var previewBackground: some View {
        let w = ChatWallpaper(stored: UserDefaults.standard.string(forKey: WallpaperStore.defaultKey))
        switch w {
        case .none:
            Color(.secondarySystemGroupedBackground)
        case .gradient(let id):
            if let g = ChatWallpapers.gradient(id) {
                GradientWallpaperView(g: g, dark: dark)
            } else { Color(.secondarySystemGroupedBackground) }
        case .photo(let id):
            LibraryWallpaperThumb(id: id, placeholder: Color(.secondarySystemGroupedBackground))
        case .color(let hex):
            Color(hex: hex)
        case .animated(let id):
            if let a = AnimatedWallpapers.find(id) {
                AnimatedWallpaperView(wallpaper: a, dark: dark, preview: true)
            } else { Color(.secondarySystemGroupedBackground) }
        case .preset(let id):
            if let g = WallpaperPreset(id: id).theme {
                GradientWallpaperView(g: g, dark: dark)
            } else { Color(.secondarySystemGroupedBackground) }
        }
    }

    private func previewBubble(_ text: String, mine: Bool) -> some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundStyle(mine ? .white : .primary)
            .padding(.horizontal, 13).padding(.vertical, 8)
            // What a chat without its own colour draws: this page's pick, or Auto's.
            .background(mine ? (colorStore.globalColor.map { AnyShapeStyle($0.fill) } ?? AnyShapeStyle(Theme.defaultBubble(dark)))
                             : AnyShapeStyle(Color(.systemGray5)),
                        in: RoundedRectangle(cornerRadius: 17, style: .continuous))
    }

    /// ⛔ A colour puts my picture bubble style away (owner 2026-11-07: "picking a colour changes
    /// nothing, the bubbles keep the picture style"), as Default does in Bubble Styles. Only one
    /// applies at a time; picking a style later brings the style back.
    private func pick(_ spec: ChatColorSpec?) {
        colorStore.applyToAllChats(spec)
        BubbleStyles.current = nil
    }

    private func circleButton<C: View>(_ spec: ChatColorSpec?, @ViewBuilder content: () -> C) -> some View {
        let isSel = selected?.stored == spec?.stored
        return Button { pick(spec) } label: {
            content()
                .frame(width: 54, height: 54)
                .overlay(Circle().strokeBorder(isSel ? Color.primary : .clear, lineWidth: 3).padding(-5))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - App Icon (alternate icons made from the user's logo)

/// Icons that shipped once and no longer do. Someone who chose one is still on it — iOS remembers the
/// name, and with the file gone their Home Screen has an icon the system can no longer resolve. Nothing
/// in the picker would show as selected either, since the name matches none of its rows. So on launch
/// we put them back on the default, which is the one honest outcome available.
enum RetiredAppIcons {
    /// `icon-black` too since 2026-10-15: black became the primary icon, so it is no longer declared
    /// as an alternate (its files stay, the QR code's centre mark uses them) and anyone on it lands on
    /// the default, which is the same black.
    private static let names: Set<String> = ["icon-blue", "icon-ivory", "icon-chrome", "icon-black"]

    @MainActor static func resetIfInUse() {
        guard let current = UIApplication.shared.alternateIconName, names.contains(current) else { return }
        UIApplication.shared.setAlternateIconName(nil)
    }
}

/// FARIIN PLUS ICONS (feature `appIcons`, 2026-11-19). Five icons that only Plus may use. The gate is
/// PlusStore's answer from the server, never anything kept on this phone.
enum PlusAppIcons {
    /// Every Plus icon in the build, with the names people see. `enforce` reads all of them, so
    /// someone still on a hidden one goes back to the default when Plus ends.
    static let all: [(name: String, label: String)] = [
        ("icon-plus-black", "Plus Black"), ("icon-plus-blue", "Plus Blue"),
        ("icon-blush", "Blush"), ("icon-lavender", "Lavender"), ("icon-peach", "Peach"),
        // The owner's 2026-11-20 set (chosen from the design rounds).
        ("icon-plus-ocean", "Ocean"), ("icon-plus-graphite-line", "Graphite Line"), ("icon-plus-grape", "Grape"),
        ("icon-plus-aurora", "Aurora"), ("icon-plus-night-sky", "Night Sky"),
        ("icon-plus-obsidian", "Obsidian Blue"), ("icon-plus-prism", "Prism Blue"),
        // Owner 2026-11-28: the pixel-art bubble, the one Plus icon of his character set.
        ("icon-plus-pixel", "Pixel"),
    ]
    /// ⛔ THE PICKER OFFERS ONLY THESE (owner 2026-11-20): Blush, Lavender and Peach are hidden, not
    /// deleted. Their files and Info.plist entries stay in the build, so anyone already on one keeps it.
    /// 2026-11-20: the owner's new set replaces Plus Black and Plus Blue in the picker (those stay in
    /// the build for anyone already using them).
    /// 2026-11-28: the owner took Ocean, Grape and Obsidian Blue out of the picker (same rule: hidden,
    /// still in the build, still reset by `enforce` when Plus ends).
    private static let hidden: Set<String> = ["icon-plus-black", "icon-plus-blue",
                                              "icon-plus-ocean", "icon-plus-grape", "icon-plus-obsidian"]
    static let offered: [(name: String, label: String)] = all.filter { $0.name.hasPrefix("icon-plus-") && !hidden.contains($0.name) }
    static let names: Set<String> = Set(all.map { $0.name })

    /// Plus ended (or the feature was switched off): someone still on a Plus icon goes back to the
    /// default. Called by PlusStore only after a real server answer, never on offline guesses, so a
    /// phone without signal keeps its icon. Once reset there is nothing left to do on later answers.
    /// iOS refuses an icon change while the app is not active; the next answer tries again.
    @MainActor static func enforce() {
        guard UIApplication.shared.applicationState == .active,
              let current = UIApplication.shared.alternateIconName, names.contains(current),
              PlusStore.shared.state("appIcons") != .on else { return }
        UIApplication.shared.setAlternateIconName(nil)
    }
}

struct AppIconPage: View {
    @State private var current = UIApplication.shared.alternateIconName
    @State private var iconError: String?
    @State private var showingPlus = false
    private var store = PlusStore.shared

    /// The Plus section exists only while Plus is visible and the server has not switched the
    /// feature off. "locked" shows it, but a tap opens the Plus page instead of changing the icon.
    private var plusShown: Bool { store.visible && store.state("appIcons") != .off }
    private var plusUnlocked: Bool { store.state("appIcons") == .on }
    /// The icon names that are Plus's; each tile carries the Plus star.
    private static let plusNames: Set<String> = PlusAppIcons.names

    /// One mark, several grounds. `nil` is the primary (black, since 2026-10-15) bubble from the asset catalog; the rest are
    /// the same bubble composited onto a flat colour. The old tri-arrow icons (Blue/Ivory/Chrome) were
    /// the PREVIOUS logo and were removed at the user's request — an app whose icon picker offers two
    /// different logos does not look like it knows what it is.
    private var icons: [(name: String?, label: String)] { Self.freeIcons }
    /// The free icons, in the picker's order (the Fariin Plus preview of the picker reads it too).
    static let freeIcons: [(name: String?, label: String)] = [
        // Black is the default (owner 2026-10-15); blue is an option like the rest.
        // 2026-11-20 owner's set: Black (primary) and his five free picks. Blue, Graphite, Indigo,
        // Emerald, Crimson and Sand are hidden from the picker, not deleted: their files and Info.plist
        // entries stay, so anyone already on one keeps it (shown with nothing ringed).
        // 2026-11-28 owner: Midnight, Snow, Mint, Tangerine and Glow leave the picker (hidden, not
        // deleted, same rule as above); his new character set joins, all free.
        (nil, "Black"), ("icon-classic", "Classic"),
        // Owner 2026-11-26: the Fariin bubble on yellow autumn leaves, free for everyone.
        ("icon-autumn", "Autumn"),
        ("icon-deepblue", "Deep Blue"),
        ("icon-peek", "Peek"), ("icon-bigeyes", "Big Eyes"), ("icon-ghost", "Ghost"),
        ("icon-beanie", "Beanie"), ("icon-bunny", "Bunny"), ("icon-sleepy", "Sleepy"),
        ("icon-peekover", "Peek Over"),
    ]
    // 4 across, so the set wraps onto a second row rather than being squeezed.
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 18), count: 4)

    private var tiles: [(name: String?, label: String, starred: Bool)] {
        var out = icons.map { (name: $0.name, label: $0.label, starred: false) }
        if plusShown {
            out += PlusAppIcons.offered.map { (name: Optional($0.name), label: $0.label, starred: true) }
        }
        return out
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // ONE CARD (owner 2026-11-20): the free icons first, then the Plus ones in the same
                // grid, each Plus tile with the star. Locked: a Plus tile opens the appIcons gate.
                grid(tiles) { name in
                    if let name, Self.plusNames.contains(name), !plusUnlocked {
                        PlusStore.presentLocked(feature: "appIcons")
                        return
                    }
                    choose(name)
                }

                Text("The icon changes on your Home Screen, in notifications and in the App Library.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                if plusShown {
                    Text("Icons with a star come with Fariin Plus.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("App Icon")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingPlus) {
            NavigationStack { PlusView(asSheet: true) }
        }
        .alert("Couldn't change the icon",
               isPresented: Binding(get: { iconError != nil }, set: { if !$0 { iconError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(iconError ?? "")
        }
    }

    /// One card of icon tiles, 4 across; the current icon is ringed. `starred` tiles carry the Plus star.
    private func grid(_ items: [(name: String?, label: String, starred: Bool)],
                      tap: @escaping (String?) -> Void) -> some View {
        LazyVGrid(columns: cols, spacing: 18) {
            ForEach(items, id: \.label) { icon in
                Button { tap(icon.name) } label: {
                    AppIconTile(name: icon.name, label: icon.label, starred: icon.starred,
                                selected: current == icon.name)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(icon.starred ? "\(icon.label), Fariin Plus" : icon.label)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func choose(_ name: String?) {
        guard name != current else { return }
        // THE FAILURE IS SAID OUT LOUD NOW. This used to keep the error and drop it on the floor, so a
        // refused icon looked exactly like a tap that did nothing: the tile never became selected, the
        // Home Screen never changed, and there was nothing to go on (user: "icons look good but they
        // are not working"). The cause that time was an alpha channel in the generated PNGs, which iOS
        // will not accept in an app icon — but the point is that it took a guess to find, and it should
        // not have.
        UIApplication.shared.setAlternateIconName(name) { err in
            DispatchQueue.main.async {
                if let err {
                    iconError = err.localizedDescription
                } else {
                    current = name
                }
            }
        }
    }
}

/// One tile of the App Icon picker: the icon, ringed when it is the current one, the Plus star on a
/// Plus icon's corner, and its name. Shared with the Fariin Plus preview of the picker.
struct AppIconTile: View {
    /// The alternate icon's name; nil is the primary icon.
    let name: String?
    let label: String
    var starred = false
    var selected = false

    var body: some View {
        VStack(spacing: 6) {
            iconImage
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(selected ? Color.fariinAction : Color.primary.opacity(0.1),
                                      lineWidth: selected ? 2.5 : 1)
                )
                .overlay(alignment: .topTrailing) {
                    if starred {
                        PlusBadgeImage(size: 14)
                            .padding(4)
                            .background(Circle().fill(Color(.secondarySystemGroupedBackground)))
                            .offset(x: 7, y: -7)
                    }
                }
                // Locked: no lock badge (owner 2026-11-20); the corner star above
                // already marks a Plus icon, and a tap opens the locked-feature sheet.
            Text(label).font(.caption)
                .foregroundStyle(selected ? Color.fariinAction : .secondary)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private var iconImage: some View {
        if let name, let ui = UIImage(named: name) {
            Image(uiImage: ui).resizable().scaledToFill()
        } else if let ui = UIImage(named: "icon-1024") ?? Bundle.main.icon {
            Image(uiImage: ui).resizable().scaledToFill()
        } else {
            RoundedRectangle(cornerRadius: 15).fill(Color.black)
        }
    }
}

private extension Bundle {
    // The primary icon straight from the bundle (for the picker's "Midnight" tile).
    var icon: UIImage? {
        guard let icons = infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let last = files.last else { return nil }
        return UIImage(named: last)
    }
}

// MARK: - Quick Reaction

// Which emoji a double-tap on a message sends. It was hard-coded to ❤️ in two separate places (the
// SwiftUI bubble's double-tap and the UIKit-routed row's), so a double tap always meant "love" and there
// was no way to change it. One stored value now feeds both.
enum QuickReaction {
    static let key = "chat.quickReaction"
    static let fallback = "❤️"
    /// The emoji a double-tap sends. Read from UserDefaults so the UIKit row path can reach it too.
    static var current: String {
        let v = UserDefaults.standard.string(forKey: key) ?? fallback
        return v.isEmpty ? fallback : v
    }
    /// Offered in the picker. The common reaction set, so a choice is one tap rather than a keyboard.
    static let choices = ["❤️", "👍", "👎", "😂", "😮", "😢", "🙏", "🔥", "🎉", "💯"]
    /// ⛔ The long-press reaction bar's six, in this order, ALWAYS — owner, 2026-09-28, with a picture
    /// of this exact row: "never change the default emojis". Using an emoji never moves or replaces one.
    static let bar = ["👍", "❤️", "😂", "😮", "😢", "🙏"]
}

struct QuickReactionPage: View {
    @AppStorage(QuickReaction.key) private var emoji = QuickReaction.fallback

    private let columns = [GridItem(.adaptive(minimum: 56), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Show what the setting actually does, rather than describing it. Tapping the sample
                // reacts to it with the current choice, so the behaviour is visible before you commit.
                VStack(alignment: .leading, spacing: 8) {
                    Text("DOUBLE TAP ON A MESSAGE TO REACT")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.leading, 4)
                    HStack {
                        Text("I hope you're enjoying your day as much as I am.")
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(Color(.secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(alignment: .bottomTrailing) {
                                Text(emoji).font(.system(size: 20))
                                    .padding(5)
                                    .background(Color(.systemBackground), in: Circle())
                                    .offset(x: 6, y: 10)
                            }
                        Spacer(minLength: 0)
                    }
                }

                Text("CHOOSE YOUR QUICK REACTION")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.leading, 4)

                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(QuickReaction.choices, id: \.self) { e in
                        Button {
                            emoji = e
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Text(e).font(.system(size: 30))
                                .frame(width: 56, height: 56)
                                .background {
                                    if emoji == e {
                                        Circle().fill(Color.fariinAction.opacity(0.18))
                                            .overlay(Circle().stroke(Color.fariinAction, lineWidth: 2))
                                    } else {
                                        Circle().fill(Color(.secondarySystemGroupedBackground))
                                    }
                                }
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text("Double tap any message to send this reaction.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Quick Reaction")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A library wallpaper in a small tile: its thumbnail, decoded off the main thread at tile size
/// (perf audit 2026-11-11 S6), never the full 1600 px picture decoded on main and drawn into a square.
struct LibraryWallpaperThumb: View {
    let id: String
    var placeholder: Color = Color.secondary.opacity(0.15)
    @State private var img: UIImage?

    var body: some View {
        Group {
            if let ui = img ?? WallpaperStore.shared.libraryThumb(id) {
                // Color.clear takes the tile frame; the image fills it and is clipped, so any
                // aspect ratio crops uniformly (no bleed).
                Color.clear.overlay { Image(uiImage: ui).resizable().scaledToFill() }.clipped()
            } else {
                placeholder
            }
        }
        .task(id: id) {
            img = WallpaperStore.shared.libraryThumb(id)
            if img == nil { img = await WallpaperStore.shared.loadLibraryThumb(id) }
        }
    }
}
