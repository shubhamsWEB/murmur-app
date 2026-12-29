#if !canImport(AppKit)
import CMiniz
import Foundation

public enum Inflate {
    /// Unpacks raw DEFLATE (what's inside a .gz file), up to 64 MB of it.
    public static func raw(_ data: Data) throws -> Data {
        var size = 0
        let made = data.withUnsafeBytes { tinfl_decompress_mem_to_heap($0.baseAddress, $0.count, &size, 0) }
        guard let made else { throw ExtractError.unreadable("can't unpack it") }
        defer { mz_free(made) }
        guard size <= 64 << 20 else { throw ExtractError.unreadable("too much in it") }
        return Data(bytes: made, count: size)
    }
}
#endif
