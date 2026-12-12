// 改编自 Caby 的原生 Markdown 与代码渲染实现。
import AppKit

extension NSTextView {
    func syncTextContainerWidth(_ width: CGFloat) -> NSTextContainer? {
        guard let textContainer else { return nil }
        let size = NSSize(width: max(1, width - 2 * textContainerInset.width), height: .greatestFiniteMagnitude)
        if abs(textContainer.containerSize.width - size.width) > 0.5
            || textContainer.containerSize.height != size.height
        {
            textContainer.containerSize = size
        }
        return textContainer
    }

    func measuredTextHeight(for width: CGFloat, minimum: CGFloat) -> CGFloat {
        guard let layoutManager, let container = syncTextContainerWidth(width) else { return minimum }
        layoutManager.ensureLayout(for: container)
        let height = max(layoutManager.usedRect(for: container).maxY, layoutManager.extraLineFragmentUsedRect.maxY)
        return max(minimum, ceil(height + 2 * textContainerInset.height))
    }
}
