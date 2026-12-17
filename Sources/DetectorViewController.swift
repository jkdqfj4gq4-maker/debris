import ARKit
import AVFoundation
import UIKit

/// Live camera (ARKit, 4K) with neon rings drawn over detected specks.
final class DetectorViewController: UIViewController, ARSessionDelegate {
    private let sceneView = ARSCNView()
    private let dimView = UIView()
    private let overlay = UIView()
    private let ringLayer = CAShapeLayer()
    private let statusLabel = UILabel()
    private let sensLabel = UILabel()
    private let sizeLabel = UILabel()
    private let minLabel = UILabel()
    private let floorLabel = UILabel()
    private let polarity = UISegmentedControl(items: ["Dark only", "Both", "Light only"])
    private var floorFraction: CGFloat = 0.75     // only the bottom part of the screen counts
    private let defaults = UserDefaults.standard
    private let maskLayer = CAShapeLayer()
    private let maskButton = UIButton(type: .system)
    private var maskRect: CGRect?            // area to ignore, normalized to the screen (0-1)
    private var drawingMask = false
    private var dragStart = CGPoint.zero
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))

    private let detector = DebrisDetector()
    private let tracker = SpeckTracker()
    private let work = DispatchQueue(label: "debris.detect", qos: .userInitiated)
    private var busy = false
    private var lastRun: TimeInterval = 0
    private var settings = DetectorSettings()
    private var frames = 0
    private var fpsStamp = Date()
    private var fps = 0

    private let neon = UIColor(red: 0.22, green: 1.0, blue: 0.08, alpha: 1)   // #39FF14

    // MARK: setup
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        sceneView.frame = view.bounds
        sceneView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        sceneView.preferredFramesPerSecond = 30
        sceneView.session.delegate = self
        view.addSubview(sceneView)

        dimView.frame = view.bounds
        dimView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        dimView.isUserInteractionEnabled = false
        view.addSubview(dimView)

        overlay.frame = view.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.isUserInteractionEnabled = false
        view.addSubview(overlay)

        ringLayer.strokeColor = neon.cgColor
        ringLayer.fillColor = UIColor.clear.cgColor
        ringLayer.lineWidth = 3
        ringLayer.shadowColor = neon.cgColor
        ringLayer.shadowOpacity = 1
        ringLayer.shadowRadius = 7
        ringLayer.shadowOffset = .zero
        overlay.layer.addSublayer(ringLayer)

        maskLayer.strokeColor = UIColor.systemRed.cgColor
        maskLayer.fillColor = UIColor.systemRed.withAlphaComponent(0.2).cgColor
        maskLayer.lineWidth = 2
        maskLayer.lineDashPattern = [6, 4]
        overlay.layer.addSublayer(maskLayer)

        if let m = defaults.array(forKey: "mask") as? [Double], m.count == 4 {
            maskRect = CGRect(x: m[0], y: m[1], width: m[2], height: m[3])
        }
        pan.isEnabled = false
        sceneView.addGestureRecognizer(pan)

        buildControls()
        drawMask()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        ringLayer.frame = overlay.bounds
        maskLayer.frame = overlay.bounds
        drawMask()
    }

    private func buildControls() {
        statusLabel.textColor = .white
        statusLabel.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        statusLabel.numberOfLines = 0
        statusLabel.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        statusLabel.layer.cornerRadius = 8
        statusLabel.layer.masksToBounds = true
        statusLabel.text = " starting… "
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)

        let sens = makeSlider(min: 0, max: 1, value: saved("sens", 0.55), action: #selector(sensChanged(_:)))
        let size = makeSlider(min: 8, max: 60, value: saved("max", 24), action: #selector(sizeChanged(_:)))
        let minS = makeSlider(min: 2, max: 30, value: saved("min", 5), action: #selector(minChanged(_:)))
        let floor = makeSlider(min: 0.3, max: 1, value: saved("floor", 0.75), action: #selector(floorChanged(_:)))
        for l in [sensLabel, sizeLabel, minLabel, floorLabel] {
            l.textColor = .white
            l.font = .systemFont(ofSize: 13, weight: .semibold)
            l.widthAnchor.constraint(equalToConstant: 132).isActive = true
        }
        sensChanged(sens)
        sizeChanged(size)
        minChanged(minS)
        floorChanged(floor)

        polarity.selectedSegmentIndex = Int(saved("pol", 1))
        polarity.addTarget(self, action: #selector(polarityChanged(_:)), for: .valueChanged)
        polarityChanged(polarity)

        let torch = UIButton(type: .system)
        torch.setTitle("Torch", for: .normal)
        torch.tintColor = neon
        torch.addTarget(self, action: #selector(toggleTorch), for: .touchUpInside)

        let dimText = UILabel()
        dimText.text = "Dim floor"
        dimText.textColor = .white
        dimText.font = .systemFont(ofSize: 13, weight: .semibold)
        let dimSwitch = UISwitch()
        dimSwitch.isOn = saved("dim", 1) > 0.5
        dimView.isHidden = !dimSwitch.isOn
        dimSwitch.onTintColor = neon
        dimSwitch.addTarget(self, action: #selector(dimChanged(_:)), for: .valueChanged)

        maskButton.tintColor = .systemRed
        maskButton.addTarget(self, action: #selector(maskTapped), for: .touchUpInside)
        updateMaskButton()

        let buttons = UIStackView(arrangedSubviews: [torch, maskButton, UIView(), dimText, dimSwitch])
        buttons.spacing = 8
        buttons.alignment = .center

        let rows = [(sensLabel, sens), (sizeLabel, size), (minLabel, minS), (floorLabel, floor)]
            .map { UIStackView(arrangedSubviews: [$0.0, $0.1]) }
        var items: [UIView] = rows
        items.append(polarity)
        items.append(buttons)
        let stack = UIStackView(arrangedSubviews: items)
        stack.axis = .vertical
        stack.spacing = 6
        stack.layoutMargins = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        stack.isLayoutMarginsRelativeArrangement = true
        stack.translatesAutoresizingMaskIntoConstraints = false

        let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        panel.layer.cornerRadius = 16
        panel.layer.masksToBounds = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(stack)
        view.addSubview(panel)

        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12),
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            panel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: panel.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor),
        ])
    }

    private func makeSlider(min: Float, max: Float, value: Float, action: Selector) -> UISlider {
        let s = UISlider()
        s.minimumValue = min
        s.maximumValue = max
        s.value = value
        s.minimumTrackTintColor = neon
        s.addTarget(self, action: action, for: .valueChanged)
        return s
    }

    // MARK: controls
    @objc private func sensChanged(_ s: UISlider) {
        // right = more sensitive = smaller brightness difference needed
        settings.threshold = Int((50 - 42 * s.value).rounded())
        sensLabel.text = "Sensitivity (\(settings.threshold))"
        defaults.set(s.value, forKey: "sens")
        tracker.reset()
    }

    @objc private func sizeChanged(_ s: UISlider) {
        settings.maxSize = Int(s.value.rounded())
        sizeLabel.text = "Max size (\(settings.maxSize)px)"
        defaults.set(s.value, forKey: "max")
        tracker.reset()
    }

    @objc private func minChanged(_ s: UISlider) {
        settings.minArea = Int(s.value.rounded())
        minLabel.text = "Min size (\(settings.minArea)px²)"
        defaults.set(s.value, forKey: "min")
        tracker.reset()
    }

    @objc private func floorChanged(_ s: UISlider) {
        floorFraction = CGFloat(s.value)
        floorLabel.text = "Floor area (\(Int(s.value * 100))%)"
        defaults.set(s.value, forKey: "floor")
    }

    @objc private func polarityChanged(_ s: UISegmentedControl) {
        settings.polarity = s.selectedSegmentIndex - 1     // 0 dark -> -1, 1 both -> 0, 2 light -> 1
        defaults.set(s.selectedSegmentIndex, forKey: "pol")
        tracker.reset()
    }

    private func saved(_ key: String, _ fallback: Float) -> Float {
        defaults.object(forKey: key) != nil ? defaults.float(forKey: key) : fallback
    }

    @objc private func dimChanged(_ s: UISwitch) {
        dimView.isHidden = !s.isOn
        defaults.set(s.isOn ? 1 : 0, forKey: "dim")
    }

    private func updateMaskButton() {
        let title = drawingMask ? "Drag a box…" : (maskRect == nil ? "Mask vacuum" : "Clear mask")
        maskButton.setTitle(title, for: .normal)
    }

    private func drawMask() {
        let w = view.bounds.width, h = view.bounds.height
        if let m = maskRect {
            maskLayer.path = UIBezierPath(rect: CGRect(x: m.minX * w, y: m.minY * h,
                                                       width: m.width * w, height: m.height * h)).cgPath
        } else {
            maskLayer.path = nil
        }
    }

    @objc private func maskTapped() {
        if maskRect != nil {
            maskRect = nil
            defaults.removeObject(forKey: "mask")
            drawMask()
        } else {
            drawingMask.toggle()
            pan.isEnabled = drawingMask
        }
        updateMaskButton()
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: view)
        let w = view.bounds.width, h = view.bounds.height
        switch g.state {
        case .began:
            dragStart = g.location(in: view)
            fallthrough
        case .changed, .ended:
            let r = CGRect(x: min(dragStart.x, p.x), y: min(dragStart.y, p.y),
                           width: abs(p.x - dragStart.x), height: abs(p.y - dragStart.y))
            maskLayer.path = UIBezierPath(rect: r).cgPath
            if g.state == .ended {
                drawingMask = false
                pan.isEnabled = false
                if r.width > 30 && r.height > 30 {
                    let m = CGRect(x: r.minX / w, y: r.minY / h, width: r.width / w, height: r.height / h)
                    maskRect = m
                    defaults.set([Double(m.minX), Double(m.minY), Double(m.width), Double(m.height)], forKey: "mask")
                }
                drawMask()
                updateMaskButton()
            }
        default:
            break
        }
    }

    @objc private func toggleTorch() {
        guard let d = AVCaptureDevice.default(for: .video), d.hasTorch else { return }
        do {
            try d.lockForConfiguration()
            if d.torchMode == .on { d.torchMode = .off } else { try d.setTorchModeOn(level: 0.6) }
            d.unlockForConfiguration()
        } catch {}
    }

    // MARK: session
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let config = ARWorldTrackingConfiguration()
        if let f = ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution {
            config.videoFormat = f
        }
        config.isAutoFocusEnabled = true
        sceneView.session.run(config)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sceneView.session.pause()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    override var prefersStatusBarHidden: Bool { true }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let interval: TimeInterval = hot ? 0.1 : 0.033
        guard !busy, frame.timestamp - lastRun >= interval else { return }
        lastRun = frame.timestamp
        busy = true

        let pb = frame.capturedImage
        let size = sceneView.bounds.size
        let transform = frame.displayTransform(for: .portrait, viewportSize: size)
        let aspect = CGFloat(CVPixelBufferGetHeight(pb)) / CGFloat(CVPixelBufferGetWidth(pb))
        var s = settings
        if let m = maskRect {
            let inv = transform.inverted()
            let pts = [CGPoint(x: m.minX, y: m.minY), CGPoint(x: m.maxX, y: m.minY),
                       CGPoint(x: m.minX, y: m.maxY), CGPoint(x: m.maxX, y: m.maxY)].map { $0.applying(inv) }
            let xs = pts.map { $0.x }, ys = pts.map { $0.y }
            if let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() {
                s.exclude = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            }
        }

        work.async { [weak self] in
            guard let self = self else { return }
            let res = self.detector.detect(pb, settings: s)
            let confirmed = res.tooNoisy ? [] : self.tracker.update(res.detections, aspect: aspect)
            DispatchQueue.main.async {
                self.show(confirmed, res, transform, size, hot)
                self.busy = false
            }
        }
    }

    // MARK: drawing
    private func show(_ dets: [Detection], _ res: DetectionResult, _ t: CGAffineTransform, _ size: CGSize, _ hot: Bool) {
        let path = UIBezierPath()
        var shown = 0
        for d in dets {
            let p1 = d.center.applying(t)
            let p2 = CGPoint(x: d.center.x + d.radius, y: d.center.y).applying(t)
            let c = CGPoint(x: p1.x * size.width, y: p1.y * size.height)
            if c.y < size.height * (1 - floorFraction) { continue }   // above the floor area: ignore
            shown += 1
            let e = CGPoint(x: p2.x * size.width, y: p2.y * size.height)
            let r = max(16, hypot(e.x - c.x, e.y - c.y) * 1.8 + 10)
            path.append(UIBezierPath(arcCenter: c, radius: r, startAngle: 0, endAngle: .pi * 2, clockwise: true))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.path = path.cgPath
        CATransaction.commit()

        frames += 1
        if Date().timeIntervalSince(fpsStamp) >= 1 {
            fps = frames
            frames = 0
            fpsStamp = Date()
        }
        var text = " specks \(shown) · blobs \(res.blobs) · busy \(res.rejectedBusy) · crowd \(res.rejectedCrowded) · \(fps)fps "
        if res.tooNoisy { text += "\n too much texture: lower Sensitivity " }
        else if hot { text += "\n phone is hot: slowed down " }
        statusLabel.text = text
    }
}
