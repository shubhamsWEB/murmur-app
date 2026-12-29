import Foundation

public enum Gzip {
    /// What's inside a .gz file. `inflate`: unpacks raw DEFLATE (each system has its own).
    public static func unpack(_ file: Data, inflate: (Data) throws -> Data) throws -> Data {
        let bytes = [UInt8](file)
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { throw SpeakingError.file("not a .gz file") }
        let flags = bytes[3]
        var at = 10
        if flags & 4 != 0 { at += 2 + Int(bytes[at]) + Int(bytes[at + 1]) << 8 }
        for flag in [UInt8(8), 16] where flags & flag != 0 {  // a name, a comment
            while at < bytes.count, bytes[at] != 0 { at += 1 }
            at += 1
        }
        if flags & 2 != 0 { at += 2 }
        guard at < bytes.count - 8 else { throw SpeakingError.file("the .gz file is cut off") }
        return try inflate(Data(bytes[at..<(bytes.count - 8)]))
    }

    #if canImport(Darwin)
    public static func unpack(_ file: Data) throws -> Data {
        try unpack(file) { try ($0 as NSData).decompressed(using: .zlib) as Data }
    }
    #endif
}
