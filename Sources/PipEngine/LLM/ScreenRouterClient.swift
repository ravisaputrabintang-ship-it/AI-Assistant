import Foundation
import PipCore

public enum ScreenRouterClient {
    /// Whether `question` needs the screenshot, and how it was decided ("keyword", "model", "model-unclear",
    /// "model-failed"). Unclear or failed → true: a slower answer beats one that can't see the screen.
    public static func needsScreen(client: OllamaClient, model: String, question: String) async -> (Bool, String, Int) {
        let started = ContinuousClock.now
        func ms() -> Int {
            let d = ContinuousClock.now - started
            return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
        }
        if ScreenRouter.obviouslyAboutScreen(question) { return (true, "keyword", ms()) }
        if !ScreenRouter.mightBeAboutScreen(question) { return (false, "no-pointing-words", ms()) }
        var options = ChatOptions(num_predict: 3)
        options.temperature = 0
        var reply = ""
        do {
            for try await chunk in client.chat(ChatRequest(model: model, messages: ScreenRouter.messages(question: question),
                                                           options: options)) {
                reply += chunk.message?.content ?? ""
            }
        } catch {
            return (true, "model-failed", ms())
        }
        guard let yes = ScreenRouter.parse(reply) else { return (true, "model-unclear(\(reply))", ms()) }
        return (yes, "model", ms())
    }
}
