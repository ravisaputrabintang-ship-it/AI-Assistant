import AVFoundation
import CoreGraphics
import Foundation
import PipCore
import PipEngine

/// Automated verification suite covering Phases 0–6 (concurrency hardening, capability NetworkPolicy,
/// Weather/Location services, Direct Intent Tool Calling, ExecutionPolicy Tiers 0-3, Stationary HUD,
/// Wake-Word matching, Neural TTS protocol, Generation-safe TTS cancellation, and Companion RPC).
enum UpgradeChecks {
    private struct MockOSLocation: OSLocationProvider {
        let location: ResolvedLocation?
        func resolveCurrentLocation(timeoutSeconds: Double) async -> ResolvedLocation? { location }
    }

    static func run() {
        // 1. Lock-free SPSC Ring Buffer & Audio Pre-Roll Buffer
        Harness.run("SPSCRingBuffer") {
            let ring = SPSCRingBuffer(minimumCapacity: 1024)
            expectEqual(ring.capacity, 1024, "ringPow2Capacity")
            expectEqual(ring.availableToRead, 0, "ringStartsEmpty")

            let a = (0..<600).map { Float($0) }
            expectEqual(ring.write(a), 600, "ringWrites600")
            expectEqual(ring.availableToRead, 600, "ringAvail600")
            let first = ring.read(maxCount: 400)
            expectEqual(first.count, 400, "ringRead400")
            expectEqual(first.first, 0, "ringFirstSample")
            expectEqual(first.last, 399, "ring400thSample")

            // Wrap around boundary
            let b = (600..<1300).map { Float($0) }
            expectEqual(ring.write(b), 700, "ringWrapWrite700")
            expectEqual(ring.availableToRead, 900, "ringWrapAvail900")
            let rest = ring.read(maxCount: 1000)
            expectEqual(rest.count, 900, "ringWrapRead900")
            expectEqual(rest.first, 400, "ringWrapContinuityFirst")
            expectEqual(rest.last, 1299, "ringWrapContinuityLast")

            // Overflow drops safely without crashing
            let huge = [Float](repeating: 1.0, count: 2000)
            expectEqual(ring.write(huge), 1024, "ringOverflowClampsToCapacity")
            ring.clear()
            expectEqual(ring.availableToRead, 0, "ringClearEmpties")

            // AudioPreRollBuffer keeps chronological last N samples
            var pre = AudioPreRollBuffer(seconds: 0.01, sampleRate: 1000) // 10 samples
            pre.append([1, 2, 3, 4, 5, 6])
            pre.append([7, 8, 9, 10, 11, 12])
            expectEqual(pre.snapshot(), [3, 4, 5, 6, 7, 8, 9, 10, 11, 12], "preRollChronologicalWrap")
        }

        // 2. Capability-Scoped NetworkPolicy
        Harness.run("CapabilityNetworkPolicy") {
            let weatherURL = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=0&longitude=0")!
            let geoURL = URL(string: "https://geocoding-api.open-meteo.com/v1/search?name=Tokyo")!
            let ipURL = URL(string: "https://ipwho.is/")!
            let geminiURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!

            // Offline always blocks every external capability
            expect(!NetworkPolicy.isAllowed(weatherURL, internetAllowed: false, enabledCapabilities: Set(NetworkCapability.allCases)), "offlineBlocksWeather")
            expect(!NetworkPolicy.isAllowed(ipURL, internetAllowed: false, enabledCapabilities: Set(NetworkCapability.allCases)), "offlineBlocksIPGeo")

            // Capability scoping: weather disabled -> blocked even when internet is ON
            expect(!NetworkPolicy.isAllowed(weatherURL, internetAllowed: true, enabledCapabilities: [.gemini]), "weatherNeedsCapability")
            expect(NetworkPolicy.isAllowed(weatherURL, internetAllowed: true, enabledCapabilities: [.weather]), "weatherAllowedWithCapability")
            expect(NetworkPolicy.isAllowed(geoURL, internetAllowed: true, enabledCapabilities: [.weather]), "geocodingAllowedWithWeatherCapability")
            expect(NetworkPolicy.isAllowed(ipURL, internetAllowed: true, enabledCapabilities: [.ipGeolocation]), "ipGeoAllowedWithCapability")
            expect(!NetworkPolicy.isAllowed(URL(string: "http://api.open-meteo.com/v1/forecast")!, internetAllowed: true, enabledCapabilities: [.weather]), "weatherRequiresHTTPS")
            expect(NetworkPolicy.isAllowed(geminiURL, internetAllowed: true, enabledCapabilities: [.gemini]), "geminiInteractionsAllowed")

            let hosts = NetworkPolicy.permittedExternalHosts(internetAllowed: true, enabledCapabilities: [.gemini, .weather])
            expect(hosts.contains("api.open-meteo.com") && hosts.contains("generativelanguage.googleapis.com") && !hosts.contains("ipwho.is"), "permittedHostsListExact")
            expectEqual(NetworkPolicy.permittedExternalHosts(internetAllowed: false, enabledCapabilities: [.gemini, .weather]), [], "permittedHostsEmptyWhenOffline")
        }

        // 3. WeatherService & LocationService
        Harness.run("WeatherAndLocation") {
            let sampleWeather = """
            {"current":{"temperature_2m":29.4,"relative_humidity_2m":72,"apparent_temperature":33.1,"weather_code":2,"wind_speed_10m":11.5},
             "daily":{"temperature_2m_max":[32.0],"temperature_2m_min":[25.2],"precipitation_probability_max":[40]}}
            """
            let snap = try WeatherService.parseForecast(Data(sampleWeather.utf8), locationName: "Jakarta, Indonesia")
            expectEqual(snap.condition, "Partly cloudy", "wmoCode2PartlyCloudy")
            expectEqual(snap.formattedTemperature(29.4, unit: .celsius), "29°C", "weatherFormatC")
            expectEqual(snap.formattedTemperature(0.0, unit: .fahrenheit), "32°F", "weatherFormatF")
            expect(snap.summary(unit: .celsius).contains("Jakarta, Indonesia: 29°C, Partly cloudy"), "weatherSummaryText")
            expectEqual(WeatherSnapshot.describeWMOCode(95), "Thunderstorm", "wmoThunderstorm")

            // Weather blocked when internet off
            let blockedSvc = WeatherService(internetAllowed: { false })
            let blockedErr: WeatherError? = try runBlocking {
                do { _ = try await blockedSvc.currentWeather(latitude: -6.2, longitude: 106.8, locationName: "Jakarta"); return nil }
                catch let e as WeatherError { return e }
            }
            expectEqual(blockedErr, .blockedByPolicy, "weatherBlockedWhenOffline")

            // IP geolocation parser
            let sampleIP = """
            {"success":true,"city":"Jakarta","region":"Jakarta","country":"Indonesia","latitude":-6.2088,"longitude":106.8456,"timezone":{"id":"Asia/Jakarta"}}
            """
            let ipLoc = LocationService.parseIPWhoIs(Data(sampleIP.utf8))
            expectEqual(ipLoc?.city, "Jakarta", "ipGeoCity")
            expectEqual(ipLoc?.timeZone, "Asia/Jakarta", "ipGeoTimezone")
            expectEqual(ipLoc?.source, .ipFallback, "ipGeoSource")

            // 3-tier LocationService resolution: OS wins first; manual wins when OS nil and offline
            let mockOS = ResolvedLocation(city: "Bandung", region: "West Java", country: "Indonesia",
                                          latitude: -6.91, longitude: 107.61, timeZone: "Asia/Jakarta", source: .osCoreLocation)
            let osLocSvc = LocationService(osProvider: MockOSLocation(location: mockOS), internetAllowed: { false })
            let resolvedOS = try runBlocking { await osLocSvc.resolve() }
            expectEqual(resolvedOS?.city, "Bandung", "locationPrefersOS")
            expectEqual(resolvedOS?.source, .osCoreLocation, "locationOSSource")

            let manualSvc = LocationService(osProvider: MockOSLocation(location: nil), internetAllowed: { false }, manualCity: { "Tokyo" })
            let resolvedManual = try runBlocking { await manualSvc.resolve() }
            expectEqual(resolvedManual?.city, "Tokyo", "locationFallsBackToManualOffline")
            expectEqual(resolvedManual?.source, .manualOverride, "locationManualSource")
        }

        // 4. ContextEnvelope & Direct Tool Calling / Grounding Protocol
        Harness.run("ContextAndToolCalling") {
            let env = ContextEnvelope(
                timestamp: Date(timeIntervalSince1970: 1_797_300_000),
                timeZoneIdentifier: "Asia/Jakarta",
                osDescription: "macOS 27.2",
                activeAppName: "Visual Studio Code",
                activeAppBundleID: "com.microsoft.VSCode",
                activeWindowTitle: "PipCoordinator.swift",
                locationSummary: "Jakarta, Indonesia",
                temperatureUnit: .celsius
            )
            let block = env.promptBlock()
            expect(block.contains("Asia/Jakarta") && block.contains("Visual Studio Code") && block.contains("Jakarta, Indonesia"), "contextEnvelopeBlock")

            let decls = ToolRegistry.geminiFunctionDeclarations(weatherEnabled: true, screenControlEnabled: true)
            expect(decls.count >= 15, "toolRegistryHasUniversalTools")

            let body = try GeminiProtocol.bodyWithTools(
                messages: [ChatMessage(role: "system", content: "SYS"), ChatMessage(role: "user", content: "Weather?")],
                thinking: nil,
                functionDeclarations: decls,
                enableGoogleSearch: true
            )
            let obj = try JSONSerialization.jsonObject(with: body) as! [String: Any]
            let tools = obj["tools"] as! [[String: Any]]
            expectEqual(tools.count, 2, "toolsHasFunctionsAndGoogleSearch")
            expect(tools[1]["google_search"] != nil, "googleSearchEnabled")

            // Parse streamed functionCall event
            let fcEvent = Data(#"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"get_weather","args":{"city":"Tokyo"}}}]}}]}"#.utf8)
            let parsed = GeminiProtocol.events(fromEvent: fcEvent)
            expectEqual(parsed.count, 1, "parsesFunctionCallCount")
            if case .functionCall(let call) = parsed.first {
                expectEqual(call.name, "get_weather", "fcName")
                expectEqual(call.stringArg("city"), "Tokyo", "fcCityArg")
            } else {
                expect(false, "expectedFunctionCallEvent")
            }

            // Gemini Neural TTS Interactions protocol
            let ttsReq = try GeminiTTSProtocol.requestBody(text: "Hello Pip!", voice: "Kore")
            let ttsJSON = try JSONSerialization.jsonObject(with: ttsReq) as! [String: Any]
            expectEqual(ttsJSON["model"] as? String, "gemini-3.8-flash-lite-tts", "ttsModelName")
            expectEqual(ttsJSON["stream"] as? Bool, true, "ttsStreamTrue")

            let pcmBytes = Data([0x01, 0x02, 0x03, 0x04])
            let sseAudio = Data("{\"event_type\":\"step.delta\",\"delta\":{\"type\":\"audio\",\"data\":\"\(pcmBytes.base64EncodedString())\"}}".utf8)
            expectEqual(GeminiTTSProtocol.audioChunk(fromEvent: sseAudio), pcmBytes, "ttsDecodesStreamedPCM")
        }

        // 5. ExecutionPolicy (Tiers 0–3 Hard-Coded Safety)
        Harness.run("ExecutionPolicy") {
            let weatherCall = ToolCall(name: "get_weather", argumentsJSON: "{\"city\":\"Tokyo\"}")
            expectEqual(ExecutionPolicy.evaluate(call: weatherCall, mode: .strict), .allowDirect, "tier0AlwaysDirect")

            let openAppCall = ToolCall(name: "open_app", argumentsJSON: "{\"app_name\":\"Safari\"}")
            expectEqual(ExecutionPolicy.evaluate(call: openAppCall, mode: .direct), .allowDirect, "tier1DirectInDirectMode")
            expectEqual(ExecutionPolicy.evaluate(call: openAppCall, mode: .confirmMultiStep), .allowDirect, "tier1DirectInBalancedMode")
            if case .requireConfirmation = ExecutionPolicy.evaluate(call: openAppCall, mode: .strict) {
                expect(true, "tier1ConfirmsInStrictMode")
            } else { expect(false, "tier1ShouldConfirmInStrictMode") }

            // URL scheme block
            let badURL = ToolCall(name: "open_url", argumentsJSON: "{\"url\":\"file:///etc/passwd\"}")
            if case .block = ExecutionPolicy.evaluate(call: badURL, mode: .direct) {
                expect(true, "blocksNonHTTPURL")
            } else { expect(false, "shouldBlockFileURL") }

            // Password field hard-blocks even in `.direct` mode
            let inject = ToolCall(name: "inject_text", argumentsJSON: "{\"text\":\"hello\"}")
            if case .block = ExecutionPolicy.evaluate(call: inject, mode: .direct, focusSecurity: .passwordField) {
                expect(true, "hardBlocksPasswordField")
            } else { expect(false, "shouldBlockPasswordField") }

            // Non-secure unknown AX tree (e.g. Electron/canvas) allows direct text inject when secureInput is OFF
            expectEqual(ExecutionPolicy.evaluate(call: inject, mode: .direct, focusSecurity: .unknown), .allowDirect, "allowsCanvasDirectInject")

            // Tier 3 risky click / shortcut ALWAYS requires confirmation even in `.direct` mode
            let sendClick = ToolCall(name: "ui_click", argumentsJSON: "{\"target\":\"Send email\"}")
            if case .requireConfirmation = ExecutionPolicy.evaluate(call: sendClick, mode: .direct) {
                expect(true, "hardGatesSendClick")
            } else { expect(false, "shouldGateSendClick") }

            let quitKey = ToolCall(name: "ui_keys", argumentsJSON: "{\"keys\":\"cmd+q\"}")
            if case .requireConfirmation = ExecutionPolicy.evaluate(call: quitKey, mode: .direct) {
                expect(true, "hardGatesCmdQ")
            } else { expect(false, "shouldGateCmdQ") }
        }

        // 6. Stationary Output Panel Placement & Themes
        Harness.run("OutputPanelPlacement") {
            let screen = CGRect(x: 0, y: 0, width: 1440, height: 870)
            let size = CGSize(width: 400, height: 120)
            let topC = OutputPanelPlacement.origin(for: .topCenter, panelSize: size, visibleFrame: screen).origin
            expectEqual(topC, CGPoint(x: 520, y: 736), "topCenterOrigin")
            let topR = OutputPanelPlacement.origin(for: .topRight, panelSize: size, visibleFrame: screen).origin
            expectEqual(topR, CGPoint(x: 1024, y: 736), "topRightOrigin")
            let botR = OutputPanelPlacement.origin(for: .bottomRight, panelSize: size, visibleFrame: screen).origin
            expectEqual(botR, CGPoint(x: 1024, y: 16), "bottomRightOrigin")
            let botL = OutputPanelPlacement.origin(for: .bottomLeft, panelSize: size, visibleFrame: screen).origin
            expectEqual(botL, CGPoint(x: 16, y: 16), "bottomLeftOrigin")

            let dragged = CGRect(x: 980, y: 30, width: 400, height: 120)
            expectEqual(OutputPanelPlacement.nearestAnchor(forFrame: dragged, in: screen), .bottomRight, "nearestAnchorBottomRight")

            let gold = PipThemePalette.palette(for: .pipGold, systemIsDark: false)
            expect(gold.usesCrownAccent && gold.borderWidth == 3.0, "pipGoldThemeTokens")
        }

        // 7. Wake-Word Phrase Matching
        Harness.run("WakePhraseMatcher") {
            expectEqual(WakePhraseMatcher.match("Pip"), .init(matchedPhrase: "pip", trailingCommand: ""), "wakeBarePip")
            expectEqual(WakePhraseMatcher.match("Hello Pip, what's the weather?"),
                        .init(matchedPhrase: "hello pip", trailingCommand: "what's the weather"), "wakeHelloPipWithCommand")
            expectEqual(WakePhraseMatcher.match("Hey Pip! Open Safari"),
                        .init(matchedPhrase: "hello pip", trailingCommand: "Open Safari"), "wakeFuzzyHeyPip")
            expectEqual(WakePhraseMatcher.match("Halo Pip, buka catatan"),
                        .init(matchedPhrase: "hello pip", trailingCommand: "buka catatan"), "wakeIndonesianHaloPip")
            expectEqual(WakePhraseMatcher.match("Peep, turn volume down"),
                        .init(matchedPhrase: "pip", trailingCommand: "turn volume down"), "wakePhoneticPeep")
            expectEqual(WakePhraseMatcher.match("What is the capital of Japan?"), nil, "wakeIgnoresNormalSpeech")
        }

        // 8. Prose-Safe AnswerText & SentenceSplitter + UISnapshot + Companion RPC
        Harness.run("ProseSafetyAndUI") {
            expectEqual(AnswerText.spoken("2 * 3 = 6"), "2 * 3 = 6", "spokenPreservesMathAsterisk")
            expectEqual(AnswerText.spoken("Check [Open-Meteo](https://open-meteo.com) now."), "Check Open-Meteo now.", "spokenStripsMarkdownLinkURL")
            expectEqual(AnswerText.spoken("Here:\n```swift\nlet x = 1\n```\nDone."), "Here:\nDone.", "spokenSkipsCodeFence")
            expect(!AnswerText.isMachineLine("PLAN ahead for next week"), "prosePLANNotSwallowed")
            expect(!AnswerText.isMachineLine("POINT: remember to save"), "prosePOINTNotSwallowed")

            var splitter = SentenceSplitter()
            let pieces = splitter.consume("PLAN ahead for tomorrow. It helps!\n")
            let rest = splitter.finish()
            expectEqual(pieces + (rest.map { [$0] } ?? []), ["PLAN ahead for tomorrow.", "It helps!"], "splitterKeepsProsePLAN")

            // Universal ActionIntent OS verbs
            expect(ActionIntent.looksLikeOSAction("Open Safari"), "osActionOpenApp")
            expect(ActionIntent.looksLikeOSAction("Turn down the volume"), "osActionVolume")
            expect(ActionIntent.looksLikeOSAction("Buka Spotify"), "osActionIndonesian")
            expect(ActionIntent.looksLikeOSAction("Safariを開いて"), "osActionJapanese")

            // Semantic UISnapshot lookup
            let node = UIElementNode(id: 1, role: "Button", title: "Export", frame: CGRect(x: 100, y: 200, width: 80, height: 30))
            let uiSnap = UISnapshot(appName: "CapCut", bundleID: "com.lemon.lvoverseas", windowTitle: "Edit", elements: [node])
            expectEqual(uiSnap.element(withID: 1)?.center, CGPoint(x: 140, y: 215), "uiSnapshotCenter")
            expect(uiSnap.promptSummary().contains("[1] Button \"Export\""), "uiSnapshotCompactLine")

            // Companion RPC & QR pairing payload
            let msg = CompanionRPCMessage(type: "command", payload: ["text": "What's the weather?"])
            let encoded = try JSONEncoder().encode(msg)
            let decoded = try JSONDecoder().decode(CompanionRPCMessage.self, from: encoded)
            expectEqual(decoded, msg, "companionRPCRoundTrip")

            let server = PipCompanionServer()
            let uri = try runBlocking { await server.pairingQRPayload(hostName: "MyMac") }
            expect(uri.hasPrefix("pip://pair?v=1&host=MyMac&port=47821&token="), "companionQRFormat")
        }

        // 9. Generation-Safe SystemTTSEngine Cancellation Race Test
        Harness.run("TTSGenerationRace") {
            let result: (finishedCalls: Int, stillSpeaking: Bool) = MainActor.assumeIsolated {
                let engine = SystemTTSEngine()
                var finishCount = 0
                engine.onFinished = { finishCount += 1 }
                let oldUtterance = AVSpeechUtterance(string: "old")
                let newUtterance = AVSpeechUtterance(string: "new")
                // Simulate rapid stop() followed immediately by enqueue(), then stale didCancel/didFinish from old utterance
                engine.enqueue("first", languageCode: "en")
                engine.stop()
                engine.enqueue("second", languageCode: "en")
                engine.handleDelegateEvent(utteranceID: ObjectIdentifier(oldUtterance), event: .cancelled)
                engine.handleDelegateEvent(utteranceID: ObjectIdentifier(oldUtterance), event: .finished)
                let speakingAfterStale = engine.isSpeaking
                engine.stop()
                _ = newUtterance
                return (finishCount, speakingAfterStale)
            }
            expectEqual(result.finishedCalls, 0, "staleDelegateNeverFiresOnFinished")
            expect(result.stillSpeaking, "newUtteranceRemainsActiveAfterStaleCancel")
        }

        // 10. Extended PipSettings Round-Trip
        Harness.run("ExtendedSettings") {
            let suite = "pip.upgrade.checks.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let s = PipSettings(defaults: defaults)
            expectEqual(s.panelAnchor, .topCenter, "defaultPanelAnchorTopCenter")
            expectEqual(s.executionMode, .confirmMultiStep, "defaultExecutionAsks")
            expectEqual(s.ttsProvider, .auto, "defaultTTSAuto")
            expectEqual(s.theme, .pipGold, "defaultThemePipGold")

            s.wakeWordEnabled = true
            s.panelAnchor = .bottomRight
            s.temperatureUnit = .fahrenheit
            s.ttsVoiceName = "Puck"
            let reread = PipSettings(defaults: defaults)
            expectEqual(reread.wakeWordEnabled, true, "roundTripWakeWord")
            expectEqual(reread.panelAnchor, .bottomRight, "roundTripAnchor")
            expectEqual(reread.temperatureUnit, .fahrenheit, "roundTripTempUnit")
            expectEqual(reread.ttsVoiceName, "Puck", "roundTripVoice")
        }
    }
}
