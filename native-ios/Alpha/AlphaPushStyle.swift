import CoreText
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

// Shared reading, audio and push conversation presentation from the December Nuri Lab delivery.
// Only presentation primitives are shared. No lab sessions, sample content or synthetic media.
enum NuriTheme {
    static let ink = Color(red: 0.290, green: 0.271, blue: 0.302)
    static let accent = Color(red: 0.451, green: 0.361, blue: 0.518)
    static let title = Color(red: 0.286, green: 0.129, blue: 0.216)
    static let secondary = Color(red: 0.439, green: 0.416, blue: 0.455)
    static func font(_ size: CGFloat = 16, bold: Bool = false, serif: Bool = false) -> Font {
        Font(platformFont(size, bold: bold, serif: serif))
    }
    static func platformFont(_ size: CGFloat = 16, bold: Bool = false, serif: Bool = false) -> UIFont {
        let name = serif ? "NotoSerifSC-ExtraLight" : "NotoSansSC-Thin"
        let descriptor = UIFontDescriptor(name: name, size: size).addingAttributes([
            UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [NSNumber(value: 2003265652): NSNumber(value: bold ? 700 : 400)]
        ])
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: UIFont(descriptor: descriptor, size: size))
    }
}

/// Shared metrics; nested media cards and compact playlist rows intentionally keep their own insets.
enum NuriMetrics {
    static let pageInset: CGFloat = 12
    static let cardInset: CGFloat = 20
    static let nestedCardInset: CGFloat = 16
    static let bodyLineSpacing: CGFloat = 1
    static let captionLineSpacing: CGFloat = 2
    static let readerBodySpacing: CGFloat = 5
    static let readerCaptionSpacing: CGFloat = 4
    static let primaryButtonHeight: CGFloat = 48
    static let primaryButtonRadius: CGFloat = 24
    static let hitSize: CGFloat = 44
}

struct NuriBackground: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.92, green: 0.85, blue: 0.94),
                                Color(red: 1, green: 0.83, blue: 0.83),
                                Color(red: 1, green: 0.98, blue: 0.94)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct CardSurface: ViewModifier {
    var radius: CGFloat = 28
    func body(content: Content) -> some View {
        content.padding(NuriMetrics.cardInset).frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: radius).fill(.white.opacity(0.72))
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius))
            }
            .shadow(color: NuriTheme.ink.opacity(0.08), radius: 10, y: 3)
    }
}

struct NuriIcon: View {
    let name: String
    var size: CGFloat = 20
    var tint: Color = NuriTheme.accent
    private static let vectors: [String:(String,CGFloat)] = [
        "chevron.left": ("Back",1), "chevron.right": ("Next",1),
        "headphones": ("Listen",0.90), "arrow.down": ("Down",1),
        "doc.on.doc": ("Copy",1), "hand.thumbsdown": ("Dislike",1), "bookmark": ("Save",1),
        "plus": ("Plus",1), "mic": ("Mic",1), "arrow.up": ("Send",1),
        "play.fill": ("Play",0.92), "pause.fill": ("Pause",0.92),
        "goforward.15": ("Skip",0.93), "gobackward.15": ("Rewind",0.93),
        "repeat": ("Repeat",0.975), "xmark": ("Close",0.5),
        "arrow.clockwise": ("Retry",0.75), "hand.thumbsup": ("Upvote",0.67)
    ]
    var body: some View {
        Group {
            if let (file, scale) = Self.vectors[name] {
                Image("Push" + file).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: size * scale, height: size * scale)
            } else {
                Image(systemName: name).font(.system(size: size, weight: .regular)).symbolRenderingMode(.monochrome)
            }
        }.foregroundColor(tint).frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct StableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.contentShape(Rectangle()) }
}

struct MediaPlaceholder: View {
    var cornerRadius: CGFloat = 20
    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(Color(red: 0.83, green: 0.82, blue: 0.83))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(.black.opacity(0.04), lineWidth: 1))
            .accessibilityLabel("配图占位")
    }
}

struct BackdropBlur: UIViewRepresentable {
    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialLight))
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}

/// Low-intensity blur, without the gray system-material tint used by the page fades.
struct ClearLensBlur: UIViewRepresentable {
    func makeUIView(context: Context) -> LensView { LensView() }
    func updateUIView(_ uiView: LensView, context: Context) {}
    final class LensView: UIVisualEffectView {
        private var animator: UIViewPropertyAnimator?
        init() {
            super.init(effect: nil)
            backgroundColor = .clear; isOpaque = false; isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            animator?.stopAnimation(true)
            effect = nil
            guard window != nil else { animator = nil; return }
            let animation = UIViewPropertyAnimator(duration: 1, curve: .linear) { [weak self] in
                self?.effect = UIBlurEffect(style: .light)
            }
            animator = animation
            animation.startAnimation(); animation.pauseAnimation(); animation.fractionComplete = 0.16
        }
        deinit { animator?.stopAnimation(true) }
    }
}

struct GlassLens: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        ZStack {
            if reduceTransparency { Circle().fill(Color(red: 1, green: 0.98, blue: 0.95)) }
            else { ClearLensBlur().clipShape(Circle()) }
            Circle().fill(LinearGradient(colors: [.white.opacity(0.1), .clear, .white.opacity(0.03)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Circle().strokeBorder(LinearGradient(stops: [
                .init(color: .white.opacity(0.95), location: 0),
                .init(color: .white.opacity(0.38), location: 0.24),
                .init(color: NuriTheme.ink.opacity(0.15), location: 0.52),
                .init(color: .white.opacity(0.22), location: 0.72),
                .init(color: .white.opacity(0.9), location: 1)
            ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            Circle().inset(by: 1.5).stroke(.white.opacity(0.22), lineWidth: 0.5)
        }
        .shadow(color: NuriTheme.ink.opacity(0.1), radius: 3, x: 0, y: 2)
        .allowsHitTesting(false)
    }
}

struct BottomFade: View {
    var body: some View {
        BackdropBlur()
            .mask(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
            .padding(.top, -24).ignoresSafeArea(edges: .bottom).allowsHitTesting(false)
    }
}

/// Permanent status-bar backdrop; the floating controls themselves may disappear.
struct TopFade: View {
    var body: some View {
        BackdropBlur()
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.45), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            .allowsHitTesting(false)
    }
}

struct PushNavigationRow: View {
    let title: String
    let label: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: action) {
                NuriIcon(name: "chevron.left", size: 24, tint: NuriTheme.ink)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(label).accessibilityIdentifier(identifier)
            Text(title).font(NuriTheme.font(20, bold: true)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).foregroundColor(NuriTheme.ink)
        .frame(minHeight: 44)
    }
}

struct CompactAction: View {
    let icon: String
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            NuriIcon(name: icon, size: 20).frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize).contentShape(Rectangle())
        }.buttonStyle(StableButtonStyle()).accessibilityLabel(label)
    }
}

struct CopyNotice: View {
    var label = "已复制"
    var body: some View {
        Text(label).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
            .padding(.horizontal, 20).frame(height: 44)
            .background(.regularMaterial, in: Capsule()).allowsHitTesting(false)
    }
}

struct CitationPill: View {
    let count: Int
    var primary: URL?
    var page: URL?
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                PushArtwork(primary: primary, page: page, purpose: .citation).frame(width: 26, height: 26).clipShape(Circle())
                if count > 1 { Text("+\(count - 1)").font(NuriTheme.font(12)) }
            }.padding(.horizontal, 8).padding(.vertical, 6).background(Color(red: 1, green: 0.98, blue: 0.95), in: Capsule())
        }.frame(minHeight: NuriMetrics.hitSize).accessibilityLabel("查看 \(count) 篇参考来源")
    }
}

enum ReadingPosition {
    static func restore(relativeOffset: Double, contentHeight: Double, viewportHeight: Double, topInset: Double, bottomInset: Double) -> Double {
        let start = -topInset
        let end = max(start, contentHeight - viewportHeight + bottomInset)
        return min(max(relativeOffset - topInset, start), end)
    }
    static func isAtEnd(offset: Double, contentHeight: Double, viewportHeight: Double, topInset: Double = 0, bottomInset: Double = 0, tolerance: Double = 24) -> Bool {
        guard viewportHeight > 0 else { return false }
        let start = -topInset
        let end = max(start, contentHeight - viewportHeight + bottomInset)
        guard end - start > tolerance else { return false }
        return offset >= end - tolerance
    }
}

final class ScrollMemory: ObservableObject {
    @Published private(set) var revision = 0
    private(set) var relativeOffset: Double?
    private(set) var suspended = false
    private(set) var jumpToEnd: Bool?
    private(set) var animateJump = false
    var atEnd = false
    func record(offset: Double, topInset: Double) {
        guard !suspended else { return }
        relativeOffset = max(0, offset + topInset)
    }
    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if !value { restore() }
    }
    func restore() { revision += 1 }
    func jump(toEnd: Bool, animated: Bool = false) {
        jumpToEnd = toEnd; animateJump = animated; revision += 1
    }
    func finishJump(offset: Double, topInset: Double) {
        if jumpToEnd != nil { record(offset: offset, topInset: topInset) }
        jumpToEnd = nil; animateJump = false
    }
}

struct ScrollActivity {
    let atTop: Bool
    let touching: Bool
    let atEnd: Bool
    let scrolling: Bool
}

/// Observes the existing scroll recognizer and geometry; never competes for a drag.
// Observe a finger landing anywhere in the article, even without a pan.
// Remain passive so buttons, selection and interactive scrolling keep their gestures.
private final class ReaderContact: UIGestureRecognizer {
    var notify: ((Bool) -> Void)?
    private var contacts = Set<UITouch>()

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let first = contacts.isEmpty
        contacts.formUnion(touches)
        if first { notify?(true) }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        contacts.subtract(touches)
        if contacts.isEmpty {
            notify?(false)
            state = .failed
        }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        touchesEnded(touches, with: event)
    }
    override func reset() {
        if !contacts.isEmpty { contacts.removeAll(); notify?(false) }
        super.reset()
    }
}

struct ScrollActivityProbe: UIViewRepresentable {
    @ObservedObject var memory: ScrollMemory
    var readerTouch: ((Bool) -> Void)? = nil
    let changed: (ScrollActivity) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(memory: memory, readerTouch: readerTouch, changed: changed) }
    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.attach = { [weak coordinator = context.coordinator] view in coordinator?.attach(from: view) }
        return view
    }
    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.changed = changed
        context.coordinator.readerTouch = readerTouch
        context.coordinator.updateRequest()
    }
    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) { coordinator.detach() }
    final class ProbeView: UIView {
        var attach: ((UIView) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); attach?(self) }
        override func layoutSubviews() { super.layoutSubviews(); attach?(self) }
    }
    final class Coordinator: NSObject {
        var changed: (ScrollActivity) -> Void
        let memory: ScrollMemory
        weak var scroll: UIScrollView?
        private var observations: [NSKeyValueObservation] = []
        private var revision = -1
        private var needsRestore = false
        private var scheduled = false
        var readerTouch: ((Bool) -> Void)?
        private var contact: ReaderContact?
        init(memory: ScrollMemory, readerTouch: ((Bool) -> Void)?, changed: @escaping (ScrollActivity) -> Void) {
            self.memory = memory
            self.readerTouch = readerTouch
            self.changed = changed
        }
        func updateRequest() {
            if revision != memory.revision {
                revision = memory.revision
                needsRestore = memory.relativeOffset != nil || memory.jumpToEnd != nil
                scheduleRestore()
            }
        }
        private func scheduleRestore() {
            guard needsRestore, !scheduled, !memory.suspended else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.scheduled = false
                self.restoreIfReady()
            }
        }
        private func restoreIfReady() {
            guard needsRestore, !memory.suspended, let sv = scroll, sv.window != nil,
                  sv.bounds.height > 0, sv.contentSize.height > 0 else { return }
            // A new user gesture always wins over a pending restoration.
            guard !sv.isDragging, !sv.isTracking, !sv.isDecelerating else { needsRestore = false; return }
            sv.layoutIfNeeded()
            let top = Double(sv.adjustedContentInset.top)
            let bottom = Double(sv.adjustedContentInset.bottom)
            let end = max(-top, Double(sv.contentSize.height - sv.bounds.height) + bottom)
            let target: Double
            if let jump = memory.jumpToEnd { target = jump ? end : -top }
            else { target = ReadingPosition.restore(relativeOffset: memory.relativeOffset ?? 0, contentHeight: Double(sv.contentSize.height), viewportHeight: Double(sv.bounds.height), topInset: top, bottomInset: bottom) }
            let animated = memory.jumpToEnd != nil && memory.animateJump
            needsRestore = false
            memory.finishJump(offset: target, topInset: top)
            sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: target), animated: animated)
            report(scrolling: false)
        }
        func attach(from view: UIView) {
            var ancestor = view.superview
            while let candidate = ancestor {
                if let sv = candidate as? UIScrollView {
                    guard scroll !== sv else { scheduleRestore(); return }
                    detach(); scroll = sv
                    if readerTouch != nil {
                        let observer = ReaderContact(target: nil, action: nil)
                        observer.cancelsTouchesInView = false
                        observer.delaysTouchesBegan = false
                        observer.delaysTouchesEnded = false
                        observer.notify = { [weak self] in self?.readerTouch?($0) }
                        sv.addGestureRecognizer(observer)
                        contact = observer
                    }
                    needsRestore = memory.relativeOffset != nil || memory.jumpToEnd != nil
                    sv.panGestureRecognizer.addTarget(self, action: #selector(panChanged(_:)))
                    observations = [
                        sv.observe(\.contentOffset, options: [.old, .new]) { [weak self] sv, change in
                            guard change.oldValue != change.newValue else { return }
                            if sv.isTracking || sv.isDragging || sv.isDecelerating {
                                self?.needsRestore = false
                                self?.memory.record(offset: Double(sv.contentOffset.y), topInset: Double(sv.adjustedContentInset.top))
                            }
                            self?.report(scrolling: sv.isTracking || sv.isDragging || sv.isDecelerating)
                        },
                        sv.observe(\.contentSize) { [weak self] _, _ in self?.scheduleRestore(); self?.report(scrolling: false) },
                        sv.observe(\.bounds, options: [.old, .new]) { [weak self] _, change in
                            if change.oldValue?.size != change.newValue?.size {
                                self?.needsRestore = self?.memory.relativeOffset != nil || self?.memory.jumpToEnd != nil
                                self?.scheduleRestore(); self?.report(scrolling: false)
                            }
                        },
                        sv.observe(\.adjustedContentInset, options: [.old, .new]) { [weak self] _, change in
                            if change.oldValue != change.newValue {
                                self?.needsRestore = self?.memory.relativeOffset != nil || self?.memory.jumpToEnd != nil
                                self?.scheduleRestore()
                            }
                        }
                    ]
                    scheduleRestore()
                    report(scrolling: false)
                    return
                }
                ancestor = candidate.superview
            }
        }
        private func report(scrolling: Bool, touching: Bool? = nil) {
            guard let sv = scroll else { return }
            let event = ScrollActivity(
                atTop: sv.contentOffset.y + sv.adjustedContentInset.top <= 1,
                touching: touching ?? (sv.isTracking || sv.isDragging),
                atEnd: ReadingPosition.isAtEnd(offset: Double(sv.contentOffset.y), contentHeight: Double(sv.contentSize.height), viewportHeight: Double(sv.bounds.height), topInset: Double(sv.adjustedContentInset.top), bottomInset: Double(sv.adjustedContentInset.bottom)),
                scrolling: scrolling)
            if !memory.suspended {
                let fits = sv.contentSize.height + sv.adjustedContentInset.top + sv.adjustedContentInset.bottom <= sv.bounds.height + 24
                memory.atEnd = event.atEnd || fits
            }
            DispatchQueue.main.async { [weak self] in self?.changed(event) }
        }
        @objc private func panChanged(_ pan: UIPanGestureRecognizer) {
            report(scrolling: true, touching: pan.state == .began || pan.state == .changed)
        }
        func detach() {
            if let contact {
                contact.notify = nil
                scroll?.removeGestureRecognizer(contact)
                self.contact = nil
            }
            scroll?.panGestureRecognizer.removeTarget(self, action: #selector(panChanged(_:)))
            observations = []; scroll = nil
        }
    }
}
