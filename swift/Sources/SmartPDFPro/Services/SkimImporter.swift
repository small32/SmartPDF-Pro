import AppKit
import Foundation

enum SkimImporter {
    static func annotations(from url: URL) -> [SkimAnnotation] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let root = unarchive(data)
        guard let notes = (root as? [[String: Any]]) ?? ((root as? [Any])?.compactMap { $0 as? [String: Any] }) else {
            return []
        }
        return notes.compactMap(parse)
    }

    private static func unarchive(_ data: Data) -> Any? {
        if let object = try? NSKeyedUnarchiver.unarchiveTopLevelObjectWithData(data) {
            return object
        }
        return try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    }

    private static func parse(_ note: [String: Any]) -> SkimAnnotation? {
        guard let rawType = string(note["type"]) else { return nil }
        let typeName = rawType.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let type: SkimAnnotationType
        switch typeName {
        case "Note", "Text": type = .note
        case "Square": type = .square
        case "Highlight": type = .highlight
        case "Underline": type = .underline
        case "StrikeOut": type = .strike
        case "Ink": type = .ink
        case "FreeText": type = .text
        default: return nil
        }

        guard let page = integer(note["pageIndex"]), page >= 0,
              let boundsString = string(note["bounds"]),
              let bounds = parseBounds(boundsString) else { return nil }

        let text = string(note["contents"]) ?? string(note["string"]) ?? ""
        let hasGeometry = type == .square || type == .highlight || type == .underline || type == .strike || type == .ink
        guard !text.isEmpty || hasGeometry else { return nil }

        var points: [NSPoint]?
        if type == .ink, let lists = note["pointLists"] as? [[String]] {
            points = lists
                .flatMap { $0.compactMap(parsePoint) }
                .map { NSPoint(x: $0.x + bounds.origin.x, y: $0.y + bounds.origin.y) }
            if points?.isEmpty == true { points = nil }
        }

        return SkimAnnotation(
            pageIndex: page,
            type: type,
            bounds: bounds,
            contents: text,
            color: color(note["color"]),
            points: points
        )
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func color(_ value: Any?) -> NSColor? {
        if let color = value as? NSColor { return color }
        guard let components = value as? [Double], components.count >= 3 else { return nil }
        let alpha = components.count >= 4 ? components[3] : 1
        return NSColor(
            red: CGFloat(components[0]),
            green: CGFloat(components[1]),
            blue: CGFloat(components[2]),
            alpha: CGFloat(alpha)
        )
    }

    private static func parseBounds(_ text: String) -> NSRect? {
        let scanner = Scanner(string: text)
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: "{}, ")
        var x = 0.0, y = 0.0, width = 0.0, height = 0.0
        guard scanner.scanDouble(&x), scanner.scanDouble(&y),
              scanner.scanDouble(&width), scanner.scanDouble(&height),
              width > 0, height > 0 else { return nil }
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private static func parsePoint(_ text: String) -> NSPoint? {
        let scanner = Scanner(string: text)
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: "{}, ")
        var x = 0.0, y = 0.0
        guard scanner.scanDouble(&x), scanner.scanDouble(&y) else { return nil }
        return NSPoint(x: x, y: y)
    }
}
