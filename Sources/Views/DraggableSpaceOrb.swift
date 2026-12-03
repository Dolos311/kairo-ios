import SwiftUI
import UIKit

/// 原生 UIKit 液态玻璃可拖动悬浮球 + 系统级 UIMenu：
/// - 用 UIPanGestureRecognizer (cancelsTouchesInView = true) 在拖动开始的瞬间直接取消 UIButton 的菜单高亮/抬起快照，
///   并通过 CoreAnimation transform 平移，彻底杜绝 SwiftUI + GlassEffect 的拖动残影；
/// - 点按或长按后上下滑动，原生弹出 iOS 26 底层液态玻璃 UIMenu；
/// - 切换空间列表直接渲染用户自定义头像并自带前置勾选。
@MainActor
struct DraggableSpaceOrb: UIViewRepresentable {
    let activeSpace: Space
    let spaces: [Space]
    let speedResults: [UUID: SpeedTestStore.Result]
    let currentNode: ProxyNode?
    let hasSessionIssue: Bool
    let maxLeft: CGFloat
    let maxBottom: CGFloat
    @Binding var offsetX: Double
    @Binding var offsetY: Double

    let onOpenSecurityAndVPN: () -> Void
    let onWipeAndRelogin: () -> Void
    let onSwitchSpace: (Space) -> Void
    let onCreateSpace: () -> Void
    let onOpenSettings: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        var config = UIButton.Configuration.glass()
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 5)
        button.configuration = config
        button.showsMenuAsPrimaryAction = true

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.cancelsTouchesInView = true
        pan.minimumNumberOfTouches = 1
        button.addGestureRecognizer(pan)

        context.coordinator.button = button
        updateButtonAppearance(button)
        button.menu = buildMenu()
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.parent = self
        updateButtonAppearance(button)
        button.menu = buildMenu()
    }

    private func updateButtonAppearance(_ button: UIButton) {
        var config = button.configuration ?? .glass()
        config.cornerStyle = .capsule
        config.image = Self.renderAvatarImage(for: activeSpace, size: 32)
        config.imagePadding = 0
        button.configuration = config
        button.accessibilityLabel = "当前空间：\(activeSpace.name)，点按或长按上下滑动选择，拖动换位置"
    }

    private func buildMenu() -> UIMenu {
        // 1. 顶部当前空间条目：延迟彩点 + 延迟 + 国旗 + 节点名 + 右箭头 >
        let (dotColor, latencyText) = latencyIndicator()
        let nodeText: String = {
            guard activeSpace.proxyEnabled, activeSpace.proxy.kind != .none else { return "已关闭 VPN" }
            let ccFlag = flagEmoji(for: activeSpace.proxy.country)
            let name = activeSpace.proxy.nodeLabel ?? "当前节点"
            return ccFlag.isEmpty ? name : "\(ccFlag) \(name)"
        }()
        let topTitle = "\(activeSpace.name) · \(latencyText) · \(nodeText)  ›"
        let topAction = UIAction(
            title: topTitle,
            subtitle: "IP 纯净度、地址风险与 VPN 控制",
            image: Self.renderDotImage(color: dotColor)
        ) { _ in
            onOpenSecurityAndVPN()
        }

        var children: [UIMenuElement] = [topAction]

        if hasSessionIssue {
            let wipe = UIAction(
                title: "一键清理会话并重登",
                image: UIImage(systemName: "exclamationmark.triangle"),
                attributes: .destructive
            ) { _ in
                onWipeAndRelogin()
            }
            children.append(wipe)
        }

        // 2. 切换空间：显示每个空间的自定义头像，当前使用的空间在前面打勾
        if spaces.count > 1 {
            let switchActions = spaces.map { item in
                let isCurrent = (item.id == activeSpace.id)
                return UIAction(
                    title: item.name,
                    image: Self.renderAvatarImage(for: item, size: 24),
                    state: isCurrent ? .on : .off
                ) { _ in
                    onSwitchSpace(item)
                }
            }
            children.append(UIMenu(title: "切换空间", options: .displayInline, children: switchActions))
        }

        // 3. 新建空间与设置
        let create = UIAction(title: "新建空间", image: UIImage(systemName: "plus")) { _ in
            onCreateSpace()
        }
        let settings = UIAction(title: "设置", image: UIImage(systemName: "gearshape")) { _ in
            onOpenSettings()
        }
        children.append(UIMenu(options: .displayInline, children: [create, settings]))

        return UIMenu(children: children)
    }

    private func latencyIndicator() -> (UIColor, String) {
        guard activeSpace.proxyEnabled, activeSpace.proxy.kind != .none else {
            return (.systemRed, "离线")
        }
        guard let node = currentNode else {
            return (.systemYellow, "在线")
        }
        switch speedResults[node.id] {
        case .ms(let ms):
            if ms < 300 { return (.systemGreen, "\(ms)ms") }
            if ms <= 800 { return (.systemYellow, "\(ms)ms") }
            return (.systemRed, "\(ms)ms")
        case .testing:
            return (.systemYellow, "测速中")
        case .failed:
            return (.systemRed, "超时")
        case nil:
            return (.systemGreen, "已连接")
        }
    }

    private func flagEmoji(for country: String?) -> String {
        guard let code = country?.uppercased(), code.count == 2 else { return "" }
        let base: UInt32 = 127397
        var scalars = String.UnicodeScalarView()
        for v in code.unicodeScalars {
            if let s = UnicodeScalar(base + v.value) { scalars.append(s) }
        }
        return String(scalars)
    }

    static func renderAvatarImage(for space: Space, size: CGFloat) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let img = renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: CGSize(width: size, height: size))
            UIBezierPath(ovalIn: rect).addClip()
            if let data = space.avatarImageData, let raw = UIImage(data: data) {
                let scale = max(size / raw.size.width, size / raw.size.height)
                let w = raw.size.width * scale
                let h = raw.size.height * scale
                raw.draw(in: CGRect(x: (size - w) / 2, y: (size - h) / 2, width: w, height: h))
            } else {
                UIColor.secondarySystemFill.setFill()
                ctx.fill(rect)
                let font = UIFont.systemFont(ofSize: size * 0.56)
                let attrs: [NSAttributedString.Key: Any] = [.font: font]
                let text = space.emoji as NSString
                let tSize = text.size(withAttributes: attrs)
                text.draw(at: CGPoint(x: (size - tSize.width) / 2, y: (size - tSize.height) / 2), withAttributes: attrs)
            }
        }
        return img.withRenderingMode(.alwaysOriginal)
    }

    static func renderDotImage(color: UIColor) -> UIImage {
        let size: CGFloat = 12
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let img = renderer.image { _ in
            color.setFill()
            UIBezierPath(ovalIn: CGRect(x: 1, y: 1, width: 10, height: 10)).fill()
        }
        return img.withRenderingMode(.alwaysOriginal)
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: DraggableSpaceOrb
        weak var button: UIButton?
        private var startX: Double = 0
        private var startY: Double = 0

        init(parent: DraggableSpaceOrb) {
            self.parent = parent
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            switch recognizer.state {
            case .began:
                startX = parent.offsetX
                startY = parent.offsetY
                button?.isHighlighted = false
            case .changed:
                let t = recognizer.translation(in: view.superview)
                let nextX = min(max(CGFloat(startX) + t.x, -parent.maxLeft), 0)
                let nextY = min(max(CGFloat(startY) + t.y, 8), parent.maxBottom)
                let dx = nextX - CGFloat(parent.offsetX)
                let dy = nextY - CGFloat(parent.offsetY)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                view.transform = CGAffineTransform(translationX: dx, y: dy)
                CATransaction.commit()
            case .ended, .cancelled, .failed:
                let t = recognizer.translation(in: view.superview)
                let finalX = Double(min(max(CGFloat(startX) + t.x, -parent.maxLeft), 0))
                let finalY = Double(min(max(CGFloat(startY) + t.y, 8), parent.maxBottom))
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                view.transform = .identity
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    parent.offsetX = finalX
                    parent.offsetY = finalY
                }
                CATransaction.commit()
            default:
                break
            }
        }
    }
}
