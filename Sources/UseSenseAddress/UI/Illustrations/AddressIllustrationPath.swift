//
//  AddressIllustrationPath.swift
//  UseSenseAddress
//
//  The illustrations are absolute path strings using only M, L, C and Z
//  (AddressIllustrationData, generated). This reads them into CGPaths,
//  once per illustration.
//

import CoreGraphics
import Foundation

enum AddressIllustrationPath {
    enum Segment: Equatable {
        case move(CGPoint)
        case line(CGPoint)
        case curve(CGPoint, CGPoint, CGPoint)
        case close
    }

    enum ParseError: Error, Equatable {
        /// A letter other than M, L, C or Z (either case is read as absolute).
        case unknownCommand(String)
        /// A number that does not read as one.
        case badNumber(String)
        /// Numbers before any command.
        case noCommand
        /// A command left with too few numbers (the leftover count).
        case leftover(command: Character, count: Int)
    }

    // MARK: Tokens

    enum Token: Equatable {
        case command(Character)
        case number(Double)
    }

    /// Commands, and numbers split on spaces, commas, a sign, or a second dot.
    static func tokens(_ d: String) throws -> [Token] {
        var out: [Token] = []
        var number = ""
        func flush() throws {
            guard !number.isEmpty else { return }
            guard let value = Double(number) else { throw ParseError.badNumber(number) }
            out.append(.number(value))
            number = ""
        }
        for ch in d {
            switch ch {
            case "0"..."9":
                number.append(ch)
            case ".":
                if number.contains(".") { try flush() }
                number.append(ch)
            case "-", "+":
                if !number.isEmpty && !(number.last == "e" || number.last == "E") { try flush() }
                number.append(ch)
            case "e", "E":
                guard !number.isEmpty else { throw ParseError.unknownCommand(String(ch)) }
                number.append(ch)
            case " ", ",", "\n", "\t", "\r":
                try flush()
            default:
                try flush()
                guard "MmLlCcZz".contains(ch) else { throw ParseError.unknownCommand(String(ch)) }
                out.append(.command(Character(ch.uppercased())))
            }
        }
        try flush()
        return out
    }

    // MARK: Segments

    static func parse(_ d: String) throws -> [Segment] {
        var segments: [Segment] = []
        var command: Character?
        var numbers: [Double] = []

        func arity(_ c: Character) -> Int {
            switch c {
            case "M", "L": return 2
            case "C": return 6
            default: return 0
            }
        }

        /// Emits the numbers after a command in whole groups; more groups
        /// repeat the command, and those after M are lines (the SVG rule).
        func drain() throws {
            guard let c = command else {
                if !numbers.isEmpty { throw ParseError.noCommand }
                return
            }
            let n = arity(c)
            guard n > 0 else {
                if !numbers.isEmpty { throw ParseError.leftover(command: c, count: numbers.count) }
                return
            }
            guard !numbers.isEmpty, numbers.count % n == 0 else {
                throw ParseError.leftover(command: c, count: numbers.count % n)
            }
            var current = c
            for i in stride(from: 0, to: numbers.count, by: n) {
                let v = numbers[i..<(i + n)].map { CGFloat($0) }
                switch current {
                case "M": segments.append(.move(CGPoint(x: v[0], y: v[1])))
                case "L": segments.append(.line(CGPoint(x: v[0], y: v[1])))
                default: segments.append(.curve(CGPoint(x: v[0], y: v[1]), CGPoint(x: v[2], y: v[3]), CGPoint(x: v[4], y: v[5])))
                }
                if current == "M" { current = "L" }
            }
            numbers.removeAll()
        }

        for token in try tokens(d) {
            switch token {
            case .number(let v):
                numbers.append(v)
            case .command(let c):
                try drain()
                command = c
                if c == "Z" { segments.append(.close) }
            }
        }
        try drain()
        return segments
    }

    static func cgPath(_ segments: [Segment]) -> CGPath {
        let path = CGMutablePath()
        for s in segments {
            switch s {
            case .move(let p): path.move(to: p)
            case .line(let p): path.addLine(to: p)
            case .curve(let c1, let c2, let p): path.addCurve(to: p, control1: c1, control2: c2)
            case .close: path.closeSubpath()
            }
        }
        return path
    }

    // MARK: Cache

    /// A parsed layer: its path on the 240 x 180 canvas and its paint.
    struct Layer {
        let path: CGPath
        let fill: AddressIllustrationTone?
        let stroke: AddressIllustrationTone?
        let width: Double
    }

    private static let lock = NSLock()
    private static var cache: [String: [Layer]] = [:]

    /// The layers of an illustration, parsed on first use. A layer that does
    /// not parse is left out (the tests make sure none does).
    static func layers(_ name: String) -> [Layer] {
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[name] { return hit }
        let parsed = (AddressIllustrationData.all[name] ?? []).compactMap { layer -> Layer? in
            guard let segments = try? parse(layer.d) else { return nil }
            return Layer(path: cgPath(segments), fill: layer.fill, stroke: layer.stroke, width: layer.width)
        }
        cache[name] = parsed
        return parsed
    }
}
