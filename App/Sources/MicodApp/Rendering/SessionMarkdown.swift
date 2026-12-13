// 改编自 Caby 的原生 Markdown 与代码渲染实现。
import AppKit
import SwiftUI

@MainActor
struct SessionMarkdown: View {
    let content: String
    let language: String?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let segments = MarkdownDocumentBuilder.segments(from: content, colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 11) {
            ForEach(segments.indices, id: \.self) { index in
                switch segments[index] {
                case let .prose(attributed):
                    NativeSelectableText(attributedText: attributed)
                case let .codeBlock(blockLanguage, code):
                    markdownCodeBlock(code: code, language: blockLanguage)
                case let .table(rows):
                    markdownTable(rows)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func markdownTable(_ rows: [[NSAttributedString]]) -> some View {
        let widths = (rows.first?.indices ?? 0..<0).map { column in
            min(260, max(44, ceil(rows.map { $0[column].size().width }.max() ?? 0)))
        }
        return ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 8) {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 {
                        Divider().gridCellUnsizedAxes(.horizontal)
                    }
                    GridRow(alignment: .top) {
                        ForEach(widths.indices, id: \.self) { column in
                            NativeSelectableText(attributedText: rows[index][column])
                                .frame(width: widths[column], alignment: .leading)
                        }
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(10)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(.quaternary.opacity(0.28), in: .rect(cornerRadius: 12))
    }

    private func markdownCodeBlock(code: String, language blockLanguage: String?) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let declared = blockLanguage?.split(whereSeparator: \.isWhitespace).first.map(String.init)
        let syntax = declared ?? language
        let attributed = CodeHighlighting.attributedCodeText(code, language: syntax, colorScheme: colorScheme)
        return VStack(alignment: .leading, spacing: 4) {
            if let declared {
                Text(declared)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 11)
                    .padding(.top, 8)
            }
            NativeSelectableText(
                attributedText: attributed,
                inset: NSSize(width: 11, height: declared == nil ? 9 : 6)
            )
            .padding(.bottom, declared == nil ? 0 : 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: shape)
        .overlay { shape.strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.5).allowsHitTesting(false) }
    }
}

/// 非滚动、只读、原生 AppKit NSTextView，消除 macOS SwiftUI Text.textSelection 的选区抖动并阻止拖选时误拖窗口。
@MainActor
struct NativeSelectableText: NSViewRepresentable {
    let attributedText: NSAttributedString
    var inset: NSSize = .zero

    func makeNSView(context: Context) -> SelectableNSTextView {
        let view = SelectableNSTextView()
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.isAutomaticLinkDetectionEnabled = false
        view.displaysLinkToolTips = true
        view.textContainerInset = inset
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.textContainer?.lineBreakMode = .byWordWrapping
        view.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        return view
    }

    func updateNSView(_ view: SelectableNSTextView, context: Context) {
        var changed = false
        if view.textContainerInset != inset {
            view.textContainerInset = inset
            changed = true
        }
        if view.renderedText !== attributedText {
            view.renderedText = attributedText
            view.textStorage?.setAttributedString(attributedText)
            changed = true
        }
        if changed {
            view.invalidateIntrinsicContentSize()
            view.needsLayout = true
            view.needsDisplay = true
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: SelectableNSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return CGSize(width: width, height: view.measuredTextHeight(for: width, minimum: 16))
    }

    final class SelectableNSTextView: NSTextView {
        var renderedText: NSAttributedString?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func layout() {
            super.layout()
            _ = syncTextContainerWidth(bounds.width)
        }
    }
}

@MainActor
private enum MarkdownDocumentBuilder {
    enum Segment {
        case prose(NSAttributedString)
        case codeBlock(language: String?, code: String)
        case table([[NSAttributedString]])
    }

    private final class Document {
        let segments: [Segment]

        init(_ segments: [Segment]) { self.segments = segments }
    }

    private static let cache: NSCache<TextRenderKey, Document> = {
        let cache = NSCache<TextRenderKey, Document>()
        cache.countLimit = 48
        cache.totalCostLimit = 2 * 1_024 * 1_024
        return cache
    }()

    private struct ProseBlock {
        let leafKind: PresentationIntent.Kind?
        let listItemOrdinal: Int?
        let listOrdered: Bool
        let listDepth: Int
        let isBlockQuote: Bool
        let text: NSMutableAttributedString
    }

    private struct TableBlock {
        let id: Int
        var rowID: Int?
        var rows: [[NSMutableAttributedString]] = []
    }

    static func segments(from markdown: String, colorScheme: ColorScheme) -> [Segment] {
        let key = TextRenderKey(text: markdown, dark: colorScheme == .dark)
        if let document = cache.object(forKey: key) { return document.segments }
        let segments = buildSegments(from: markdown, dark: key.dark)
        cache.setObject(Document(segments), forKey: key, cost: markdown.utf8.count * 4)
        return segments
    }

    private static func buildSegments(from markdown: String, dark: Bool) -> [Segment] {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: markdown, options: options), !parsed.characters.isEmpty else {
            return [.prose(plainFallback(markdown))]
        }

        var result: [Segment] = []
        var proseBlocks: [ProseBlock] = []
        var currentBlockID: Int?
        var activeTable: TableBlock?
        var activeCode: (id: Int, language: String?, text: String)?
        func flushProse() {
            guard !proseBlocks.isEmpty else { return }
            let rendered = composeProse(proseBlocks)
            if rendered.length > 0 {
                result.append(.prose(rendered))
            }
            proseBlocks.removeAll()
            currentBlockID = nil
        }

        func flushCode() {
            guard let code = activeCode else { return }
            let trimmed = code.text.hasSuffix("\n") ? String(code.text.dropLast()) : code.text
            result.append(.codeBlock(language: code.language, code: trimmed))
            activeCode = nil
        }

        func flushTable() {
            guard let table = activeTable else { return }
            result.append(.table(table.rows))
            activeTable = nil
        }

        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            let components = run.presentationIntent?.components ?? []

            if let codeComponent = components.first(where: {
                if case .codeBlock = $0.kind { return true }
                return false
            }) {
                flushProse()
                flushTable()
                let languageHint: String?
                if case let .codeBlock(hint) = codeComponent.kind { languageHint = hint } else { languageHint = nil }
                if var active = activeCode, active.id == codeComponent.identity {
                    active.text += text
                    activeCode = active
                } else {
                    flushCode()
                    activeCode = (codeComponent.identity, languageHint, text)
                }
                continue
            }

            flushCode()

            let tableRow = components.first {
                switch $0.kind {
                case .tableHeaderRow, .tableRow: return true
                default: return false
                }
            }
            if let tableRow, let table = components.first(where: {
                if case .table = $0.kind { return true }
                return false
            }), case let .table(columns) = table.kind,
               let cell = components.first(where: {
                   if case .tableCell = $0.kind { return true }
                   return false
               }), case let .tableCell(column) = cell.kind, columns.indices.contains(column) {
                flushProse()
                if activeTable?.id != table.identity {
                    flushTable()
                    activeTable = TableBlock(id: table.identity)
                }
                let isHeader: Bool
                if case .tableHeaderRow = tableRow.kind { isHeader = true } else { isHeader = false }
                if activeTable?.rowID != tableRow.identity {
                    activeTable?.rows.append(columns.map { _ in NSMutableAttributedString() })
                    activeTable?.rowID = tableRow.identity
                }
                activeTable?.rows.last?[column].append(
                    styledRun(text, run: run, headerLevel: nil, isBlockQuote: false, isTableHeader: isHeader, dark: dark)
                )
                continue
            }
            flushTable()

            let leaf = components.first
            let blockID = leaf?.identity ?? -1
            let headerLevel: Int? = {
                if case let .header(level) = leaf?.kind { return level }
                return nil
            }()
            let isBlockQuote = components.contains {
                if case .blockQuote = $0.kind { return true }
                return false
            }

            if currentBlockID != blockID {
                let listItem = components.first {
                    if case .listItem = $0.kind { return true }
                    return false
                }
                let ordinal: Int? = {
                    if case let .listItem(value) = listItem?.kind { return value }
                    return nil
                }()
                let listContainer = components.first {
                    switch $0.kind {
                    case .orderedList, .unorderedList: return true
                    default: return false
                    }
                }
                let isOrdered: Bool = {
                    if case .orderedList = listContainer?.kind { return true }
                    return false
                }()
                let listDepth = components.reduce(into: 0) { count, item in
                    switch item.kind {
                    case .orderedList, .unorderedList: count += 1
                    default: break
                    }
                }
                let block = ProseBlock(
                    leafKind: leaf?.kind,
                    listItemOrdinal: ordinal,
                    listOrdered: isOrdered,
                    listDepth: max(0, listDepth - 1),
                    isBlockQuote: isBlockQuote,
                    text: NSMutableAttributedString()
                )
                if let ordinal {
                    let marker = isOrdered ? "\(ordinal). " : "• "
                    block.text.append(NSAttributedString(
                        string: marker,
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 14, weight: .regular),
                            .foregroundColor: NSColor.secondaryLabelColor
                        ]
                    ))
                }
                proseBlocks.append(block)
                currentBlockID = blockID
            }

            guard !proseBlocks.isEmpty else { continue }
            proseBlocks[proseBlocks.count - 1].text.append(
                styledRun(
                    text, run: run, headerLevel: headerLevel,
                    isBlockQuote: isBlockQuote, isTableHeader: false, dark: dark
                )
            )
        }

        flushCode()
        flushProse()
        flushTable()

        if result.isEmpty {
            return [.prose(plainFallback(markdown))]
        }
        return result
    }

    private static func styledRun(
        _ text: String,
        run: AttributedString.Runs.Run,
        headerLevel: Int?,
        isBlockQuote: Bool,
        isTableHeader: Bool,
        dark: Bool
    ) -> NSAttributedString {
        let inline = run.inlinePresentationIntent ?? []
        let isCode = inline.contains(.code)
        let isBold = inline.contains(.stronglyEmphasized) || headerLevel != nil || isTableHeader
        let isItalic = inline.contains(.emphasized)
        let baseSize: CGFloat = {
            guard let level = headerLevel else { return 14.5 }
            return level <= 2 ? 17 : 15
        }()

        var font: NSFont
        if isCode {
            font = NSFont.monospacedSystemFont(ofSize: baseSize * 0.88, weight: isBold ? .semibold : .regular)
        } else {
            font = NSFont.systemFont(ofSize: baseSize, weight: isBold ? .semibold : .regular)
        }
        if isItalic {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: isBlockQuote ? NSColor.secondaryLabelColor : NSColor.labelColor
        ]
        if isCode {
            attributes[.backgroundColor] = dark
                ? NSColor(white: 1.0, alpha: 0.11)
                : NSColor(white: 0.0, alpha: 0.065)
        }
        if inline.contains(.strikethrough) {
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if let link = run.link {
            attributes[.link] = link
            attributes[.foregroundColor] = NSColor.linkColor
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    private static func composeProse(_ blocks: [ProseBlock]) -> NSAttributedString {
        let combined = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            let isFirst = index == 0
            let isLast = index == blocks.count - 1
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping

            if case .header = block.leafKind {
                style.lineSpacing = 3.5
                style.paragraphSpacingBefore = isFirst ? 0 : 8
                style.paragraphSpacing = isLast ? 0 : 4
            } else if block.listItemOrdinal != nil {
                style.lineSpacing = 5
                style.paragraphSpacing = isLast ? 0 : 4
                let baseIndent = CGFloat(block.listDepth) * 14
                style.firstLineHeadIndent = 2 + baseIndent
                style.headIndent = (block.listOrdered ? 20 : 14) + baseIndent
            } else if block.isBlockQuote {
                style.lineSpacing = 5
                style.paragraphSpacing = isLast ? 0 : 6
                style.firstLineHeadIndent = 10
                style.headIndent = 10
            } else {
                style.lineSpacing = 5.5
                style.paragraphSpacing = isLast ? 0 : 10
            }

            let entry = NSMutableAttributedString(attributedString: block.text)
            if !isLast { entry.append(NSAttributedString(string: "\n")) }
            entry.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: entry.length))
            combined.append(entry)
        }
        return combined
    }

    private static func plainFallback(_ text: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 5.5
        style.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style
        ])
    }
}
