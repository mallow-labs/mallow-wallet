import DeviceCheck
import Flutter
import Foundation

/// App attestation on iOS, by App Attest (`DCAppAttestService`).
///
/// Some backend requests are worth abusing at scale, so the backend can ask
/// for proof that they come from an unmodified build of this app on a real
/// device. App Attest gives that proof with a key pair the Secure Enclave
/// creates for this app: `attestKey` has Apple vouch for the key once, and
/// every later request is signed with it by `generateAssertion`. The backend
/// verifies both. `clientDataHash` binds each proof to the one request it
/// came with, so a proof cannot be replayed on another.
///
/// The key identifier is the caller's to keep. The key itself never leaves the
/// Secure Enclave and is lost on reinstall or on restore to another device,
/// where the identifier answers `invalid_key`.
///
/// Error codes, the same set the Android channel answers:
/// - `unsupported`: this device or build can never attest (a simulator, an
///   app extension, hardware without App Attest).
/// - `unavailable`: Apple's server could not be reached; retry later with the
///   same key.
/// - `invalid_key`: discard the key identifier and generate a new key.
/// - `failed`: anything else, with the error's name as the message.
/// - `invalid_args`: a missing or malformed argument.
///
/// Nothing here is logged: not the key identifier, not a hash, not a result.
class AttestationChannel: NSObject, FlutterPlugin {
    static let channelName = "mallow_wallet/attestation"

    /// Length of a SHA-256 digest, which is what App Attest signs over.
    private static let clientDataHashLength = 32

    private let service = DCAppAttestService.shared

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger()
        )
        registrar.addMethodCallDelegate(AttestationChannel(), channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "isSupported":
            result(service.isSupported)
        case "generateKey":
            generateKey(result: result)
        case "attestKey":
            guard let args = keyAndHash(call.arguments, result: result) else { return }
            attestKey(keyId: args.keyId, clientDataHash: args.clientDataHash, result: result)
        case "generateAssertion":
            guard let args = keyAndHash(call.arguments, result: result) else { return }
            generateAssertion(keyId: args.keyId, clientDataHash: args.clientDataHash, result: result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    /// The `keyId` and 32-byte `clientDataHash` arguments, or nil after
    /// answering `invalid_args`.
    private func keyAndHash(
        _ arguments: Any?,
        result: @escaping FlutterResult
    ) -> (keyId: String, clientDataHash: Data)? {
        guard let args = arguments as? [String: Any],
              let keyId = args["keyId"] as? String,
              !keyId.isEmpty else {
            result(FlutterError(code: "invalid_args", message: "Missing keyId", details: nil))
            return nil
        }
        guard let typed = args["clientDataHash"] as? FlutterStandardTypedData,
              typed.data.count == Self.clientDataHashLength else {
            result(FlutterError(
                code: "invalid_args",
                message: "clientDataHash must be \(Self.clientDataHashLength) bytes",
                details: nil
            ))
            return nil
        }
        return (keyId: keyId, clientDataHash: typed.data)
    }

    private func generateKey(result: @escaping FlutterResult) {
        guard service.isSupported else {
            result(Self.unsupported())
            return
        }
        service.generateKey { keyId, error in
            DispatchQueue.main.async {
                if let keyId {
                    result(keyId)
                } else {
                    result(Self.flutterError(for: error))
                }
            }
        }
    }

    /// Apple: retry `serverUnavailable` later with the same key, and discard
    /// the key on any other attestation error. So every other failure here is
    /// `invalid_key`, which tells the caller to do exactly that; its message
    /// still names the underlying error.
    private func attestKey(keyId: String, clientDataHash: Data, result: @escaping FlutterResult) {
        guard service.isSupported else {
            result(Self.unsupported())
            return
        }
        service.attestKey(keyId, clientDataHash: clientDataHash) { attestation, error in
            DispatchQueue.main.async {
                if let attestation {
                    result(FlutterStandardTypedData(bytes: attestation))
                    return
                }
                let code = Self.dcErrorCode(error)
                if code == .serverUnavailable {
                    result(Self.flutterError(for: error))
                } else {
                    result(FlutterError(code: "invalid_key", message: Self.errorName(error), details: nil))
                }
            }
        }
    }

    private func generateAssertion(keyId: String, clientDataHash: Data, result: @escaping FlutterResult) {
        guard service.isSupported else {
            result(Self.unsupported())
            return
        }
        service.generateAssertion(keyId, clientDataHash: clientDataHash) { assertion, error in
            DispatchQueue.main.async {
                if let assertion {
                    result(FlutterStandardTypedData(bytes: assertion))
                } else {
                    result(Self.flutterError(for: error))
                }
            }
        }
    }

    private static func unsupported() -> FlutterError {
        return FlutterError(code: "unsupported", message: "featureUnsupported", details: nil)
    }

    /// The DeviceCheck error code behind `error`, or nil for any other error.
    private static func dcErrorCode(_ error: Error?) -> DCError.Code? {
        guard let error else { return nil }
        let nsError = error as NSError
        guard nsError.domain == DCError.errorDomain else { return nil }
        return DCError.Code(rawValue: nsError.code)
    }

    private static func flutterError(for error: Error?) -> FlutterError {
        let code: String
        switch dcErrorCode(error) {
        case .featureUnsupported?:
            code = "unsupported"
        case .serverUnavailable?:
            code = "unavailable"
        case .invalidKey?:
            code = "invalid_key"
        default:
            // invalidInput, unknownSystemFailure, a code added after this was
            // written, an error from another domain, or no error at all.
            code = "failed"
        }
        return FlutterError(code: code, message: errorName(error), details: nil)
    }

    /// A name for the error that carries no request data: the DeviceCheck
    /// case name, or the domain and code of anything else.
    private static func errorName(_ error: Error?) -> String {
        guard let error else { return "noResult" }
        switch dcErrorCode(error) {
        case .unknownSystemFailure?: return "unknownSystemFailure"
        case .featureUnsupported?: return "featureUnsupported"
        case .invalidInput?: return "invalidInput"
        case .invalidKey?: return "invalidKey"
        case .serverUnavailable?: return "serverUnavailable"
        default:
            let nsError = error as NSError
            return "\(nsError.domain) \(nsError.code)"
        }
    }
}
