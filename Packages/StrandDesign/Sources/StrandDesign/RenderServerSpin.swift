import SwiftUI
#if os(watchOS)
// No layer animations on watchOS, and no sync spinner on the watch: the content stands still there.
#elseif canImport(UIKit)
import UIKit
private typealias SpinPlatformView = UIView
private typealias SpinRepresentable = UIViewRepresentable
#elseif canImport(AppKit)
import AppKit
private typealias SpinPlatformView = NSView
private typealias SpinRepresentable = NSViewRepresentable
#endif

/// A still picture of `content`, turned by a Core Animation animation, so the render server does the
/// spinning and the app draws nothing per frame.
///
/// A SwiftUI `TimelineView` or a `rotationEffect` under `.repeatForever` interpolates inside the app for
/// every display frame; on an iPhone 17 Pro simulator both cost about 0.5 CPU-seconds per 20 s of
/// spinning, and this costs none. That matters during a history offload, when the main thread is busy.
///
/// The angle is `(now - epoch) / period` turns, so a caller that computes the angle from the same epoch
/// (the sync ring's wind-down) agrees with what is on screen, and re-adding the animation never jumps.
/// `content` is drawn once per `key`, colour scheme and display scale: put everything that changes its
/// look into `key`.
public struct RenderServerSpin<Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    private let key: AnyHashable
    private let size: CGSize
    private let period: Double
    private let epoch: Date
    private let content: () -> Content

    public init(
        key: AnyHashable,
        size: CGSize,
        period: Double = StrandMotion.syncIndicatorSpinPeriod,
        epoch: Date = Date(timeIntervalSinceReferenceDate: 0),
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.key = key
        self.size = size
        self.period = period
        self.epoch = epoch
        self.content = content
    }

    public var body: some View {
        #if os(watchOS)
        content().frame(width: size.width, height: size.height)
        #else
        SpinLayerHost(
            imageKey: AnyHashable([key, AnyHashable(colorScheme), AnyHashable(displayScale),
                                   AnyHashable(size.width), AnyHashable(size.height)]),
            period: period,
            epoch: epoch,
            render: {
                let renderer = ImageRenderer(
                    content: content()
                        .frame(width: size.width, height: size.height)
                        .environment(\.colorScheme, colorScheme)
                )
                renderer.scale = displayScale
                return renderer.cgImage
            }
        )
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        #endif
    }
}

#if !os(watchOS)

private struct SpinLayerHost: SpinRepresentable {
    let imageKey: AnyHashable
    let period: Double
    let epoch: Date
    let render: @MainActor () -> CGImage?

    @MainActor
    private func apply(to view: SpinLayerView) {
        if view.imageKey != imageKey {
            view.imageKey = imageKey
            view.picture.contents = render()
        }
        view.setSpin(period: period, epoch: epoch)
    }

    #if canImport(UIKit)
    func makeUIView(context: Context) -> SpinLayerView { SpinLayerView() }
    func updateUIView(_ view: SpinLayerView, context: Context) { apply(to: view) }
    #else
    func makeNSView(context: Context) -> SpinLayerView { SpinLayerView() }
    func updateNSView(_ view: SpinLayerView, context: Context) { apply(to: view) }
    #endif
}

/// Hosts one layer of its own (never the view's backing layer, whose anchor AppKit manages) and keeps
/// the rotation on it. Core Animation drops animations when a view leaves its window or the app goes to
/// the background, so both paths put it back.
private final class SpinLayerView: SpinPlatformView {
    static let animationKey = "spin"
    let picture = CALayer()
    var imageKey: AnyHashable?
    private var period = 1.0
    private var epoch = Date(timeIntervalSinceReferenceDate: 0)

    override init(frame: CGRect) {
        super.init(frame: frame)
        picture.contentsGravity = .resizeAspect
        #if canImport(UIKit)
        isUserInteractionEnabled = false
        layer.addSublayer(picture)
        NotificationCenter.default.addObserver(self, selector: #selector(restart),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
        #else
        wantsLayer = true
        layer?.addSublayer(picture)
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    func setSpin(period: Double, epoch: Date) {
        guard period != self.period || epoch != self.epoch || picture.animation(forKey: Self.animationKey) == nil
        else { return }
        self.period = period
        self.epoch = epoch
        restart()
    }

    @objc private func restart() {
        picture.removeAnimation(forKey: Self.animationKey)
        guard window != nil, period > 0 else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        // Clockwise on screen: a UIKit layer's y axis points down, an AppKit layer's points up.
        #if canImport(UIKit)
        spin.toValue = Double.pi * 2
        #else
        spin.toValue = -Double.pi * 2
        #endif
        spin.duration = period
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        let turned = Date().timeIntervalSince(epoch).truncatingRemainder(dividingBy: period)
        spin.beginTime = picture.convertTime(CACurrentMediaTime(), from: nil) - turned
        picture.add(spin, forKey: Self.animationKey)
    }

    private func placePicture() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // bounds and position, not frame: frame is undefined under a rotation.
        picture.bounds = CGRect(origin: .zero, size: bounds.size)
        picture.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    #if canImport(UIKit)
    override func layoutSubviews() {
        super.layoutSubviews()
        placePicture()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        restart()
    }
    #else
    override func layout() {
        super.layout()
        placePicture()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restart()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #endif
}
#endif
