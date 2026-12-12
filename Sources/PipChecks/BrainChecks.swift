import Foundation
import PipCore

enum BrainChecks {
    static func run() {
        Harness.run("BrainChooser") {
            let t0 = Date(timeIntervalSince1970: 1_000_000)

            // Choice order: internet off, then no key, then network down, then back-off.
            let fresh = BrainChooser()
            expectEqual(fresh.choose(internetAllowed: false, hasKey: true, networkUp: true, now: t0),
                        .local(reason: "internet-off"), "brainInternetOff")
            expectEqual(fresh.choose(internetAllowed: true, hasKey: false, networkUp: true, now: t0),
                        .local(reason: "no-key"), "brainNoKey")
            expectEqual(fresh.choose(internetAllowed: true, hasKey: true, networkUp: false, now: t0),
                        .local(reason: "offline"), "brainOffline")
            expectEqual(fresh.choose(internetAllowed: false, hasKey: false, networkUp: false, now: t0),
                        .local(reason: "internet-off"), "brainInternetOffWins")
            expectEqual(fresh.choose(internetAllowed: true, hasKey: true, networkUp: true, now: t0),
                        .online, "brainOnline")

            // Quota errors back off 900 s.
            var quota = BrainChooser()
            quota.recordFailure(.quota, at: t0)
            expectEqual(quota.lastFailure, .quota, "lastFailureRecorded")
            expectEqual(quota.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                     now: t0.addingTimeInterval(899)),
                        .local(reason: "backoff"), "quotaBacksOff15Min")
            expectEqual(quota.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                     now: t0.addingTimeInterval(901)),
                        .online, "quotaBackoffEnds")

            // Timeouts back off 60 s.
            var timeout = BrainChooser()
            timeout.recordFailure(.timeout, at: t0)
            expectEqual(timeout.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                       now: t0.addingTimeInterval(59)),
                        .local(reason: "backoff"), "timeoutBacksOffOneMinute")
            expectEqual(timeout.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                       now: t0.addingTimeInterval(61)),
                        .online, "timeoutBackoffEnds")

            // A rejected key backs off 60 s, like other errors.
            var rejected = BrainChooser()
            rejected.recordFailure(.keyRejected, at: t0)
            expectEqual(rejected.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                        now: t0.addingTimeInterval(59)),
                        .local(reason: "backoff"), "keyRejectedBacksOffOneMinute")
            expectEqual(rejected.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                        now: t0.addingTimeInterval(61)),
                        .online, "keyRejectedBackoffEnds")

            // Success clears the last failure but does not shorten an active back-off.
            var recovered = BrainChooser()
            recovered.recordFailure(.quota, at: t0)
            recovered.recordSuccess()
            expectEqual(recovered.lastFailure, nil, "successClearsLastFailure")
            expectEqual(recovered.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                         now: t0.addingTimeInterval(10)),
                        .local(reason: "backoff"), "successKeepsActiveBackoff")

            // Failure reasons as logged.
            expectEqual(GeminiFailure.quota.logReason, "http-429", "logReasonQuota")
            expectEqual(GeminiFailure.keyRejected.logReason, "key-rejected", "logReasonKeyRejected")
            expectEqual(GeminiFailure.timeout.logReason, "timeout", "logReasonTimeout")
            expectEqual(GeminiFailure.noText.logReason, "no-text", "logReasonNoText")
            expectEqual(GeminiFailure.other("http-500").logReason, "error:http-500", "logReasonOther")

            // HTTP status and error status mapping. Quota is checked first.
            expectEqual(GeminiFailure.from(httpStatus: 429, errorStatus: nil), .quota, "failure429")
            expectEqual(GeminiFailure.from(httpStatus: 400, errorStatus: "RESOURCE_EXHAUSTED"), .quota,
                        "failureExhausted")
            expectEqual(GeminiFailure.from(httpStatus: 403, errorStatus: "RESOURCE_EXHAUSTED"), .quota,
                        "quotaBeforeKeyRejected")
            expectEqual(GeminiFailure.from(httpStatus: 400, errorStatus: "API_KEY_INVALID"), .keyRejected,
                        "failureApiKeyInvalid")
            expectEqual(GeminiFailure.from(httpStatus: 401, errorStatus: nil), .keyRejected, "failure401")
            expectEqual(GeminiFailure.from(httpStatus: 403, errorStatus: "PERMISSION_DENIED"), .keyRejected,
                        "keyRejectedReason")
            expectEqual(GeminiFailure.from(httpStatus: 500, errorStatus: "INTERNAL"), .other("http-500"),
                        "failureOther")
            expectEqual(GeminiFailure.from(httpStatus: 400, errorStatus: "INVALID_ARGUMENT"), .other("http-400"),
                        "failureOtherBadRequest")
        }
    }
}
