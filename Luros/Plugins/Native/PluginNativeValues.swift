import LurosCore
import UIKit

/// JSON ↔ UIKit / CoreGraphics codec for the plugin native executor. Plugins
/// describe colors, fonts, geometry and paths as plain JSON; the executor
/// turns them into real values and turns live objects back into descriptors.
enum PluginNativeValues {
    // MARK: Encode

    static func encode(_ value: Any?) -> JSONValue {
        guard let value, !(value is NSNull) else { return .null }
        if let bool = value as? Bool { return .bool(bool) }
        if let number = value as? NSNumber { return .number(number.doubleValue) }
        if let string = value as? String { return .string(string) }
        if let color = value as? UIColor { return encodeColor(color) }
        if let font = value as? UIFont { return encodeFont(font) }
        if let point = value as? CGPoint { return .object(["x": .number(point.x), "y": .number(point.y)]) }
        if let size = value as? CGSize { return .object(["w": .number(size.width), "h": .number(size.height)]) }
        if let rect = value as? CGRect {
            return .object([
                "x": .number(rect.origin.x), "y": .number(rect.origin.y),
                "w": .number(rect.size.width), "h": .number(rect.size.height),
            ])
        }
        if let transform = value as? CGAffineTransform {
            return .object([
                "a": .number(transform.a), "b": .number(transform.b),
                "c": .number(transform.c), "d": .number(transform.d),
                "tx": .number(transform.tx), "ty": .number(transform.ty),
            ])
        }
        if let insets = value as? UIEdgeInsets {
            return .object([
                "top": .number(insets.top), "left": .number(insets.left),
                "bottom": .number(insets.bottom), "right": .number(insets.right),
            ])
        }
        if let array = value as? [Any] { return .array(array.map(encode)) }
        if let dict = value as? [String: Any] {
            return .object(dict.mapValues(encode))
        }
        if let object = value as? NSObject {
            return .object(["class": .string(NSStringFromClass(type(of: object)))])
        }
        return .null
    }

    static func encodeColor(_ color: UIColor) -> JSONValue {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return .string("label")
        }
        return .object([
            "r": .number(Double(red)), "g": .number(Double(green)),
            "b": .number(Double(blue)), "a": .number(Double(alpha)),
        ])
    }

    static func encodeFont(_ font: UIFont) -> JSONValue {
        .object(["name": .string(font.fontName), "size": .number(Double(font.pointSize))])
    }

    // MARK: Decode

    static func decode(_ json: JSONValue, as hint: String?) -> Any? {
        switch hint {
        case "color": return decodeColor(json)
        case "font": return decodeFont(json)
        case "point": return decodePoint(json)
        case "size": return decodeSize(json)
        case "rect": return decodeRect(json)
        case "transform": return decodeTransform(json)
        case "insets", "edgeInsets": return decodeInsets(json)
        case "path": return decodePath(json)
        default: return decodeBasic(json)
        }
    }

    static func decodeBasic(_ json: JSONValue) -> Any? {
        switch json {
        case .null: return nil
        case .bool(let value): return value
        case .number(let value): return NSNumber(value: value)
        case .string(let value): return value
        case .array(let values): return values.map(decodeBasic)
        case .object(let values): return values.mapValues(decodeBasic)
        }
    }

    static func decodeColor(_ json: JSONValue) -> UIColor? {
        if let name = json.stringValue { return semanticColor(name) ?? hexColor(name) }
        guard let obj = json.objectValue else { return nil }
        if let name = obj["name"]?.stringValue, let color = semanticColor(name) { return color }
        let red = obj["r"]?.doubleValue ?? 0
        let green = obj["g"]?.doubleValue ?? 0
        let blue = obj["b"]?.doubleValue ?? 0
        let alpha = obj["a"]?.doubleValue ?? 1
        return UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    static func semanticColor(_ name: String) -> UIColor? {
        switch name {
        case "label": return .label
        case "secondaryLabel": return .secondaryLabel
        case "tertiaryLabel": return .tertiaryLabel
        case "quaternaryLabel": return .quaternaryLabel
        case "systemBackground": return .systemBackground
        case "secondarySystemBackground": return .secondarySystemBackground
        case "tertiarySystemBackground": return .tertiarySystemBackground
        case "systemGroupedBackground": return .systemGroupedBackground
        case "separator": return .separator
        case "opaqueSeparator": return .opaqueSeparator
        case "link": return .link
        case "systemRed": return .systemRed
        case "systemGreen": return .systemGreen
        case "systemBlue": return .systemBlue
        case "systemOrange": return .systemOrange
        case "systemYellow": return .systemYellow
        case "systemPink": return .systemPink
        case "systemPurple": return .systemPurple
        case "systemTeal": return .systemTeal
        case "systemIndigo": return .systemIndigo
        case "systemMint": return .systemMint
        case "systemCyan": return .systemCyan
        case "systemBrown": return .systemBrown
        case "systemGray": return .systemGray
        case "systemGray2": return .systemGray2
        case "systemGray3": return .systemGray3
        case "systemGray4": return .systemGray4
        case "systemGray5": return .systemGray5
        case "systemGray6": return .systemGray6
        case "clear": return .clear
        case "black": return .black
        case "white": return .white
        default: return nil
        }
    }

    static func hexColor(_ text: String) -> UIColor? {
        var hex = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6 || hex.count == 8, let value = UInt64(hex, radix: 16) else { return nil }
        if hex.count == 6 {
            return UIColor(
                red: CGFloat((value >> 16) & 0xff) / 255,
                green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255,
                alpha: 1
            )
        }
        return UIColor(
            red: CGFloat((value >> 24) & 0xff) / 255,
            green: CGFloat((value >> 16) & 0xff) / 255,
            blue: CGFloat((value >> 8) & 0xff) / 255,
            alpha: CGFloat(value & 0xff) / 255
        )
    }

    static func decodeFont(_ json: JSONValue) -> UIFont? {
        guard let obj = json.objectValue else { return nil }
        let size = obj["size"]?.doubleValue ?? Double(UIFont.preferredFont(forTextStyle: .body).pointSize)
        let weight = fontWeight(obj["weight"]?.stringValue)
        if obj["monospaced"]?.boolValue == true {
            return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        }
        if let name = obj["name"]?.stringValue, let font = UIFont(name: name, size: size) { return font }
        return UIFont.systemFont(ofSize: size, weight: weight)
    }

    static func fontWeight(_ name: String?) -> UIFont.Weight {
        switch name {
        case "ultraLight": return .ultraLight
        case "thin": return .thin
        case "light": return .light
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        case "heavy": return .heavy
        case "black": return .black
        default: return .regular
        }
    }

    static func decodePoint(_ json: JSONValue) -> CGPoint? {
        guard let obj = json.objectValue else { return nil }
        return CGPoint(x: obj["x"]?.doubleValue ?? 0, y: obj["y"]?.doubleValue ?? 0)
    }

    static func decodeSize(_ json: JSONValue) -> CGSize? {
        guard let obj = json.objectValue else { return nil }
        return CGSize(width: obj["w"]?.doubleValue ?? 0, height: obj["h"]?.doubleValue ?? 0)
    }

    static func decodeRect(_ json: JSONValue) -> CGRect? {
        guard let obj = json.objectValue else { return nil }
        return CGRect(
            x: obj["x"]?.doubleValue ?? 0, y: obj["y"]?.doubleValue ?? 0,
            width: obj["w"]?.doubleValue ?? 0, height: obj["h"]?.doubleValue ?? 0
        )
    }

    static func decodeTransform(_ json: JSONValue) -> CGAffineTransform? {
        guard let obj = json.objectValue else { return nil }
        if let angle = obj["rotation"]?.doubleValue { return CGAffineTransform(rotationAngle: angle) }
        if let scale = obj["scale"]?.doubleValue { return CGAffineTransform(scaleX: scale, y: scale) }
        return CGAffineTransform(
            a: obj["a"]?.doubleValue ?? 1, b: obj["b"]?.doubleValue ?? 0,
            c: obj["c"]?.doubleValue ?? 0, d: obj["d"]?.doubleValue ?? 1,
            tx: obj["tx"]?.doubleValue ?? 0, ty: obj["ty"]?.doubleValue ?? 0
        )
    }

    static func decodeInsets(_ json: JSONValue) -> UIEdgeInsets? {
        guard let obj = json.objectValue else { return nil }
        return UIEdgeInsets(
            top: obj["top"]?.doubleValue ?? 0, left: obj["left"]?.doubleValue ?? 0,
            bottom: obj["bottom"]?.doubleValue ?? 0, right: obj["right"]?.doubleValue ?? 0
        )
    }

    /// A path as an ordered command list: `moveTo`, `lineTo`, `curveTo`
    /// (two control points + end), `quadTo`, `close`. Enough for vines, rings
    /// and arbitrary shapes without shipping an SVG parser.
    static func decodePath(_ json: JSONValue) -> CGPath? {
        guard let commands = json.objectValue?["commands"]?.arrayValue else { return nil }
        let path = UIBezierPath()
        for command in commands {
            guard let obj = command.objectValue, let op = obj["op"]?.stringValue else { continue }
            let args = obj["args"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            switch op {
            case "moveTo" where args.count >= 2:
                path.move(to: CGPoint(x: args[0], y: args[1]))
            case "lineTo" where args.count >= 2:
                path.addLine(to: CGPoint(x: args[0], y: args[1]))
            case "curveTo", "cubicTo":
                guard args.count >= 6 else { continue }
                path.addCurve(
                    to: CGPoint(x: args[4], y: args[5]),
                    controlPoint1: CGPoint(x: args[0], y: args[1]),
                    controlPoint2: CGPoint(x: args[2], y: args[3])
                )
            case "quadTo" where args.count >= 4:
                path.addQuadCurve(
                    to: CGPoint(x: args[2], y: args[3]),
                    controlPoint: CGPoint(x: args[0], y: args[1])
                )
            case "close":
                path.close()
            default:
                continue
            }
        }
        return path.cgPath
    }
}