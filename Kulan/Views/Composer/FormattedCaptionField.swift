import SwiftUI
import UIKit

/// The formatting of a photo or video caption, handed from the caption field to the send
/// (owner 2026-12-19: "Format is not in the image caption"). Like `ComposerFormat`, each entry is
/// tied to the exact words it was made for, so spans never land on other words: the send asks with
/// the trimmed caption it is about to seal and gets them once. A send that does not find its words
/// here (a queued resend after a relaunch, a caption changed elsewhere) goes out plain.
enum CaptionFormat {
    struct Spans { let bold: [NSRange]; let links: [TextLink] }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var byText: [String: Spans] = [:]

    /// The field's raw text and its spans; stored under the trimmed words, the spans moved with them.
    static func note(raw: String, bold: [NSRange], links: [TextLink]) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let at = (raw as NSString).range(of: trimmed)
        lock.lock(); defer { lock.unlock() }
        // One caption field is open at a time: what it held before is not wanted any more.
        byText.removeAll()
        guard !trimmed.isEmpty, at.location != NSNotFound, !bold.isEmpty || !links.isEmpty else { return }
        func move(_ r: NSRange) -> NSRange? {
            let start = max(0, r.location - at.location), end = min(at.length, NSMaxRange(r) - at.location)
            return end > start ? NSRange(location: start, length: end - start) : nil
        }
        let b = TextFormat.normalized(bold.compactMap(move), length: at.length)
        let l = TextFormat.normalizedLinks(links.compactMap { k in move(k.range).map { TextLink(location: $0.location, length: $0.length, url: k.url) } },
                                           length: at.length)
        guard !b.isEmpty || !l.isEmpty else { return }
        byText[trimmed] = Spans(bold: b, links: l)
    }

    /// The spans for these trimmed words, once.
    static func take(for trimmed: String) -> Spans? {
        lock.lock(); defer { lock.unlock() }
        return byText.removeValue(forKey: trimmed)
    }
}

/// A caption field with the chat composer's Format menu: Bold, Italic, Underline, Strikethrough
/// (owner 2026-12-19). One line with the keyboard down, growing to `maxLines` with it up, then
/// scrolling, as the plain field it replaces did. `focused` works both ways: set it to raise or
/// drop the keyboard, and it follows the field.
struct FormattedCaptionField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var placeholder: String = "Add a caption…"
    /// The photo and video editors are dark whatever the phone is set to: white words, dark keyboard.
    var textColor: UIColor = .white
    var maxLines: Int = 7
    var maxChars: Int = Limits.captionMaxChars

    static let font = UIFont.preferredFont(forTextStyle: .body)

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> CaptionTextView {
        let tv = CaptionTextView()
        tv.delegate = context.coordinator
        tv.font = Self.font
        tv.adjustsFontForContentSizeCategory = true
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = false
        tv.textColor = textColor
        tv.keyboardAppearance = .dark
        tv.overrideUserInterfaceStyle = .dark
        tv.tintColor = UIColor(red: 0x3D / 255, green: 0xA1 / 255, blue: 0xFD / 255, alpha: 1)
        tv.placeholderLabel.text = placeholder
        tv.text = text
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.refreshPlaceholder()
        return tv
    }

    func updateUIView(_ tv: CaptionTextView, context: Context) {
        context.coordinator.parent = self
        tv.textColor = textColor
        tv.placeholderLabel.text = placeholder
        // Words set from outside (cleared for View Once, a draft) drop the formatting with them.
        if CaptionTextView.plain(tv) != text {
            tv.text = text
            context.coordinator.noteFormat(tv)
            tv.refreshPlaceholder()
        }
        tv.oneLine = !focused
        if focused, !tv.isFirstResponder {
            DispatchQueue.main.async { _ = tv.becomeFirstResponder() }
        } else if !focused, tv.isFirstResponder {
            DispatchQueue.main.async { _ = tv.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView tv: CaptionTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 240
        let line = Self.font.lineHeight
        let lines = tv.oneLine ? 1 : maxLines
        let natural = tv.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let cap = ceil(line * CGFloat(lines))
        let scrolls = natural > cap + 1
        if tv.isScrollEnabled != scrolls { DispatchQueue.main.async { tv.isScrollEnabled = scrolls } }
        return CGSize(width: width, height: max(ceil(line), min(natural, cap)))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: FormattedCaptionField
        init(_ p: FormattedCaptionField) { parent = p }

        func textViewDidChange(_ tv: UITextView) {
            var s = CaptionTextView.plain(tv)
            if s.count > parent.maxChars {
                let cut = String(s.prefix(parent.maxChars))
                let keep = (cut as NSString).length
                tv.textStorage.deleteCharacters(in: NSRange(location: keep, length: tv.textStorage.length - keep))
                s = cut
            }
            (tv as? CaptionTextView)?.refreshPlaceholder()
            noteFormat(tv)
            if parent.text != s { parent.text = s }
        }

        func textViewDidBeginEditing(_ tv: UITextView) {
            if !parent.focused { parent.focused = true }
        }

        func textViewDidEndEditing(_ tv: UITextView) {
            if parent.focused { parent.focused = false }
        }

        /// New typing after a styled word starts plain, as in the chat's field.
        func textViewDidChangeSelection(_ tv: UITextView) {
            guard tv.selectedRange.length == 0 else { return }
            var ta = tv.typingAttributes
            ta[.font] = FormattedCaptionField.font
            for k in CaptionTextView.markKeys { ta[k] = nil }
            ta[.underlineStyle] = nil; ta[.strikethroughStyle] = nil
            tv.typingAttributes = ta
        }

        func textView(_ tv: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0, let ctv = tv as? CaptionTextView else { return nil }
            let items: [(NSAttributedString.Key, String, String)] = [
                (.composerBold, "Bold", "bold"),
                (.composerItalic, "Italic", "italic"),
                (.composerUnderline, "Underline", "underline"),
                (.composerStrike, "Strikethrough", "strikethrough"),
            ]
            let actions = items.map { key, title, icon in
                UIAction(title: title, image: UIImage(systemName: icon)) { [weak self, weak ctv] _ in
                    guard let self, let ctv else { return }
                    ctv.toggle(key, range)
                    self.noteFormat(ctv)
                }
            }
            let format = UIMenu(title: "Format", image: UIImage(systemName: "textformat"), children: actions)
            var all = suggestedActions
            let afterEdit = all.firstIndex { ($0 as? UIMenu)?.identifier == .standardEdit }.map { $0 + 1 }
            all.insert(format, at: min(afterEdit ?? 0, all.count))
            return UIMenu(children: all)
        }

        func noteFormat(_ tv: UITextView) {
            guard let ctv = tv as? CaptionTextView else { return }
            CaptionFormat.note(raw: CaptionTextView.plain(ctv), bold: ctv.boldRanges(), links: ctv.styleMarks())
        }
    }
}

/// The caption's text view: a placeholder, and the marks the Format menu sets.
final class CaptionTextView: UITextView {
    let placeholderLabel = UILabel()
    static let markKeys: [NSAttributedString.Key] = [.composerBold, .composerItalic, .composerUnderline, .composerStrike]

    /// One line, cut with "…", while the keyboard is down.
    var oneLine = true {
        didSet {
            guard oldValue != oneLine else { return }
            textContainer.maximumNumberOfLines = oneLine ? 1 : 0
            textContainer.lineBreakMode = oneLine ? .byTruncatingTail : .byWordWrapping
            if oneLine { setContentOffset(.zero, animated: false) }
            invalidateIntrinsicContentSize()
        }
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        placeholderLabel.font = FormattedCaptionField.font
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = .systemGray3
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            placeholderLabel.topAnchor.constraint(equalTo: topAnchor),
        ])
        self.textContainer.maximumNumberOfLines = 1
        self.textContainer.lineBreakMode = .byTruncatingTail
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshPlaceholder() { placeholderLabel.isHidden = !textStorage.string.isEmpty }

    static func plain(_ tv: UITextView) -> String { tv.textStorage.string }

    /// On if any of the range lacks it, else off; then each run is drawn from its marks.
    func toggle(_ key: NSAttributedString.Key, _ range: NSRange) {
        guard range.length > 0, NSMaxRange(range) <= textStorage.length else { return }
        var all = true
        textStorage.enumerateAttribute(key, in: range) { v, _, stop in if v == nil { all = false; stop.pointee = true } }
        let sel = selectedRange
        textStorage.beginEditing()
        if all { textStorage.removeAttribute(key, range: range) } else { textStorage.addAttribute(key, value: true, range: range) }
        textStorage.enumerateAttributes(in: range) { a, r, _ in
            let base = FormattedCaptionField.font
            var f = a[.composerBold] != nil ? UIFont.systemFont(ofSize: base.pointSize, weight: .semibold) : base
            if a[.composerItalic] != nil { f = TextFormat.italic(f) }
            textStorage.addAttribute(.font, value: f, range: r)
            if a[.composerUnderline] != nil { textStorage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
            else { textStorage.removeAttribute(.underlineStyle, range: r) }
            if a[.composerStrike] != nil { textStorage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
            else { textStorage.removeAttribute(.strikethroughStyle, range: r) }
        }
        textStorage.endEditing()
        selectedRange = sel
    }

    func boldRanges() -> [NSRange] {
        var rs: [NSRange] = []
        textStorage.enumerateAttribute(.composerBold, in: NSRange(location: 0, length: textStorage.length)) { v, r, _ in
            if v != nil { rs.append(r) }
        }
        return TextFormat.normalized(rs, length: textStorage.length)
    }

    func styleMarks() -> [TextLink] {
        let pairs: [(NSAttributedString.Key, TextStyleMark)] = [(.composerItalic, .italic), (.composerUnderline, .underline), (.composerStrike, .strike)]
        var out: [TextLink] = []
        for (key, m) in pairs {
            var rs: [NSRange] = []
            textStorage.enumerateAttribute(key, in: NSRange(location: 0, length: textStorage.length)) { v, r, _ in
                if v != nil { rs.append(r) }
            }
            out += TextFormat.normalized(rs, length: textStorage.length).map(m.link)
        }
        return out
    }
}
