import SwiftUI
import MapKit
import CoreLocation

// Requests When-In-Use permission and delivers one-shot GPS fixes. Clean CLLocationManager wrapper:
// request() is safe to call any time — it asks for permission first if needed, then fetches.
final class LocationFetcher: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var location: CLLocationCoordinate2D?
    @Published var denied = false
    /// 2026-09-24 fix-all #210: the phone only allows Approximate Location for this app, and the
    /// one-time request for a precise fix was declined (or not answered). A fix under reduced
    /// accuracy can be kilometres off, so the picker says so and does not name it as a place.
    @Published var approximate = false
    /// Goes up by one on every fix that lands, even one at the same spot as the last (2026-12-02: the
    /// story weather pill watched `location`'s latitude, and a fix equal to the one before changed
    /// nothing it could see, so it waited for its timer).
    @Published private(set) var fixCount = 0
    /// Goes up by one each time a one-shot fix fails. Watchers that need a fix (the weather pill) stop
    /// waiting at once instead of on a timer. The map picker does not watch it.
    @Published private(set) var failCount = 0
    /// 2026-09-24 fix-all #210: set by the chat's location picker only. Sharing where you are needs
    /// metres; the story sticker's "places near you" does not, so it never asks.
    var wantsFullAccuracy = false
    /// ⛔ WHETHER A PERMISSION ANSWER STARTS A FIX BY ITSELF. True everywhere it always was (the map
    /// picker, the Location sticker). The story tray's weather pill makes one with `false`, so that
    /// opening the tray starts no GPS: only `request(...)` turns it on.
    var autoLocate = true
    private var askedFullAccuracy = false
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// ⛔ THE FIX THE PHONE ALREADY HAS. `requestLocation()` goes and gets a NEW fix, and a new fix is
    /// seconds — GPS has to acquire, and indoors or on a weak signal it is many seconds. iOS is
    /// already holding the last one every other app asked for, and for "what is near me" a fix from a
    /// minute ago is the same answer.
    ///
    /// Nil when nothing is cached or the permission was never granted. Reading it starts nothing and
    /// costs nothing.
    var cached: CLLocationCoordinate2D? {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: return manager.location?.coordinate
        default: return nil
        }
    }

    /// Permission already granted. Lets the story tray fetch the weather in the background on open
    /// without ever raising the permission prompt itself (only a tap may do that).
    var authorized: Bool {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: return true
        default: return false
        }
    }

    /// The permission prompt has not been answered yet (it may be on screen right now).
    var undecided: Bool { manager.authorizationStatus == .notDetermined }

    /// `accuracy` exists for the same reason `cached` does: a map you drop a pin on wants metres, and
    /// a list of places near you does not. A coarser target is answered from wifi and cell towers
    /// instead of waiting on a GPS lock, which is most of the wait. The default is what the map
    /// picker has always used, so that screen is unchanged.
    convenience init(autoLocate: Bool) {
        self.init()
        self.autoLocate = autoLocate
    }

    func request(accuracy: CLLocationAccuracy = kCLLocationAccuracyHundredMeters) {
        autoLocate = true
        manager.desiredAccuracy = accuracy
        switch manager.authorizationStatus {
        case .notDetermined:        manager.requestWhenInUseAuthorization()   // → callback below fetches
        case .denied, .restricted:  denied = true
        default:                    askFullAccuracyThenLocate()   // 2026-09-24 fix-all #210
        }
    }

    /// 2026-09-24 fix-all #210: with Approximate Location on, ask ONCE per picker for a precise fix
    /// (purpose key `ShareLocation` in Info.plist's NSLocationTemporaryUsageDescriptionDictionary),
    /// then fetch. A decline is final for this sheet: the fix is used, marked approximate.
    private func askFullAccuracyThenLocate() {
        guard wantsFullAccuracy, manager.accuracyAuthorization == .reducedAccuracy else {
            approximate = wantsFullAccuracy && manager.accuracyAuthorization == .reducedAccuracy
            manager.requestLocation()
            return
        }
        guard !askedFullAccuracy else {
            approximate = true
            manager.requestLocation()
            return
        }
        askedFullAccuracy = true
        manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "ShareLocation") { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.approximate = self.manager.accuracyAuthorization == .reducedAccuracy
                self.manager.requestLocation()
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        switch m.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            if autoLocate { askFullAccuracyThenLocate() }   // 2026-09-24 fix-all #210
        case .denied, .restricted:                    denied = true
        default: break
        }
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        location = locs.last?.coordinate
        if location != nil { fixCount += 1 }
    }
    /// A one-shot request ends here when it fails; nothing else changes (the picker keeps what it had).
    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) { failCount += 1 }
}

/// The window's top inset — the status bar and, on a phone that has one, the island. Read from the
/// window rather than a `GeometryReader`, because this header sits over a view that deliberately
/// ignores the safe area and would therefore be handed the full screen by any reader inside it.
private func _locationTopInset() -> CGFloat {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let w = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
    return w?.safeAreaInsets.top ?? 44
}

// "Select Location" (user design): full-screen map with a fixed CENTER PIN (pan the map to choose),
// a locate-me button, a bottom search field (MKLocalSearch), and a Send Location button that outputs
// the chosen coordinates (falls back to the live GPS fix when the map hasn't been moved).
struct LocationPickerSheet: View {
    var onSend: (_ lat: Double, _ lon: Double, _ label: String?) -> Void
    /// "Share Live Location" (2026-11-13): the row above Send Location; nil hides it.
    var onShareLive: (() -> Void)? = nil
    /// ⛔ INSIDE THE ATTACH SHEET — owner 2026-10-15, with a picture: "tapping Location closes the
    /// attach sheet and then the location page appears; open it directly in the sheet, back goes to
    /// the photos". Embedded, this page is a layer of the attach sheet (ThreadView `attachLocation`):
    /// back chevron, "Location", search; "Places In This Area"; a blue pin; map controls on the right;
    /// one big Send Location naming the spot. The logic below (naming, search, approximate fix, send)
    /// is the same for both.
    var embedded: Bool = false
    var onBack: (() -> Void)? = nil
    /// The search field wants the keyboard, and the sheet must be full height for it (embedded).
    var onWantsFullHeight: (() -> Void)? = nil
    @State private var searching = false
    @Environment(\.dismiss) private var dismiss
    @StateObject private var fetcher = LocationFetcher()
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var center: CLLocationCoordinate2D?
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    /// 2026-09-24 fix-all #211: what the last search came back with when it was not a list:
    /// "No results", or the offline line. Nil while there is a list or nothing was searched.
    @State private var searchNote: String?
    /// 2026-09-24 fix-all #211: bumped by every search; an answer for an older one is dropped, so
    /// a slow first search can no longer land on top of the second one's results.
    @State private var searchSeq = 0
    @State private var selectedName: String?
    @State private var userMovedMap = false   // the user actually panned the map to a spot
    /// ⛔ MAP · SATELLITE · HYBRID — owner, 2026-08-24, as a thing he expected and did not find.
    /// Three cases rather than a free-form style so the control and the map cannot disagree.
    @State private var styleKind: MapStyleKind = .standard
    /// What the pin is standing on, resolved from the coordinate — see `resolveName`. This is what
    /// makes the sent bubble say a PLACE instead of "Location": without it the label was nil for
    /// every share except one picked out of search, which is his "the name is not appearing".
    @State private var resolvedName: String?
    @State private var resolvedAddress: String?
    @State private var geocodeTask: Task<Void, Never>?
    /// The spot whose name is being looked up right now (nil once it answered or gave up).
    @State private var resolvingAt: CLLocationCoordinate2D?

    enum MapStyleKind: String, CaseIterable, Identifiable {
        case standard = "Map", satellite = "Satellite", hybrid = "Hybrid"
        var id: String { rawValue }
        var style: MapStyle {
            switch self {
            case .standard:  return .standard(elevation: .realistic)
            case .satellite: return .imagery(elevation: .realistic)
            case .hybrid:    return .hybrid(elevation: .realistic)
            }
        }
    }

    /// The name that travels with the share: what he picked out of search if he did, otherwise
    /// whatever the pin resolved to. Nil only while a fresh spot is still being looked up.
    private var sendName: String? {
        // 2026-09-24 fix-all #210: an approximate GPS fix is not named after whatever it landed on,
        // which can be a street kilometres away; the bubble says it is approximate instead.
        if sendsApproximateFix { return "Approximate location" }
        return selectedName ?? resolvedName
    }

    /// Under "Send Location": the place, or "Finding place…" while it is looked up, or the
    /// coordinates when no name could be found. Never the bare word "Location".
    private var sendButtonSubtitle: String {
        if let n = sendName, !n.isEmpty { return n }
        if resolvingAt != nil { return "Finding place…" }
        if let c = sendCoordinate { return String(format: "%.5f, %.5f", c.latitude, c.longitude) }
        return "Finding place…"
    }

    /// 2026-09-24 fix-all #210: Send would ship the phone's own fix, and that fix is approximate.
    /// A spot the person panned to or picked from search is their choice and stays exact.
    private var sendsApproximateFix: Bool {
        fetcher.approximate && !userMovedMap && selectedName == nil
    }

    /// One reverse-geocode for wherever the pin is now, debounced, because the camera reports
    /// continuously while a finger is moving and CLGeocoder rate-limits hard — a request per frame
    /// gets the whole app throttled, and the only answer that matters is the one after it settles.
    private func resolveName(for c: CLLocationCoordinate2D) {
        geocodeTask?.cancel()
        // The old name belongs to the OLD spot. It used to stay up until the new lookup answered, and
        // with no network the lookup never answers, so Send shipped the new pin under the previous
        // place's name. Drop it now; the new one appears when (and only if) it resolves.
        resolvedName = nil
        resolvedAddress = nil
        resolvingAt = c
        // ⛔ SOMETIMES "Location", SOMETIMES THE AREA — owner 2026-10-15. The lookup is throttled by
        // the system when the map settles often, and one refused or empty answer left the button
        // on the bare word "Location". Now: up to three tries with a growing wait, a wider fallback
        // (area, district, city) when the spot has no building name, and if every try fails the
        // button shows the coordinates, never the bare word.
        geocodeTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            for attempt in 0..<3 {
                guard !Task.isCancelled else { return }
                if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_200_000_000) }
                guard !Task.isCancelled else { return }
                let placemarks = try? await CLGeocoder()
                    .reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude))
                guard !Task.isCancelled else { return }
                if let p = placemarks?.first,
                   let name = p.name ?? p.thoroughfare ?? p.subLocality ?? p.locality
                       ?? p.subAdministrativeArea ?? p.administrativeArea ?? p.country {
                    await MainActor.run {
                        // `name` is the building or landmark; the street and then the area are the
                        // fallbacks so a spot with no building still says where it is.
                        resolvedName = name
                        resolvedAddress = [p.thoroughfare, p.locality, p.country]
                            .compactMap { $0 }.joined(separator: ", ")
                        resolvingAt = nil
                    }
                    return
                }
            }
            await MainActor.run { resolvingAt = nil }
        }
    }
    @FocusState private var searchFocused: Bool

    // Only a location the user actually CHOSE counts: a spot they panned to, a search result they
    // picked, or a real GPS fix. Without this, `center` was set on the first automatic camera settle
    // (even the default region when permission is denied), so Send shipped a bogus default location.
    private var sendCoordinate: CLLocationCoordinate2D? {
        if userMovedMap || selectedName != nil { return center }
        return fetcher.location
    }

    var body: some View {
        Group {
            if embedded { embeddedBody } else { sheetBody }
        }
        .alert("Location access is off", isPresented: $fetcher.denied) {
            Button("Open Settings") {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Allow location access in Settings to share where you are.") }
        .onAppear {
            fetcher.wantsFullAccuracy = true   // 2026-09-24 fix-all #210: sharing a spot needs metres
            fetcher.request()
        }
    }

    private var sheetBody: some View {
        ZStack(alignment: .top) {
            Map(position: $camera) {
                UserAnnotation()
            }
            .mapStyle(styleKind.style)
            .ignoresSafeArea()
            .onMapCameraChange(frequency: .continuous) { ctx in
                center = ctx.camera.centerCoordinate
                if searchFocused == false && !results.isEmpty { results = [] }
            }
            // The name is looked up when the map STOPS, not while it moves. `onEnded` is the settle,
            // which is the only camera value worth spending a geocode on.
            .onMapCameraChange(frequency: .onEnd) { ctx in
                let c = ctx.camera.centerCoordinate
                center = c
                // A spot chosen by hand is no longer the search result that was picked before it.
                if userMovedMap { selectedName = nil }
                resolveName(for: c)
            }
            // A finger drag on the map = the user deliberately choosing a spot (enables Send even with
            // no GPS / permission denied — they're pointing at a real place).
            .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in userMovedMap = true })
            // Fixed center pin — pan the map to choose the spot.
            .overlay {
                Image(systemName: "mappin")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.red)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .offset(y: -17)   // tip of the pin sits ON the center point
                    .allowsHitTesting(false)
            }

            // Header: X on the LEADING edge, title centred.
            //
            // ⛔ THE ✕ MOVED OFF THE RIGHT BECAUSE MAPKIT OWNS THAT CORNER — owner, 2026-08-24, with
            // the ✕ and the compass circled together. `Map` draws its compass at the top-TRAILING
            // corner, and our close button was put in the same place, so the two sat on top of each
            // other. Nothing was going to separate them there: the compass appears and disappears on
            // its own as the map rotates, so on a north-up map the collision is invisible and the
            // moment the map turns it is not.
            //
            // Leading is also where this app already puts a sheet's close: the GIF picker and the
            // photo sheet both do, and both get it from a real toolbar's `.topBarLeading`. Same
            // position, reached the same way a bar item would be.
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .liquidGlass(Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                Spacer()
                Text("Select Location").font(.headline)
                Spacer()
                // Balances the title against the button so it is centred on the SCREEN, not on the
                // space left over beside the ✕.
                Spacer().frame(width: 44)
            }
            .padding(.horizontal, 12)
            // ⛔ INSIDE THE SAFE AREA — owner, 2026-08-24: the ✕ sat under the status bar and the
            // island. The map below is deliberately full-bleed (`ignoresSafeArea`), and this header
            // is layered over it in the same ZStack, so it inherited the map's edge-to-edge frame
            // instead of the screen's usable one. Pushing the header down by the top inset leaves
            // the map full-bleed and puts only the controls where they can be reached.
            .padding(.top, _locationTopInset())

            // Map · Satellite · Hybrid, under the header and over the map. A plain segmented picker
            // rather than a custom control: it is the shape iOS uses for exactly this choice, and it
            // stays legible over both a street map and satellite imagery because the system draws it
            // on its own background.
            VStack(spacing: 8) {
                // ⛔ IT NEEDS A SURFACE OF ITS OWN — owner, 2026-08-24: "to bar aits hard to see".
                // A segmented picker draws its own background, but that background is translucent and
                // it was sitting straight on a street map, so the roads and labels read through both
                // the track and the selected segment. Backing it with an opaque material and lifting
                // it off the map with a shadow is what separates a control from the picture under it.
                Picker("", selection: $styleKind) {
                    ForEach(MapStyleKind.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 280)
                .padding(3)
                .background(.thickMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)

                // What the pin is standing on. It appears as soon as the lookup answers, so the spot
                // is named BEFORE it is sent rather than only afterwards in the bubble.
                if let name = sendName, !name.isEmpty {
                    VStack(spacing: 1) {
                        Text(name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        if let addr = resolvedAddress, !addr.isEmpty, addr != name {
                            Text(addr).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    // Thick, not regular, and for the same reason as the picker above it: a regular
                    // material over pale map tiles let the street names underneath compete with the
                    // place name, which is the one piece of text on this screen that has to be read
                    // before Send is pressed.
                    .background(.thickMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                    .transition(.opacity)
                }
            }
            // Header height + the gap under it. 44 is the close button, which came down from 48 with
            // the bar-item sizing above, so this follows it rather than leaving 4pt of drift.
            .padding(.top, _locationTopInset() + 52)
            .animation(.easeOut(duration: 0.2), value: sendName)
        }
        // Locate-me + send + search pinned at the bottom.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                HStack {
                    Spacer()
                    Button {
                        fetcher.request()
                        withAnimation { camera = .userLocation(fallback: .automatic) }
                    } label: {
                        Image(systemName: "location.fill").font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 48, height: 48)
                            .liquidGlass(Circle(), interactive: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
                // Search results (top 4) above the field.
                if !results.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(results.prefix(4).enumerated()), id: \.offset) { _, item in
                            Button { pick(item) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "mappin.circle.fill").foregroundStyle(.red)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.name ?? "Location").font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(.primary).lineLimit(1)
                                        if let addr = item.placemark.title {
                                            Text(addr).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 14).padding(.vertical, 9)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if let searchNote {
                    // 2026-09-24 fix-all #211: the empty and offline answers, in the results' place.
                    Text(searchNote)
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                // 2026-09-24 fix-all #210: the phone's own fix is approximate; say so before Send.
                if sendsApproximateFix && results.isEmpty {
                    Label("Approximate location", systemImage: "location.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                }
                if let onShareLive {
                    Button { dismiss(); onShareLive() } label: {
                        VStack(spacing: 1) {
                            Label("Share location live", systemImage: "location.circle.fill")
                                .font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                            Text("Updates as you move, for as long as you choose")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                            .frame(maxWidth: .infinity).frame(height: 54)
                            .liquidGlass(Capsule(), interactive: true)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                // Send Location — outputs the chosen (or current GPS) coordinates.
                Button {
                    guard let c = sendCoordinate else { fetcher.request(); return }
                    // The resolved name travels with it, so the bubble can say the place rather
                    // than "Location" — see `sendName`.
                    onSend(c.latitude, c.longitude, sendName)
                    dismiss()
                } label: {
                    Label("Send Location", systemImage: "location.fill")
                        .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .liquidGlass(Capsule(), interactive: true, tint: Theme.defaultBubble(false))
                        // ⛔ THE WHOLE CAPSULE IS THE BUTTON — owner, 2026-09-29: "only works when I
                        // tap the text". A plain-style button over a glass fill hit-tests only the
                        // label's drawn pixels; the shape makes the full 50pt capsule answer.
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(sendCoordinate == nil)
                .opacity(sendCoordinate == nil ? 0.5 : 1)
                // Search by name or address (design's bottom bar).
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search by name or address", text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .onSubmit { runSearch() }
                        // 2026-09-24 fix-all #211: an edited query retires the answer in flight
                        // and the note about the old one.
                        .onChange(of: query) { _, _ in searchSeq += 1; searchNote = nil }
                }
                .padding(.horizontal, 14).frame(height: 48)
                .liquidGlass(Capsule(), interactive: true)
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
        }
    }

    // MARK: - Inside the attach sheet

    private var embeddedBody: some View {
        ZStack(alignment: .top) {
            Map(position: $camera) {
                UserAnnotation()
            }
            .mapStyle(styleKind.style)
            .mapControls { }   // the page draws its own controls
            .ignoresSafeArea()
            .onMapCameraChange(frequency: .continuous) { ctx in
                center = ctx.camera.centerCoordinate
                if searchFocused == false && !results.isEmpty && !searching { results = [] }
            }
            .onMapCameraChange(frequency: .onEnd) { ctx in
                let c = ctx.camera.centerCoordinate
                center = c
                if userMovedMap { selectedName = nil }
                resolveName(for: c)
            }
            .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in userMovedMap = true })
            .overlay { blueCenterPin.allowsHitTesting(false) }

            // ⛔ THE HEADER IS THE SHEET'S HANDLE, NOT MAP — owner 2026-10-15: "with my finger on the
            // top header I swipe down and the sheet doesn't close". The map ran under the title row,
            // so a downward drag there panned the map. A plain strip behind the header takes those
            // touches and leaves the drag to the sheet; the buttons on top still answer.
            Color.white.opacity(0.001)
                .frame(maxWidth: .infinity)
                .frame(height: 76)
                .contentShape(Rectangle())

            VStack(spacing: 12) {
                HStack {
                    // An X that closes the page (owner 2026-10-15), not a back chevron.
                    glassCircle("xmark", label: "Close") { onBack?() }
                    Spacer()
                    Text("Location").font(.headline)
                    Spacer()
                    glassCircle(searching ? "xmark" : "magnifyingglass", label: searching ? "Close search" : "Search") {
                        withAnimation(.easeInOut(duration: 0.2)) { searching.toggle() }
                        if searching {
                            onWantsFullHeight?()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { searchFocused = true }
                        } else {
                            searchFocused = false; query = ""; results = []; searchNote = nil
                        }
                    }
                }
                if searching {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search by name or address", text: $query)
                            .focused($searchFocused)
                            .submitLabel(.search)
                            .onSubmit { runSearch() }
                            .onChange(of: query) { _, _ in searchSeq += 1; searchNote = nil }
                    }
                    .padding(.horizontal, 14).frame(height: 44)
                    .liquidGlass(Capsule(), interactive: true)
                    .transition(.opacity)
                } else {
                    Button { searchNearby() } label: {
                        Text("Places In This Area")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 20).frame(height: 42)
                            .liquidGlass(Capsule(), interactive: true)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                }
                resultsList
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)   // under the sheet's grabber
        }
        // Map style and my location, a glass column on the right above Send.
        .overlay(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                Menu {
                    Picker("Map", selection: $styleKind) {
                        ForEach(MapStyleKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Image(systemName: "map").font(.system(size: 19, weight: .regular))
                        .foregroundStyle(.primary).frame(width: 46, height: 46).contentShape(Rectangle())
                }
                Button {
                    fetcher.request()
                    userMovedMap = false; selectedName = nil
                    withAnimation { camera = .userLocation(fallback: .automatic) }
                } label: {
                    Image(systemName: "location").font(.system(size: 19, weight: .regular))
                        .foregroundStyle(.primary).frame(width: 46, height: 46).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .liquidGlass(Capsule(), interactive: true)
            .padding(.trailing, 12)
            .padding(.bottom, 92)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if sendsApproximateFix && results.isEmpty {
                    Label("Approximate location", systemImage: "location.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                }
                if let onShareLive {
                    Button { onShareLive() } label: {
                        VStack(spacing: 1) {
                            Label("Share location live", systemImage: "location.circle.fill")
                                .font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                            Text("Updates as you move, for as long as you choose")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                            .frame(maxWidth: .infinity).frame(height: 54)
                            .liquidGlass(Capsule(), interactive: true)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    guard let c = sendCoordinate else { fetcher.request(); return }
                    onSend(c.latitude, c.longitude, sendName)
                } label: {
                    VStack(spacing: 1) {
                        Text("Send Location").font(.system(size: 17, weight: .semibold))
                        Text(sendButtonSubtitle).font(.system(size: 13)).opacity(0.85).lineLimit(1)
                    }
                    .foregroundStyle(Color.onFariinAction)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity).frame(height: 58)
                    .background(Color.fariinAction, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(sendCoordinate == nil)
                .opacity(sendCoordinate == nil ? 0.5 : 1)
            }
            .padding(.horizontal, 24).padding(.bottom, 8)
        }
    }

    /// The pin from his picture: a blue disc holding a white map pin, its point marked by a small
    /// blue dot that sits exactly on the map's centre.
    private var blueCenterPin: some View {
        VStack(spacing: 2) {
            Image(systemName: "mappin")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 58, height: 58)
                .background(Color.blue, in: Circle())
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            Circle().fill(Color.blue).frame(width: 7, height: 7)
        }
        // The dot's centre (58 + 2 + 3.5 from the top of 67) onto the map's centre.
        .offset(y: -(67 / 2 - 3.5))
    }

    private func glassCircle(_ symbol: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Search results or the nearby places, under the header.
    @ViewBuilder private var resultsList: some View {
        if !results.isEmpty {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(results.prefix(12).enumerated()), id: \.offset) { _, item in
                        Button { pick(item); searching = false } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "mappin.circle.fill").foregroundStyle(.blue).font(.system(size: 22))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name ?? "Location").font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(.primary).lineLimit(1)
                                    if let addr = item.placemark.title {
                                        Text(addr).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 260)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else if let searchNote {
            Text(searchNote)
                .font(.system(size: 15)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    /// "Places In This Area": points of interest around the pin (or the phone, before a pin).
    private func searchNearby() {
        searchSeq += 1
        let seq = searchSeq
        searchNote = nil
        guard NetworkState.shared.isOnline else {
            results = []
            searchNote = "No internet connection. Check your connection and try again."
            return
        }
        guard let c = center ?? fetcher.location else { fetcher.request(); return }
        let req = MKLocalPointsOfInterestRequest(center: c, radius: 800)
        MKLocalSearch(request: req).start { resp, _ in
            guard seq == searchSeq else { return }
            let items = resp?.mapItems ?? []
            results = items
            if items.isEmpty { searchNote = "No places found here" }
        }
    }

    private func pick(_ item: MKMapItem) {
        selectedName = item.name
        // A drag made BEFORE picking left this true, so the camera settling on the result cleared
        // the name that was just picked (see `.onEnd`). Picking is a new choice; a later drag sets it again.
        userMovedMap = false
        results = []
        query = item.name ?? query
        searchFocused = false
        let coord = item.placemark.coordinate
        center = coord
        withAnimation {
            camera = .region(MKCoordinateRegion(center: coord,
                                                span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)))
        }
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        // 2026-09-24 fix-all #211: offline says so instead of an empty nothing, and only the
        // newest search may write its answer.
        searchSeq += 1
        let seq = searchSeq
        searchNote = nil
        guard NetworkState.shared.isOnline else {
            results = []
            searchNote = "No internet connection. Check your connection and try again."
            return
        }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = q
        if let c = sendCoordinate {
            req.region = MKCoordinateRegion(center: c, span: MKCoordinateSpan(latitudeDelta: 1, longitudeDelta: 1))
        }
        MKLocalSearch(request: req).start { resp, _ in
            guard seq == searchSeq else { return }   // a newer search owns the list now
            let items = resp?.mapItems ?? []
            results = items
            if items.isEmpty {
                // MapKit answers "no match" as an error too; offline is the one worth telling apart.
                searchNote = NetworkState.shared.isOnline
                    ? "No results"
                    : "No internet connection. Check your connection and try again."
            }
        }
    }
}
