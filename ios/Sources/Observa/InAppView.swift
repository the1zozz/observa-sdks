#if canImport(UIKit) && !os(watchOS)
import UIKit

/// One of the message's colours, or the default when it isn't `#rrggbb`.
func colour(_ value: String, _ fallback: String) -> UIColor {
    let hex = value.count == 7 && value.hasPrefix("#") && value.dropFirst().allSatisfy({ $0.isHexDigit }) ? value : fallback
    let number = UInt32(hex.dropFirst(), radix: 16) ?? 0
    return UIColor(red: CGFloat((number >> 16) & 0xff) / 255, green: CGFloat((number >> 8) & 0xff) / 255,
                   blue: CGFloat(number & 0xff) / 255, alpha: 1)
}

/// Dark words on a light button, light words on a dark one.
func ink(on background: UIColor) -> UIColor {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    background.getRed(&r, green: &g, blue: &b, alpha: &a)
    func channel(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    let luminance = 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
    return luminance > 0.4 ? colour("#111827", "#111827") : .white
}

/// Draws one pop-up in a window of its own above the app: a card in the middle with the app dimmed behind it
/// (`modal`), a card at the top or the bottom, or the whole screen. × and a tap outside a card close it. Arabic reads
/// right to left. On the main thread.
final class InAppWindow {
    private var window: UIWindow?

    /// Nil when no scene of the app is on screen.
    init?(_ message: InAppMessage, clicked: @escaping () -> Void, closed: @escaping () -> Void) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return nil }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.rootViewController = InAppController(message, clicked: clicked, closed: closed)
        window.isHidden = false
        self.window = window
    }

    func dismiss() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }
}

private final class InAppController: UIViewController {
    private let message: InAppMessage
    private let clicked: () -> Void
    private let closed: () -> Void
    private let rtl: Bool
    private var imageTask: URLSessionDataTask?

    init(_ message: InAppMessage, clicked: @escaping () -> Void, closed: @escaping () -> Void) {
        self.message = message
        self.clicked = clicked
        self.closed = closed
        rtl = message.language == "ar"
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit { imageTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        let display = message.display
        let layout = ["modal", "top", "bottom", "full"].contains(display.layout) ? display.layout : "modal"
        let full = layout == "full"
        let fill = colour(display.background, "#ffffff")
        let text = colour(display.text, "#111827")
        let accent = colour(display.accent, "#0f766e")
        let radius = CGFloat(min(max(display.radius, 0), 32))

        // Outside the card: dimmed for a card in the middle, clear otherwise; a tap there closes it.
        view.backgroundColor = full ? fill : (layout == "modal" ? UIColor.black.withAlphaComponent(0.45) : .clear)
        if !full {
            view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(outside(_:))))
        }

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let address = message.image, let url = URL(string: address), ["http", "https"].contains(url.scheme ?? "") {
            let image = UIImageView()
            image.contentMode = .scaleAspectFill
            image.clipsToBounds = true
            image.layer.cornerRadius = max(radius - 4, 0)
            image.isHidden = true
            image.heightAnchor.constraint(equalTo: image.widthAnchor, multiplier: 9.0 / 16).isActive = true
            stack.addArrangedSubview(image)
            stack.setCustomSpacing(12, after: image)
            imageTask = URLSession.shared.dataTask(with: url) { data, _, _ in
                guard let data = data, data.count < 4 * 1024 * 1024, let picture = UIImage(data: data) else { return }
                DispatchQueue.main.async {
                    image.image = picture
                    image.isHidden = false
                }
            }
            imageTask?.resume()
        }
        if let title = message.title {
            let label = words(title, text, size: full ? 24 : 18, bold: true)
            label.accessibilityTraits = .header
            stack.addArrangedSubview(besideClose(label))
        }
        let body = words(message.body, text, size: full ? 17 : 15, bold: false)
        stack.addArrangedSubview(message.title == nil ? besideClose(body) : body)
        if let label = message.button {
            let button = UIButton(type: .system)
            button.setTitle(label, for: .normal)
            button.setTitleColor(ink(on: accent), for: .normal)
            button.titleLabel?.font = .boldSystemFont(ofSize: 16)
            button.titleLabel?.numberOfLines = 0
            button.titleLabel?.textAlignment = .center
            button.backgroundColor = accent
            button.layer.cornerRadius = min(radius, 12)
            button.contentEdgeInsets = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
            button.accessibilityIdentifier = "observa-message-button"
            button.addTarget(self, action: #selector(press), for: .touchUpInside)
            stack.setCustomSpacing(16, after: stack.arrangedSubviews.last!)
            stack.addArrangedSubview(button)
        }

        let close = UIButton(type: .system)
        close.setTitle("×", for: .normal)
        close.setTitleColor(text.withAlphaComponent(0.7), for: .normal)
        close.titleLabel?.font = .systemFont(ofSize: 26)
        close.accessibilityLabel = rtl ? "إغلاق" : "Close"
        close.accessibilityIdentifier = "observa-message-close"
        close.addTarget(self, action: #selector(dismissTapped), for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = fill
        card.accessibilityViewIsModal = true
        view.addSubview(card)
        let guide = view.safeAreaLayoutGuide

        if full {
            let scroll = UIScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(scroll)
            scroll.addSubview(stack)
            NSLayoutConstraint.activate([
                card.topAnchor.constraint(equalTo: view.topAnchor),
                card.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                card.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                card.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: guide.topAnchor, constant: 48),
                scroll.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
                scroll.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
                stack.topAnchor.constraint(greaterThanOrEqualTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
                stack.bottomAnchor.constraint(lessThanOrEqualTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
                stack.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor).with(priority: .defaultLow),
                stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 24),
                stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -24),
            ])
        } else {
            card.layer.cornerRadius = radius
            card.layer.shadowColor = UIColor.black.cgColor
            card.layer.shadowOpacity = 0.2
            card.layer.shadowRadius = 16
            card.layer.shadowOffset = CGSize(width: 0, height: 6)
            card.addSubview(stack)
            let place: NSLayoutConstraint
            switch layout {
            case "top": place = card.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8)
            case "bottom": place = card.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -8)
            default: place = card.centerYAnchor.constraint(equalTo: guide.centerYAnchor)
            }
            NSLayoutConstraint.activate([
                place,
                card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                card.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
                card.widthAnchor.constraint(equalTo: guide.widthAnchor, constant: -32).with(priority: .defaultHigh),
                card.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor, constant: 8),
                card.bottomAnchor.constraint(lessThanOrEqualTo: guide.bottomAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
                stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
                stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
                stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            ])
        }

        // Left and right, not leading and trailing: the message's language decides, not the phone's.
        card.addSubview(close)
        let side = rtl ? close.leftAnchor.constraint(equalTo: card.safeAreaLayoutGuide.leftAnchor, constant: 6)
            : close.rightAnchor.constraint(equalTo: card.safeAreaLayoutGuide.rightAnchor, constant: -6)
        NSLayoutConstraint.activate([
            side,
            close.topAnchor.constraint(equalTo: full ? guide.topAnchor : card.topAnchor, constant: 6),
            close.widthAnchor.constraint(equalToConstant: 40),
            close.heightAnchor.constraint(equalToConstant: 40),
        ])
    }

    /// The first line, with room on the ×'s side.
    private func besideClose(_ label: UILabel) -> UIView {
        let box = UIView()
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            label.leftAnchor.constraint(equalTo: box.leftAnchor, constant: rtl ? 28 : 0),
            label.rightAnchor.constraint(equalTo: box.rightAnchor, constant: rtl ? 0 : -28),
        ])
        return box
    }

    private func words(_ value: String, _ colour: UIColor, size: CGFloat, bold: Bool) -> UILabel {
        let label = UILabel()
        // Plain text, never HTML or markup.
        label.text = value
        label.textColor = colour
        label.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        label.numberOfLines = 0
        label.textAlignment = rtl ? .right : .left
        label.semanticContentAttribute = rtl ? .forceRightToLeft : .forceLeftToRight
        return label
    }

    @objc private func press() { clicked() }

    @objc private func dismissTapped() { closed() }

    @objc private func outside(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: view)
        let card = view.subviews.first
        if let card = card, card.frame.contains(point) { return }
        closed()
    }

    override func accessibilityPerformEscape() -> Bool {
        closed()
        return true
    }
}

private extension NSLayoutConstraint {
    func with(priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
#endif
