// Runs a small neural network stored as an ONNX file, on the processor, with nothing but Foundation (and Accelerate
// where there is one). Only the operations Murmur's voice needs; a file with any other is refused when it's opened.
//
// Why not ONNX Runtime: it's thirty times the size of the voice itself, for networks that take a few milliseconds.

import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Numbers in a grid: decimals, or whole numbers (also for true and false, and for bytes).
struct Tensor {
    enum Values { case real([Float]), whole([Int]) }
    var shape: [Int]
    var values: Values

    init(_ shape: [Int], _ real: [Float]) { self.shape = shape; values = .real(real) }
    init(_ shape: [Int], _ whole: [Int]) { self.shape = shape; values = .whole(whole) }

    var count: Int { shape.reduce(1, *) }
    var real: [Float] {
        switch values {
        case .real(let v): return v
        case .whole(let v): return v.map(Float.init)
        }
    }
    var whole: [Int] {
        switch values {
        case .real(let v): return v.map { Int($0) }
        case .whole(let v): return v
        }
    }
    var isReal: Bool { if case .real = values { return true } else { return false } }

    /// The same operation on either kind of numbers.
    func with(_ shape: [Int], real: ([Float]) -> [Float], whole: ([Int]) -> [Int]) -> Tensor {
        switch values {
        case .real(let v): return Tensor(shape, real(v))
        case .whole(let v): return Tensor(shape, whole(v))
        }
    }
}

public enum SpeakingError: Error, CustomStringConvertible, LocalizedError {
    case file(String), unsupported(String), text(String)
    public var description: String {
        switch self {
        case .file(let what): return "The voice's file can't be used: \(what)"
        case .unsupported(let what): return "The voice needs something Murmur's player doesn't have: \(what)"
        case .text(let what): return what
        }
    }
    public var errorDescription: String? { description }
}

/// An ONNX file, ready to run. Not to be used from two threads at once.
final class Network {
    struct Node {
        let kind: String
        let inputs: [Int]      // places in `slots`; -1: left out
        let outputs: [Int]
        let whole: [String: Int]
        let real: [String: Float]
        let list: [String: [Int]]
        let text: [String: String]
        let tensor: Tensor?
    }

    private var nodes: [Node] = []
    private var slots: [Tensor?] = []
    private var names: [String: Int] = [:]
    /// Which slots can be let go after each node.
    private var done: [[Int]] = []

    init(_ file: Data) throws {
        var graph: Wire?
        try Wire([UInt8](file)).each { field, value in if field == 7 { graph = value.bytes } }
        guard let graph else { throw SpeakingError.file("no network in it") }
        var all: [Node] = []
        try graph.each { field, value in
            if field == 5, let bytes = value.bytes {
                let (name, tensor) = try Self.tensor(bytes)
                slots[slot(name)] = tensor
            }
        }
        try graph.each { field, value in
            if field == 1, let bytes = value.bytes { all.append(try node(bytes)) }
        }
        // What depends on nothing but the file (the packed weights being unpacked) is worked out once, now.
        for node in all {
            if node.inputs.allSatisfy({ $0 < 0 || slots[$0] != nil }) {
                try run(node, &slots)
            } else {
                nodes.append(node)
            }
        }
        let needed = Set(nodes.flatMap(\.inputs))
        for (name, place) in names where !needed.contains(place) && slots[place] != nil { slots[place] = nil; names[name] = nil }
        var last: [Int: Int] = [:]
        for (i, node) in nodes.enumerated() { for place in node.inputs where place >= 0 && slots[place] == nil { last[place] = i } }
        done = nodes.indices.map { i in last.filter { $0.value == i }.map(\.key) }
    }

    func run(_ given: [String: Tensor], _ wanted: [String]) throws -> [String: Tensor] {
        var now = slots
        for (name, tensor) in given {
            guard let place = names[name] else { throw SpeakingError.file("no input \(name)") }
            now[place] = tensor
        }
        let keep = Set(wanted.compactMap { names[$0] })
        for (i, node) in nodes.enumerated() {
            try run(node, &now)
            for place in done[i] where !keep.contains(place) { now[place] = nil }
        }
        var out: [String: Tensor] = [:]
        for name in wanted {
            guard let place = names[name], let tensor = now[place] else { throw SpeakingError.file("no output \(name)") }
            out[name] = tensor
        }
        return out
    }

    // MARK: Reading the file

    private func slot(_ name: String) -> Int {
        if name.isEmpty { return -1 }
        if let place = names[name] { return place }
        slots.append(nil)
        names[name] = slots.count - 1
        return slots.count - 1
    }

    private func node(_ bytes: Wire) throws -> Node {
        var kind = "", inputs: [Int] = [], outputs: [Int] = []
        var whole: [String: Int] = [:], real: [String: Float] = [:], list: [String: [Int]] = [:], text: [String: String] = [:]
        var tensor: Tensor?
        try bytes.each { field, value in
            switch field {
            case 1: inputs.append(slot(value.string))
            case 2: outputs.append(slot(value.string))
            case 4: kind = value.string
            case 5:
                var name = "", ints: [Int] = []
                guard let attribute = value.bytes else { return }
                try attribute.each { field, value in if field == 1 { name = value.string } }
                try attribute.each { field, value in
                    switch field {
                    case 2: real[name] = value.float
                    case 3: whole[name] = value.int
                    case 4: text[name] = value.string
                    case 5: if let bytes = value.bytes { tensor = try Self.tensor(bytes).1 }
                    case 8: ints += try value.ints()
                    default: break
                    }
                }
                if !ints.isEmpty { list[name] = ints }
            default: break
            }
        }
        guard Self.known.contains(kind) else { throw SpeakingError.unsupported(kind) }
        return Node(kind: kind, inputs: inputs, outputs: outputs, whole: whole, real: real, list: list, text: text, tensor: tensor)
    }

    private static func tensor(_ bytes: Wire) throws -> (String, Tensor) {
        var shape: [Int] = [], kind = 0, name = "", raw: Wire?, floats: [Float] = [], ints: [Int] = []
        try bytes.each { field, value in
            switch field {
            case 1: shape += try value.ints()
            case 2: kind = value.int
            case 4: floats += value.floats()
            case 5, 7: ints += try value.ints()
            case 8: name = value.string
            case 9: raw = value.bytes
            default: break
            }
        }
        let count = shape.reduce(1, *)
        func read<T>(_ type: T.Type, _ size: Int) throws -> [T] {
            guard let raw, raw.count == count * size else { throw SpeakingError.file("\(name) is damaged") }
            return raw.load(type, count: count)
        }
        switch kind {
        case 1:
            let values = raw == nil ? floats : try read(UInt32.self, 4).map { Float(bitPattern: UInt32(littleEndian: $0)) }
            guard values.count == count else { throw SpeakingError.file("\(name) is damaged") }
            return (name, Tensor(shape, values))
        case 10:
            let half = raw == nil ? ints.map { UInt16(truncatingIfNeeded: $0) } : try read(UInt16.self, 2).map { UInt16(littleEndian: $0) }
            return (name, Tensor(shape, half.map(Self.float)))
        case 2: return (name, Tensor(shape, raw == nil ? ints : try read(UInt8.self, 1).map(Int.init)))
        case 9: return (name, Tensor(shape, raw == nil ? ints : try read(UInt8.self, 1).map(Int.init)))
        case 6: return (name, Tensor(shape, raw == nil ? ints : try read(Int32.self, 4).map { Int(Int32(littleEndian: $0)) }))
        case 7: return (name, Tensor(shape, raw == nil ? ints : try read(Int64.self, 8).map { Int(Int64(littleEndian: $0)) }))
        default: throw SpeakingError.unsupported("numbers of kind \(kind)")
        }
    }

    /// A 16-bit decimal as a 32-bit one (Float16 isn't there on every Mac's processor).
    static func float(_ half: UInt16) -> Float {
        let sign: Float = half & 0x8000 == 0 ? 1 : -1
        let exponent = Int(half >> 10 & 0x1F), rest = Float(half & 0x3FF)
        if exponent == 0 { return sign * rest * 0x1p-24 }
        if exponent == 31 { return rest == 0 ? sign * .infinity : .nan }
        return sign * (1 + rest / 1024) * Float(sign: .plus, exponent: exponent - 15, significand: 1)
    }
}

/// Protocol Buffers, as much of it as an ONNX file needs: numbered fields holding a number or a run of bytes.
struct Wire {
    enum Value {
        case number(UInt64), four(UInt32), bytes(Wire)
        var bytes: Wire? { if case .bytes(let b) = self { return b } else { return nil } }
        var int: Int { if case .number(let n) = self { return Int(truncatingIfNeeded: Int64(bitPattern: n)) } else { return 0 } }
        var float: Float { if case .four(let n) = self { return Float(bitPattern: n) } else { return 0 } }
        var string: String { bytes.map { String(decoding: $0.all[$0.range], as: UTF8.self) } ?? "" }
        /// One number, or many packed together.
        func ints() throws -> [Int] {
            guard let bytes else { return [int] }
            var out: [Int] = [], at = bytes.range.lowerBound
            while at < bytes.range.upperBound { out.append(Int(truncatingIfNeeded: Int64(bitPattern: try bytes.varint(&at)))) }
            return out
        }
        func floats() -> [Float] {
            guard let bytes else { return [float] }
            return bytes.load(UInt32.self, count: bytes.count / 4).map { Float(bitPattern: UInt32(littleEndian: $0)) }
        }
    }

    let all: [UInt8]
    let range: Range<Int>
    var count: Int { range.count }

    init(_ all: [UInt8], _ range: Range<Int>? = nil) { self.all = all; self.range = range ?? 0..<all.count }

    func load<T>(_ type: T.Type, count: Int) -> [T] {
        all.withUnsafeBytes { raw in
            (0..<count).map { raw.loadUnaligned(fromByteOffset: range.lowerBound + $0 * MemoryLayout<T>.size, as: T.self) }
        }
    }

    fileprivate func varint(_ at: inout Int) throws -> UInt64 {
        var value: UInt64 = 0, shift: UInt64 = 0
        while at < range.upperBound, shift < 64 {
            let byte = all[at]
            at += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        throw SpeakingError.file("it ends too early")
    }

    func each(_ body: (Int, Value) throws -> Void) throws {
        var at = range.lowerBound
        while at < range.upperBound {
            let key = try varint(&at)
            let field = Int(truncatingIfNeeded: key >> 3)
            func take(_ size: Int) throws -> Int {
                guard size >= 0, size <= range.upperBound - at else { throw SpeakingError.file("it ends too early") }
                at += size
                return at - size
            }
            switch key & 7 {
            case 0: try body(field, .number(try varint(&at)))
            case 1: _ = try take(8)
            case 2:
                let size = Int(truncatingIfNeeded: try varint(&at))
                let start = try take(size)
                try body(field, .bytes(Wire(all, start..<start + size)))
            case 5:
                let start = try take(4)
                try body(field, .four(UInt32(all[start]) | UInt32(all[start + 1]) << 8 | UInt32(all[start + 2]) << 16 | UInt32(all[start + 3]) << 24))
            default: throw SpeakingError.file("it isn't a network")
            }
        }
    }
}
