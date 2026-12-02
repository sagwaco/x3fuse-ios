import Foundation
import X3FuseEngine

/// Original Sigma exports and grid previews share the same path-based reader.
enum OriginalConversion {
    enum Format: Sendable, CaseIterable {
        case dng, tiff, embeddedJPEG

        var fileExtension: String {
            switch self {
            case .dng: return "dng"
            case .tiff: return "tif"
            case .embeddedJPEG: return "jpg"
            }
        }

        fileprivate var engineValue: X3fOriginalFormat {
            switch self {
            case .dng: return X3F_ORIGINAL_DNG
            case .tiff: return X3F_ORIGINAL_TIFF
            case .embeddedJPEG: return X3F_EMBEDDED_JPEG
            }
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    // The engine's cancellation flag is atomic. Both closures retain it until
    // the native call and any overlapping cancellation handler have returned.
    private final class Token: @unchecked Sendable {
        let pointer: OpaquePointer
        init() throws {
            guard let pointer = x3f_cancel_new() else {
                throw Failure(errorDescription: "Could not allocate a conversion cancellation token.")
            }
            self.pointer = pointer
        }
        deinit { x3f_cancel_free(pointer) }
    }

    private static let queue = DispatchQueue(label: "x3fuse.original-conversion", qos: .userInitiated)

    /// The caller chooses a new file in an existing directory. Success always
    /// means it was published, even if cancellation raced with completion.
    @discardableResult
    static func convert(source: URL, destination: URL, format: Format,
                        compress: Bool = false, highlightRecovery: Bool = false) async throws -> [String] {
        try await perform(source: source, destination: destination, format: format, compress: compress,
                          recovery: highlightRecovery, options: nil)
    }

    @discardableResult
    static func convert(source: URL, destination: URL, format: Format,
                        options: OriginalConversionOptions) async throws -> [String] {
        try await perform(source: source, destination: destination, format: format, compress: options.compress,
                          recovery: options.highlightRecovery, options: options)
    }

    private static func perform(source: URL, destination: URL, format: Format, compress: Bool,
                                recovery: Bool, options: OriginalConversionOptions?) async throws -> [String] {
        try Task.checkCancellation()
        guard source.isFileURL, destination.isFileURL,
              !source.path.utf8.contains(0), !destination.path.utf8.contains(0) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let token = try Token()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result {
                        if x3f_cancel_is_set(token.pointer) { throw CancellationError() }
                        let opcodes = format == .dng && !recovery
                            ? Bundle.main.url(forResource: "opcodes", withExtension: nil)?.path : nil
                        var warnings: UnsafeMutablePointer<CChar>?
                        var error: UnsafeMutablePointer<CChar>?
                        defer { x3f_string_free(warnings); x3f_string_free(error) }
                        let status: X3fStatus
                        if let options {
                            status = try x3f_original_convert_options(source.path, destination.path, format.engineValue,
                                                                      options.engineJSON(for: format), opcodes, token.pointer,
                                                                      &warnings, &error)
                        } else {
                            status = x3f_original_convert(source.path, destination.path, format.engineValue,
                                                          compress, recovery, opcodes, token.pointer, &warnings, &error)
                        }
                        if status == X3F_ERR_CANCELLED { throw CancellationError() }
                        if status == X3F_ERR_RESOURCE || status == X3F_ERR_STORAGE {
                            throw ExportPaused(message: error.map { String(cString: $0) } ?? "More memory or disk space is needed for original conversion.")
                        }
                        guard status == X3F_OK else {
                            throw Failure(errorDescription: error.map { String(cString: $0) } ?? "Original conversion failed.")
                        }
                        guard let warnings else { return [] }
                        return try JSONDecoder().decode([String].self, from: Data(String(cString: warnings).utf8))
                    })
                }
            }
        } onCancel: {
            x3f_cancel_set(token.pointer)
        }
    }
}
