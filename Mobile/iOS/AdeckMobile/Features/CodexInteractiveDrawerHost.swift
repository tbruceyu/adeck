import Observation
import SwiftUI
import UIKit

/// Pure geometry and spring-velocity calculations for the interactive left drawer.
enum CodexDrawerMath {
    static let edgeSwipeZoneWidth: CGFloat = 44
    static let edgeShadowWidth: CGFloat = 16
    static let maximumScrimAlpha: CGFloat = 0.36
    static let flingVelocityThreshold: CGFloat = 350
    static let openProgressThreshold: CGFloat = 0.22
    static let closeProgressThreshold: CGFloat = 0.78

    static func drawerWidth(for containerWidth: CGFloat) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0 else { return 304 }
        return min(304, max(268, floor(containerWidth * 0.84)))
    }

    static func clampedOffset(
        for translation: CGFloat,
        startOffset: CGFloat,
        drawerWidth: CGFloat
    ) -> CGFloat {
        guard drawerWidth > 0 else { return 0 }
        return min(0, max(-drawerWidth, startOffset + translation))
    }

    static func progress(for offset: CGFloat, drawerWidth: CGFloat) -> CGFloat {
        guard drawerWidth > 0 else { return 0 }
        return max(0, min(1, 1 + offset / drawerWidth))
    }

    static func shouldEndOpen(
        progress: CGFloat,
        velocityX: CGFloat,
        wasOpen: Bool
    ) -> Bool {
        if velocityX > flingVelocityThreshold {
            return true
        }
        if velocityX < -flingVelocityThreshold {
            return false
        }
        return wasOpen
            ? (progress >= closeProgressThreshold)
            : (progress > openProgressThreshold)
    }

    static func initialSpringVelocity(
        velocityX: CGFloat,
        remainingDistance: CGFloat
    ) -> CGFloat {
        guard abs(remainingDistance) >= 1 else { return 0 }
        let normalized = velocityX / remainingDistance
        guard normalized.isFinite, normalized > 0 else { return 0 }
        return min(14, normalized)
    }
}

@MainActor
private protocol CodexDrawerHostControlling: AnyObject {
    var isOpen: Bool { get }
    func setOpen(_ open: Bool, animated: Bool)
}

/// Fine-grained observable visibility flag so `CodexSidebarDrawerView` freezes
/// expensive O(H log H) archive/project grouping while completely off-screen,
/// waking up on frame 0 before any open tap or interactive edge drag begins.
@MainActor
@Observable
final class CodexDrawerVisibility {
    var isVisible: Bool = false
}

/// Imperative, non-ObservableObject handle for opening and closing the left
/// workspace drawer directly on CoreAnimation layers without re-evaluating
/// SwiftUI view hierarchies.
@MainActor
final class CodexDrawerController {
    fileprivate weak var host: (any CodexDrawerHostControlling)?
    let visibility = CodexDrawerVisibility()

    var isOpen: Bool {
        host?.isOpen ?? false
    }

    func open(animated: Bool = true) {
        host?.setOpen(true, animated: animated)
    }

    func close(animated: Bool = true) {
        host?.setOpen(false, animated: animated)
    }

    func toggle(animated: Bool = true) {
        host?.setOpen(!(host?.isOpen ?? false), animated: animated)
    }
}

/// Native UIKit-backed 120fps drawer container hosting independent SwiftUI
/// `UIHostingController`s for the main canvas and sidebar drawer.
///
/// Interactive drags and open/close transitions animate `drawerWrapperView.transform`,
/// `scrimView.alpha`, and a hardware-composited `CAGradientLayer` edge shadow
/// directly on CoreAnimation layers—producing zero SwiftUI body diffs and zero
/// off-screen CoreAnimation shadow blur passes.
struct CodexInteractiveDrawerHost<MainContent: View, DrawerContent: View>: UIViewControllerRepresentable {
    let controller: CodexDrawerController
    let isGestureEnabled: Bool
    let preferredColorScheme: ColorScheme?
    let main: () -> MainContent
    let drawer: () -> DrawerContent

    init(
        controller: CodexDrawerController,
        isGestureEnabled: Bool,
        preferredColorScheme: ColorScheme?,
        @ViewBuilder main: @escaping () -> MainContent,
        @ViewBuilder drawer: @escaping () -> DrawerContent
    ) {
        self.controller = controller
        self.isGestureEnabled = isGestureEnabled
        self.preferredColorScheme = preferredColorScheme
        self.main = main
        self.drawer = drawer
    }

    func makeUIViewController(context: Context) -> CodexInteractiveDrawerViewController<MainContent, DrawerContent> {
        let vc = CodexInteractiveDrawerViewController(
            mainRootView: main(),
            drawerRootView: drawer(),
            visibility: controller.visibility
        )
        vc.isGestureEnabled = isGestureEnabled
        vc.applyPreferredColorScheme(preferredColorScheme)
        controller.host = vc
        return vc
    }

    func updateUIViewController(
        _ uiViewController: CodexInteractiveDrawerViewController<MainContent, DrawerContent>,
        context: Context
    ) {
        controller.host = uiViewController
        uiViewController.isGestureEnabled = isGestureEnabled
        uiViewController.applyPreferredColorScheme(preferredColorScheme)
        uiViewController.updateContent(main: main(), drawer: drawer())
    }
}

@MainActor
final class CodexInteractiveDrawerViewController<MainContent: View, DrawerContent: View>: UIViewController,
    UIGestureRecognizerDelegate,
    CodexDrawerHostControlling
{
    private let mainHost: UIHostingController<MainContent>
    private let drawerHost: UIHostingController<DrawerContent>
    private let visibility: CodexDrawerVisibility

    private let scrimView = UIView()
    private let drawerWrapperView = UIView()
    private let drawerClipView = UIView()
    private let borderView = UIView()
    private let edgeShadowView = UIView()
    private let edgeShadowLayer = CAGradientLayer()

    private lazy var openPanGesture = UIPanGestureRecognizer(
        target: self,
        action: #selector(handlePan(_:))
    )
    private lazy var closePanGesture = UIPanGestureRecognizer(
        target: self,
        action: #selector(handlePan(_:))
    )
    private lazy var scrimTapGesture = UITapGestureRecognizer(
        target: self,
        action: #selector(handleScrimTap)
    )

    var isGestureEnabled = true
    private(set) var isOpen = false

    private var currentDrawerWidth: CGFloat = 304
    private var lastLaidOutHeight: CGFloat = 0
    private var hasWarmedDrawerLayout = false
    private var currentOffset: CGFloat = -304
    private var isDragging = false
    private var dragStartOffset: CGFloat = -304
    private var dragStartedOpen = false
    private var activeAnimator: UIViewPropertyAnimator?
    private var pendingMainRootView: MainContent?
    private var pendingDrawerRootView: DrawerContent?

    init(
        mainRootView: MainContent,
        drawerRootView: DrawerContent,
        visibility: CodexDrawerVisibility = CodexDrawerVisibility()
    ) {
        self.mainHost = UIHostingController(rootView: mainRootView)
        self.drawerHost = UIHostingController(rootView: drawerRootView)
        self.visibility = visibility
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        // Main canvas child host
        addChild(mainHost)
        mainHost.view.backgroundColor = .clear
        mainHost.view.frame = view.bounds
        mainHost.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(mainHost.view)
        mainHost.didMove(toParent: self)

        // Native dimming scrim
        scrimView.backgroundColor = .black
        scrimView.alpha = 0
        scrimView.isHidden = true
        scrimView.isUserInteractionEnabled = false
        scrimView.frame = view.bounds
        scrimView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrimView.addGestureRecognizer(scrimTapGesture)
        view.addSubview(scrimView)

        // Drawer container (translated purely via `transform`)
        drawerWrapperView.backgroundColor = .clear
        drawerWrapperView.clipsToBounds = false
        drawerWrapperView.accessibilityElementsHidden = true
        view.addSubview(drawerWrapperView)

        // Hardware-composited edge gradient shadow (avoids CoreAnimation off-screen blur passes)
        edgeShadowView.backgroundColor = .clear
        edgeShadowView.isUserInteractionEnabled = false
        edgeShadowView.alpha = 0
        edgeShadowLayer.colors = [
            UIColor.black.withAlphaComponent(0.20).cgColor,
            UIColor.black.withAlphaComponent(0.06).cgColor,
            UIColor.black.withAlphaComponent(0.0).cgColor,
        ]
        edgeShadowLayer.locations = [0.0, 0.45, 1.0]
        edgeShadowLayer.startPoint = CGPoint(x: 0, y: 0.5)
        edgeShadowLayer.endPoint = CGPoint(x: 1, y: 0.5)
        edgeShadowView.layer.addSublayer(edgeShadowLayer)
        drawerWrapperView.addSubview(edgeShadowView)

        // Clipped sidebar SwiftUI host
        drawerClipView.backgroundColor = .clear
        drawerClipView.clipsToBounds = true
        drawerWrapperView.addSubview(drawerClipView)

        addChild(drawerHost)
        drawerHost.view.backgroundColor = .clear
        drawerClipView.addSubview(drawerHost.view)
        drawerHost.didMove(toParent: self)

        // Trailing hairline divider
        borderView.backgroundColor = UIColor(Theme.border)
        borderView.isUserInteractionEnabled = false
        drawerWrapperView.addSubview(borderView)

        // Interactive pan gestures
        openPanGesture.maximumNumberOfTouches = 1
        openPanGesture.cancelsTouchesInView = true
        openPanGesture.delegate = self
        view.addGestureRecognizer(openPanGesture)

        closePanGesture.maximumNumberOfTouches = 1
        closePanGesture.cancelsTouchesInView = true
        closePanGesture.delegate = self
        view.addGestureRecognizer(closePanGesture)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        mainHost.view.frame = bounds
        scrimView.frame = bounds

        let nextWidth = CodexDrawerMath.drawerWidth(for: bounds.width)
        let widthChanged = abs(nextWidth - currentDrawerWidth) > 0.5
        let heightChanged = abs(bounds.height - lastLaidOutHeight) > 0.5

        if widthChanged || heightChanged || !hasWarmedDrawerLayout {
            currentDrawerWidth = nextWidth
            lastLaidOutHeight = bounds.height

            let wrapperSize = CGSize(width: nextWidth, height: bounds.height)
            drawerWrapperView.bounds = CGRect(origin: .zero, size: wrapperSize)
            drawerWrapperView.center = CGPoint(x: nextWidth * 0.5, y: bounds.height * 0.5)

            drawerClipView.frame = drawerWrapperView.bounds
            drawerHost.view.frame = drawerClipView.bounds

            let hairline = 1.0 / max(traitCollection.displayScale, 1.0)
            borderView.frame = CGRect(
                x: nextWidth - hairline,
                y: 0,
                width: hairline,
                height: bounds.height
            )
            edgeShadowView.frame = CGRect(
                x: nextWidth,
                y: 0,
                width: CodexDrawerMath.edgeShadowWidth,
                height: bounds.height
            )
            edgeShadowLayer.frame = edgeShadowView.bounds

            if !hasWarmedDrawerLayout {
                // Warm the drawer hosting hierarchy once off-screen so the very
                // first tap/drag open incurs zero cold-mount SwiftUI layout hitch.
                hasWarmedDrawerLayout = true
                drawerHost.view.layoutIfNeeded()
                applyOffset(isOpen ? 0 : -nextWidth)
                finalizeRestingVisibility(isOpen: isOpen)
            } else if !isDragging && activeAnimator == nil {
                applyOffset(isOpen ? 0 : -nextWidth)
                finalizeRestingVisibility(isOpen: isOpen)
            }
        }
    }

    func applyPreferredColorScheme(_ scheme: ColorScheme?) {
        let style: UIUserInterfaceStyle = switch scheme {
        case .dark: .dark
        case .light: .light
        case nil: .unspecified
        @unknown default: .unspecified
        }
        if overrideUserInterfaceStyle != style {
            overrideUserInterfaceStyle = style
        }
    }

    func updateContent(main: MainContent, drawer: DrawerContent) {
        if isDragging {
            // Defer SwiftUI root updates until the active finger drag settles so
            // streaming ticks never interrupt 120fps touch tracking.
            pendingMainRootView = main
            pendingDrawerRootView = drawer
            return
        }
        mainHost.rootView = main
        if isOpen || activeAnimator != nil || !drawerWrapperView.isHidden {
            pendingDrawerRootView = nil
            drawerHost.rootView = drawer
        } else {
            // Keep the off-screen closed drawer frozen so 120ms streaming snapshots
            // never re-evaluate sidebar history/project grouping.
            pendingDrawerRootView = drawer
        }
    }

    private func flushPendingDrawerContentIfNeeded() {
        if let pendingDrawer = pendingDrawerRootView {
            pendingDrawerRootView = nil
            drawerHost.rootView = pendingDrawer
        }
    }

    private func flushPendingContentIfNeeded() {
        if let pendingMain = pendingMainRootView {
            pendingMainRootView = nil
            mainHost.rootView = pendingMain
        }
        if isOpen || activeAnimator != nil || !drawerWrapperView.isHidden {
            flushPendingDrawerContentIfNeeded()
        }
    }

    func setOpen(_ open: Bool, animated: Bool) {
        if open {
            dismissKeyboardIfActive(in: mainHost.view)
            Self.arrestScrollDeceleration(in: mainHost.view)
        } else {
            dismissKeyboardIfActive(in: drawerHost.view)
        }

        let targetOffset: CGFloat = open ? 0 : -currentDrawerWidth
        if !animated {
            stopActiveAnimator(applyPresentationOffset: false)
            isDragging = false
            isOpen = open
            if open {
                prepareVisibleForTransition()
            }
            applyOffset(targetOffset)
            finalizeRestingVisibility(isOpen: open)
            flushPendingContentIfNeeded()
            return
        }

        if open == isOpen && activeAnimator == nil && !isDragging {
            return
        }

        animate(toOpen: open, initialVelocityX: 0)
    }

    // MARK: - Gesture Handling

    @objc private func handleScrimTap() {
        setOpen(false, animated: true)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let width = max(currentDrawerWidth, 1)

        switch gesture.state {
        case .began:
            let liveOffset = stopActiveAnimator(applyPresentationOffset: true)
            isDragging = true
            dragStartOffset = liveOffset
            dragStartedOpen = isOpen || CodexDrawerMath.progress(for: liveOffset, drawerWidth: width) > 0.5
            prepareVisibleForTransition()
            if !dragStartedOpen {
                dismissKeyboardIfActive(in: mainHost.view)
                Self.arrestScrollDeceleration(in: mainHost.view)
            } else {
                dismissKeyboardIfActive(in: drawerHost.view)
            }
            applyOffset(liveOffset)

        case .changed:
            let translationX = gesture.translation(in: view).x
            let nextOffset = CodexDrawerMath.clampedOffset(
                for: translationX,
                startOffset: dragStartOffset,
                drawerWidth: width
            )
            applyOffset(nextOffset)

        case .ended, .cancelled, .failed:
            let translationX = gesture.translation(in: view).x
            let finalOffset = CodexDrawerMath.clampedOffset(
                for: translationX,
                startOffset: dragStartOffset,
                drawerWidth: width
            )
            let progress = CodexDrawerMath.progress(for: finalOffset, drawerWidth: width)
            let velocityX = gesture.velocity(in: view).x
            let shouldOpen = gesture.state == .ended
                ? CodexDrawerMath.shouldEndOpen(
                    progress: progress,
                    velocityX: velocityX,
                    wasOpen: dragStartedOpen
                )
                : dragStartedOpen

            isDragging = false
            applyOffset(finalOffset)
            animate(toOpen: shouldOpen, initialVelocityX: velocityX)
            flushPendingContentIfNeeded()

        default:
            break
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: view)

        // Require horizontal intent so vertical scrolling in the transcript or
        // sidebar never feels sticky or delayed.
        guard abs(velocity.x) > abs(velocity.y) * 1.15 else { return false }

        if pan === openPanGesture {
            guard isGestureEnabled else { return false }
            if isOpen && activeAnimator == nil {
                return false
            }
            let startX = pan.location(in: view).x
            if activeAnimator != nil {
                return velocity.x > 0
            }
            return startX <= CodexDrawerMath.edgeSwipeZoneWidth && velocity.x > 0
        }

        if pan === closePanGesture {
            guard isOpen || activeAnimator != nil else { return false }
            return velocity.x < 0
        }

        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // When touching right on the far-left edge while closed, prevent the
        // underlying vertical transcript UIScrollView from hijacking an edge swipe.
        if gestureRecognizer === openPanGesture,
           isGestureEnabled,
           !isOpen,
           otherGestureRecognizer is UIPanGestureRecognizer,
           otherGestureRecognizer.view is UIScrollView {
            return openPanGesture.location(in: view).x <= 24
        }
        return false
    }

    // MARK: - CoreAnimation Layer Updates

    private func prepareVisibleForTransition() {
        if !visibility.isVisible {
            visibility.isVisible = true
        }
        flushPendingDrawerContentIfNeeded()
        drawerWrapperView.isHidden = false
        scrimView.isHidden = false
        scrimView.isUserInteractionEnabled = true
        drawerHost.view.layoutIfNeeded()
    }

    private func applyOffset(_ offset: CGFloat) {
        let clamped = min(0, max(-currentDrawerWidth, offset))
        currentOffset = clamped
        let progress = CodexDrawerMath.progress(for: clamped, drawerWidth: currentDrawerWidth)
        drawerWrapperView.transform = CGAffineTransform(translationX: clamped, y: 0)
        scrimView.alpha = CodexDrawerMath.maximumScrimAlpha * progress
        edgeShadowView.alpha = progress
    }

    private func finalizeRestingVisibility(isOpen: Bool) {
        drawerWrapperView.isHidden = !isOpen
        scrimView.isHidden = !isOpen
        scrimView.isUserInteractionEnabled = isOpen
        mainHost.view.accessibilityElementsHidden = isOpen
        drawerWrapperView.accessibilityElementsHidden = !isOpen
        if visibility.isVisible != isOpen {
            visibility.isVisible = isOpen
        }
    }

    @discardableResult
    private func stopActiveAnimator(applyPresentationOffset: Bool) -> CGFloat {
        let liveOffset: CGFloat
        if applyPresentationOffset,
           let presentation = drawerWrapperView.layer.presentation() {
            liveOffset = min(0, max(-currentDrawerWidth, presentation.affineTransform().tx))
        } else {
            liveOffset = currentOffset
        }
        if let animator = activeAnimator {
            activeAnimator = nil
            animator.stopAnimation(true)
        }
        currentOffset = liveOffset
        return liveOffset
    }

    private func animate(toOpen open: Bool, initialVelocityX: CGFloat) {
        let startOffset = stopActiveAnimator(applyPresentationOffset: true)
        prepareVisibleForTransition()
        applyOffset(startOffset)

        let targetOffset: CGFloat = open ? 0 : -currentDrawerWidth
        let remainingDistance = targetOffset - startOffset
        isOpen = open

        if abs(remainingDistance) < 0.5 {
            applyOffset(targetOffset)
            finalizeRestingVisibility(isOpen: open)
            return
        }

        let normalizedVelocity = CodexDrawerMath.initialSpringVelocity(
            velocityX: initialVelocityX,
            remainingDistance: remainingDistance
        )
        let timing = UISpringTimingParameters(
            dampingRatio: open ? 0.92 : 0.95,
            initialVelocity: CGVector(dx: normalizedVelocity, dy: 0)
        )
        let duration: TimeInterval = open ? 0.28 : 0.25
        let animator = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
        animator.isInterruptible = true
        animator.addAnimations { [weak self] in
            self?.applyOffset(targetOffset)
        }
        animator.addCompletion { [weak self] position in
            guard let self, self.activeAnimator === animator else { return }
            self.activeAnimator = nil
            if position == .end {
                self.currentOffset = targetOffset
                self.finalizeRestingVisibility(isOpen: open)
            }
        }
        activeAnimator = animator
        animator.startAnimation()
    }

    private func dismissKeyboardIfActive(in container: UIView) {
        guard Self.hasFirstResponder(in: container) else { return }
        container.endEditing(true)
    }

    private static func hasFirstResponder(in root: UIView) -> Bool {
        if root.isFirstResponder { return true }
        for subview in root.subviews {
            if hasFirstResponder(in: subview) {
                return true
            }
        }
        return false
    }

    private static func arrestScrollDeceleration(in root: UIView) {
        if let scrollView = root as? UIScrollView,
           scrollView.isDecelerating || scrollView.isTracking {
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        }
        for subview in root.subviews {
            arrestScrollDeceleration(in: subview)
        }
    }
}
