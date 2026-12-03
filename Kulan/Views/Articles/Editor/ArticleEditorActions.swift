import UIKit
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// THE EDITOR'S ACTIONS: the + menu (cover, pictures, camera, divider, pull quote, code block),
// picture and cover handling (4.3.6), the X's long-press menu (Preview, Outline, Article info,
// Delete draft / Discard changes), the publish sheet and its errors (4.3.10), conflicts and the other
// alerts of 4.3.7. Pictures are prepared off the main thread (ImageIO, 2,560 px, metadata dropped)
// and inserted at once; the draft session uploads them in the background.

/// PHPicker / camera delegate. Hands back the picked files' bytes in the order they were chosen.
final class ArticlePickerBridge: NSObject, PHPickerViewControllerDelegate, UIImagePickerControllerDelegate,
    UINavigationControllerDelegate {
    private let onPicked: ([Data]) -> Void

    init(onPicked: @escaping ([Data]) -> Void) {
        self.onPicked = onPicked
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        let providers = results.map(\.itemProvider)
        guard !providers.isEmpty else { return }
        let done = onPicked
        // All at once, not one after another (owner 2026-12-03: pictures took long to appear). A
        // picture still in iCloud downloads while the others are read; the order chosen is kept.
        Task { @MainActor in
            let loaded = await withTaskGroup(of: (Int, Data?).self) { group -> [Data?] in
                for (i, p) in providers.enumerated() {
                    group.addTask { (i, await Self.load(p)) }
                }
                var slots = [Data?](repeating: nil, count: providers.count)
                for await (i, d) in group { slots[i] = d }
                return slots
            }
            done(loaded.compactMap { $0 })
        }
    }

    private static func load(_ p: NSItemProvider) async -> Data? {
        guard p.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return nil }
        return await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                c.resume(returning: data)
            }
        }
    }

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let photo = info[.originalImage] as? UIImage else { return }
        let done = onPicked
        // Off the main thread, and made small first: encoding the full camera frame at 0.95 here
        // froze the screen for most of a second, and `prepare` threw most of those pixels away.
        Task { @MainActor in
            let data = await Task.detached(priority: .userInitiated) { () -> Data? in
                Self.cameraJPEG(photo)
            }.value
            if let data { done([data]) }
        }
    }

    /// The camera frame drawn upright at the upload size, as JPEG (still re-encoded by `prepare`).
    /// `nonisolated`: called from a detached task; the UIKit delegate conformances make this class
    /// main actor, which would otherwise make this an actor hop the detached closure cannot do.
    nonisolated private static func cameraJPEG(_ photo: UIImage) -> Data? {
        let px = CGSize(width: photo.size.width * photo.scale, height: photo.size.height * photo.scale)
        let longSide = max(px.width, px.height)
        guard longSide > 0 else { return nil }
        let f = min(1, CGFloat(ArticleMedia.maxPixel) / longSide)
        let size = CGSize(width: max(1, (px.width * f).rounded()), height: max(1, (px.height * f).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let upright = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            photo.draw(in: CGRect(origin: .zero, size: size))
        }
        return upright.jpegData(compressionQuality: 0.95)
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }
}

extension ArticleEditorController {

    // MARK: - + menu (11.3: Cover, Pictures, Camera, Divider, Pull quote, Code block)

    func plusMenuItems() -> [UIMenuElement] {
        guard !session.readOnly else { return [] }
        let caret = currentCaret()
        var items: [UIMenuElement] = []
        let cover = UIAction(title: doc.state.cover == nil ? "Cover" : "Change cover",
                             image: ArticleEditorUI.icon("ic_picture_add", system: "photo.badge.plus")) { [weak self] _ in
            self?.pickCover()
        }
        items.append(cover)
        let full = doc.pictureCount >= ArticleLimits.imgsMax
        let pictures = UIAction(title: "Pictures", image: ArticleEditorUI.icon("ic_photo", system: "photo.on.rectangle")) { [weak self] _ in
            self?.pickPictures(replacing: nil, at: caret)
        }
        if full {
            pictures.attributes = .disabled
            pictures.subtitle = "\(ArticleLimits.imgsMax) pictures max"
        }
        items.append(pictures)
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            let camera = UIAction(title: "Camera", image: ArticleEditorUI.icon("ic_camera_line", system: "camera")) { [weak self] _ in
                self?.openCamera(at: caret)
            }
            if full { camera.attributes = .disabled }
            items.append(camera)
        }
        items.append(UIAction(title: "Divider", image: ArticleEditorUI.icon("ic_divider", system: "ellipsis")) { [weak self] _ in
            self?.insertObjects([ArticleBlock(id: ArticleContract.newBlockId(), kind: .divider)], name: "Insert Divider", at: caret)
        })
        items.append(UIAction(title: "Pull quote", image: ArticleEditorUI.icon("ic_pull_quote", system: "text.quote")) { [weak self] _ in
            self?.insertTextBlock(.pull, at: caret)
        })
        items.append(UIAction(title: "Code block", image: ArticleEditorUI.icon("ic_code_block", system: "curlybraces")) { [weak self] _ in
            self?.insertTextBlock(.code, at: caret)
        })
        return items
    }

    /// The body caret, or the end of the article when there is none (title focused, nothing focused).
    private func bodyCaret(_ caret: ArticleCaret?) -> ArticleCaret {
        if let caret, caret.blockId != ArticleCaret.titleId, doc.block(caret.blockId) != nil { return caret }
        let last = doc.state.blocks.last ?? ArticleBlock.paragraph()
        return ArticleCaret(blockId: last.id, offset: (last.text as NSString).length)
    }

    /// Puts objects (pictures, a divider) at the caret: before an empty paragraph, after the end of
    /// a full one, or splitting it in the middle (4.3.4). One undo step.
    func insertObjects(_ objects: [ArticleBlock], name: String, at caretHint: ArticleCaret?) {
        guard !objects.isEmpty else { return }
        guard doc.state.blocks.count + objects.count < ArticleLimits.blocksMax else { return limitToast() }
        let caret = bodyCaret(caretHint)
        var caretAfter: ArticleCaret?
        doc.perform(name, caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == caret.blockId }) else {
                st.blocks.append(contentsOf: objects)
                return
            }
            let b = st.blocks[i]
            let len = (b.text as NSString).length
            if !b.isText {
                st.blocks.insert(contentsOf: objects, at: i + 1)
            } else if b.text.isEmpty || caret.offset <= 0 {
                st.blocks.insert(contentsOf: objects, at: i)
                caretAfter = ArticleCaret(blockId: b.id, offset: 0)
            } else if caret.offset >= len {
                let after = i + 1
                st.blocks.insert(contentsOf: objects, at: after)
                let next = after + objects.count
                if next < st.blocks.count, st.blocks[next].isText {
                    caretAfter = ArticleCaret(blockId: st.blocks[next].id, offset: 0)
                } else {
                    let p = ArticleBlock.paragraph()
                    st.blocks.insert(p, at: next)
                    caretAfter = ArticleCaret(blockId: p.id, offset: 0)
                }
            } else {
                let right = ArticleEdits.split(&st.blocks, at: i, offset: caret.offset)
                st.blocks.insert(contentsOf: objects, at: i + 1)
                caretAfter = ArticleCaret(blockId: right, offset: 0)
            }
        }
        if let caretAfter { setCaret(caretAfter) }
        Haptics.impact(.light)
    }

    /// Pull quote or code block: the empty paragraph at the caret becomes one, else a new one is
    /// placed after (or splits) the paragraph.
    func insertTextBlock(_ kind: ArticleBlock.Kind, at caretHint: ArticleCaret?) {
        guard doc.state.blocks.count < ArticleLimits.blocksMax else { return limitToast() }
        let caret = bodyCaret(caretHint)
        let fresh = ArticleBlock(id: ArticleContract.newBlockId(), kind: kind)
        var focus = fresh.id
        doc.perform(kind == .code ? "Insert Code Block" : "Insert Pull Quote", caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == caret.blockId }) else {
                st.blocks.append(fresh)
                return
            }
            let b = st.blocks[i]
            let len = (b.text as NSString).length
            if b.isText, b.text.isEmpty, case .paragraph = b.kind {
                st.blocks[i] = ArticleEdits.converted(b, to: kind)
                focus = b.id
            } else if !b.isText || caret.offset >= len {
                st.blocks.insert(fresh, at: i + 1)
            } else if caret.offset <= 0 {
                st.blocks.insert(fresh, at: i)
            } else {
                ArticleEdits.split(&st.blocks, at: i, offset: caret.offset)
                st.blocks.insert(fresh, at: i + 1)
            }
        }
        setCaret(ArticleCaret(blockId: focus, offset: 0))
    }

    // MARK: - Pictures

    func pickPictures(replacing: String?, at caret: ArticleCaret? = nil) {
        let keep = caret ?? currentCaret()
        let room = ArticleLimits.imgsMax - doc.pictureCount + (replacing == nil ? 0 : 1)
        guard room > 0 else { return showTip("\(ArticleLimits.imgsMax) pictures max") }
        var cfg = PHPickerConfiguration()
        cfg.filter = .images
        cfg.selectionLimit = replacing == nil ? room : 1
        cfg.selection = .ordered
        cfg.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: cfg)
        let bridge = ArticlePickerBridge { [weak self] datas in
            self?.picked(datas, replacing: replacing, at: keep)
        }
        pickerBridge = bridge
        picker.delegate = bridge
        present(picker, animated: true)
    }

    func openCamera(at caret: ArticleCaret?) {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else { return }
        let keep = caret ?? currentCaret()
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        let bridge = ArticlePickerBridge { [weak self] datas in
            self?.picked(datas, replacing: nil, at: keep)
        }
        pickerBridge = bridge
        picker.delegate = bridge
        present(picker, animated: true)
    }

    private func picked(_ datas: [Data], replacing: String?, at caret: ArticleCaret?) {
        guard !datas.isEmpty else { return }
        Task { @MainActor [weak self] in
            let prepared = await Self.prepare(datas)
            self?.insertPrepared(prepared, replacing: replacing, at: caret, failedCount: datas.count - prepared.count)
        }
    }

    /// ImageIO decode at `ArticleMedia.maxPixel`, JPEG (PNG only with real transparency), metadata
    /// dropped. Three at a time (was one after another), in the order given; three bounds the memory
    /// of the decoded bitmaps when ten pictures are picked.
    static func prepare(_ datas: [Data]) async -> [ArticlePreparedPicture] {
        await withTaskGroup(of: (Int, ArticlePreparedPicture?).self) { group -> [ArticlePreparedPicture] in
            var slots = [ArticlePreparedPicture?](repeating: nil, count: datas.count)
            var next = 0
            func add() {
                guard next < datas.count else { return }
                let i = next, data = datas[i]
                next += 1
                group.addTask(priority: .userInitiated) { (i, try? ArticleMedia.prepare(data)) }
            }
            for _ in 0..<min(3, datas.count) { add() }
            while let done = await group.next() {
                slots[done.0] = done.1
                add()
            }
            return slots.compactMap { $0 }
        }
    }

    private func insertPrepared(_ pictures: [ArticlePreparedPicture], replacing: String?, at caret: ArticleCaret?, failedCount: Int) {
        if failedCount > 0 { ToastNotice.show(failedCount == 1 ? "A picture couldn't be read." : "\(failedCount) pictures couldn't be read.") }
        if pictures.contains(where: \.firstFrameOnly) { ToastNotice.show("Only the first frame of a GIF is used") }
        var blocks: [ArticleBlock] = []
        for p in pictures {
            guard let k = try? session.addPicture(p, isCover: false) else { continue }
            let img = ArticleImage(k: k, w: p.width, h: p.height, bh: p.blurhash)
            blocks.append(ArticleBlock(id: ArticleContract.newBlockId(), kind: .image(img)))
        }
        guard !blocks.isEmpty else { return }
        if let replacing, let fresh = blocks.first?.image {
            doc.perform("Replace Picture", caret: nil) { st in
                guard let i = st.blocks.firstIndex(where: { $0.id == replacing }), case .image(var img) = st.blocks[i].kind else { return }
                img.k = fresh.k
                img.w = fresh.w
                img.h = fresh.h
                img.bh = fresh.bh
                st.blocks[i].kind = .image(img)
            }
            if let row = rows["o:" + replacing], let v = row.content as? ArticleImageSegment {
                v.picture.image = nil
                if let b = doc.block(replacing)?.image { v.update(b) }
            }
            return
        }
        insertObjects(blocks, name: blocks.count == 1 ? "Insert Picture" : "Insert Pictures", at: caret)
    }

    func retryPicture(blockId: String) {
        guard let key = doc.block(blockId)?.image?.localKey else { return }
        session.retryPicture(key: key)
        refreshUploads()
    }

    func setCaption(_ id: String, _ text: String) {
        doc.applyFieldTyping(key: "cap:" + id) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }), case .image(var img) = st.blocks[i].kind else { return }
            img.cap = text.isEmpty ? nil : text
            st.blocks[i].kind = .image(img)
        }
    }

    func toggleWide(_ id: String) {
        doc.perform("Wide Picture", caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }), case .image(var img) = st.blocks[i].kind else { return }
            img.wide.toggle()
            st.blocks[i].kind = .image(img)
        }
        selectObject(id)
    }

    /// "Describe this picture for people who can't see it" (alt text, 300 max).
    func describePicture(_ id: String) {
        guard let img = doc.block(id)?.image else { return }
        askLine(title: "Describe this picture", message: "For people who can't see it.", text: img.alt ?? "",
                placeholder: "What the picture shows", max: ArticleContract.maxAltLength) { [weak self] value in
            self?.doc.perform("Describe Picture", caret: nil) { st in
                guard let i = st.blocks.firstIndex(where: { $0.id == id }), case .image(var img) = st.blocks[i].kind else { return }
                img.alt = value.isEmpty ? nil : value
                st.blocks[i].kind = .image(img)
            }
        }
    }

    /// A one-line question (system alert, glass on iOS 26), cleaned and cut to `max` scalars.
    func askLine(title: String, message: String?, text: String, placeholder: String, max: Int,
                 done: @escaping (String) -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = text
            field.placeholder = placeholder
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak alert] _ in
            var value = ArticleHygiene.stripRefused(alert?.textFields?.first?.text ?? "", allowNewline: false, allowTab: false)
                .trimmingCharacters(in: .whitespaces)
                .precomposedStringWithCanonicalMapping
            if value.unicodeScalars.count > max {
                value = String(String.UnicodeScalarView(value.unicodeScalars.prefix(max)))
            }
            done(value)
        })
        present(alert, animated: true)
    }

    // MARK: - Cover

    func pickCover() {
        var cfg = PHPickerConfiguration()
        cfg.filter = .images
        cfg.selectionLimit = 1
        cfg.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: cfg)
        let bridge = ArticlePickerBridge { [weak self] datas in
            guard let self, let data = datas.first else { return }
            Task { @MainActor [weak self] in
                guard let p = await Self.prepare([data]).first else {
                    ToastNotice.show("That picture couldn't be read.")
                    return
                }
                self?.setCover(p)
            }
        }
        pickerBridge = bridge
        picker.delegate = bridge
        present(picker, animated: true)
    }

    private func setCover(_ p: ArticlePreparedPicture) {
        guard let k = try? session.addPicture(p, isCover: true) else { return }
        let old = doc.state.cover
        var cover = ArticleCover(k: k, w: p.width, h: p.height, bh: p.blurhash, fx: nil, fy: nil, tint: p.tint)
        cover.cap = old?.cap
        cover.cr = old?.cr
        doc.perform(old == nil ? "Add Cover" : "Replace Cover", caret: nil) { st in st.cover = cover }
        (coverRow?.content as? ArticleCoverSegment)?.reload()
        if p.firstFrameOnly { ToastNotice.show("Only the first frame of a GIF is used") }
        // Wide or tall pictures: let the writer place the focus for the two frames at once.
        if let preview = p.preview, abs(CGFloat(p.width) / CGFloat(max(p.height, 1)) - 0.8) > 0.2 {
            presentFocus(image: preview, focus: cover.focus)
        }
    }

    func adjustCoverFocus() {
        guard let cover = doc.state.cover else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let image = await self.loadImage(cover.k, maxPixel: 1_600)
            guard let image else { return }
            self.presentFocus(image: image, focus: cover.focus)
        }
    }

    private func presentFocus(image: UIImage, focus: CGPoint) {
        // The words the two previews show: the card's and the reader's, as they will be published.
        let d = doc.makeDoc()
        let written = doc.state.sumEdited ? doc.state.sum.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let info = ArticleCoverPreviewInfo(
            title: d.title,
            summary: written.isEmpty ? ArticlePublishModel.autoSummary(d) : written,
            subtitle: written.isEmpty ? nil : written,
            mins: ArticleCodec.localStats(d).mins,
            rtl: d.dir == .rtl,
            tint: d.cover?.tint,
            channelName: context.channelName,
            pageColor: theme.palette.page,
            heroScale: min(theme.scale, 1.3))
        let vc = ArticleCoverFocusController(image: image, focus: focus, info: info) { [weak self] point in
            self?.doc.perform("Adjust Focus", caret: nil) { st in
                st.cover?.fx = (Double(point.x) * 1000).rounded() / 1000
                st.cover?.fy = (Double(point.y) * 1000).rounded() / 1000
            }
        }
        present(vc.inSheet(), animated: true)
    }

    func editCoverCaption() {
        guard let cover = doc.state.cover else { return }
        askLine(title: "Cover caption", message: nil, text: cover.cap ?? "", placeholder: "Add a caption",
                max: ArticleContract.maxCaptionLength) { [weak self] value in
            self?.doc.perform("Caption", caret: nil) { st in st.cover?.cap = value.isEmpty ? nil : value }
        }
    }

    func removeCover() {
        doc.perform("Remove Cover", caret: nil) { st in st.cover = nil }
    }

    // MARK: - X long press: Preview, Outline, Article info, Delete

    func closeMenuItems() -> [UIMenuElement] {
        var items: [UIMenuElement] = [
            UIAction(title: "Preview", image: UIImage(systemName: "eye")) { [weak self] _ in self?.showPreview() },
            UIAction(title: "Outline", image: ArticleEditorUI.icon("ic_outline", system: "list.bullet.indent")) { [weak self] _ in
                self?.showOutline()
            },
            UIAction(title: "Article info", image: UIImage(systemName: "info.circle")) { [weak self] _ in self?.showInfo() },
        ]
        if !session.readOnly {
            let title = session.mode == .edit ? "Discard changes" : "Delete draft"
            items.append(UIMenu(options: .displayInline, children: [
                UIAction(title: title, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    self?.confirmDelete()
                },
            ]))
        }
        return items
    }

    func showPreview() {
        flushToSession(now: true)
        let d = doc.makeDoc()
        let localImage: (String) -> URL? = { [weak self] key in self?.session.localFile(forKey: key) }
        let vc: UIViewController
        if let make = ArticleEditorHooks.makePreview {
            vc = make(d, context, localImage)
        } else {
            vc = ArticlePreviewController(doc: d, theme: theme, loader: { [weak self] k, px in await self?.loadImage(k, maxPixel: px) })
        }
        vc.modalPresentationStyle = .fullScreen
        present(vc, animated: true)
    }

    func showOutline() {
        view.endEditing(true)
        let outline = ArticleOutlineView(
            accent: Color(theme.accent),
            loadThumb: { [weak self] k in await self?.loadImage(k, maxPixel: 120) },
            onMove: { [weak self] id, dest in self?.outlineMove(id, to: dest) ?? [] },
            onDelete: { [weak self] id in self?.outlineDelete(id) ?? [] },
            onPick: { [weak self] id in
                self?.dismiss(animated: true) {
                    guard let self else { return }
                    if self.doc.block(id)?.isText == true {
                        self.setCaret(ArticleCaret(blockId: id, offset: 0))
                    } else {
                        self.selectObject(id)
                    }
                }
            },
            onClose: { [weak self] in self?.dismiss(animated: true) },
            items: ArticleOutlineItem.make(doc.state.blocks))
        let host = UIHostingController(rootView: outline)
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }

    private func outlineMove(_ id: String, to destination: Int) -> [ArticleOutlineItem] {
        guard let i = doc.index(of: id) else { return ArticleOutlineItem.make(doc.state.blocks) }
        let range = ArticleEdits.sectionRange(doc.state.blocks, at: i)
        doc.perform("Move", caret: nil) { st in
            ArticleEdits.move(&st.blocks, range: range, to: destination)
        }
        return ArticleOutlineItem.make(doc.state.blocks)
    }

    private func outlineDelete(_ id: String) -> [ArticleOutlineItem] {
        doc.perform("Delete", caret: nil) { st in st.blocks.removeAll { $0.id == id } }
        return ArticleOutlineItem.make(doc.state.blocks)
    }

    func showInfo() {
        let stats = session.stats ?? ArticleCodec.localStats(doc.makeDoc())
        let words = ArticleCodec.localStats(doc.makeDoc())
        let chars = ArticleValidator.countedScalars(doc.makeDoc())
        let message = "\(words.words.formatted()) words\n\(max(stats.mins, words.mins)) min read\n"
            + "\(chars.formatted()) of \(ArticleLimits.charsMax.formatted()) characters\n"
            + "\(doc.pictureCount) of \(ArticleLimits.imgsMax) pictures"
        let alert = UIAlertController(title: "Article info", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    func confirmDelete() {
        let edit = session.mode == .edit
        GlassConfirmDoor.show(title: edit ? "Discard changes?" : "Delete this draft?",
                              message: edit ? "The published article stays as it is." : "Its pictures will be deleted too.",
                              confirm: edit ? "Discard" : "Delete") { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.deleteDraft()
                    self.closing = true
                    self.view.endEditing(true)
                    self.dismiss(animated: true)
                } catch {
                    ToastNotice.show(ArticleError(error).text)
                }
            }
        }
    }

    // MARK: - Status, conflicts, read-only flows (4.3.7)

    func statusTapped() {
        if let c = session.conflict { return showConflict(c) }
        let failed = session.picturesFailed
        if !failed.isEmpty {
            for k in failed { session.retryPicture(key: k) }
            refreshUploads()
            refreshChrome()
        }
        if case .cantSave(let reason, let blockId) = session.status {
            if let blockId, reason?.jumpsToBlock == true { jump(to: blockId) }
            if let reason { ToastNotice.show(reason.text()) }
        }
        flushToSession(now: true)
        session.flushNow()
    }

    func jump(to blockId: String) {
        guard let b = doc.block(blockId) else { return }
        if b.isText {
            setCaret(ArticleCaret(blockId: blockId, offset: 0))
        } else {
            selectObject(blockId)
        }
    }

    func showConflict(_ c: ArticleConflict) {
        var when = "recently"
        if let at = c.savedAt {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .full
            when = f.localizedString(for: at, relativeTo: Date())
        }
        let from = c.dev ?? c.savedByName ?? "another device"
        GlassConfirmDoor.show(title: "This draft changed on another device", message: "Saved \(when) from \(from).",
                              confirm: "Open the newer one", cancel: "Later", confirmColor: .accentColor,
                              second: "Keep mine", onSecond: { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                do { try await self.session.resolveKeepMine() } catch { ToastNotice.show(ArticleError(error).text) }
            }
        }) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.resolveOpenNewer()
                    ToastNotice.show("Your version was kept as a copy in Drafts.")
                } catch {
                    ToastNotice.show(ArticleError(error).text)
                }
            }
        }
    }

    /// Another admin's draft, opened read only: a copy of my own to edit.
    func duplicateOthersDraft() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let copy = try await self.session.duplicateToEdit()
                self.replaceEditor(with: copy)
            } catch {
                ToastNotice.show(ArticleError(error).text)
            }
        }
    }

    /// ART_GONE while editing a published article: offer the text as a new article.
    func offerPublishAsNew() {
        publishHost?.dismiss(animated: true)
        GlassConfirmDoor.show(title: "This article was deleted.", message: "Publish your text as a new article?",
                              confirm: "Use as new article", cancel: "Not now", confirmColor: .accentColor) { [weak self] in
            guard let self, let aid = self.session.aid else { return }
            let wire = ArticleCodec.wireDoc(self.doc.makeDoc(), forPublish: false)
            Task { @MainActor in
                do {
                    let r = try await ArticleService.draftDuplicate(cid: self.context.cid, fromAid: aid, localId: ArticleService.newOpId(),
                                                                    opId: ArticleService.newOpId(), doc: wire)
                    let next = try await ArticleDraftSession.open(cid: self.context.cid, uid: self.session.uid, aid: r.aid)
                    self.replaceEditor(with: next)
                } catch {
                    ToastNotice.show(ArticleError(error).text)
                }
            }
        }
    }

    /// Closes this editor and opens another session in a fresh one.
    func replaceEditor(with next: ArticleDraftSession) {
        let ctx = context
        closing = true
        view.endEditing(true)
        let presenter = presentingViewController
        dismiss(animated: true) {
            ArticleEditor.present(session: next, context: ctx, from: presenter)
        }
    }

    // MARK: - Publish / Update (4.3.10)

    func publishTapped() {
        if let why = publishBlocker(waitForUploads: true) {
            island.shakePublish()
            Haptics.notify(.error)
            showTip(why)
            return
        }
        if session.mode == .edit, staleLiveSeen, !forceNextUpdate {
            GlassConfirmDoor.show(title: "Replace their changes?", message: "Your version will replace the one that is published now.",
                                  confirm: "Replace") { [weak self] in
                self?.forceNextUpdate = true
                self?.presentPublishSheet()
            }
            return
        }
        presentPublishSheet()
    }

    func presentPublishSheet() {
        flushToSession(now: true)
        view.endEditing(true)
        let d = doc.makeDoc()
        let stats = ArticleCodec.localStats(d)
        let model = ArticlePublishModel(title: d.title, channelName: context.channelName, accent: theme.accent, mins: stats.mins,
                                        autoSummary: ArticlePublishModel.autoSummary(d), summary: doc.state.sumEdited ? doc.state.sum : "",
                                        summaryEdited: doc.state.sumEdited, isUpdate: session.mode == .edit,
                                        showCoverNudge: d.cover == nil && !coverNudgeShown)
        coverNudgeShown = true
        model.followers = context.followers
        model.blocker = publishBlocker(waitForUploads: true)
        model.checkBlocker = { [weak self] in self?.publishBlocker(waitForUploads: true) }
        model.uploading = session.picturesWaiting
        model.checkUploading = { [weak self] in self?.session.picturesWaiting ?? 0 }
        model.coverTint = ArticleColor.hex(d.cover?.tint)
        model.coverFocus = d.cover?.focus ?? CGPoint(x: 0.5, y: 0.5)
        if let k = d.cover?.k {
            Task { @MainActor [weak self, weak model] in
                let img = await self?.loadImage(k, maxPixel: 1_200)
                model?.coverImage = img
            }
        }
        model.onPublish = { [weak self] in self?.runPublish() }
        model.onCancel = { [weak self, weak model] in
            model?.waitCancelled = true   // stops a publish still waiting for pictures
            self?.publishHost?.dismiss(animated: true)
        }
        model.onShow = { [weak self] id in
            self?.dismiss(animated: true) { self?.jump(to: id) }
        }
        model.onAddCover = { [weak self] in
            self?.dismiss(animated: true) { self?.pickCover() }
        }
        // The X's long-press items, also here (11.3). Each closes this sheet first.
        model.onPreview = { [weak self] in
            self?.dismiss(animated: true) { self?.showPreview() }
        }
        model.onInfo = { [weak self] in
            self?.dismiss(animated: true) { self?.showInfo() }
        }
        model.onDelete = { [weak self] in
            self?.dismiss(animated: true) { self?.confirmDelete() }
        }
        publishModel = model
        let host = UIHostingController(rootView: ArticlePublishSheet(model: model))
        if let sheet = host.sheetPresentationController {
            // Full height: the half-height sheet showed only the card, and Publish sat below the
            // fold. The sheet pins Publish at its bottom edge.
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        publishHost = host
        present(host, animated: true)
    }

    private func runPublish() {
        guard let model = publishModel, !model.publishing else { return }
        // A send from an earlier tap is still out (it ran past the deadline): wait for that one,
        // never a second post. The document is not handed over again while it is out.
        if publishTask != nil {
            model.publishing = true
            model.errorText = nil
            model.errorBlockId = nil
            publishHost?.isModalInPresentation = true
            sendPublish(model)
            return
        }
        // Something changed since the sheet opened (offline, a picture failed): grey the button and
        // show the reason instead of sending.
        if let why = publishBlocker(waitForUploads: true) {
            Haptics.notify(.error)
            model.blocker = why
            return
        }
        doc.setSummary(model.summary.trimmingCharacters(in: .whitespaces), edited: model.summaryEdited)
        // The document on screen, with the summary as the sheet shows it (R10).
        session.setDoc(doc.makeDoc())
        model.publishing = true
        model.errorText = nil
        model.errorBlockId = nil
        model.waitCancelled = false
        publishHost?.isModalInPresentation = true
        // Pictures still going up: Publish waits for them on the button ("Uploading 1 of 2") instead
        // of refusing the tap (owner 2026-12-03). Cancel stops the wait; the uploads carry on.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let why = await self.waitForUploads(model) {
                model.publishing = false
                model.uploadNote = nil
                self.publishHost?.isModalInPresentation = false
                if !model.waitCancelled {
                    Haptics.notify(.error)
                    model.blocker = why
                }
                return
            }
            model.uploadNote = nil
            // The landed pictures' references are in the editor's model now: hand it over again.
            self.session.setDoc(self.doc.makeDoc())
            self.sendPublish(model)
        }
    }

    /// Waits until every picture in the text has landed and the server draft exists. nil = go on;
    /// otherwise the reason to show ("" when the writer cancelled).
    private func waitForUploads(_ model: ArticlePublishModel) async -> String? {
        let total = session.picturesWaiting
        var draftTicks = 0
        while session.picturesWaiting > 0 || session.aid == nil {
            if model.waitCancelled || closing { return "" }
            if let why = publishBlocker(waitForUploads: true) { return why }
            let left = session.picturesWaiting
            if left > 0 {
                let all = max(total, left)
                model.uploadNote = all == 1 ? "Uploading picture" : "Uploading \(all - left + 1) of \(all)"
            } else {
                // A new draft's first server save is still on its way (it names the pictures' folder).
                draftTicks += 1
                if draftTicks > 75 { return "Still saving. Try again in a moment." }
                model.uploadNote = "Saving..."   // non-nil keeps Cancel usable while it waits
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return nil
    }

    /// How long the Publish button may spin. The call itself has its own 40 s limit
    /// (ArticleService.sendTimeout); this one ends the busy state whatever the network layer does.
    private static let publishDeadline: UInt64 = 30_000_000_000

    /// While a Publish / Update is out (it can run past the 30 s deadline), the text can't change:
    /// a late success closes the editor, and words typed meanwhile would be neither sent nor kept.
    private func lockForSend(_ locked: Bool) {
        guard !session.readOnly else { return }
        titleView.isEditable = !locked
        for seg in textSegments { seg.isEditable = !locked }
        if locked { view.endEditing(true) }
    }

    private func sendPublish(_ model: ArticlePublishModel) {
        let isEdit = session.mode == .edit
        let aid = session.aid
        let task: Task<Int, Error>
        if let running = publishTask {
            task = running
            DiagLog.add("ARTICLE# publish tap waits for the send already out")
        } else {
            let session = self.session
            let force = forceNextUpdate
            let silent = model.silent
            task = Task { @MainActor () async throws -> Int in
                if isEdit { return try await session.submitUpdate(force: force) }
                return try await session.publish(silent: silent)
            }
            publishTask = task
            lockForSend(true)
            DiagLog.add("ARTICLE# publish sent cid=\(context.cid.suffix(5)) edit=\(isEdit)")
        }
        publishAttempt += 1
        let attempt = publishAttempt

        // The deadline: the spinner stops and the reason shows; the send keeps going, and a late
        // answer still closes the editor (below). Tapping again waits for that same send.
        Task { @MainActor [weak self, weak model] in
            try? await Task.sleep(nanoseconds: Self.publishDeadline)
            guard let self, let model, self.publishAttempt == attempt, model.publishing, !self.closing else { return }
            DiagLog.add("ARTICLE# publish deadline: no answer in 30 s")
            model.publishing = false
            self.publishHost?.isModalInPresentation = false
            Haptics.notify(.error)
            model.errorText = "Publishing is taking too long. Check your connection and tap Publish again."
            model.errorBlockId = nil
        }

        Task { @MainActor [weak self] in
            let result: Result<Int, Error>
            do { result = .success(try await task.value) } catch { result = .failure(error) }
            guard let self else { return }
            if self.publishTask == task {
                self.publishTask = nil
                // A failed send gives the text back; a success closes the editor anyway.
                if case .failure = result { self.lockForSend(false) }
            }
            // Only the newest tap's waiter acts (a tap after the deadline waits for the same send):
            // one close, one onPublished, one error line.
            guard self.publishAttempt == attempt else { return }
            switch result {
            case .success(let rev):
                // Closes also when the answer arrives after the deadline.
                self.publishSucceeded(rev: rev, aid: aid, isEdit: isEdit, model: model)
            case .failure(let error):
                let e = ArticleError(error)
                DiagLog.add("ARTICLE# publish failed reason=\(e.reasonCode ?? "-")")
                model.publishing = false
                self.publishHost?.isModalInPresentation = false
                self.publishFailed(e, model: model)
            }
        }
    }

    /// The server took it: busy state off, the sheet and the editor close, the channel shows.
    private func publishSucceeded(rev: Int, aid: String?, isEdit: Bool, model: ArticlePublishModel) {
        Haptics.notify(.success)
        let published = doc.makeDoc()
        model.publishing = false
        model.errorText = nil
        let ctx = context
        DiagLog.add("ARTICLE# \(isEdit ? "updated" : "published") cid=\(ctx.cid.suffix(5)) rev=\(rev)")
        let done = { if let aid { ctx.onPublished?(aid, rev, published) } }
        // Closed by the writer while the answer was on its way: only tell the channel.
        guard !closing else { done(); return }
        closing = true
        publishHost?.isModalInPresentation = false
        view.endEditing(true)
        if let presenter = presentingViewController {
            // Takes the publish sheet and the editor away together.
            presenter.dismiss(animated: true) { done() }
        } else {
            publishHost?.dismiss(animated: false)
            dismiss(animated: true) { done() }
        }
    }

    private func publishFailed(_ e: ArticleError, model: ArticlePublishModel) {
        Haptics.notify(.error)
        switch e.reason {
        case .staleLive?:
            let name = (e.details["ebName"] as? String) ?? (e.details["byName"] as? String)
            staleLiveSeen = true
            forceNextUpdate = false
            let aid = session.aid
            let open = context.onOpenLive
            publishHost?.dismiss(animated: true)
            GlassConfirmDoor.show(title: "Updated while you were editing", message: ArticleReason.staleLive.text(name: name),
                                  confirm: "See their version", cancel: "Keep editing", confirmColor: .accentColor) {
                if let aid { open?(aid) }
            }
        case .gone?:
            // The session already turned read only and raised `.gone` (offer to publish as new).
            publishHost?.dismiss(animated: true)
        case .stale?, .takenOver?, .notAdmin?:
            if e.reason == .stale, session.conflict == nil {
                // No conflict to show: keep the sheet open with the reason, never close it silently.
                model.errorText = e.text
                model.errorBlockId = nil
                return
            }
            publishHost?.dismiss(animated: true)
            if e.reason == .stale, let c = session.conflict { showConflict(c) }
        default:
            model.errorText = e.text
            model.errorBlockId = (e.reason?.jumpsToBlock ?? false) ? e.blockId : nil
        }
    }
}
