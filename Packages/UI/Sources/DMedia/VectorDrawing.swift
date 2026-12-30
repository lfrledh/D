import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A non-executable SVG subset for generated drawings. Only bytes reconstructed
/// by this parser may be persisted, exported or offered to the native renderer.
public struct VectorDrawing: Sendable, Equatable {
    public static let mediaType = "image/svg+xml"
    public static let maximumBytes = 8 * 1_024 * 1_024
    public let data: Data
    public let width: Double
    public let height: Double

    public enum Failure: Error, Equatable { case invalid, limit, noDrawing }

    public init(sanitizing input: Data) throws {
        guard input.count <= Self.maximumBytes else { throw Failure.limit }
        // Decode as UTF-8 only. No external subsets, processing instructions
        // or entity definitions, including declarations in alternate encodings.
        guard var xml = String(data: input, encoding: .utf8), !input.contains(0),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw Failure.invalid }
        if xml.first == "\u{feff}" { xml.removeFirst() }
        if xml.hasPrefix("<?xml "), let end = xml.range(of: "?>") { xml.removeSubrange(..<end.upperBound) }
        guard !xml.contains("<?") else { throw Failure.invalid }
        let reader = DrawingReader()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        let parsed = parser.parse()
        if let failure = reader.failure { throw failure }
        guard parsed, parser.parserError == nil, reader.depth == 0, let canvas = reader.canvas else {
            throw Failure.invalid
        }
        guard reader.shapes > 0 else { throw Failure.noDrawing }
        guard reader.paintReferences.isSubset(of: reader.gradients) else { throw Failure.invalid }
        data = reader.out
        width = canvas.0
        height = canvas.1
    }
}

private final class DrawingReader: NSObject, XMLParserDelegate {
    private static let namespace = "http://www.w3.org/2000/svg"
    private static let geometry: Set<String> = ["path", "rect", "circle", "ellipse", "line", "polygon", "polyline"]
    private static let groups: Set<String> = ["svg", "g", "defs", "linearGradient", "radialGradient", "stop"]
    private static let lengths: Set<String> = [
        "x", "y", "width", "height", "cx", "cy", "r", "rx", "ry", "x1", "y1", "x2", "y2", "fx", "fy",
        "offset", "stroke-width", "stroke-miterlimit", "stroke-dashoffset", "fill-opacity", "stroke-opacity",
        "opacity", "stop-opacity"
    ]
    private static let paint: Set<String> = ["fill", "stroke", "stop-color", "color"]
    private static let keywords = [
        "stroke-linecap": ["butt", "round", "square"], "stroke-linejoin": ["miter", "round", "bevel"],
        "fill-rule": ["nonzero", "evenodd"], "gradientUnits": ["userSpaceOnUse", "objectBoundingBox"],
        "spreadMethod": ["pad", "reflect", "repeat"]
    ]
    private static let nameBytes = Set("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-".utf8)
    private static let pathBytes = Set("MmZzLlHhVvCcSsQqTtAa0123456789+.-eE, \t\r\n".utf8)
    private static let numberBytes = Set("0123456789+.-eE, \t\r\n".utf8)

    var depth = 0
    var failure: VectorDrawing.Failure?
    var out = Data()
    var canvas: (Double, Double)?
    var shapes = 0
    var gradients = Set<String>()
    var paintReferences = Set<String>()
    private var ids = Set<String>()
    private var count = 0
    private var ignored = 0
    private var defs = 0
    private var bounds: [Double] = [1]
    private var geometry = DrawingGeometry()

    private func stop(_ parser: XMLParser, _ reason: VectorDrawing.Failure) {
        failure = reason
        parser.abortParsing()
    }

    private func append(_ value: String, _ parser: XMLParser) {
        guard value.utf8.count <= VectorDrawing.maximumBytes - out.count else { return stop(parser, .limit) }
        out.append(contentsOf: value.utf8)
    }

    func parser(_ parser: XMLParser, didStartElement tag: String, namespaceURI ns: String?,
                qualifiedName: String?, attributes attrs: [String: String]) {
        depth += 1
        count += 1
        guard depth <= 64, count <= 65_536, attrs.count <= 128 else { return stop(parser, .limit) }
        let allowed = ns == nil || ns == "" || ns == Self.namespace
        if depth == 1 {
            guard allowed, tag == "svg", canvas == nil, let size = Self.dimensions(attrs) else {
                return stop(parser, .invalid)
            }
            canvas = size
        }
        guard ignored == 0, allowed, (depth == 1 || tag != "svg"),
              Self.geometry.contains(tag) || Self.groups.contains(tag) else { ignored += 1; return }
        if tag == "defs" { defs += 1 }
        var attributes = [String: String]()
        var bound = bounds.last ?? 1
        for (key, value) in attrs where !key.contains(":") {
            if key == "id", Self.validID(value) {
                guard ids.insert(value).inserted else { return stop(parser, .invalid) }
                attributes[key] = value
                if tag == "linearGradient" || tag == "radialGradient" { gradients.insert(value) }
            } else if key == "transform" || key == "gradientTransform" {
                let list = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                guard let factor = geometry.transform(list), !list.isEmpty else { return stop(parser, .invalid) }
                bound *= factor
                guard bound <= 65_536 else { return stop(parser, .limit) }
                attributes[key] = list
            } else if let clean = safeValue(key, value, tag: tag) {
                attributes[key] = clean.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            } else if Self.lengths.contains(key) || ["clip-path", "mask", "filter", "stroke-dasharray"].contains(key) {
                return stop(parser, .invalid)
            }
        }
        if depth == 1 {
            attributes["xmlns"] = Self.namespace
            if let box = attrs["viewBox"] { attributes["viewBox"] = box.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        }
        bounds.append(bound)
        if Self.geometry.contains(tag) {
            func positive(_ key: String) -> Bool {
                guard let s = attributes[key] else { return false }
                return (Double(s.prefix { $0 != "%" && $0 != "p" }) ?? 0) > 0
            }
            let valid: Bool
            switch tag {
            case "path": valid = geometry.path(attributes["d"] ?? "")
            case "rect": valid = positive("width") && positive("height")
            case "circle": valid = positive("r")
            case "ellipse": valid = positive("rx") && positive("ry")
            case "line": valid = attributes["x1"] != attributes["x2"] || attributes["y1"] != attributes["y2"]
            default: valid = geometry.points(attributes["points"] ?? "")
            }
            guard valid else { return stop(parser, .invalid) }
            if defs == 0 { shapes += 1 }
        }
        append("<" + tag, parser)
        for key in attributes.keys.sorted() {
            // Rebuilt names are fixed constants. Attribute values have an
            // allowlist too, and cannot introduce markup via character refs.
            guard let value = attributes[key], !value.contains(where: { "&<\">".contains($0) }) else {
                return stop(parser, .invalid)
            }
            append(" \(key)=\"\(value)\"", parser)
        }
        append(">", parser)
    }

    func parser(_ parser: XMLParser, didEndElement tag: String, namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
        if ignored > 0 { ignored -= 1; return }
        _ = bounds.popLast()
        if tag == "defs" { defs -= 1 }
        append("</" + tag + ">", parser)
    }

    private static func validID(_ s: String) -> Bool {
        (1...128).contains(s.utf8.count) && s.utf8.allSatisfy(nameBytes.contains)
    }

    private static func scalar(_ text: String) -> Double? {
        guard text.utf8.count <= 48, text.utf8.allSatisfy(numberBytes.contains),
              let n = Double(text), n.isFinite, abs(n) <= 1_000_000 else { return nil }
        return n
    }

    private static func dimensions(_ attrs: [String: String]) -> (Double, Double)? {
        var size: (Double, Double)?
        if let box = attrs["viewBox"] {
            guard box.utf8.count <= 200, box.utf8.allSatisfy(numberBytes.contains) else { return nil }
            let parts = box.split { $0 == "," || $0.isWhitespace }
            let v = parts.compactMap { scalar(String($0)) }
            guard parts.count == 4, v.count == 4, v[2] > 0, v[3] > 0 else { return nil }
            size = (v[2], v[3])
        }
        func dimension(_ raw: String?, fallback: Double?) -> Double? {
            guard let raw else { return fallback }
            if raw == "100%" { return fallback }
            return scalar(raw.hasSuffix("px") ? String(raw.dropLast(2)) : raw)
        }
        guard let w = dimension(attrs["width"], fallback: size?.0),
              let h = dimension(attrs["height"], fallback: size?.1),
              w >= 0.001, h >= 0.001, w <= 8192, h <= 8192, w * h <= 32 * 1_024 * 1_024 else { return nil }
        if let (vw, vh) = size {
            guard (1.0/65536...65536).contains(w / vw),
                  (1.0/65536...65536).contains(h / vh) else { return nil }
        }
        return (w, h)
    }

    private func safeValue(_ key: String, _ value: String, tag: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return nil }
        if key == "d", tag == "path" {
            guard v.first == "M" || v.first == "m", v.utf8.allSatisfy(Self.pathBytes.contains) else { return nil }
            return v
        }
        if key == "stroke-dasharray" {
            return v == "none" || geometry.dashes(v) ? v : nil
        }
        if key == "points" {
            return v.utf8.allSatisfy(Self.numberBytes.contains) ? v : nil
        }
        if Self.lengths.contains(key) {
            let s = v.hasSuffix("px") ? String(v.dropLast(2)) : v.hasSuffix("%") ? String(v.dropLast()) : v
            return Self.scalar(s) != nil ? v : nil
        }
        if Self.paint.contains(key) {
            if v.hasPrefix("url(#"), v.hasSuffix(")"), Self.validID(String(v.dropFirst(5).dropLast())) {
                paintReferences.insert(String(v.dropFirst(5).dropLast()))
                return v
            }
            if v.first == "#", [4, 5, 7, 9].contains(v.utf8.count),
               v.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }) { return v }
            if v.utf8.count <= 32, v.allSatisfy({ $0.isASCII && $0.isLetter }) { return v }
            if (v.hasPrefix("rgb(") || v.hasPrefix("rgba(")), v.hasSuffix(")"), geometry.color(v) { return v }
        }
        return Self.keywords[key]?.contains(v) == true ? v : nil
    }
}
/// Validate bounded finite numbers before handing any geometry to native code.
/// Never pass a free-form CSS value or path through on a successful read.
private struct DrawingGeometry {
    private var values = 0
    private var commands = 0
    private let token: Regex<Substring> = #/[+-]?(?:[0-9]*\.[0-9]+|[0-9]+\.?)(?:[eE][+-]?[0-9]+)?/#
    private static let arity: [Character: Int] = [
        "M": 2, "L": 2, "T": 2, "H": 1, "V": 1, "S": 4, "Q": 4, "C": 6, "A": 7, "Z": 0
    ]

    private mutating func numbers(_ s: inout Substring) -> [Double]? {
        var result: [Double] = []
        while !s.isEmpty {
            s = s.drop { $0.isWhitespace }
            let comma = s.first == ","
            if comma {
                guard !result.isEmpty else { return nil }
                s = s.dropFirst().drop { $0.isWhitespace }
            }
            guard let m = s.prefixMatch(of: token) else { return comma ? nil : result }
            guard m.0.utf8.count <= 48, let n = Double(m.0), n.isFinite, abs(n) <= 1_000_000 else { return nil }
            values += 1
            guard values <= 262_144 else { return nil }
            result.append(n)
            s = s[m.range.upperBound...]
        }
        return result
    }

    mutating func path(_ raw: String) -> Bool {
        var s = raw[...]
        guard s.first == "M" || s.first == "m" else { return false }
        var painted = false
        var travel = 0.0
        while let c = s.popFirst() {
            commands += 1
            guard commands <= 65_536 else { return false }
            let command = Character(c.uppercased())
            guard let size = Self.arity[command], let params = numbers(&s) else { return false }
            if size == 0 {
                guard params.isEmpty else { return false }
                continue
            }
            guard !params.isEmpty, params.count % size == 0 else { return false }
            // Further parameter tuples repeat the command, including implicit lines after M/m.
            commands += (params.count / size) - 1
            guard commands <= 65_536 else { return false }
            if c.isLowercase {
                travel += params.reduce(0) { $0 + abs($1) }
                guard travel <= 16_777_216 else { return false }
            }
            if command == "A" {
                for start in stride(from: 0, to: params.count, by: 7) {
                    guard params[start] >= 0, params[start+1] >= 0,
                          [0, 1].contains(params[start+3]), [0, 1].contains(params[start+4]) else { return false }
                }
            }
            if command != "M" || params.count > 2 { painted = true }
        }
        return painted
    }

    mutating func dashes(_ text: String) -> Bool {
        var s = text[...]
        guard let v = numbers(&s), s.isEmpty, !v.isEmpty, v.count <= 256 else { return false }
        return v.allSatisfy { $0 >= 0 } && v.contains { $0 > 0 }
    }

    mutating func color(_ text: String) -> Bool {
        let alpha = text.hasPrefix("rgba(")
        var s = text.dropFirst(alpha ? 5 : 4).dropLast()
        guard let v = numbers(&s), s.isEmpty, v.count == (alpha ? 4 : 3) else { return false }
        return v.prefix(3).allSatisfy { (0...255).contains($0) } && (!alpha || (0...1).contains(v[3]))
    }

    mutating func points(_ text: String) -> Bool {
        var s = text[...]
        guard let v = numbers(&s) else { return false }
        return s.isEmpty && v.count >= 4 && v.count.isMultiple(of: 2)
    }

    mutating func transform(_ value: String) -> Double? {
        guard value.utf8.count <= 1024 else { return nil }
        var s = value[...]
        var factor = 1.0
        while !s.isEmpty {
            let name = s.prefix { $0.isLetter }
            s = s.dropFirst(name.count).drop { $0.isWhitespace }
            guard s.popFirst() == "(", let v = numbers(&s), s.popFirst() == ")" else { return nil }
            switch name {
            case "matrix" where v.count == 6:
                factor *= max(1, abs(v[0]) + abs(v[2]), abs(v[1]) + abs(v[3]), abs(v[4]), abs(v[5]))
            case "translate" where (1...2).contains(v.count):
                factor += (v.map(abs).max() ?? 1)
            case "scale" where (1...2).contains(v.count):
                factor *= max(1, (v.map(abs).max() ?? 1))
            case "rotate" where v.count == 1 || v.count == 3:
                factor += 2 * (v.dropFirst().map(abs).max() ?? 0)
            case "skewX" where v.count == 1, "skewY" where v.count == 1:
                factor *= 1 + abs(tan(v[0] * .pi / 180))
            default: return nil
            }
            guard factor.isFinite, factor <= 65_536 else { return nil }
            s = s.drop { $0.isWhitespace }
            if s.first == "," { s = s.dropFirst().drop { $0.isWhitespace } }
        }
        return factor
    }
}
