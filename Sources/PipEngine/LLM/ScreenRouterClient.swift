import Foundation
import PipCore

public enum ScreenRouterClient {
    /// Whether `question` needs the screenshot, and how it was decided ("keyword", "model", "model-unclear",
    /// "model-failed"). Unclear or failed → true: a slower answer beats one that can't see the screen.
    public static func needsScreen(client: OllamaClient, model: String, question: String) async -> (Bool, String, Int) {
        await needsScreen(question: question, via: "model") { messages in
            var options = ChatOptions(num_predict: 3)
            options.temperature = 0
            var reply = ""
            for try await chunk in client.chat(ChatRequest(model: model, messages: messages, options: options)) {
                reply += chunk.message?.content ?? ""
            }
            return reply
        }
    }

    /// The same decision with the yes/no question sent by `ask` (Gemini while online, when the local model
    /// is unloaded). `via` names the asker in the log: "<via>", "<via>-unclear(…)" or "<via>-failed".
    /// `doRequests` (online only): a "do this on my screen" request needs the screenshot without asking.
    public static func needsScreen(question: String, via: String, doRequests: Bool = false,
                                   ask: @Sendable ([ChatMessage]) async throws -> String) async -> (Bool, String, Int) {
        let started = ContinuousClock.now
        func ms() -> Int {
            let d = ContinuousClock.now - started
            return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
        }
        if ScreenRouter.obviouslyAboutScreen(question) { return (true, "keyword", ms()) }
        if doRequests && ActionIntent.looksLikeDoRequest(question) { return (true, "do-request", ms()) }
        if !ScreenRouter.mightBeAboutScreen(question) { return (false, "no-pointing-words", ms()) }
        let reply: String
        do {
            reply = try await ask(ScreenRouter.messages(question: question))
        } catch {
            return (true, "\(via)-failed", ms())
        }
        guard let yes = ScreenRouter.parse(reply) else { return (true, "\(via)-unclear(\(reply))", ms()) }
        return (yes, via, ms())
    }
}
