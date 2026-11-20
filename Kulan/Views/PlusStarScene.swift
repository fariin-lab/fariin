// No longer used (owner 2026-11-20): the Plus page header draws the vector star in PlusHeaderArt.
import SwiftUI
import UIKit
import SceneKit
import CoreMotion

// FARIIN PLUS, THE 3D STAR (owner 2026-11-20: the old flat header "looks basic"). The Plus page's
// header star as a real 3D object: our shooting-star badge (asset ic_plus_badge, traced below from
// its SVG) extruded with a small bevel, in the Plus blue with a glossy metal finish lit by a soft
// studio environment, so the highlight slides across it as it turns.
//
// Motion: a one-time spin in on first show, a slow sway with a full turn now and then while
// nobody touches it, a sideways drag spins it and it springs back to rest (a hard flick makes a
// full turn), a tap gives it a turn, and tilting the phone leans it a little. Small soft dots
// drift out from it and fade before they reach the frame's edge.
//
// No hard edges: the view and the scene are fully transparent, the dots fade to nothing well
// inside the frame, and the glow behind (drawn in SwiftUI) is a radial gradient that is clear
// long before its frame ends.
// Reduce Motion: a still star at a slight angle, no dots, no tilt, no gestures.
// Cost: renders only while the page is in front and the header is on screen.

/// SwiftUI wrapper. `active`: the page is in front and the header is visible.
struct PlusStarScene: UIViewRepresentable {
    var active: Bool
    var still: Bool
    var dark: Bool
    /// False once the intro has played for this header: a list row rebuilt after a long scroll
    /// must not spin in again.
    var intro: Bool = true
    var onIntro: (() -> Void)? = nil

    func makeUIView(context: Context) -> PlusStarSceneView {
        PlusStarSceneView(still: still, dark: dark)
    }

    func updateUIView(_ view: PlusStarSceneView, context: Context) {
        view.wantsIntro = intro
        view.onIntro = onIntro
        view.update(active: active, still: still, dark: dark)
    }

    static func dismantleUIView(_ view: PlusStarSceneView, coordinator: Coordinator) {
        view.shutDown()
    }
}

/// Hosts the SceneKit view and turns touches and device tilt into inputs for the rig.
final class PlusStarSceneView: UIView {
    private let sceneView = SCNView(frame: .zero, options: nil)
    private let rig: PlusStarRig
    private let motion = CMMotionManager()
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    private var pan: UIPanGestureRecognizer?
    private var tap: UITapGestureRecognizer?
    private var still: Bool
    private var dark: Bool
    private var active = false
    private var introPlayed = false
    var wantsIntro = true
    var onIntro: (() -> Void)?

    init(still: Bool, dark: Bool) {
        self.still = still
        self.dark = dark
        self.rig = PlusStarRig(still: still, dark: dark)
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        accessibilityElementsHidden = true

        sceneView.backgroundColor = .clear
        sceneView.isOpaque = false
        sceneView.antialiasingMode = .multisampling4X
        sceneView.preferredFramesPerSecond = 60
        sceneView.autoenablesDefaultLighting = false
        sceneView.isUserInteractionEnabled = false
        sceneView.scene = rig.scene
        sceneView.pointOfView = rig.cameraNode
        sceneView.delegate = rig
        sceneView.isPlaying = false
        addSubview(sceneView)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
        self.pan = pan
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
        self.tap = tap
        pan.isEnabled = !still
        tap.isEnabled = !still
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        motion.stopDeviceMotionUpdates()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        sceneView.frame = bounds
        rig.fit(height: bounds.height)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refresh()
    }

    func update(active: Bool, still: Bool, dark: Bool) {
        if dark != self.dark {
            self.dark = dark
            rig.setDark(dark)
        }
        if still != self.still {
            self.still = still
            rig.setStill(still)
            pan?.isEnabled = !still
            tap?.isEnabled = !still
        }
        self.active = active
        refresh()
    }

    func shutDown() {
        active = false
        refresh()
    }

    /// Plays only while it can be seen; Reduce Motion never plays.
    private func refresh() {
        let run = active && !still && window != nil
        if sceneView.isPlaying != run { sceneView.isPlaying = run }
        if run {
            if !introPlayed {
                introPlayed = true
                if wantsIntro {
                    rig.playIntro()
                    let done = onIntro
                    DispatchQueue.main.async { done?() }
                } else {
                    rig.skipIntro()
                }
            }
            startTilt()
        } else {
            stopTilt()
        }
    }

    private func startTilt() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30.0
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let a = data?.attitude else { return }
            self.rig.feedTilt(pitch: Float(a.pitch), roll: Float(a.roll))
        }
    }

    private func stopTilt() {
        if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
        rig.resetTilt()
    }

    /// Only a mostly sideways drag turns the star; an up/down drag stays with the page's scroll.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if let p = g as? UIPanGestureRecognizer, p === pan {
            let v = p.velocity(in: self)
            return abs(v.x) > abs(v.y) * 1.2
        }
        return super.gestureRecognizerShouldBegin(g)
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began, .changed:
            rig.drag(dx: Float(t.x), dy: Float(t.y))
        case .ended, .cancelled, .failed:
            let v = g.velocity(in: self)
            rig.release(dx: Float(t.x), dy: Float(t.y), vx: Float(v.x), vy: Float(v.y))
            if abs(v.x) > 700 { haptic.impactOccurred(intensity: 0.6) }
        default:
            break
        }
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        let x = g.location(in: self).x
        rig.nudge(direction: x < bounds.midX ? -1 : 1)
        haptic.impactOccurred(intensity: 0.5)
    }
}

/// The scene and its motion. Inputs arrive on the main thread; the motion runs on SceneKit's
/// render thread in `renderer(_:updateAtTime:)`. The two meet only through `lock`.
final class PlusStarRig: NSObject, SCNSceneRendererDelegate {
    let scene = SCNScene()
    let cameraNode = SCNNode()
    private let tiltNode = SCNNode()       // device tilt and finger pitch
    private let spinNode = SCNNode()       // yaw: sway, turns, finger
    private let starNode = SCNNode()       // the star itself: float and intro scale
    private let dotsNode = SCNNode()
    private let dots: SCNParticleSystem
    private let faceMaterial: SCNMaterial
    private let sideMaterial: SCNMaterial

    /// The star's width in scene units (the SVG's 24-unit box, the star spans about 22).
    private static let starWidth: Float = 22
    /// How wide the star is drawn on screen, in points.
    private static let starPoints: Float = 148
    private static let fov: Float = 30
    private static let twoPi = Float.pi * 2

    // MARK: Inputs (main thread writes, render thread reads; guarded by `lock`)
    private let lock = NSLock()
    private var inDragging = false
    private var inDrag = SIMD2<Float>(0, 0)
    private var inRelease: SIMD2<Float>?
    private var inNudge: Float = 0
    private var inTilt = SIMD2<Float>(0, 0)
    private var inIntro = false
    /// Reduce Motion: the render loop leaves the still pose alone.
    private var inStill = false

    // Main thread only: a slowly following baseline so holding the phone at any angle is "level".
    private var tiltBase: SIMD2<Float>?

    // MARK: Render thread only
    private var lastTime: TimeInterval = 0
    private var clock: Double = 0
    private var yaw: Float = 0
    private var yawVel: Float = 0
    private var yawRest: Float = 0
    private var pitch: Float = 0
    private var pitchVel: Float = 0
    private var dragging = false
    private var dragBase: Float = 0
    private var pitchBase: Float = 0
    private var swayBlend: Float = 1
    private var swayPhase: Double = 0
    private var tilt = SIMD2<Float>(0, 0)
    private var quiet: Double = 0
    private var nextTurnSign: Float = 1
    private var turnStart: Double?
    private var turnSign: Float = 1
    private static let turnLength: Double = 1.9
    private var introSpinStart: Double?
    private var introScaleStart: Double?
    private var waitingForIntro: Bool

    init(still: Bool, dark: Bool) {
        faceMaterial = PlusStarRig.makeFaceMaterial()
        sideMaterial = PlusStarRig.makeSideMaterial()
        dots = PlusStarRig.makeDots(dark: dark)
        waitingForIntro = !still
        super.init()
        buildScene(dark: dark)
        setStill(still)
    }

    // MARK: Building

    private func buildScene(dark: Bool) {
        scene.background.contents = UIColor.clear
        scene.lightingEnvironment.contents = PlusStarRig.studioImage()
        scene.lightingEnvironment.intensity = dark ? 1.35 : 1.5

        let camera = SCNCamera()
        camera.fieldOfView = CGFloat(PlusStarRig.fov)
        camera.zNear = 1
        camera.zFar = 400
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0, 64)
        scene.rootNode.addChildNode(cameraNode)

        // Key light from the upper left, in front.
        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 900
        key.light?.color = UIColor.white
        key.eulerAngles = SCNVector3(-0.65, -0.45, 0)
        scene.rootNode.addChildNode(key)

        // A cool rim from behind on the right: it catches the bevel as the star turns.
        let rim = SCNNode()
        rim.light = SCNLight()
        rim.light?.type = .directional
        rim.light?.intensity = 650
        rim.light?.color = UIColor(red: 0.72, green: 0.87, blue: 1, alpha: 1)
        rim.eulerAngles = SCNVector3(-0.35, Float.pi - 0.7, 0)
        scene.rootNode.addChildNode(rim)

        // Soft fill so the lower faces never go black.
        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light?.type = .ambient
        fill.light?.intensity = 140
        fill.light?.color = UIColor(red: 0.80, green: 0.90, blue: 1, alpha: 1)
        scene.rootNode.addChildNode(fill)

        let geometry = PlusStarRig.makeStarGeometry()
        // SCNShape's elements: front, back, sides, front bevel, back bevel.
        geometry.materials = [faceMaterial, faceMaterial, sideMaterial, faceMaterial, faceMaterial]
        starNode.geometry = geometry

        scene.rootNode.addChildNode(tiltNode)
        tiltNode.addChildNode(spinNode)
        spinNode.addChildNode(starNode)
        scene.rootNode.addChildNode(dotsNode)
    }

    /// The badge's three pieces, from ic_plus_badge.svg (24 x 24 box), centred, y pointing up.
    private static func starPath() -> UIBezierPath {
        let pieces: [[CGPoint]] = [
            [CGPoint(x: 9.31, y: 4.52), CGPoint(x: 11.16, y: 8.07), CGPoint(x: 6.84, y: 9.24)],
            [CGPoint(x: 1.00, y: 12.00), CGPoint(x: 23.00, y: 5.62), CGPoint(x: 5.53, y: 12.92),
             CGPoint(x: 19.98, y: 8.88), CGPoint(x: 6.04, y: 15.07), CGPoint(x: 15.61, y: 12.47),
             CGPoint(x: 3.18, y: 19.48), CGPoint(x: 4.69, y: 14.86)],
            [CGPoint(x: 9.73, y: 16.96), CGPoint(x: 13.93, y: 14.52), CGPoint(x: 16.45, y: 19.56)],
        ]
        // The pieces span x 1...23 and y 4.52...19.56.
        let cx: CGFloat = 12, cy: CGFloat = 12.04
        let path = UIBezierPath()
        for piece in pieces {
            for (i, p) in piece.enumerated() {
                let q = CGPoint(x: p.x - cx, y: cy - p.y)
                if i == 0 { path.move(to: q) } else { path.addLine(to: q) }
            }
            path.close()
        }
        return path
    }

    private static func makeStarGeometry() -> SCNShape {
        let shape = SCNShape(path: starPath(), extrusionDepth: 2.2)
        // Small bevel: the tails taper to fine points, a larger radius would fold over them.
        shape.chamferRadius = 0.12
        shape.chamferMode = .both
        return shape
    }

    private static func plusBlue(_ brightness: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat(0x05) / 255 * brightness, green: CGFloat(0x90) / 255 * brightness,
                blue: CGFloat(0xF7) / 255 * brightness, alpha: 1)
    }

    /// The faces: the Plus blue as a glossy coated metal, so it mirrors the soft studio around it.
    private static func makeFaceMaterial() -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = plusBlue()
        m.metalness.contents = NSNumber(value: 0.55)
        m.roughness.contents = NSNumber(value: 0.24)
        m.clearCoat.contents = NSNumber(value: 0.85)
        m.clearCoatRoughness.contents = NSNumber(value: 0.06)
        // A touch of its own colour so the faces turned away stay blue, not grey.
        m.emission.contents = plusBlue()
        m.emission.intensity = 0.10
        return m
    }

    /// The extruded sides: a deeper blue, a little rougher, so the outline reads in 3D.
    private static func makeSideMaterial() -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = plusBlue(0.72)
        m.metalness.contents = NSNumber(value: 0.5)
        m.roughness.contents = NSNumber(value: 0.32)
        m.emission.contents = plusBlue(0.6)
        m.emission.intensity = 0.08
        return m
    }

    /// A soft studio (latitude-longitude image): a bright sky, a cool horizon, a dark floor and
    /// two soft light panels, which give the moving highlights on the star.
    private static func studioImage() -> UIImage {
        let size = CGSize(width: 512, height: 256)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            let colors = [
                UIColor(red: 1.00, green: 1.00, blue: 1.00, alpha: 1).cgColor,
                UIColor(red: 0.78, green: 0.89, blue: 1.00, alpha: 1).cgColor,
                UIColor(red: 0.42, green: 0.58, blue: 0.80, alpha: 1).cgColor,
                UIColor(red: 0.10, green: 0.16, blue: 0.30, alpha: 1).cgColor,
                UIColor(red: 0.03, green: 0.05, blue: 0.10, alpha: 1).cgColor,
            ] as CFArray
            let stops: [CGFloat] = [0, 0.3, 0.5, 0.66, 1]
            if let g = CGGradient(colorsSpace: space, colors: colors, locations: stops) {
                cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let panel = [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray
            if let g = CGGradient(colorsSpace: space, colors: panel, locations: [0, 1]) {
                for (x, y, r) in [(0.30, 0.32, 54.0), (0.74, 0.40, 40.0)] {
                    let c = CGPoint(x: size.width * x, y: size.height * y)
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c,
                                          endRadius: CGFloat(r), options: [])
                }
            }
        }
    }

    /// A soft round dot: bright middle, clear edge.
    private static func dotImage() -> UIImage {
        let side: CGFloat = 64
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
            let colors = [UIColor.white.cgColor,
                          UIColor.white.withAlphaComponent(0.45).cgColor,
                          UIColor.white.withAlphaComponent(0).cgColor] as CFArray
            guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors,
                                     locations: [0, 0.3, 1]) else { return }
            let c = CGPoint(x: side / 2, y: side / 2)
            ctx.cgContext.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c,
                                             endRadius: side / 2, options: [])
        }
    }

    private static func dotColor(dark: Bool) -> UIColor {
        dark ? UIColor(red: 0.42, green: 0.74, blue: 1, alpha: 1) : plusBlue()
    }

    /// Small dots born on a ring around the star, drifting outward, gone before the frame's edge:
    /// furthest reach is 7 + 2.2 x 3.8, about 15.4 units; the frame's half height is about 17.
    private static func makeDots(dark: Bool) -> SCNParticleSystem {
        let p = SCNParticleSystem()
        p.loops = true
        p.birthRate = 14
        p.emissionDuration = 1
        p.warmupDuration = 3            // already a field of dots when the page opens
        p.particleLifeSpan = 3
        p.particleLifeSpanVariation = 0.8
        p.emitterShape = SCNSphere(radius: 7)
        p.birthLocation = .surface
        p.birthDirection = .surfaceNormal
        p.particleVelocity = 1.5
        p.particleVelocityVariation = 0.7
        p.particleSize = 0.5
        p.particleSizeVariation = 0.28
        p.particleImage = dotImage()
        p.particleColor = dotColor(dark: dark)
        p.particleColorVariation = SCNVector4(0.02, 0.1, 0.15, 0)
        p.blendMode = .alpha
        p.isLightingEnabled = false
        p.isAffectedByGravity = false
        p.sortingMode = .none
        // Fade in fast, hold, then fade out completely by the end of the life (= the distance).
        let fade = CAKeyframeAnimation()
        fade.values = [0, 0.9, 0.7, 0].map { NSNumber(value: $0) }
        fade.keyTimes = [0, 0.15, 0.55, 1].map { NSNumber(value: $0) }
        p.propertyControllers = [.opacity: SCNParticlePropertyController(animation: fade)]
        return p
    }

    // MARK: Settings (main thread)

    func setDark(_ dark: Bool) {
        dots.particleColor = PlusStarRig.dotColor(dark: dark)
        scene.lightingEnvironment.intensity = dark ? 1.35 : 1.5
    }

    /// Reduce Motion: a still star at a slight angle, no dots.
    func setStill(_ still: Bool) {
        lock.lock(); inStill = still; lock.unlock()
        if still {
            dotsNode.removeAllParticleSystems()
            starNode.scale = SCNVector3(1, 1, 1)
            starNode.position = SCNVector3(0, 0, 0)
            spinNode.eulerAngles = SCNVector3(0, -0.34, 0)
            tiltNode.eulerAngles = SCNVector3(0.1, 0, 0)
        } else {
            if dotsNode.particleSystems?.isEmpty ?? true {
                dotsNode.addParticleSystem(dots)
            }
            lock.lock()
            let hide = waitingForIntro
            lock.unlock()
            // Hidden (tiny) until the intro plays, so it does not pop from full size.
            if hide { starNode.scale = SCNVector3(0.001, 0.001, 0.001) }
        }
    }

    /// Keeps the star about `starPoints` wide whatever height the view gets.
    func fit(height: CGFloat) {
        guard height > 0 else { return }
        let visibleHeight = Float(height) * PlusStarRig.starWidth / PlusStarRig.starPoints
        let distance = (visibleHeight / 2) / tan(PlusStarRig.fov / 2 * .pi / 180)
        cameraNode.position = SCNVector3(0, 0, distance)
    }

    // MARK: Inputs (main thread)

    func playIntro() {
        lock.lock(); inIntro = true; lock.unlock()
    }

    /// Straight to full size, no spin.
    func skipIntro() {
        lock.lock(); waitingForIntro = false; lock.unlock()
    }

    func drag(dx: Float, dy: Float) {
        lock.lock(); inDragging = true; inDrag = SIMD2(dx, dy); lock.unlock()
    }

    func release(dx: Float, dy: Float, vx: Float, vy: Float) {
        lock.lock()
        inDragging = false
        inDrag = SIMD2(dx, dy)
        inRelease = SIMD2(vx, vy)
        lock.unlock()
    }

    func nudge(direction: Float) {
        lock.lock(); inNudge = direction; lock.unlock()
    }

    func feedTilt(pitch: Float, roll: Float) {
        let raw = SIMD2<Float>(pitch, roll)
        var base = tiltBase ?? raw
        // The baseline follows slowly, so only a change of angle leans the star.
        base += (raw - base) * 0.02
        tiltBase = base
        func wrapped(_ a: Float) -> Float { atan2(sin(a), cos(a)) }
        let d = SIMD2<Float>(wrapped(raw.x - base.x), wrapped(raw.y - base.y))
        let lean = SIMD2<Float>(max(-0.35, min(0.35, d.x * 0.6)), max(-0.45, min(0.45, d.y * 0.7)))
        lock.lock(); inTilt = lean; lock.unlock()
    }

    func resetTilt() {
        tiltBase = nil
        lock.lock(); inTilt = SIMD2(0, 0); lock.unlock()
    }

    // MARK: Motion (render thread)

    private static func easeInOut(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    private static func easeOutCubic(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return 1 - pow(1 - t, 3)
    }

    /// Overshoots a little past 1, then settles.
    private static func easeOutBack(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        let s = 1.4
        return 1 + (s + 1) * pow(t - 1, 3) + s * pow(t - 1, 2)
    }

    /// Up/down drag: leans the star, harder to push the further it goes, never past ~26 degrees.
    private static func pitchFor(_ dy: Float) -> Float {
        let limit: Float = 0.45
        let v = limit * (1 - 1 / (1 + abs(dy) / 110))
        return dy < 0 ? -v : v
    }

    private var idlePitch: Float {
        Float(sin(swayPhase * 0.45)) * 0.07 * swayBlend
    }

    private var swayAngle: Float {
        Float(sin(swayPhase * 0.7)) * 0.24 * swayBlend * swayBlend * (3 - 2 * swayBlend)
    }

    private func turnAngle(at now: Double) -> Float {
        guard let start = turnStart else { return 0 }
        return Float(PlusStarRig.easeInOut((now - start) / PlusStarRig.turnLength)) * PlusStarRig.twoPi * turnSign
    }

    private func introAngle(at now: Double) -> Float {
        guard let start = introSpinStart else { return 0 }
        return -Float(1 - PlusStarRig.easeOutCubic((now - start) / 1.6)) * PlusStarRig.twoPi
    }

    /// The finger takes over: everything the star is doing now becomes its starting angle.
    private func beginDrag() {
        dragging = true
        dragBase = yaw + swayAngle + turnAngle(at: clock) + introAngle(at: clock)
        pitchBase = pitch + idlePitch
        swayBlend = 0
        turnStart = nil
        introSpinStart = nil
        yawRest = 0
    }

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        let dt = Float(lastTime == 0 ? 1.0 / 60.0 : min(max(time - lastTime, 0), 1.0 / 20.0))
        lastTime = time

        lock.lock()
        if inStill {
            lock.unlock()
            return
        }
        let fingerDown = inDragging
        let drag = inDrag
        let release = inRelease
        let nudge = inNudge
        let tiltTarget = inTilt
        let intro = inIntro
        inRelease = nil
        inNudge = 0
        inIntro = false
        if intro { waitingForIntro = false }
        let waiting = waitingForIntro
        lock.unlock()

        clock += Double(dt)
        let k = PlusStarRig.twoPi

        if intro {
            introSpinStart = clock
            introScaleStart = clock
        }

        if fingerDown {
            if !dragging { beginDrag() }
            yaw = dragBase + drag.x * 0.0175
            pitch = pitchBase + PlusStarRig.pitchFor(drag.y)
            yawVel = 0
            pitchVel = 0
            quiet = 0
        } else if let v = release {
            if !dragging { beginDrag() }
            dragging = false
            yaw = dragBase + drag.x * 0.0175
            pitch = pitchBase + PlusStarRig.pitchFor(drag.y)
            yawVel = max(-28, min(28, v.x * 0.0175))
            pitchVel = max(-6, min(6, v.y * 0.004))
            // Rest at the whole turn nearest to where the flick would carry it.
            yawRest = ((yaw + yawVel * 0.3) / k).rounded() * k
            quiet = 0
        }

        if nudge != 0, !dragging {
            let sign: Float = nudge < 0 ? -1 : 1
            yawRest += k * sign
            yawVel += 3 * sign
            quiet = 0
        }

        if !dragging {
            // Spring back to rest: a little bounce, settled in about a second.
            let stiffness: Float = 26, damping: Float = 6.4
            yawVel += (-stiffness * (yaw - yawRest) - damping * yawVel) * dt
            yaw += yawVel * dt
            pitchVel += (-stiffness * pitch - damping * pitchVel) * dt
            pitch += pitchVel * dt
            if abs(yaw - yawRest) < 0.002, abs(yawVel) < 0.02 {
                // A whole turn looks the same: drop it so the numbers stay small.
                yaw -= yawRest
                yawRest = 0
            }
            swayPhase += Double(dt)
            swayBlend = min(1, swayBlend + dt / 2)
            quiet += Double(dt)
        }

        // Now and then, while left alone, one slow full turn (alternating direction).
        if let start = turnStart, clock - start >= PlusStarRig.turnLength {
            turnStart = nil
            quiet = 0
        }
        if turnStart == nil, introSpinStart == nil, !dragging, quiet > 9,
           yawRest == 0, abs(yawVel) < 0.05 {
            turnStart = clock
            turnSign = nextTurnSign
            nextTurnSign = -nextTurnSign
        }

        if let start = introSpinStart, clock - start >= 1.6 {
            introSpinStart = nil
            quiet = 0
        }

        tilt += (tiltTarget - tilt) * min(1, dt * 5)

        let totalYaw = yaw + swayAngle + turnAngle(at: clock) + introAngle(at: clock)
        spinNode.eulerAngles = SCNVector3(0, totalYaw + tilt.y, 0)
        tiltNode.eulerAngles = SCNVector3(pitch + idlePitch + tilt.x, 0, 0)
        starNode.position = SCNVector3(0, Float(sin(clock * 1.3)) * 0.3, 0)

        var scale: Float = 1
        if waiting {
            scale = 0.001
        } else if let start = introScaleStart {
            let p = (clock - start) / 0.9
            if p >= 1 {
                introScaleStart = nil
            } else {
                scale = Float(0.35 + 0.65 * PlusStarRig.easeOutBack(p))
            }
        }
        starNode.scale = SCNVector3(scale, scale, scale)
    }
}
