import SwiftUI
import UIKit
import Observation

// THE PUBLISH SHEET (SPEC.md 4.3.10), owner's design A 2026-12-02: one grouped column (iOS settings
// style) with the article row (cover thumbnail, title, channel and read time), the summary, the
// options (Preview, Article Info) and Delete Draft, and ONE big
// "Publish to <channel>" button pinned at the bottom. Every control is in Fariin blue, never the
// channel's accent (owner). When Publish can't go yet the button is grey and the reason is the red
// line under it; errors are the same line, and a problem in one block has "Show", which jumps to it.

@MainActor @Observable final class ArticlePublishModel {
    var title: String
    var channelName: String
    var accent: UIColor
    var coverImage: UIImage?
    var coverTint: UIColor?
    var coverFocus = CGPoint(x: 0.5, y: 0.5)
    var mins: Int
    var autoSummary: String
    var summary: String
    var summaryEdited: Bool
    var isUpdate: Bool
    var silent = false
    var publishing = false
    var errorText: String?
    var errorBlockId: String?
    var showCoverNudge: Bool
    /// The channel's follower count for the line under Publish; nil = not known, no line.
    var followers: Int?
    /// Why Publish can't go right now (no title, a picture still uploading, offline...): the
    /// editor's own `publishBlocker()` text. Non-nil = the button is grey and this shows in red.
    var blocker: String?
    /// Asks the editor again; the sheet calls it once a second while it is open.
    var checkBlocker: (() -> String?)?
    /// Pictures still going up. They do not block: Publish waits for them after the tap.
    var uploading = 0
    var checkUploading: (() -> Int)?
    /// "Uploading 1 of 2" on the button while a tapped Publish waits for its pictures.
    var uploadNote: String?
    /// Cancel was tapped while Publish waited for pictures: the wait stops, nothing is sent.
    var waitCancelled = false

    var onPublish: (() -> Void)?
    var onCancel: (() -> Void)?
    var onShow: ((String) -> Void)?
    var onAddCover: (() -> Void)?
    /// The items that left the top bar (11.3): Preview, Outline, Article info, Delete draft.
    var onPreview: (() -> Void)?
    var onInfo: (() -> Void)?
    var onDelete: (() -> Void)?

    init(title: String, channelName: String, accent: UIColor, mins: Int, autoSummary: String, summary: String,
         summaryEdited: Bool, isUpdate: Bool, showCoverNudge: Bool) {
        self.title = title
        self.channelName = channelName
        self.accent = accent
        self.mins = mins
        self.autoSummary = autoSummary
        self.summary = summary
        self.summaryEdited = summaryEdited
        self.isUpdate = isUpdate
        self.showCoverNudge = showCoverNudge
    }

    /// What the card shows under the cover.
    var shownSummary: String { summaryEdited ? summary : autoSummary }

    /// Re-reads the blocker; writes only on a change, so an idle sheet never redraws.
    func refreshBlocker() {
        guard !publishing, let check = checkBlocker else { return }
        let now = check()
        if now != blocker { blocker = now }
        let n = checkUploading?() ?? 0
        if n != uploading { uploading = n }
    }

    /// A first look at the server's automatic summary: the first words of the first paragraph.
    static func autoSummary(_ doc: ArticleDoc) -> String {
        guard let b = doc.blocks.first(where: { $0.isText && ArticleUnicode.hasLetterOrDigit($0.text) }) else { return "" }
        let line = b.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let scalars = Array(line.unicodeScalars)
        guard scalars.count > 200 else { return line }
        var head = String(String.UnicodeScalarView(scalars.prefix(200)))
        if let space = head.lastIndex(of: " ") { head = String(head[..<space]) }
        return head + "\u{2026}"
    }
}

struct ArticlePublishSheet: View {
    @Bindable var model: ArticlePublishModel
    @FocusState private var summaryFocused: Bool

    /// Fariin blue for every control on this sheet (owner 2026-12-02: the app's colour, never the
    /// channel's accent).
    /// The app action colour (Theme.swift, owner "we stay black"): black in light, white in dark.
    private let blue = Color.fariinAction
    /// Text/spinner on the filled button: the opposite of `fariinAction`.
    private let onBlue = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .white })

    private var canPublish: Bool { model.blocker == nil && !model.publishing }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            form
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        // Asks the editor again once a second (offline, a picture still uploading), so the grey
        // button turns blue by itself when the reason goes away. Stops when the sheet closes.
        .task {
            while !Task.isCancelled {
                await model.refreshBlocker()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // MARK: - Top bar

    /// The app's round glass X on the left (every sheet's Cancel, owner 2026-11-20), "Publish" centred.
    private var topBar: some View {
        ZStack {
            Text(model.isUpdate ? "Update" : "Publish")
                .font(.headline)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            HStack {
                CloseXButton(diameter: 44) { model.onCancel?() }
                    .accessibilityLabel("Cancel")
                    // Still open while Publish only waits for pictures: nothing was sent yet.
                    .disabled(model.publishing && model.uploadNote == nil)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }

    // MARK: - The column

    private var form: some View {
        Form {
            articleSection
            summarySection
            optionsSection
            deleteSection
        }
        .disabled(model.publishing)
        .scrollDismissesKeyboard(.interactively)
        // Publish (and its line) pinned above the bottom edge: always in sight, never reached by
        // scrolling, also with the summary keyboard up.
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
    }

    private var articleSection: some View {
        Section {
            HStack(spacing: 12) {
                coverThumb
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.title.isEmpty ? "Title" : model.title)
                        .font(.system(.body, design: .serif).weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text("\(model.channelName) \u{00B7} \(model.mins) min read")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            if model.showCoverNudge {
                Button("Add Cover") { model.onAddCover?() }
                    .foregroundStyle(blue)
            }
        } footer: {
            if model.showCoverNudge {
                Text("Posts with a cover get more readers.")
            }
        }
    }

    private var coverThumb: some View {
        ZStack {
            Color(uiColor: .tertiarySystemFill)
            if let img = model.coverImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 64, height: 64)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }

    private var summarySection: some View {
        let count = model.summary.unicodeScalars.count
        return Section {
            TextField("Summary", text: summaryBinding,
                      prompt: Text(model.autoSummary.isEmpty ? "One line shown under the title" : model.autoSummary),
                      axis: .vertical)
                .lineLimit(2...5)
                .focused($summaryFocused)
        } header: {
            HStack {
                Text("Summary")
                Spacer()
                if model.summaryEdited {
                    Button("Reset") {
                        model.summary = ""
                        model.summaryEdited = false
                    }
                    .buttonStyle(.borderless)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(blue)
                    .textCase(nil)
                }
            }
        } footer: {
            Text("Shown under the title in the channel. \(count)/\(ArticleLimits.sumMax)")
                .monospacedDigit()
                .foregroundStyle(count >= ArticleLimits.sumMax ? Color.red : Color.secondary)
        }
    }

    /// Edits make the summary the writer's own (`sumAuto: false`); one line, 280 max.
    private var summaryBinding: Binding<String> {
        Binding(get: { model.summary }, set: { value in
            var v = value.replacingOccurrences(of: "\n", with: " ")
            v = ArticleHygiene.stripRefused(v, allowNewline: false, allowTab: false)
            if v.unicodeScalars.count > ArticleLimits.sumMax {
                v = String(String.UnicodeScalarView(v.unicodeScalars.prefix(ArticleLimits.sumMax)))
            }
            model.summary = v
            model.summaryEdited = !v.trimmingCharacters(in: .whitespaces).isEmpty
        })
    }

    private var optionsSection: some View {
        Section {
            // No "Send Without Sound" switch and no Outline row (owner 2026-12-03): silent send lives
            // on the composer's send button, so Publish always goes with sound (model.silent stays false).
            chevronRow("Preview") { model.onPreview?() }
            chevronRow("Article Info") { model.onInfo?() }
        } footer: {
            if model.isUpdate {
                Text("Followers will see the new version. Comments and reactions stay.")
            }
        }
    }

    private func chevronRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                // Explicit label colours: inside a Button, .primary/.tertiary resolve against the tint
                // (that made these rows blue). Settings-style: label text, tertiaryLabel chevron.
                Text(title)
                    .foregroundStyle(Color(uiColor: .label))
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(.isButton)
    }

    private var deleteSection: some View {
        Section {
            Button(role: .destructive) { model.onDelete?() } label: {
                Text(model.isUpdate ? "Discard Changes" : "Delete Draft")
                    .foregroundStyle(Color.red)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Pinned Publish

    private var publishTitle: String {
        model.isUpdate ? "Update" : "Publish to \(model.channelName)"
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            publishButton
            caption
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private var publishButton: some View {
        Button {
            summaryFocused = false
            model.onPublish?()
        } label: {
            ZStack {
                if model.publishing, let note = model.uploadNote {
                    HStack(spacing: 8) {
                        ProgressView().tint(onBlue)
                        Text(note)
                            .font(.headline)
                            .lineLimit(1)
                            .foregroundStyle(onBlue)
                            .monospacedDigit()
                    }
                } else if model.publishing {
                    ProgressView().tint(onBlue)
                } else {
                    Text(publishTitle)
                        .font(.headline)
                        .lineLimit(1)
                        .foregroundStyle(canPublish ? onBlue : Color(uiColor: .secondaryLabel))
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Capsule().fill(model.blocker == nil ? blue : Color(uiColor: .systemGray5)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canPublish)
        .accessibilityLabel(model.uploadNote ?? publishTitle)
    }

    /// "N followers" in grey; the reason Publish can't go, or the last error, in red instead.
    @ViewBuilder private var caption: some View {
        if let error = model.errorText {
            errorLine(error)
        } else if let why = model.blocker {
            Text(why)
                .font(.footnote)
                .foregroundStyle(Color.red)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        } else if model.uploading > 0, !model.publishing {
            Text(model.uploading == 1 ? "1 picture is still uploading. Publish waits for it."
                                      : "\(model.uploading) pictures are still uploading. Publish waits for them.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        } else if let n = model.followers {
            Text(n == 1 ? "1 follower" : "\(n) followers")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func errorLine(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(error)
                .font(.footnote)
                .foregroundStyle(Color.red)
                .fixedSize(horizontal: false, vertical: true)
            if let id = model.errorBlockId {
                Button("Show") { model.onShow?(id) }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(blue)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
