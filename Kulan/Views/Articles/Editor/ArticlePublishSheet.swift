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
                publishButton
                if let error = model.errorText { errorLine(error) }
                toolsRow
                deleteButton
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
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

/// The card as it will sit in the channel (11.2): cover with the gradient into its own colour,
/// "ARTICLE", the title, read time and a glass "Read" capsule on it, the summary below.
struct ArticleCardPreview: View {
    let model: ArticlePublishModel

    private var heroColor: Color {
        Color(model.coverTint ?? model.accent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            cover
            if !model.shownSummary.isEmpty {
                Text(model.shownSummary)
                    .font(.system(size: 15))
                    .lineSpacing(2)
                    .foregroundStyle(.secondary)
                    .opacity(model.summaryEdited ? 1 : 0.5)
                    .lineLimit(2)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Card preview. \(model.title)")
    }

    private var cover: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                heroColor
                if let img = model.coverImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
                LinearGradient(colors: [heroColor.opacity(0), heroColor], startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 6) {
                    Text("ARTICLE")
                        .font(.system(size: 12, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(.white.opacity(0.8))
                    Text(model.title.isEmpty ? "Title" : model.title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                    HStack {
                        Text("\(model.mins) min read")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.8))
                        Spacer()
                        HStack(spacing: 4) {
                            Text("Read").font(.system(size: 15, weight: .semibold))
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .liquidGlass(Capsule())
                    }
                }
                .padding(14)
            }
        }
        .aspectRatio(model.coverImage == nil ? 5.0 / 3.0 : 4.0 / 5.0, contentMode: .fit)
        .frame(maxHeight: 340)
    }
}
