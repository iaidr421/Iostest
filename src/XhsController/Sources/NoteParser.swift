import Foundation

/// 小红书首页控件树解析（逻辑与 C# FeedBrowser.ParseNoteCells 一致）
final class NoteParser: NSObject, XMLParserDelegate {
    struct NoteCell {
        let title: String
        let author: String
        let likes: String
        let x: Int
        let y: Int
        let width: Int
        let height: Int
        var key: String { title + "|" + author }
    }

    private var notes: [NoteCell] = []
    private var texts: [String] = []
    private var cellX = 0
    private var cellY = 0
    private var cellW = 0
    private var cellH = 0
    private var depthInCell = 0

    static func parse(_ xml: String) -> [NoteCell] {
        let delegate = NoteParser()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = delegate
        parser.parse()
        return delegate.notes
    }

    /// 首页特征：发现/同城/关注按钮命中 2 个以上
    static func isFeedPage(_ xml: String) -> Bool {
        var marks = 0
        for key in ["发现", "同城", "关注"] {
            if xml.contains("label=\"\(key)\"") {
                marks += 1
            }
        }
        return marks >= 2
    }

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        if elementName == "XCUIElementTypeCell" {
            cellX = Int(attributeDict["x"] ?? "") ?? 0
            cellY = Int(attributeDict["y"] ?? "") ?? 0
            cellW = Int(attributeDict["width"] ?? "") ?? 0
            cellH = Int(attributeDict["height"] ?? "") ?? 0
            texts = []
            depthInCell = 1
        } else if depthInCell > 0 {
            depthInCell += 1
            if elementName == "XCUIElementTypeStaticText" {
                texts.append(attributeDict["label"] ?? "")
            }
        }
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        guard depthInCell > 0 else { return }
        if elementName == "XCUIElementTypeCell" {
            finalizeCell()
            depthInCell = 0
        } else {
            depthInCell -= 1
        }
    }

    private func finalizeCell() {
        guard cellH >= 200, texts.count >= 3 else { return }

        let title = texts[0]
        guard !title.isEmpty, !isTimeText(title) else { return }

        let author = texts.count > 2 ? texts[2] : ""
        let likes = texts.count > 3 ? texts[3] : ""
        guard isLikeCount(likes) else { return }

        notes.append(NoteCell(
            title: title,
            author: author,
            likes: likes,
            x: cellX,
            y: cellY,
            width: cellW,
            height: cellH
        ))
    }

    private func isTimeText(_ text: String) -> Bool {
        text.contains("前发布") || text.contains("分钟前")
            || text.contains("小时前") || text.contains("天前")
    }

    private func isLikeCount(_ text: String) -> Bool {
        if text.isEmpty { return true }
        var body = text
        if body.hasSuffix("万") {
            body.removeLast()
        }
        if body.isEmpty { return false }
        for ch in body {
            if ch != "." && !(ch >= "0" && ch <= "9") {
                return false
            }
        }
        return true
    }
}
