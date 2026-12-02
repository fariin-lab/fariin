import SwiftUI
import UIKit
import Observation

// THE PUBLISH SHEET (SPEC.md 4.3.10 + the card of 11.2). Opened by the Publish arrow: the card exactly
// as followers will see it, the summary (pre-filled with the automatic one at 50% until the writer
// edits it), "Send without sound" for a new article, and one big Publish (or Update) button. Errors are
// plain lines under the button; a problem in one block has "Show", which jumps to it.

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

    var onPublish: (() -> Void)?
    var onShow: ((String) -> Void)?
    var onAddCover: (() -> Void)?
    /// The items that left the top bar (11.3): Preview, Outline, Article info, Delete draft.
    var onPreview: (() -> Void)?
    var onOutline: (() -> Void)?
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ArticleCardPreview(model: model)
                    .padding(.top, 8)
                summarySection
                if model.showCoverNudge { coverNudge }
                if !model.isUpdate {
                    Toggle("Send without sound", isOn: $model.silent)
                        .font(.system(size: 16))
                        .tint(Color(model.accent))
                } else {
                    Text("Followers will see the new version. Comments and reactions stay.")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                toolsRow
                deleteButton
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        // Publish (and its error line) pinned above the bottom edge: always in sight, never
        // reached by scrolling, also with the summary keyboard up.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                publishButton
                if let error = model.errorText { errorLine(error) }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(.bar)
        }
    }

    private var summarySection: some View {
        let count = model.summary.unicodeScalars.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Summary")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if model.summaryEdited {
                    if count >= 240 {
                        Text("\(ArticleLimits.sumMax - count)")
                            .font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(count >= ArticleLimits.sumMax ? Color.red : Color.secondary)
                    }
                    Button("Reset") {
                        model.summary = ""
                        model.summaryEdited = false
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(model.accent))
                }
            }
            TextField("", text: summaryBinding, prompt: Text(model.autoSummary.isEmpty ? "A line about this article" : model.autoSummary),
                      axis: .vertical)
                .font(.system(size: 16))
                .lineLimit(2...5)
                .focused($summaryFocused)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.06)))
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

    private var coverNudge: some View {
        HStack(spacing: 10) {
            Text("Posts with a cover get more readers.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Add cover") { model.onAddCover?() }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(model.accent))
        }
    }

    private var publishButton: some View {
        Button {
            summaryFocused = false
            model.onPublish?()
        } label: {
            ZStack {
                if model.publishing {
                    ProgressView().tint(.white)
                } else {
                    Text(model.isUpdate ? "Update" : "Publish")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Capsule().fill(Color(model.accent)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(model.publishing)
        .accessibilityLabel(model.isUpdate ? "Update" : "Publish")
    }

    /// Preview, Outline and Article info, side by side under the button (11.3).
    private var toolsRow: some View {
        HStack(spacing: 8) {
            toolButton("Preview", system: "eye") { model.onPreview?() }
            toolButton("Outline", system: "list.bullet.indent") { model.onOutline?() }
            toolButton("Info", system: "info.circle") { model.onInfo?() }
        }
    }

    private func toolButton(_ title: String, system: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: system)
                    .font(.system(size: 17, weight: .medium))
                Text(title)
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(Color.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.06)))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(model.publishing)
        .accessibilityLabel(title == "Info" ? "Article info" : title)
    }

    private var deleteButton: some View {
        Button(model.isUpdate ? "Discard changes" : "Delete draft", role: .destructive) { model.onDelete?() }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(Color.red)
            .frame(maxWidth: .infinity)
            .disabled(model.publishing)
    }

    private func errorLine(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(error)
                .font(.system(size: 14))
                .foregroundStyle(Color.red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let id = model.errorBlockId {
                Button("Show") { model.onShow?(id) }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(model.accent))
            }
        }
    }
}

/// The card as it will sit in the channel (FINAL CARD 11.5, the same look as `ArticleCardView`): the
/// whole card in the cover's own colour, the cover's lower 55% fading into it, "ARTICLE · 6 MIN READ"
/// and the title on the cover, the summary under it, then the full-width "Read article" button.
struct ArticleCardPreview: View {
    let model: ArticlePublishModel

    private var hero: UIColor {
        model.coverImage == nil ? model.accent : (model.coverTint ?? model.accent)
    }

    var body: some View {
        let ink = ArticleCardLook.ink(on: hero)
        let dark = ArticleCardLook.inkIsDark(on: hero)
        let button = ArticleCardLook.buttonColors(on: hero)
        VStack(alignment: .leading, spacing: 0) {
            cover(ink: ink)
            if !model.shownSummary.isEmpty {
                Text(model.shownSummary)
                    .font(.system(size: 14))
                    .lineSpacing(2)
                    .foregroundStyle(Color(ink).opacity(dark ? 0.7 : 0.75))
                    .opacity(model.summaryEdited ? 1 : 0.6)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
            }
            HStack(spacing: 4) {
                Text("Read article").font(.system(size: 15, weight: .bold))
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold))
            }
            .foregroundStyle(Color(button.text))
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(Capsule().fill(Color(button.fill)))
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
        .background(Color(hero))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Card preview. \(model.title)")
    }

    /// The card's cover is 4:3.6 up to 1:1 (a flat 3:2 block without a cover); in this sheet it is
    /// shown at most 16:9 tall, so the card, the options and Publish fit one screen of a 6.1 inch
    /// phone without scrolling. The picture is cropped the same way, centred.
    private var coverRatio: CGFloat {
        let card: CGFloat
        if let img = model.coverImage, img.size.width > 0 {
            card = 1 / min(1, max(0.9, img.size.height / img.size.width))
        } else {
            card = 3.0 / 2.0
        }
        return max(card, 16.0 / 9.0)
    }

    private func cover(ink: UIColor) -> some View {
        let heroColor = Color(hero)
        return GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                heroColor
                if let img = model.coverImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        LinearGradient(colors: [heroColor.opacity(0), heroColor], startPoint: .top, endPoint: .bottom)
                            .frame(height: geo.size.height * 0.55)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Article \u{00B7} \(model.mins) min read".uppercased())
                        .font(.system(size: 12, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(Color(ink).opacity(0.8))
                    Text(model.title.isEmpty ? "Title" : model.title)
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(Color(ink))
                        .lineLimit(3)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
        .aspectRatio(coverRatio, contentMode: .fit)
    }
}
