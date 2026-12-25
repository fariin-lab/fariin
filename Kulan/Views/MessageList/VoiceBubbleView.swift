import Combine
import UIKit

// ===== A voice note, in UIKit =====
//
// ⛔ THIS IS THE SECOND ATTEMPT. The first (2026-08-25) shipped and was reverted the same night,
// and the reason is the most important thing in this file:
//
//   THE PLAY DISC MUST TAKE ITS TOUCH WITH A GESTURE RECOGNISER, NEVER AS A `UIControl`.
//
// A `UIControl` answers touch DELIVERY, and inside this list that is not the same thing as a tap.
// `UIScrollView.delaysContentTouches` holds `touchesBegan` back from subviews by design, and the
// list runs its own 0.2s long press with `cancelsTouchesInView` at the default — so a touch that
// did reach the control can still be taken away before it becomes `.touchUpInside`. The first tap
// on a settling list is exactly the one that loses, which is what he reported: "first play voice
// note won't play at all".
//
// `VoicePlayDiscControl` (recovered from `813b87fe`) already takes its tap with a recogniser, and
// the waveform always did — which is why the waveform never had the bug. Nothing here may go back
// to a control.
//
// ⚠️ PLAYBACK STATE IS NOT IN THE MODEL. It changes many times a second; a model carrying it would
// re-plan the row on every tick. This view subscribes to `VoiceNotePlayer` and repaints in place —
// no rect it draws depends on progress.

final class VoiceBubbleView: UIView {
    private let disc = VoicePlayDiscControl()
    private let wave = VoiceWaveformView()
    private let speedPill = UILabel()
    private let duration = UILabel()
    private let unreadDot = UIView()

    /// The disc's tap routes UP, like every other tap in this directory. `VoiceNotePlayer.toggle`
    /// takes a whole `Message`, and a view that reached for one would be a view holding app state.
    /// Seeking, scrubbing and the speed pill need only an id or a cid, so those are called directly.
    var onPlayToggle: () -> Void = {}

    private var bag = Set<AnyCancellable>()
    private var body: BubbleBody.VoiceBody?
    /// Kept because the waveform has two frames and `paint` chooses between them on playback state.
    /// Every other rect is applied once in `configure` and never asked for again.
    private var plan: VoicePlan?
    private var cid = ""
    private var tint: UIColor = .label
    /// Whether the pill and the narrow wave are what is on screen now. nil after a configure for a
    /// different note, so that note's first paint is applied as it is, never animated.
    private var shownRunning: Bool?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // ⚠️ The view itself passes touches through — the DISC and the WAVEFORM have their own
        // recognisers and must receive them, but everything else is paint.
        addSubview(disc)
        addSubview(wave)
        speedPill.textAlignment = .center
        speedPill.layer.cornerRadius = 11
        speedPill.clipsToBounds = true
        addSubview(speedPill)
        duration.isUserInteractionEnabled = false
        addSubview(duration)
        unreadDot.layer.cornerRadius = 3.5
        unreadDot.isUserInteractionEnabled = false
        addSubview(unreadDot)

        // Nothing to play while the bytes are still going up; the disc is already spinning.
        disc.onTap = { [weak self] in
            guard let self, self.body?.loading != true else { return }
            self.onPlayToggle()
        }
        wave.onSeek = { [weak self] fraction in
            guard let b = self?.body else { return }
            VoiceNotePlayer.shared.seek(fraction, id: b.messageId)
        }
        wave.onScrub = { active in
            // The list's reply-swipe yields to a scrub — the waveform is a no-reply zone while a
            // finger is on it.
            VoiceNotePlayer.shared.setScrubbing(active)
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedSpeed))
        speedPill.isUserInteractionEnabled = true
        speedPill.addGestureRecognizer(tap)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `onMaterial` says the bubble behind this note is the system blur rather than a flat colour.
    /// The disc uses it to decide whether it can be a blur too — see `VoicePlayDiscControl.usesBlur`.
    func configure(_ v: BubbleBody.VoiceBody, plan: VoicePlan, tint: UIColor,
                   onMaterial: Bool, cid: String, glass: Bool = false) {
        // A recycled cell showing another note starts from that note's own state, with no motion.
        // The SAME note reconfigured on screen (its upload just finished) may animate its flips.
        let sameNote = body?.messageId == v.messageId
        if !sameNote { shownRunning = nil }
        self.body = v
        self.cid = cid
        self.tint = tint

        self.plan = plan
        disc.frame = plan.disc
        disc.usesGlass = glass
        disc.usesBlur = onMaterial || glass
        disc.discTint = tint
        // The wave's frame is `paint`'s, not this method's: it depends on whether the speed pill is
        // on screen, which is playback state and changes without a reconfigure.
        wave.bars = v.bars
        // The bar count comes from the NARROW rect (pill on screen) at both widths, so the pill's
        // arrival slides the same bars closer instead of re-bucketing them into a different shape
        // (see `applyRunning`), and the narrow wave still keeps its 4 pt per bar.
        wave.bucketWidth = min(plan.wave.width, plan.waveWithSpeed.width)
        wave.playedColor = tint
        wave.unplayedColor = tint.withAlphaComponent(0.35)
        // ⚠️ THE TRANSFORM COMES OFF BEFORE THE FRAME GOES ON. `flashSpeedPill` scales this label, and
        // setting a frame on a view with a live transform is undefined — a reconfigure landing mid
        // press (a scroll, a playback tick) would bake the squeeze into the geometry. Clearing it
        // first cancels the flash instead, which is the harmless half of the trade.
        speedPill.transform = .identity
        speedPill.frame = plan.speedPill
        duration.frame = plan.duration
        // The TEXT is `paint`'s now, not this method's — it counts while the note runs. Setting it
        // here as well would show the full length for one frame on every reconfigure, which is
        // every scroll tick that recycles this cell.
        unreadDot.frame = plan.unreadDot
        unreadDot.backgroundColor = BubblePalette.accent

        subscribe()
        paint(animated: sameNote && window != nil)
    }

    /// One subscription for the whole view, rebuilt on every configure so a recycled cell never
    /// keeps the previous note's.
    private func subscribe() {
        bag.removeAll()
        let player = VoiceNotePlayer.shared
        // ⚠️ `receive(on:)` IS LOAD-BEARING. `objectWillChange` fires BEFORE the value changes, so
        // painting synchronously would read the state we are being told is about to be replaced.
        // Hopping to the next runloop turn means `paint` reads the new one.
        player.objectWillChange
            // DispatchQueue.main, not RunLoop.main - owner audit 2026-10-06 chat #81. RunLoop.main
            // delivers in the default mode only, so while a finger scrolled the list (tracking
            // mode) nothing painted and the progress froze, then jumped. The main queue runs in
            // every mode and still hops to the next turn, so the load-bearing delay above stays.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.paintIfChanged() }
            .store(in: &bag)
    }

    /// Everything `paint` reads from the player for THIS note. The player publishes its progress
    /// 20 times a second, and every voice row in the chat heard it.
    private struct PaintState: Equatable {
        var playing: Bool, loading: Bool, failed: Bool, heard: Bool
        var progress: Double, rate: Float
    }
    private var painted: PaintState?

    private func paintState() -> PaintState? {
        guard let b = body else { return nil }
        let p = VoiceNotePlayer.shared
        return PaintState(playing: p.isPlaying(b.messageId), loading: p.isLoading(b.messageId),
                          failed: p.loadFailed(b.messageId), heard: PlayedVoice.shared.ids.contains(b.messageId),
                          progress: p.progress(for: b.messageId), rate: p.rate(for: cid))
    }

    /// ⛔ A TICK FOR ANOTHER NOTE PAINTS NOTHING HERE (perf audit 2026-11-11 L8): every row ran the
    /// whole `paint`, label writes included, 20 times a second while any note played. Now a row
    /// repaints only when its own note's state moved.
    private func paintIfChanged() {
        guard paintState() != painted else { return }
        // A player change on a note that is on screen may animate; `configure` (build, recycle,
        // scroll) never does.
        paint(animated: window != nil)
    }

    /// Playback → the disc's glyph, the waveform's progress, the speed label. No geometry.
    /// `animated` only affects the moments when something appears or goes; the 20 Hz progress
    /// ticks change nothing that animates.
    private func paint(animated: Bool = false) {
        guard let b = body else { return }
        painted = paintState()
        let player = VoiceNotePlayer.shared
        // ⛔ A NOTE THAT IS PLAYING IS NOT UPLOADING (owner 2026-10-27: "I hear the voice but the
        // loading keeps spinning"). The row can still carry the upload flag from the snapshot that
        // first drew it while the player already has the real file; whatever the player is doing
        // with this note wins over that flag.
        let inPlayer = player.isPlaying(b.messageId) || player.progress(for: b.messageId) > 0
        let uploading = b.loading && !inPlayer
        disc.showsPause = player.isPlaying(b.messageId) && !uploading
        // The upload's spinner and the player's are the same spinner: there is nothing to play
        // until the bytes land, and the disc is the one place that says so.
        // Busy → ready cross-fades when this paint may animate (see `setBusy`); going busy is instant.
        disc.setBusy(uploading || player.isLoading(b.messageId), animated: animated)
        disc.showsFailed = !disc.isBusy && player.loadFailed(b.messageId)
        let progress = player.progress(for: b.messageId)
        wave.progress = progress

        // ⛔ THE DURATION COUNTS — owner, 2026-09-02: "when i click play Duration is not runing".
        //
        // It was set once, in `configure`, from the plan's pre-formatted total. `configure` runs
        // when the row is built or recycled and never again, so the label showed how long the note
        // is and went on showing it for the whole of playback. Nothing was broken in the player:
        // the waveform beside it was already reading the same progress on the same repaint.
        //
        // ⚠️ THE LABEL'S RECT IS NOT RE-MEASURED, and it does not need to be. The plan sizes it
        // against the TOTAL, and elapsed time is by definition never longer than the total — so
        // "0:04" always fits a box measured for "0:11", and "9:59" fits one measured for "10:00".
        // ⚠️ THAT HOLDS ONLY WITH TABULAR DIGITS, which the plan's font sets. With the default
        // proportional ones "0:04" is wider than "0:11" and drew as "0:..." (owner, 2026-09-28).
        // A label that re-measured itself would move the unread dot beside it on every tick.
        //
        // At rest it is the total again, which is what a voice note says before you play it.
        let elapsed = Int((Double(b.durationSeconds) * progress).rounded(.down))
        duration.attributedText = progress > 0
            ? NSAttributedString(string: String(format: "%d:%02d", elapsed / 60, elapsed % 60),
                                 attributes: plan?.durationAttrs ?? [:])
            : plan?.durationAttr
        // ⛔ THE SPEED PILL ONLY EXISTS ONCE THE NOTE IS RUNNING — his order, 2026-08-27, off a
        // side-by-side: a permanent "1x" was spending 40pt of a bubble whose waveform is the point.
        // "Running" is playing OR part-heard, so pausing halfway does not make the control vanish
        // under the finger that just used it.
        //
        // ⚠️ THE BUBBLE DOES NOT RESIZE. Only the waveform inside it does, between two rects the
        // PLAN supplies. The rule this file states about the unread dot — reserve the slot, never
        // change geometry on playback — is about the row's measured size, and that is a constant
        // here for a given row width. Nothing outside the bubble can move.
        let running = player.isPlaying(b.messageId) || player.progress(for: b.messageId) > 0
        applyRunning(running, animated: animated)
        // The dot is live, not planned: its slot is reserved either way, so hiding it the moment
        // this note is heard costs no layout. Playing it at all counts as hearing it.
        // ⛔ AND ONCE HEARD IT STAYS HIDDEN. `b.unplayed` is baked into the body when the model is
        // built and `PlayedVoice` publishes nothing this list observes, so the flag never goes
        // stale-to-false while the chat is open. Both LIVE conditions, meanwhile, go false the
        // instant playback completes — the engine clears the progress and the paused position — so
        // the dot popped straight back onto the note the user had just listened to all the way
        // through, and stayed there until the chat was closed and reopened.
        //
        // `PlayedVoice` is the truth and it is already written at the moment of playing, so ask it
        // rather than the snapshot. Cheap: an in-memory set lookup, on a view that is already
        // re-reading live player state on every repaint.
        // The id set alone answers it. `isUnplayed` also carries an "older than the newest played
        // note" fallback for history whose ids have been trimmed, and that half is already baked
        // into `b.unplayed` at build time — this only needs the part that changes while the chat is
        // open, which is the note that was just heard.
        let heard = PlayedVoice.shared.ids.contains(b.messageId)
        let dotHidden = !b.unplayed || heard || player.isPlaying(b.messageId)
            || player.progress(for: b.messageId) > 0
        // On the first play the dot fades out (0.2 s) rather than vanishing, as the SwiftUI bubble
        // did. Only that edge animates; a configure (recycle) sets it at once, alpha restored.
        unreadDot.setShownFading(!dotHidden, animated: animated && dotHidden)

        let rate = player.rate(for: cid)
        speedPill.attributedText = NSAttributedString(
            string: rate == 1 ? "1x" : String(format: "%.1fx", rate),
            attributes: [.font: UIFont.systemFont(ofSize: 11, weight: .bold),
                         .foregroundColor: tint])
        speedPill.backgroundColor = tint.withAlphaComponent(0.12)
    }

    /// The speed pill arrives and the wave gives up its space, or the reverse when the note ends.
    ///
    /// Animated only when the state FLIPS on a note that is on screen: the pill fades and grows in
    /// (0.2 s, the reference app's beat for a control appearing in a voice bubble) while the wave's
    /// frame eases to its narrower rect. The wave redraws at its final size and the layer stretches
    /// that drawing through the move, which reads as the bars sliding together, because the bar
    /// count is the same at both widths (`bucketWidth`). Reduce Motion keeps only the fade.
    private func applyRunning(_ running: Bool, animated: Bool) {
        guard let p = plan else {
            speedPill.isHidden = !running
            return
        }
        let target = running ? p.waveWithSpeed : p.wave
        guard running != shownRunning else {
            // No flip. Only a reconfigure can have moved the rects (a new row width); an animation
            // in flight already has `target` as its model value, so this leaves it alone.
            if wave.frame != target { wave.frame = target }
            return
        }
        let first = shownRunning == nil
        shownRunning = running
        guard animated, !first else {
            speedPill.layer.removeAllAnimations()
            wave.layer.removeAllAnimations()
            speedPill.alpha = 1
            speedPill.isHidden = !running
            wave.frame = target
            return
        }
        let reduce = UIAccessibility.isReduceMotionEnabled
        let small = CGAffineTransform(scaleX: 0.6, y: 0.6)
        if running, speedPill.isHidden {
            speedPill.alpha = 0
            if !reduce { speedPill.transform = small }
            speedPill.isHidden = false
        }
        if reduce { wave.frame = target }
        UIView.animate(withDuration: 0.2, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.speedPill.alpha = running ? 1 : 0
            self.speedPill.transform = (running || reduce) ? .identity : small
            if !reduce { self.wave.frame = target }
        } completion: { [weak self] _ in
            // Hidden only if nothing has brought it back meanwhile (a quick replay, or this cell now
            // showing another note that is not running either).
            guard let self, self.shownRunning == false else { return }
            self.speedPill.isHidden = true
            self.speedPill.alpha = 1
            self.speedPill.transform = .identity
        }
    }

    @objc private func tappedSpeed() {
        VoiceNotePlayer.shared.cycleRate(cid: cid)
        paint()
        flashSpeedPill()
    }

    /// ⛔ THE PILL HAS TO ANSWER THE FINGER — his screenshot, 2026-08-27: "when I click 1x there's no
    /// animation, the user never feels the touch."
    ///
    /// It is a `UILabel` with a tap recogniser, not a control, so it inherits none of the press
    /// feedback a button would give for free. The text changing from 1x to 1.5x is the only thing
    /// that happens, and on a pill this small that reads as nothing happening at all — especially on
    /// the second tap, where 1.5x and 2.0x are the same width and the glyphs barely move.
    ///
    /// A press-in / spring-out on the pill itself, which is what a system button does: down fast so
    /// it lands under the finger that is still on screen, back on a spring so it feels sprung rather
    /// than snapped. The background lifts for the same beat, because scale alone is easy to miss on
    /// something 40pt wide. `beginFromCurrentState` so a quick second tap re-launches from wherever
    /// the first one had got to instead of jumping back to full size first.
    private func flashSpeedPill() {
        let lifted = speedPill.backgroundColor
        UIView.animate(withDuration: 0.09, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.speedPill.transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
            self.speedPill.backgroundColor = lifted?.withAlphaComponent(0.30)
        } completion: { _ in
            UIView.animate(withDuration: 0.28, delay: 0,
                           usingSpringWithDamping: 0.55, initialSpringVelocity: 0.6,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.speedPill.transform = .identity
                self.speedPill.backgroundColor = lifted
            }
        }
    }

    /// ⛔ WHEN ONE OF THESE THREE LAST TOOK A TOUCH — his report: keyboard up, tap Play (or the 1×
    /// pill), and the keyboard closes.
    ///
    /// THE CAUSE IS NOT THE AUDIO STACK, which is where the two previous attempts looked. The proof
    /// is the speed pill: `cycleRate` sets a number and repaints, it never opens a session, never
    /// changes the category and never touches proximity monitoring — and it closes the keyboard just
    /// the same. What Play and 1× actually have in common is that they are both TAPS ON THE
    /// CONVERSATION, and the conversation has a tap-to-dismiss gesture across the whole of it.
    ///
    /// That gesture is simultaneous, so it fires for a tap that was meant for something inside a
    /// bubble as readily as for one on the wallpaper, and it cannot see what the tap was for. The
    /// composer bar hit the identical problem when the UIKit bar replaced the SwiftUI one — tapping
    /// the field for Paste closed the keyboard — and the answer there is the one used here: the view
    /// that RECEIVES the touch leaves a timestamp, and the deferred dismissal declines when it finds
    /// a fresh one.
    ///
    /// ⚠️ STAMPED IN `hitTest` RATHER THAN IN THE TAP HANDLER, and that is what makes it sound. A
    /// hit test happens while the touch is being delivered, which is strictly before any gesture on
    /// any view can recognise it, so the stamp is always there to be read. A handler fires from
    /// gesture recognition, and two recognisers on one touch have no guaranteed order between them.
    static let controlTouch = TouchClock()

    /// ⛔ DID ONE OF THE THREE CONTROLS JUST TAKE A TOUCH — his report, 2026-08-28: tapping Play,
    /// Pause or the speed pill a few times in a row leaves a heart on the message.
    ///
    /// It is the SAME shape of bug as the keyboard one above, one gesture further out: double-tap to
    /// react is recognised across the whole conversation, it cannot see what a tap was for, and two
    /// taps on Play are indistinguishable to it from two taps on the note. Play/Pause is a control
    /// people press repeatedly by its nature — that is what a pause button is for — so the collision
    /// is not an edge case, it is the normal way the control gets used.
    ///
    /// The window is a touch wider than the keyboard one: a double tap is two touches with a gap
    /// between them, and the recogniser only fires after waiting to see whether a third is coming, so
    /// the stamp being read here is already several hundred milliseconds old by then.
    ///
    /// Reacting to a voice note still works — on the note itself, which is the duration, the mic mark,
    /// the timestamp and the bubble around them — and the long-press bar reaches it from anywhere.
    static func controlTookTouchRecently(within: TimeInterval = 0.75) -> Bool {
        Date().timeIntervalSince(controlTouch.last) < within
    }

    /// The disc and the waveform own their touches; everything else lets them through so the
    /// bubble's own long press and reply swipe still work over the rest of the note.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // A pill fading out (alpha already 0 in the model) no longer takes the touch.
        for v in [disc, wave, speedPill] where !v.isHidden && v.alpha > 0.01 {
            let local = convert(point, to: v)
            if v.bounds.contains(local) {
                // A nil event is a layout-time query, not a finger; only a real touch is stamped.
                if event != nil { VoiceBubbleView.controlTouch.last = Date() }
                return v.hitTest(local, with: event) ?? v
            }
        }
        return nil
    }

    func prepareForReuse() {
        bag.removeAll()
        body = nil
        wave.progress = 0
        disc.showsPause = false
        disc.isBusy = false
        disc.showsFailed = false
    }
}
