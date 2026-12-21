import Foundation
import UIKit

/// WDA `/source` 控件树的原生解析（方案 §7.4.1：XML 不进 JS，定位在原生层完成）。
///
/// 用途：
/// - `ctx.ui.find/exists/waitFor/tap/type` 在 WDA 元素查询不可用时的兜底定位；
/// - `ctx.app.openUrl` 判定「链接是否真的落到目标 App」时，识别 Safari 的
///   「在小红书中打开此页」确认条并点「打开」。
///
/// 支持的选择器子集与方案 §7.4.1 对齐：`label`、`id`、`predicate`、`classChain`、`xpath`、`point`。
final class UiTree {
    final class Node {
        var attributes: [String: String]
        weak var parent: Node?
        private(set) var children: [Node] = []

        init(attributes: [String: String], parent: Node?) {
            self.attributes = attributes
            self.parent = parent
        }

        func append(_ child: Node) {
            children.append(child)
        }

        var type: String { attributes["type"] ?? "" }
        var label: String { attributes["label"] ?? "" }
        var name: String { attributes["name"] ?? "" }
        var value: String { attributes["value"] ?? "" }
        var isVisible: Bool { (attributes["visible"] ?? "true").lowercased() != "false" }

        var frame: CGRect {
            let x = Double(attributes["x"] ?? "") ?? 0
            let y = Double(attributes["y"] ?? "") ?? 0
            let width = Double(attributes["width"] ?? "") ?? 0
            let height = Double(attributes["height"] ?? "") ?? 0
            return CGRect(x: x, y: y, width: width, height: height)
        }

        /// 深度优先展开（含自身）。
        func flattened(into output: inout [Node]) {
            output.append(self)
            for child in children {
                child.flattened(into: &output)
            }
        }
    }

    let root: Node
    let allNodes: [Node]
    let screenSize: CGSize

    private init(root: Node) {
        self.root = root
        var nodes: [Node] = []
        root.flattened(into: &nodes)
        self.allNodes = nodes

        var width: CGFloat = 0
        var height: CGFloat = 0
        for node in nodes {
            let frame = node.frame
            width = Swift.max(width, frame.maxX)
            height = Swift.max(height, frame.maxY)
        }
        if width <= 0 || height <= 0 {
            let bounds = UIScreen.main.bounds
            width = bounds.width
            height = bounds.height
        }
        self.screenSize = CGSize(width: width, height: height)
    }

    static func parse(_ xml: String) -> UiTree? {
        guard let data = xml.data(using: .utf8), !data.isEmpty else { return nil }
        let parser = XMLParser(data: data)
        let delegate = Delegate()
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else { return nil }
        return UiTree(root: root)
    }

    /// 归一化（0–1）点：把控件中心换算成屏幕比例，供 `ctx.ui.tap*` 使用。
    func normalizedCenter(of node: Node) -> (x: Double, y: Double) {
        let frame = node.frame
        guard screenSize.width > 0, screenSize.height > 0 else { return (0.5, 0.5) }
        let x = Double(frame.midX / screenSize.width)
        let y = Double(frame.midY / screenSize.height)
        return (Swift.min(Swift.max(x, 0), 1), Swift.min(Swift.max(y, 0), 1))
    }

    /// 找到第一个 label / name / value 命中候选文本的按钮（Safari 系统确认条）。
    func firstButton(labels: [String]) -> Node? {
        let normalized = labels.map { $0.lowercased() }
        for node in allNodes where node.isVisible {
            guard node.type.lowercased().contains("button") else { continue }
            let candidates = [node.label, node.name, node.value]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            if candidates.contains(where: { normalized.contains($0) }) {
                return node
            }
        }
        return nil
    }

    /// 按选择器查找（`label` / `id` / `predicate` / `classChain` / `xpath`）。
    func find(by: String, value: String, index: Int) -> Node? {
        let key = by.lowercased()
        var matches: [Node] = []

        switch key {
        case "point":
            return nil

        case "label":
            let lowered = value.lowercased()
            matches = allNodes.filter { $0.isVisible && (matchesText($0.label, lowered) || matchesText($0.name, lowered)) }
            if matches.isEmpty {
                // 兜底：模糊包含（WDA label 常被平台改写）。
                matches = allNodes.filter {
                    $0.isVisible
                        && ($0.label.lowercased().contains(lowered) || $0.name.lowercased().contains(lowered))
                }
            }

        case "id":
            let lowered = value.lowercased()
            matches = allNodes.filter { $0.isVisible && $0.name.lowercased() == lowered }

        case "predicate":
            matches = allNodes.filter { $0.isVisible && UiTree.evaluate(predicate: value, on: $0) }

        case "classchain", "class chain":
            let parsed = UiTree.parseClassChain(value)
            matches = allNodes.filter { node in
                if let type = parsed.type, node.type.caseInsensitiveCompare(type) != .orderedSame { return false }
                if let predicate = parsed.predicate, !UiTree.evaluate(predicate: predicate, on: node) { return false }
                return node.isVisible
            }

        case "xpath":
            let parsed = UiTree.parseXPath(value)
            matches = allNodes.filter { node in
                if let type = parsed.type, type != "*", node.type.caseInsensitiveCompare(type) != .orderedSame {
                    return false
                }
                for (attribute, expected) in parsed.attributes {
                    let actual = node.attributes[attribute] ?? ""
                    if actual.caseInsensitiveCompare(expected) != .orderedSame { return false }
                }
                return node.isVisible
            }

        default:
            return nil
        }

        guard index >= 0, index < matches.count else { return nil }
        return matches[index]
    }

    private func matchesText(_ actual: String, _ expectedLowered: String) -> Bool {
        actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expectedLowered
    }

    // MARK: - 选择器解析

    private static func parseClassChain(_ value: String) -> (type: String?, predicate: String?) {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // 只取最后一段；`**/XCUIElementTypeButton[`label == "x"`]`。
        if let lastSlash = text.lastIndex(of: "/") {
            text = String(text[text.index(after: lastSlash)...])
        }
        guard let bracket = text.firstIndex(of: "[") else {
            return (text.isEmpty ? nil : text, nil)
        }
        let type = String(text[text.startIndex..<bracket])
        var predicate = String(text[text.index(after: bracket)...])
        if predicate.hasSuffix("]") { predicate.removeLast() }
        predicate = predicate.trimmingCharacters(in: CharacterSet(charactersIn: "`'\""))
        return (type.isEmpty ? nil : type, predicate.isEmpty ? nil : predicate)
    }

    private static func parseXPath(_ value: String) -> (type: String?, attributes: [String: String]) {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: "//") {
            text = String(text[range.upperBound...])
        }
        guard let bracket = text.firstIndex(of: "[") else {
            return (text.isEmpty ? nil : text, [:])
        }
        let type = String(text[text.startIndex..<bracket])
        var inner = String(text[text.index(after: bracket)...])
        if inner.hasSuffix("]") { inner.removeLast() }

        var attributes: [String: String] = [:]
        for part in inner.components(separatedBy: " and ") {
            let condition = part.trimmingCharacters(in: .whitespaces)
            guard condition.hasPrefix("@"), let equal = condition.firstIndex(of: "=") else { continue }
            let attribute = String(condition[condition.index(after: condition.startIndex)..<equal])
            var expected = String(condition[condition.index(after: equal)...])
            expected = expected.trimmingCharacters(in: CharacterSet(charactersIn: "'\" "))
            if !attribute.isEmpty {
                attributes[attribute] = expected
            }
        }
        return (type.isEmpty ? nil : type, attributes)
    }

    /// 迷你 predicate：`label == "x"`、`label CONTAINS "x"`、`name BEGINSWITH "y"`，可用 `AND` 连接。
    static func evaluate(predicate: String, on node: Node) -> Bool {
        let clauses = predicate
            .replacingOccurrences(of: "&&", with: " AND ")
            .components(separatedBy: " AND ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !clauses.isEmpty else { return false }
        for clause in clauses {
            if !evaluate(clause: clause, on: node) { return false }
        }
        return true
    }

    private static func evaluate(clause: String, on node: Node) -> Bool {
        let operators = ["==", "!=", "CONTAINS", "BEGINSWITH", "ENDSWITH", "LIKE"]
        for op in operators {
            guard let range = clause.range(of: " \(op) ", options: .caseInsensitive) else { continue }
            let attribute = clause[clause.startIndex..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            var expected = String(clause[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            expected = expected.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))

            let actual = node.attributes[attribute] ?? ""
            switch op.uppercased() {
            case "==":
                return actual.caseInsensitiveCompare(expected) == .orderedSame
            case "!=":
                return actual.caseInsensitiveCompare(expected) != .orderedSame
            case "CONTAINS", "LIKE":
                return actual.range(of: expected, options: .caseInsensitive) != nil
            case "BEGINSWITH":
                return actual.lowercased().hasPrefix(expected.lowercased())
            case "ENDSWITH":
                return actual.lowercased().hasSuffix(expected.lowercased())
            default:
                return false
            }
        }

        // 纯布尔属性：`enabled == true` 之类已由上面处理；单独的 `visible` 视为存在即可。
        return node.attributes[clause] != nil
    }

    // MARK: - XML 解析

    private final class Delegate: NSObject, XMLParserDelegate {
        var root: Node?
        private var stack: [Node] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            var attributes = attributeDict
            if attributes["type"] == nil {
                attributes["type"] = elementName
            }

            let node = Node(attributes: attributes, parent: stack.last)
            stack.last?.append(node)
            stack.append(node)
            if root == nil {
                root = node
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if !stack.isEmpty {
                stack.removeLast()
            }
        }
    }
}
