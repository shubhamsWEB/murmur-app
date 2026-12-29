// What a network's nodes do: ONNX's operations, as its documentation describes them, for one sentence at a time.

import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

extension Network {
    static let known: Set<String> = [
        "Add", "Sub", "Mul", "Div", "Pow", "Mod", "BitShift", "And", "Equal", "GreaterOrEqual", "Less", "Where", "Cast", "Clip",
        "Concat", "ConstantOfShape", "Conv", "ConvTranspose", "CumSum", "Erf", "Expand", "Gather", "Gemm", "InstanceNormalization",
        "LSTM", "LayerNormalization", "LeakyRelu", "MatMul", "Range", "ReduceSum", "Reshape", "Resize", "Round", "Shape", "Sigmoid",
        "Slice", "Softmax", "Split", "Sqrt", "Squeeze", "Tanh", "Transpose", "Unsqueeze", "ArgMax",
    ]

    func run(_ node: Node, _ slots: inout [Tensor?]) throws {
        func has(_ i: Int) -> Bool { i < node.inputs.count && node.inputs[i] >= 0 }
        func input(_ i: Int) throws -> Tensor {
            guard has(i), let tensor = slots[node.inputs[i]] else { throw SpeakingError.file("\(node.kind) has nothing to work on") }
            return tensor
        }
        func give(_ tensor: Tensor, _ i: Int = 0) { if i < node.outputs.count, node.outputs[i] >= 0 { slots[node.outputs[i]] = tensor } }
        let x = try input(0)
        let rank = x.shape.count
        func axis(_ a: Int, _ rank: Int) -> Int { a < 0 ? a + rank : a }

        switch node.kind {
        case "Add": give(Self.both(x, try input(1), { $0 + $1 }, { $0 &+ $1 }))
        case "Sub": give(Self.both(x, try input(1), { $0 - $1 }, { $0 &- $1 }))
        case "Mul": give(Self.both(x, try input(1), { $0 * $1 }, { $0 &* $1 }))
        case "Div": give(Self.both(x, try input(1), { $0 / $1 }, { $1 == 0 ? 0 : $0 / $1 }))
        case "Pow":
            let power = try input(1)
            if power.count == 1, power.real[0] == 2 { give(Self.each(x) { $0 * $0 }) }
            else { give(Self.both(x, power, { powf($0, $1) }, { Int(pow(Double($0), Double($1))) })) }
        case "Mod": give(Self.both(x, try input(1), { $0 - ($0 / $1).rounded(.down) * $1 }, { a, b in let r = a % b; return r != 0 && (r < 0) != (b < 0) ? r + b : r }))
        case "BitShift":
            let left = node.text["direction"] == "LEFT"
            give(Self.both(x, try input(1), { a, _ in a }, { left ? $0 << $1 : $0 >> $1 }))
        case "And": give(Self.both(x, try input(1), { $0 * $1 }, { $0 != 0 && $1 != 0 ? 1 : 0 }))
        case "Equal": give(Self.compare(x, try input(1)) { $0 == $1 })
        case "GreaterOrEqual": give(Self.compare(x, try input(1)) { $0 >= $1 })
        case "Less": give(Self.compare(x, try input(1)) { $0 < $1 })
        case "Where":
            let (a, b) = (try input(1), try input(2))
            let shape = Self.common(Self.common(x.shape, a.shape), b.shape)
            let (c, l, r) = (Self.spread(x, shape).whole, Self.spread(a, shape), Self.spread(b, shape))
            if l.isReal { let (l, r) = (l.real, r.real); give(Tensor(shape, c.indices.map { c[$0] != 0 ? l[$0] : r[$0] })) }
            else { let (l, r) = (l.whole, r.whole); give(Tensor(shape, c.indices.map { c[$0] != 0 ? l[$0] : r[$0] })) }
        case "Cast":
            switch node.whole["to"] {
            case 1, 10, 11: give(Tensor(x.shape, x.real))
            case 9: give(Tensor(x.shape, x.isReal ? x.real.map { $0 != 0 ? 1 : 0 } : x.whole.map { $0 != 0 ? 1 : 0 }))
            default: give(Tensor(x.shape, x.whole))
            }
        case "Clip":
            let low = has(1) ? try input(1).real[0] : -Float.infinity, high = has(2) ? try input(2).real[0] : .infinity
            give(Self.each(x) { min(max($0, low), high) })
            if !x.isReal { give(Tensor(x.shape, x.whole.map { Int(min(max(Float($0), low), high)) })) }
        case "Concat":
            let parts = try node.inputs.indices.map(input)
            let a = axis(node.whole["axis"] ?? 0, rank)
            var shape = parts[0].shape
            shape[a] = parts.reduce(0) { $0 + $1.shape[a] }
            let outer = shape[..<a].reduce(1, *), inner = shape[(a + 1)...].reduce(1, *)
            func join<T>(_ all: [[T]]) -> [T] {
                var out: [T] = []
                out.reserveCapacity(shape.reduce(1, *))
                for o in 0..<outer { for (part, values) in zip(parts, all) { let n = part.shape[a] * inner; out += values[o * n..<(o + 1) * n] } }
                return out
            }
            give(parts.allSatisfy { !$0.isReal } ? Tensor(shape, join(parts.map(\.whole))) : Tensor(shape, join(parts.map(\.real))))
        case "ConstantOfShape":
            let shape = x.whole, count = shape.reduce(1, *)
            if let value = node.tensor, !value.isReal { give(Tensor(shape, [Int](repeating: value.whole[0], count: count))) }
            else { give(Tensor(shape, [Float](repeating: node.tensor?.real[0] ?? 0, count: count))) }
        case "CumSum":
            let a = axis(try input(1).whole[0], rank)
            guard node.whole["exclusive"] ?? 0 == 0, node.whole["reverse"] ?? 0 == 0 else { throw SpeakingError.unsupported("a CumSum of this kind") }
            let inner = x.shape[(a + 1)...].reduce(1, *), n = x.shape[a]
            func sum<T: AdditiveArithmetic>(_ v: [T]) -> [T] {
                var out = v
                for i in out.indices where i / inner % n > 0 { out[i] = out[i] + out[i - inner] }
                return out
            }
            give(x.with(x.shape, real: sum, whole: sum))
        case "Erf": give(Self.each(x) { erff($0) })
        case "Round": give(Self.each(x) { $0.rounded(.toNearestOrEven) })
        case "Sigmoid": give(Self.each(x) { 1 / (1 + expf(-$0)) })
        case "Sqrt": give(Self.each(x) { $0.squareRoot() })
        case "Tanh": give(Self.each(x) { tanhf($0) })
        case "LeakyRelu":
            let slope = node.real["alpha"] ?? 0.01
            give(Self.each(x) { $0 < 0 ? $0 * slope : $0 })
        case "Expand": give(Self.spread(x, Self.common(x.shape, try input(1).whole)))
        case "Gather":
            let index = try input(1), a = axis(node.whole["axis"] ?? 0, rank), n = x.shape[a]
            let outer = x.shape[..<a].reduce(1, *), inner = x.shape[(a + 1)...].reduce(1, *)
            let picks = index.whole.map { $0 < 0 ? $0 + n : $0 }
            guard picks.allSatisfy({ (0..<n).contains($0) }) else { throw SpeakingError.file("Gather reaches outside") }
            func pick<T>(_ v: [T]) -> [T] {
                var out: [T] = []
                out.reserveCapacity(outer * picks.count * inner)
                for o in 0..<outer { for p in picks { let from = (o * n + p) * inner; out += v[from..<from + inner] } }
                return out
            }
            give(x.with(Array(x.shape[..<a]) + index.shape + Array(x.shape[(a + 1)...]), real: pick, whole: pick))
        case "Range":
            let (limit, step) = (try input(1), try input(2))
            if x.isReal { give({ let v = Array(stride(from: x.real[0], to: limit.real[0], by: step.real[0])); return Tensor([v.count], v) }()) }
            else { give({ let v = Array(stride(from: x.whole[0], to: limit.whole[0], by: step.whole[0])); return Tensor([v.count], v) }()) }
        case "ReduceSum":
            let axes = has(1) ? Set(try input(1).whole.map { axis($0, rank) }) : Set(0..<rank)
            let kept = (0..<rank).map { axes.contains($0) ? 1 : x.shape[$0] }
            let steps = Self.steps(kept, over: x.shape)
            func sum<T: AdditiveArithmetic>(_ v: [T]) -> [T] {
                var out = [T](repeating: .zero, count: kept.reduce(1, *)), i = 0
                Self.walk(x.shape, steps) { at in out[at] = out[at] + v[i]; i += 1 }
                return out
            }
            let shape = node.whole["keepdims"] ?? 1 == 1 ? kept : (0..<rank).filter { !axes.contains($0) }.map { x.shape[$0] }
            give(x.with(shape, real: sum, whole: sum))
        case "ArgMax":
            guard axis(node.whole["axis"] ?? 0, rank) == rank - 1 else { throw SpeakingError.unsupported("ArgMax over another axis") }
            let n = x.shape[rank - 1], v = x.real
            let best = (0..<v.count / max(n, 1)).map { row in (0..<n).reduce(0) { v[row * n + $1] > v[row * n + $0] ? $1 : $0 } }
            give(Tensor(Array(x.shape.dropLast()) + (node.whole["keepdims"] ?? 1 == 1 ? [1] : []), best))
        case "Shape": give(Tensor([rank], x.shape))
        case "Reshape":
            var shape = try input(1).whole
            for i in shape.indices where shape[i] == 0 && node.whole["allowzero"] ?? 0 == 0 { shape[i] = x.shape[i] }
            if let open = shape.firstIndex(of: -1) { shape[open] = x.count / max(1, shape.enumerated().reduce(1) { $1.offset == open ? $0 : $0 * $1.element }) }
            guard shape.reduce(1, *) == x.count else { throw SpeakingError.file("Reshape doesn't fit") }
            var out = x
            out.shape = shape
            give(out)
        case "Squeeze":
            let axes = has(1) ? Set(try input(1).whole.map { axis($0, rank) }) : Set((0..<rank).filter { x.shape[$0] == 1 })
            var out = x
            out.shape = (0..<rank).filter { !axes.contains($0) }.map { x.shape[$0] }
            give(out)
        case "Unsqueeze":
            let given = try input(1).whole
            var out = x
            for a in given.map({ axis($0, rank + given.count) }).sorted() { out.shape.insert(1, at: a) }
            give(out)
        case "Slice":
            let starts = try input(1).whole, ends = try input(2).whole
            let axes = has(3) ? try input(3).whole.map { axis($0, rank) } : Array(starts.indices)
            let strides = has(4) ? try input(4).whole : starts.map { _ in 1 }
            var shape = x.shape, first = [Int](repeating: 0, count: rank), step = [Int](repeating: 1, count: rank)
            for (i, a) in axes.enumerated() {
                let n = x.shape[a]
                step[a] = strides[i]
                let low = strides[i] > 0 ? 0 : -1, high = strides[i] > 0 ? n : n - 1
                let from = min(max(starts[i] < 0 ? starts[i] + n : starts[i], 0), high)
                let to = min(max(ends[i] < 0 ? max(ends[i], -n - 1) + n : ends[i], low), n)
                first[a] = from
                shape[a] = max(0, strides[i] > 0 ? (to - from + strides[i] - 1) / strides[i] : (from - to - strides[i] - 1) / -strides[i])
            }
            let whole = Self.strides(x.shape)
            let start = zip(first, whole).reduce(0) { $0 + $1.0 * $1.1 }, steps = zip(step, whole).map(*)
            give(x.with(shape, real: { Self.take($0, shape, start, steps) }, whole: { Self.take($0, shape, start, steps) }))
        case "Transpose":
            let order = node.list["perm"] ?? Array((0..<rank).reversed()), whole = Self.strides(x.shape)
            let shape = order.map { x.shape[$0] }, steps = order.map { whole[$0] }
            give(x.with(shape, real: { Self.take($0, shape, 0, steps) }, whole: { Self.take($0, shape, 0, steps) }))
        case "Split":
            let a = axis(node.whole["axis"] ?? 0, rank), n = x.shape[a]
            let sizes = has(1) ? try input(1).whole : [Int](repeating: n / node.outputs.count, count: node.outputs.count)
            let whole = Self.strides(x.shape)
            var from = 0
            for (i, size) in sizes.enumerated() {
                var shape = x.shape
                shape[a] = size
                let start = from * whole[a]
                give(x.with(shape, real: { Self.take($0, shape, start, whole) }, whole: { Self.take($0, shape, start, whole) }), i)
                from += size
            }
        case "Resize":
            guard node.text["mode"] == "nearest", node.text["coordinate_transformation_mode"] == "asymmetric", node.text["nearest_mode"] == "floor",
                  has(2) else { throw SpeakingError.unsupported("a Resize of this kind") }
            let scales = try input(2).real
            guard scales.count == rank, scales.dropLast().allSatisfy({ $0 == 1 }) else { throw SpeakingError.unsupported("a Resize of this kind") }
            let n = x.shape[rank - 1], m = Int((Float(n) * scales[rank - 1]).rounded(.down))
            let from = (0..<m).map { min(n - 1, Int((Float($0) / scales[rank - 1]).rounded(.down))) }, v = x.real
            give(Tensor(Array(x.shape.dropLast()) + [m], (0..<v.count / n).flatMap { row in from.map { v[row * n + $0] } }))
        case "Softmax":
            guard axis(node.whole["axis"] ?? -1, rank) == rank - 1 else { throw SpeakingError.unsupported("Softmax over another axis") }
            var v = x.real
            let n = x.shape[rank - 1]
            for row in stride(from: 0, to: v.count, by: n) {
                let top = v[row..<row + n].max() ?? 0
                var sum: Float = 0
                for i in row..<row + n { v[i] = expf(v[i] - top); sum += v[i] }
                for i in row..<row + n { v[i] /= sum }
            }
            give(Tensor(x.shape, v))
        case "LayerNormalization":
            guard axis(node.whole["axis"] ?? -1, rank) == rank - 1 else { throw SpeakingError.unsupported("a LayerNormalization over more axes") }
            let scale = try input(1).real, bias = has(2) ? try input(2).real : [Float](repeating: 0, count: scale.count)
            give(Tensor(x.shape, Self.normal(x.real, x.shape[rank - 1], node.real["epsilon"] ?? 1e-5) { scale[$1] * $2 + bias[$1] }))
        case "InstanceNormalization":
            let scale = try input(1).real, bias = try input(2).real, channels = x.shape[1]
            give(Tensor(x.shape, Self.normal(x.real, x.shape[2...].reduce(1, *), node.real["epsilon"] ?? 1e-5) { row, _, v in scale[row % channels] * v + bias[row % channels] }))
        case "MatMul": give(try Self.product(x, try input(1)))
        case "Gemm":
            guard node.whole["transA"] ?? 0 == 0 else { throw SpeakingError.unsupported("a turned Gemm") }
            var b = try input(1)
            if node.whole["transB"] ?? 0 == 1 { b = Tensor([b.shape[1], b.shape[0]], Self.take(b.real, [b.shape[1], b.shape[0]], 0, [1, b.shape[1]])) }
            let product = try Self.product(x, b)
            give(has(2) ? Self.both(product, try input(2), { $0 + $1 }, { $0 + $1 }) : product)
        case "Conv": give(try Self.convolve(x, try input(1), has(2) ? try input(2).real : nil, node))
        case "ConvTranspose": give(try Self.unfold(x, try input(1), has(2) ? try input(2).real : nil, node))
        case "LSTM":
            let out = try Self.remember(x, try input(1), try input(2), has(3) ? try input(3).real : nil,
                                        has(5) ? try input(5).real : nil, has(6) ? try input(6).real : nil, node)
            for (i, tensor) in out.enumerated() { give(tensor, i) }
        default: throw SpeakingError.unsupported(node.kind)
        }
    }

    // MARK: Number by number

    static func each(_ x: Tensor, _ body: (Float) -> Float) -> Tensor { Tensor(x.shape, x.real.map(body)) }

    static func strides(_ shape: [Int]) -> [Int] {
        var out = [Int](repeating: 1, count: shape.count)
        for i in shape.indices.dropLast().reversed() { out[i] = out[i + 1] * shape[i + 1] }
        return out
    }

    /// The shape two tensors are stretched to when they're put together.
    static func common(_ a: [Int], _ b: [Int]) -> [Int] {
        let n = max(a.count, b.count)
        return (0..<n).map { i in
            let l = i < n - a.count ? 1 : a[i - (n - a.count)], r = i < n - b.count ? 1 : b[i - (n - b.count)]
            return l == 1 ? r : l
        }
    }

    /// How far to move in a tensor of `shape` for each step along `target`, which it's stretched to.
    static func steps(_ shape: [Int], over target: [Int]) -> [Int] {
        let missing = target.count - shape.count, own = strides(shape)
        return target.indices.map { $0 < missing || shape[$0 - missing] == 1 ? 0 : own[$0 - missing] }
    }

    /// Every place of a grid in order, as one number each.
    static func walk(_ shape: [Int], _ steps: [Int], from start: Int = 0, _ body: (Int) -> Void) {
        guard !shape.contains(0) else { return }
        guard let n = shape.last, let step = steps.last else { return body(start) }
        var index = [Int](repeating: 0, count: shape.count), at = start
        while true {
            var p = at
            for _ in 0..<n { body(p); p += step }
            var d = shape.count - 2
            while d >= 0 {
                index[d] += 1
                at += steps[d]
                if index[d] < shape[d] { break }
                at -= steps[d] * shape[d]
                index[d] = 0
                d -= 1
            }
            if d < 0 { return }
        }
    }

    static func take<T>(_ v: [T], _ shape: [Int], _ start: Int, _ steps: [Int]) -> [T] {
        let count = shape.reduce(1, *)
        guard count > 0 else { return [] }
        return v.withUnsafeBufferPointer { v in
            [T](unsafeUninitializedCapacity: count) { out, made in
                var i = 0
                walk(shape, steps, from: start) { at in (out.baseAddress! + i).initialize(to: v[at]); i += 1 }
                made = i
            }
        }
    }

    static func spread(_ x: Tensor, _ shape: [Int]) -> Tensor {
        if x.shape == shape { return x }
        let steps = steps(x.shape, over: shape)
        return x.with(shape, real: { take($0, shape, 0, steps) }, whole: { take($0, shape, 0, steps) })
    }

    static func both(_ a: Tensor, _ b: Tensor, _ real: (Float, Float) -> Float, _ whole: (Int, Int) -> Int) -> Tensor {
        if !a.isReal, !b.isReal { return join(a, a.whole, b, b.whole) { Tensor($0, $1) } _: { whole($0, $1) } }
        return join(a, a.real, b, b.real) { Tensor($0, $1) } _: { real($0, $1) }
    }

    static func compare(_ a: Tensor, _ b: Tensor, _ body: (Float, Float) -> Bool) -> Tensor {
        let shape = common(a.shape, b.shape), l = spread(a, shape).real, r = spread(b, shape).real
        return Tensor(shape, l.indices.map { body(l[$0], r[$0]) ? 1 : 0 })
    }

    @inline(__always)
    private static func join<T>(_ a: Tensor, _ l: [T], _ b: Tensor, _ r: [T], _ make: ([Int], [T]) -> Tensor, _ body: (T, T) -> T) -> Tensor {
        if a.shape == b.shape { return make(a.shape, l.indices.map { body(l[$0], r[$0]) }) }
        let shape = common(a.shape, b.shape)
        if r.count == 1, shape == a.shape { let one = r[0]; return make(shape, l.map { body($0, one) }) }
        if l.count == 1, shape == b.shape { let one = l[0]; return make(shape, r.map { body(one, $0) }) }
        let x = a.shape == shape ? l : take(l, shape, 0, steps(a.shape, over: shape))
        let y = b.shape == shape ? r : take(r, shape, 0, steps(b.shape, over: shape))
        return make(shape, x.indices.map { body(x[$0], y[$0]) })
    }

    /// Every row of `n` numbers brought to a mean of 0 and a spread of 1, then through `after` (row, place, number).
    static func normal(_ values: [Float], _ n: Int, _ epsilon: Float, _ after: (Int, Int, Float) -> Float) -> [Float] {
        var v = values
        guard n > 0 else { return v }
        for row in 0..<v.count / n {
            let range = row * n..<(row + 1) * n
            var sum: Double = 0, square: Double = 0
            for i in range { sum += Double(v[i]) }
            let mean = sum / Double(n)
            for i in range { let d = Double(v[i]) - mean; square += d * d }
            let scale = 1 / Float((square / Double(n) + Double(epsilon)).squareRoot()), middle = Float(mean)
            for i in range { v[i] = after(row, i - range.lowerBound, (v[i] - middle) * scale) }
        }
        return v
    }

    // MARK: Tables times tables

    /// a (m × k) times b (k × n), added to nothing.
    static func multiply(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ out: UnsafeMutablePointer<Float>, _ m: Int, _ k: Int, _ n: Int) {
        #if canImport(Accelerate)
        vDSP_mmul(a, 1, b, 1, out, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
        #else
        // b in strips of 16 columns side by side in memory, a four rows at a time: the sums stay in the processor.
        let wide = 16
        var strip = [Float](repeating: 0, count: k * wide)
        strip.withUnsafeMutableBufferPointer { strip in
            let s = strip.baseAddress!
            for left in Swift.stride(from: 0, to: n, by: wide) {
                let width = min(wide, n - left)
                for j in 0..<k {
                    for c in 0..<width { s[j * wide + c] = b[j * n + left + c] }
                    for c in width..<wide { s[j * wide + c] = 0 }
                }
                let raw = UnsafeRawPointer(s)
                func put(_ low: SIMD8<Float>, _ high: SIMD8<Float>, _ row: Int) {
                    let to = out + row * n + left
                    for c in 0..<min(8, width) { to[c] = low[c] }
                    for c in 8..<max(8, width) { to[c] = high[c - 8] }
                }
                var i = 0
                while i + 4 <= m {
                    var (l0, h0, l1, h1, l2, h2, l3, h3) = (SIMD8<Float>.zero, SIMD8<Float>.zero, SIMD8<Float>.zero, SIMD8<Float>.zero, SIMD8<Float>.zero, SIMD8<Float>.zero, SIMD8<Float>.zero, SIMD8<Float>.zero)
                    let r0 = a + i * k, r1 = r0 + k, r2 = r1 + k, r3 = r2 + k
                    for j in 0..<k {
                        let low = raw.loadUnaligned(fromByteOffset: j * 64, as: SIMD8<Float>.self), high = raw.loadUnaligned(fromByteOffset: j * 64 + 32, as: SIMD8<Float>.self)
                        l0 += low * r0[j]; h0 += high * r0[j]
                        l1 += low * r1[j]; h1 += high * r1[j]
                        l2 += low * r2[j]; h2 += high * r2[j]
                        l3 += low * r3[j]; h3 += high * r3[j]
                    }
                    put(l0, h0, i); put(l1, h1, i + 1); put(l2, h2, i + 2); put(l3, h3, i + 3)
                    i += 4
                }
                while i < m {
                    var low = SIMD8<Float>.zero, high = low
                    let row = a + i * k
                    for j in 0..<k {
                        low += raw.loadUnaligned(fromByteOffset: j * 64, as: SIMD8<Float>.self) * row[j]
                        high += raw.loadUnaligned(fromByteOffset: j * 64 + 32, as: SIMD8<Float>.self) * row[j]
                    }
                    put(low, high, i)
                    i += 1
                }
            }
        }
        #endif
    }

    static func product(_ x: Tensor, _ y: Tensor) throws -> Tensor {
        guard x.shape.count >= 2, y.shape.count >= 2, x.shape.last == y.shape[y.shape.count - 2] else { throw SpeakingError.unsupported("a MatMul of this shape") }
        let m = x.shape[x.shape.count - 2], k = x.shape.last!, n = y.shape.last!
        let outer = common(Array(x.shape.dropLast(2)), Array(y.shape.dropLast(2)))
        let a = spread(x, outer + [m, k]).real, b = y.shape.count == 2 ? y.real : spread(y, outer + [k, n]).real
        let times = outer.reduce(1, *)
        var out = [Float](repeating: 0, count: times * m * n)
        if m * n * k > 0 {
            a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in out.withUnsafeMutableBufferPointer { out in
                for t in 0..<times {
                    multiply(a.baseAddress! + t * m * k, b.baseAddress! + (y.shape.count == 2 ? 0 : t * k * n), out.baseAddress! + t * m * n, m, k, n)
                }
            } } }
        }
        return Tensor(outer + [m, n], out)
    }

    static func convolve(_ x: Tensor, _ w: Tensor, _ bias: [Float]?, _ node: Node) throws -> Tensor {
        let pads = node.list["pads"] ?? [0, 0], stride = node.list["strides"]?[0] ?? 1, groups = node.whole["group"] ?? 1
        guard x.shape.count == 3, x.shape[0] == 1, node.list["dilations"] ?? [1] == [1] else { throw SpeakingError.unsupported("a Conv of this kind") }
        let (channels, length, made, kernel) = (x.shape[1], x.shape[2], w.shape[0], w.shape[2])
        let after = (length + pads[0] + pads[1] - kernel) / stride + 1
        let v = x.real, weights = w.real
        var out = [Float](repeating: 0, count: made * after)
        if groups == 1 {
            // Every place's surroundings as one column, then one large multiplication.
            var columns = [Float](repeating: 0, count: channels * kernel * after)
            for c in 0..<channels {
                for k in 0..<kernel {
                    let row = (c * kernel + k) * after
                    for t in 0..<after {
                        let at = t * stride + k - pads[0]
                        if at >= 0, at < length { columns[row + t] = v[c * length + at] }
                    }
                }
            }
            out.withUnsafeMutableBufferPointer { multiply(weights, columns, $0.baseAddress!, made, channels * kernel, after) }
        } else {
            guard groups == channels, made == channels else { throw SpeakingError.unsupported("a Conv in groups") }
            for c in 0..<channels {
                for k in 0..<kernel {
                    let f = weights[c * kernel + k], from = max(0, (pads[0] - k + stride - 1) / stride)
                    for t in from..<after {
                        let at = t * stride + k - pads[0]
                        if at >= length { break }
                        out[c * after + t] += f * v[c * length + at]
                    }
                }
            }
        }
        if let bias { for c in 0..<made { for t in c * after..<(c + 1) * after { out[t] += bias[c] } } }
        return Tensor([1, made, after], out)
    }

    static func unfold(_ x: Tensor, _ w: Tensor, _ bias: [Float]?, _ node: Node) throws -> Tensor {
        let pads = node.list["pads"] ?? [0, 0], stride = node.list["strides"]?[0] ?? 1, extra = node.list["output_padding"]?[0] ?? 0
        guard x.shape.count == 3, x.shape[0] == 1, node.whole["group"] == x.shape[1], w.shape[1] == 1, node.list["dilations"] ?? [1] == [1] else { throw SpeakingError.unsupported("a ConvTranspose of this kind") }
        let (channels, length, kernel) = (x.shape[1], x.shape[2], w.shape[2])
        let after = (length - 1) * stride - pads[0] - pads[1] + kernel + extra
        let v = x.real, weights = w.real
        var out = [Float](repeating: 0, count: channels * after)
        for c in 0..<channels {
            for t in 0..<length {
                for k in 0..<kernel {
                    let at = t * stride + k - pads[0]
                    if at >= 0, at < after { out[c * after + at] += v[c * length + t] * weights[c * kernel + k] }
                }
            }
            if let bias { for t in c * after..<(c + 1) * after { out[t] += bias[c] } }
        }
        return Tensor([1, channels, after], out)
    }

    /// A long short-term memory, forwards and backwards over the sentence.
    static func remember(_ x: Tensor, _ w: Tensor, _ r: Tensor, _ b: [Float]?, _ firstH: [Float]?, _ firstC: [Float]?, _ node: Node) throws -> [Tensor] {
        let (steps, inputs, size, ways) = (x.shape[0], x.shape[2], node.whole["hidden_size"] ?? 0, w.shape[0])
        guard x.shape[1] == 1, node.text["direction"] == "bidirectional" || ways == 1, node.whole["layout"] ?? 0 == 0, node.whole["input_forget"] ?? 0 == 0,
              size > 0 else { throw SpeakingError.unsupported("an LSTM of this kind") }
        let gates = 4 * size, v = x.real, weights = w.real, back = r.real
        var out = [Float](repeating: 0, count: steps * ways * size), lastH: [Float] = [], lastC: [Float] = []
        for way in 0..<ways {
            // The input's part for all steps at once (gates × steps), the memory's part step by step.
            let turned = take(weights, [inputs, gates], way * gates * inputs, [1, inputs])
            let own = take(back, [size, gates], way * gates * size, [1, size])
            var given = [Float](repeating: 0, count: steps * gates)
            given.withUnsafeMutableBufferPointer { multiply(v, turned, $0.baseAddress!, steps, inputs, gates) }
            let mine = way * size..<(way + 1) * size
            var h = [Float](repeating: 0, count: size), c = h
            if let firstH { h = Array(firstH[mine]) }
            if let firstC { c = Array(firstC[mine]) }
            var sum = [Float](repeating: 0, count: gates)
            var bias = [Float](repeating: 0, count: gates)
            if let b { let from = way * 2 * gates; for g in 0..<gates { bias[g] = b[from + g] + b[from + gates + g] } }
            for i in 0..<steps {
                let t = way == 1 || node.text["direction"] == "reverse" ? steps - 1 - i : i
                sum.withUnsafeMutableBufferPointer { multiply(h, own, $0.baseAddress!, 1, size, gates) }
                for g in 0..<gates { sum[g] += given[t * gates + g] + bias[g] }
                for j in 0..<size {
                    // In the file's order: input, output, forget, new.
                    let into = 1 / (1 + expf(-sum[j])), open = 1 / (1 + expf(-sum[size + j])), keep = 1 / (1 + expf(-sum[2 * size + j]))
                    c[j] = keep * c[j] + into * tanhf(sum[3 * size + j])
                    h[j] = open * tanhf(c[j])
                    out[(t * ways + way) * size + j] = h[j]
                }
            }
            lastH += h
            lastC += c
        }
        return [Tensor([steps, ways, 1, size], out), Tensor([ways, 1, size], lastH), Tensor([ways, 1, size], lastC)]
    }
}
