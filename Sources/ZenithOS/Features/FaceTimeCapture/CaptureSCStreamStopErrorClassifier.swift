import Foundation
import ScreenCaptureKit
import ZenithCaptureLifecycle

enum CaptureSCStreamStopErrorClassifier {
    /// ScreenCaptureKit uses this exact error when stop is requested for a
    /// stream that is already stopped or never reached the started state. No
    /// other framework or unknown error is proof that capture has ended.
    static func classify(_ error: Error) -> CaptureStreamStopErrorDisposition {
        let frameworkError = error as NSError
        guard frameworkError.domain == SCStreamErrorDomain,
              frameworkError.code == SCStreamError.Code.attemptToStopStreamState.rawValue
        else { return .retryableFailure }
        return .confirmedStopped
    }
}
