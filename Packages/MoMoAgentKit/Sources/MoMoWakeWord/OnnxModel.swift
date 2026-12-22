#if os(iOS) || os(macOS)
import Foundation
import onnxruntime

/// A model with one float input and one float output.
protocol WakeWordModel {
    func run(_ input: [Float], shape: [Int]) throws -> [Float]
}

/// One ONNX Runtime CPU session. Single-threaded, so it keeps no worker threads awake between runs.
final class OnnxModel: WakeWordModel {
    private struct Runtime: @unchecked Sendable {
        let api: OrtApi
        let environment: OpaquePointer
        let memory: OpaquePointer
    }

    /// The environment lives as long as the process, as ONNX Runtime expects.
    private static let runtime = Result<Runtime, any Error> {
        guard let api = OrtGetApiBase()?.pointee.GetApi(UInt32(ORT_API_VERSION))?.pointee else {
            throw WakeWordError.runtime("API version")
        }
        var environment: OpaquePointer?, memory: OpaquePointer?
        try check(api, api.CreateEnv(ORT_LOGGING_LEVEL_WARNING, "wakeword", &environment))
        try check(api, api.CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory))
        return Runtime(api: api, environment: environment!, memory: memory!)
    }

    private let runtime: Runtime
    private let session: OpaquePointer
    private let inputName: String
    private let outputName: String

    init(contentsOf url: URL) throws {
        runtime = try Self.runtime.get()
        let api = runtime.api
        var options: OpaquePointer?
        try Self.check(api, api.CreateSessionOptions(&options))
        defer { api.ReleaseSessionOptions(options) }
        try Self.check(api, api.SetIntraOpNumThreads(options, 1))
        try Self.check(api, api.SetInterOpNumThreads(options, 1))
        var created: OpaquePointer?
        try Self.check(api, api.CreateSession(runtime.environment, url.path, options, &created))
        guard let created else { throw WakeWordError.runtime("no session") }
        do {
            var inputs = 0, outputs = 0
            try Self.check(api, api.SessionGetInputCount(created, &inputs))
            try Self.check(api, api.SessionGetOutputCount(created, &outputs))
            guard inputs == 1, outputs == 1 else {
                throw WakeWordError.unsupportedPackage("\(url.lastPathComponent) inputs or outputs")
            }
            inputName = try Self.name(api) { api.SessionGetInputName(created, 0, $0, $1) }
            outputName = try Self.name(api) { api.SessionGetOutputName(created, 0, $0, $1) }
        } catch {
            api.ReleaseSession(created)
            throw error
        }
        session = created
    }

    deinit { runtime.api.ReleaseSession(session) }

    func run(_ input: [Float], shape: [Int]) throws -> [Float] {
        precondition(input.count == shape.reduce(1, *))
        let api = runtime.api
        var input = input
        let dimensions = shape.map(Int64.init)
        var output: OpaquePointer?
        defer { if let output { api.ReleaseValue(output) } }
        try input.withUnsafeMutableBytes { bytes in
            var tensor: OpaquePointer?
            try Self.check(api, api.CreateTensorWithDataAsOrtValue(runtime.memory, bytes.baseAddress, bytes.count,
                dimensions, dimensions.count, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &tensor))
            defer { api.ReleaseValue(tensor) }
            try inputName.withCString { inputName in
                try outputName.withCString { outputName in
                    var inputNames: [UnsafePointer<CChar>?] = [inputName], outputNames: [UnsafePointer<CChar>?] = [outputName]
                    var inputs: [OpaquePointer?] = [tensor]
                    try Self.check(api, api.Run(session, nil, &inputNames, &inputs, 1, &outputNames, 1, &output))
                }
            }
        }
        var info: OpaquePointer?
        try Self.check(api, api.GetTensorTypeAndShape(output, &info))
        defer { api.ReleaseTensorTypeAndShapeInfo(info) }
        var type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED, count = 0
        try Self.check(api, api.GetTensorElementType(info, &type))
        try Self.check(api, api.GetTensorShapeElementCount(info, &count))
        guard type == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT else { throw WakeWordError.unsupportedPackage("output type") }
        var data: UnsafeMutableRawPointer?
        try Self.check(api, api.GetTensorMutableData(output, &data))
        guard let data else { throw WakeWordError.runtime("no output") }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
    }

    private static func name(_ api: OrtApi,
                             _ get: (UnsafeMutablePointer<OrtAllocator>?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> OrtStatusPtr?) throws -> String {
        var allocator: UnsafeMutablePointer<OrtAllocator>?
        try check(api, api.GetAllocatorWithDefaultOptions(&allocator))
        var raw: UnsafeMutablePointer<CChar>?
        try check(api, get(allocator, &raw))
        guard let raw else { throw WakeWordError.runtime("no name") }
        defer { _ = api.AllocatorFree(allocator, raw) }
        return String(cString: raw)
    }

    private static func check(_ api: OrtApi, _ status: OrtStatusPtr?) throws {
        guard let status else { return }
        defer { api.ReleaseStatus(status) }
        throw WakeWordError.runtime(api.GetErrorMessage(status).map { String(cString: $0) } ?? "unknown")
    }
}
#endif
