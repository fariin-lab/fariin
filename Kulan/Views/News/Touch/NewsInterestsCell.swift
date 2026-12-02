import UIKit

/// The For you interests block (newsfeed SPEC 8.4 / v1 8.4, ANIMATIONS 16.1): "What are you interested
/// in?" 15 semibold centred, 10 from the top; chips 11 under it, 30 tall, emoji + 13 semibold title in
/// the accent on an 8 % accent tint, filled accent with the on-accent title when selected, 6 pt apart,
/// wrapping (each line centred); 12 above the bottom. A toggle shows at once, no animation, no haptic;
/// the store saves it after 1.0 s.
///
/// L2: draw it for `NewsItem.interests` only while `NewsInterestsStore.ready` and the category list is
/// non-empty; row height = `NewsInterestsView.height(categories:width:)`. Use `NewsInterestsCell` or
/// put a `NewsInterestsView` into your own cell; call `configure()` when the store changes.
/// The block's numbers and its pure wrap layout (tested in `NewsSwipeTests`).
enum NewsInterestsLayout {
    static let sideInset: CGFloat = 16
    static let titleTop: CGFloat = 10
    static let titleHeight: CGFloat = 20
    static let chipsTop: CGFloat = 11
    static let chipHeight: CGFloat = 30
    static let chipSpacing: CGFloat = 6
    static let bottomInset: CGFloat = 12
    static let chipPadding: CGFloat = 12

    static func chipText(_ c: NewsCategory) -> String { c.emoji.isEmpty ? c.title : "\(c.emoji) \(c.title)" }

    /// Wraps chips of the given widths into lines `maxWidth` wide, each line centred.
    static func layout(widths: [CGFloat], maxWidth: CGFloat) -> (frames: [CGRect], lines: Int) {
        var lines: [[Int]] = []
        var current: [Int] = []
        var used: CGFloat = 0
        for (i, w0) in widths.enumerated() {
            let w = min(w0, maxWidth)
            let need = current.isEmpty ? w : used + chipSpacing + w
            if !current.isEmpty && need > maxWidth {
                lines.append(current)
                current = [i]
                used = w
            } else {
                current.append(i)
                used = need
            }
        }
        if !current.isEmpty { lines.append(current) }
        var frames = [CGRect](repeating: .zero, count: widths.count)
        for (li, line) in lines.enumerated() {
            let total = line.reduce(CGFloat(0)) { $0 + min(widths[$1], maxWidth) }
                + chipSpacing * CGFloat(max(0, line.count - 1))
            var x = (maxWidth - total) / 2
            let y = CGFloat(li) * (chipHeight + chipSpacing)
            for i in line {
                let w = min(widths[i], maxWidth)
                frames[i] = CGRect(x: x, y: y, width: w, height: chipHeight)
                x += w + chipSpacing
            }
        }
        return (frames, lines.count)
    }

    static func height(lines: Int) -> CGFloat {
        let chips = lines == 0 ? 0 : CGFloat(lines) * chipHeight + CGFloat(lines - 1) * chipSpacing
        return titleTop + titleHeight + chipsTop + chips + bottomInset
    }
}

final class NewsInterestsView: UIView {
    static let chipFont = UIFont.systemFont(ofSize: 13, weight: .semibold)

    static func chipWidth(_ c: NewsCategory) -> CGFloat {
        let w = (NewsInterestsLayout.chipText(c) as NSString).size(withAttributes: [.font: chipFont]).width
        return ceil(w) + NewsInterestsLayout.chipPadding * 2
    }

    /// The block's row height for the list (L2).
    static func height(categories: [NewsCategory], width: CGFloat) -> CGFloat {
        let maxW = max(0, width - NewsInterestsLayout.sideInset * 2)
        let lines = NewsInterestsLayout.layout(widths: categories.map(chipWidth), maxWidth: maxW).lines
        return NewsInterestsLayout.height(lines: lines)
    }

    private let titleLabel = UILabel()
    private var chips: [NewsInterestChip] = []
    private var categories: [NewsCategory] = []
    private var selected: Set<Int> = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.text = "What are you interested in?"
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center
        titleLabel.accessibilityTraits = .header
        addSubview(titleLabel)
        configure()
    }

    required init?(coder: NSCoder) { return nil }

    /// Reads the store again (categories and the selection).
    func configure() {
        let store = NewsInterestsStore.shared
        if store.categories != categories {
            categories = store.categories
            chips.forEach { $0.removeFromSuperview() }
            chips = categories.map { c in
                let chip = NewsInterestChip(category: c)
                chip.addAction(UIAction { [weak self] _ in self?.toggle(c.id) }, for: .touchUpInside)
                addSubview(chip)
                return chip
            }
            setNeedsLayout()
        }
        selected = Set(store.selected)
        for chip in chips { chip.isOn = selected.contains(chip.categoryId) }
    }

    private func toggle(_ id: Int) {
        // The store shows it at once, saves after its 1.0 s debounce and reverts on failure.
        NewsInterestsStore.shared.toggle(id)
        selected = Set(NewsInterestsStore.shared.selected)
        for chip in chips { chip.isOn = selected.contains(chip.categoryId) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        typealias L = NewsInterestsLayout
        let side = L.sideInset
        let maxW = max(0, bounds.width - side * 2)
        titleLabel.frame = CGRect(x: side, y: L.titleTop, width: maxW, height: L.titleHeight)
        let top = L.titleTop + L.titleHeight + L.chipsTop
        let laid = L.layout(widths: categories.map(Self.chipWidth), maxWidth: maxW)
        for (i, chip) in chips.enumerated() where i < laid.frames.count {
            chip.frame = laid.frames[i].offsetBy(dx: side, dy: top)
        }
    }
}

/// One interest chip (instant toggle, ANIMATIONS 16.1).
private final class NewsInterestChip: UIControl {
    let categoryId: Int
    private let label = UILabel()

    var isOn = false {
        didSet { paint() }
    }

    init(category: NewsCategory) {
        categoryId = category.id
        super.init(frame: .zero)
        layer.cornerRadius = NewsInterestsLayout.chipHeight / 2
        layer.cornerCurve = .continuous
        label.text = NewsInterestsLayout.chipText(category)
        label.font = NewsInterestsView.chipFont
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        isAccessibilityElement = true
        accessibilityLabel = category.title
        paint()
    }

    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: NewsInterestsLayout.chipPadding - 2, dy: 0)
    }

    private func paint() {
        backgroundColor = isOn ? .fariinAction : UIColor.fariinAction.withAlphaComponent(0.08)
        label.textColor = isOn ? .onFariinAction : .fariinAction
        accessibilityTraits = isOn ? [.button, .selected] : .button
    }
}

/// A plain collection cell holding the interests block (for L2's list).
final class NewsInterestsCell: UICollectionViewCell {
    static let reuseId = "NewsInterestsCell"
    let block = NewsInterestsView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(block)
    }

    required init?(coder: NSCoder) { return nil }

    func configure() { block.configure() }

    override func layoutSubviews() {
        super.layoutSubviews()
        block.frame = contentView.bounds
    }
}
