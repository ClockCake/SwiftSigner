import SwiftUI

/// SwiftUI 的 Text 会渲染行内样式，标题、列表等块级结构需要单独排版。
struct ReleaseNotesView: View, Equatable {
    let markdown: String
    let baseURL: URL

    var body: some View {
        let blocks = parseBlocks()
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { index in
                let block = blocks[index]
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let marker = block.marker {
                        Text(marker)
                            .foregroundStyle(.secondary)
                    }
                    Text(block.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(block.isHeading ? .isHeader : [])
                }
                .font(block.font)
                .padding(.leading, CGFloat(max(block.depth - 1, 0)) * 14)
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  url.host != nil else { return .discarded }
            return .systemAction
        })
    }

    private struct Block {
        let text: AttributedString
        var font: Font = .footnote
        var isHeading = false
        var marker: String?
        var depth = 0
    }

    private func parseBlocks() -> [Block] {
        guard let parsed = try? AttributedString(markdown: markdown, baseURL: baseURL),
              !parsed.characters.isEmpty else {
            return [Block(text: AttributedString(markdown))]
        }
        return parsed.runs[\.presentationIntent].map { intent, range in
            var block = Block(text: AttributedString(parsed[range]))
            var ordered = false
            // 从外层列表走到所在的列表项，保留嵌套层级及原始编号。
            for component in (intent?.components ?? []).reversed() {
                switch component.kind {
                case .header(let level):
                    block.font = level <= 2 ? .headline : .subheadline.bold()
                    block.isHeading = true
                case .orderedList, .unorderedList:
                    block.depth += 1
                    ordered = component.kind == .orderedList
                case .listItem(let ordinal):
                    block.marker = ordered ? "\(ordinal)." : "•"
                case .codeBlock:
                    block.font = .footnote.monospaced()
                case .blockQuote:
                    block.marker = "▏"
                default:
                    break
                }
            }
            return block
        }
    }
}
