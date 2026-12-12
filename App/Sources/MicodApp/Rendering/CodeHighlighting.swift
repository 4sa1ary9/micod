// 改编自 Caby 的原生 Markdown 与代码渲染实现。
import AppKit
import SwiftUI

final class TextRenderKey: NSObject {
    let text: String
    let dark: Bool
    let language: String?
    let lineSpacing: CGFloat
    private let keyHash: Int

    override var hash: Int { keyHash }

    init(text: String, dark: Bool, language: String? = nil, lineSpacing: CGFloat = 0) {
        var text = text
        var hasher = Hasher()
        hasher.combine(dark)
        hasher.combine(language)
        hasher.combine(lineSpacing)
        // 键的哈希只取固定长度的文本片段，完整字节由 isEqual 判定。
        text.withUTF8 { bytes in
            let raw = UnsafeRawBufferPointer(bytes)
            hasher.combine(raw.count)
            hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: raw.prefix(32)))
            hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: raw.suffix(32)))
        }
        self.text = text
        self.dark = dark
        self.language = language
        self.lineSpacing = lineSpacing
        keyHash = hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? TextRenderKey,
              hash == other.hash, dark == other.dark, language == other.language, lineSpacing == other.lineSpacing
        else { return false }
        var lhs = text
        var rhs = other.text
        // Swift String 的相等判定会合并规范等价字符，缓存需要保留原始编码。
        return lhs.withUTF8 { lhs in
            rhs.withUTF8 { rhs in
                lhs.count == rhs.count && (lhs.baseAddress == rhs.baseAddress || lhs.elementsEqual(rhs))
            }
        }
    }
}

@MainActor
enum CodeHighlighting {
    private typealias Kind = CodeSyntaxHighlighter.Token.Kind

    private static let cache: NSCache<TextRenderKey, NSAttributedString> = {
        let cache = NSCache<TextRenderKey, NSAttributedString>()
        cache.countLimit = 64
        cache.totalCostLimit = 2 * 1_024 * 1_024
        return cache
    }()

    private static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let lightColors = tokenColors(dark: false)
    private static let darkColors = tokenColors(dark: true)

    static func attributedCodeText(_ code: String, language: String?, colorScheme: ColorScheme) -> NSAttributedString {
        attributedCodeText(for: TextRenderKey(
            text: code, dark: colorScheme == .dark, language: language, lineSpacing: 3.5
        ))
    }

    static func attributedCodeText(for key: TextRenderKey) -> NSAttributedString {
        if let cached = cache.object(forKey: key) { return cached }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = key.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        let styled = NSMutableAttributedString(string: key.text, attributes: [
            .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ])

        let colors = key.dark ? darkColors : lightColors
        for token in CodeSyntaxHighlighter.tokenize(key.text, language: key.language) {
            if let color = colors[token.kind] {
                styled.addAttribute(.foregroundColor, value: color, range: token.range)
            }
        }

        if key.text.contains("⋯") {
            let source = key.text as NSString
            var lineStart = 0
            while lineStart < source.length {
                let line = source.lineRange(for: NSRange(location: lineStart, length: 0))
                if source.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines) == "⋯" {
                    styled.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: line)
                }
                lineStart = NSMaxRange(line)
            }
        }

        let result = NSAttributedString(attributedString: styled)
        cache.setObject(result, forKey: key, cost: key.text.utf8.count * 4)
        return result
    }

    private static func tokenColors(dark: Bool) -> [Kind: NSColor] {
        let hex: [Kind: UInt32] = [
            .comment: dark ? 0x8eab79 : 0x397343,
            .keyword: dark ? 0xe29be3 : 0xad2577,
            .string: dark ? 0xb5d787 : 0xb12732,
            .number: dark ? 0xeac185 : 0x1557ad,
            .typeOrFunction: dark ? 0x8bc9f2 : 0x156681,
            .property: dark ? 0x95d2c8 : 0x6d418c
        ]
        return hex.mapValues { hex in
            NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1
            )
        }
    }
}
