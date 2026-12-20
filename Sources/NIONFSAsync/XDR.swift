import Foundation

/// RFC 4506, with bounded variable-length fields and network byte order.
struct XDR: Sendable {
    var data: Data
    private var cursor = 0
    init(_ data: Data = Data()) { self.data = data }
    var remaining: Int { data.count - cursor }

    mutating func u32(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
    mutating func u64(_ value: UInt64) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
    mutating func bool(_ value: Bool) { u32(value ? 1 : 0) }
    mutating func fixed(_ value: Data) { data.append(value) }
    mutating func opaque(_ value: Data) {
        u32(UInt32(value.count))
        fixed(value)
        data.append(contentsOf: repeatElement(0, count: (4 - value.count % 4) % 4))
    }
    mutating func string(_ value: String) { opaque(Data(value.utf8)) }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw NFSClientError.invalidResponse }
        defer { cursor += 4 }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: UInt32.self).bigEndian }
    }
    mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw NFSClientError.invalidResponse }
        defer { cursor += 8 }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: UInt64.self).bigEndian }
    }
    mutating func bool() throws -> Bool {
        let value = try u32()
        guard value < 2 else { throw NFSClientError.invalidResponse }
        return value == 1
    }
    mutating func fixed(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw NFSClientError.invalidResponse }
        let i = data.startIndex + cursor
        cursor += count
        return data.subdata(in: i ..< i + count)
    }
    mutating func opaque(max: Int = 1_048_576) throws -> Data {
        let length = try Int(u32())
        guard length <= max else { throw NFSClientError.invalidResponse }
        let value = try fixed(length)
        _ = try fixed((4 - length % 4) % 4)
        return value
    }
    mutating func string(max: Int = 4096) throws -> String {
        guard let value = String(data: try opaque(max: max), encoding: .utf8) else {
            throw NFSClientError.invalidResponse
        }
        return value
    }
}
