import Foundation
import Darwin

/// All symbols are loaded from the app resource bundle; no host-installed libraries are used.
nonisolated final class ExtraCodecs: @unchecked Sendable {
    static let shared = ExtraCodecs()
    private let handle: UnsafeMutableRawPointer?
    var available: Bool { handle != nil }
    init() {
        let override = ProcessInfo.processInfo.environment["MIROC_TEST_CODEC_BUNDLE"]
        let url = override.map { URL(fileURLWithPath: $0) } ?? Bundle.main.resourceURL?.appendingPathComponent("Codecs.bundle")
        handle = url.flatMap { dlopen($0.appendingPathComponent("libMirocCodecs.dylib").path, RTLD_NOW | RTLD_LOCAL) }
    }
    func symbol<T>(_ name: String, as type: T.Type = T.self) throws -> T {
        guard let handle, let address = dlsym(handle, name) else { throw ConversionError.message("The bundled codec could not be loaded. Reinstall this build of Miroc.") }
        return unsafeBitCast(address, to: type)
    }
    typealias FLACCreate = @convention(c) (UnsafePointer<CChar>, Int32, Int32, Int32, Int32) -> UnsafeMutableRawPointer?
    typealias FLACEncode = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<Int32>, Int32) -> Int32
    typealias FLACFinish = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias MP3Create = @convention(c) (Int32, Int32, Int32) -> UnsafeMutableRawPointer?
    typealias MP3Encode = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<Float>, UnsafePointer<Float>, Int32, UnsafeMutablePointer<UInt8>, Int32) -> Int32
    typealias Flush = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>, Int32) -> Int32
    typealias Destroy = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias WebPEncode = @convention(c) (UnsafePointer<UInt8>, Int32, Int32, Int32, Float, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>) -> Int
    typealias Free = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias OpusCreate = @convention(c) (Int32, Int32) -> UnsafeMutableRawPointer?
    typealias OpusDelay = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias OpusEncode = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<Float>, Int32, UnsafeMutablePointer<UInt8>, Int32) -> Int32
    typealias AV1Create = @convention(c) (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32) -> UnsafeMutableRawPointer?
    typealias AV1Header = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>, Int32) -> Int32
    typealias AV1Send = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, Int32, Int32, Int64) -> Int32
    typealias AV1Receive = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UnsafePointer<UInt8>?>, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int64>, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>, Int32) -> Int32
}
