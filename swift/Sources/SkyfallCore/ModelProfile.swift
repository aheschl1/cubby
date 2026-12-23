import Foundation

// ---------------------------------------------------------------------------
// Model profiles and the backend factory
//
// What differs between model families lives in a `ModelProfile`: how a pick is
// asked for, how a point is asked for and written, and how sure a pick has to
// be. How a model is reached (in-process, a local server) is a `ModelBackend`.
// ---------------------------------------------------------------------------

public struct ModelProfile: Sendable {
    /// Which coordinate a grounding reply writes first.
    public enum CoordinateOrder: Sendable, Equatable { case yThenX, xThenY }

    public var name: String
    public var coordinateOrder: CoordinateOrder
    /// The user turn of an element pick.
    public var pickTurn: @Sendable (_ task: String) -> String
    /// The question that grounds a target in a screenshot.
    public var pointPrompt: @Sendable (_ target: String) -> String
    /// Score the routes by letter from the start, not by word.
    public var routesUseLetters: Bool
    /// No pick below this is acted on, whatever a caller's own threshold.
    public var minimumConfidence: Double
    /// The live loop asks for every pick a second time, on shuffled elements,
    /// and takes it only when both agree.
    public var checksPicksTwice: Bool
    /// Its template knows no "off" for thinking: the server ends its thoughts
    /// at once instead, and a pick is an answer already begun.
    public var beginsAnswers = false

    /// The fine-tuned Gemma this app ships with. Its prompts are the ones it
    /// was trained on: `ModelProfileTests` pins them byte for byte.
    public static let gemma = ModelProfile(
        name: "gemma", coordinateOrder: .yThenX,
        pickTurn: { $0 }, pointPrompt: { "Point to the \($0)." },
        routesUseLetters: false, minimumConfidence: 0, checksPicksTwice: false
    )

    /// Stock Qwen, not tuned for Skyfall. Asked with the bare task it often
    /// names the right element in words, which leaves no probability on the
    /// ids, so its turn repeats the reply format. It writes x first.
    public static let qwen = ModelProfile(
        name: "qwen", coordinateOrder: .xThenY,
        pickTurn: {
            "Task: \($0)\n\nWhich element id? Reply with one letter from the list, or none. No other text."
        },
        pointPrompt: {
            "Point to the center of the \($0). Reply with only JSON in the form {\"point_2d\": [x, y]}, where x and y are single integers from 0 to 1000. If it is not visible in the image, reply {\"point_2d\": [-1, -1]}."
        },
        routesUseLetters: true, minimumConfidence: 0.9, checksPicksTwice: true
    )

    /// Stock Muse Glimmer, asked in the same words as Qwen.
    public static let muse: ModelProfile = {
        var profile = qwen
        profile.name = "muse"
        profile.beginsAnswers = true
        // Right as often as Qwen on labelled picks, and less sure of itself:
        // at 0.7 none of 72 was wrong, and at 0.9 it would act on 3.
        profile.minimumConfidence = 0.7
        return profile
    }()

    /// The profile whose name is part of `text`, such as a model id.
    public static func named(in text: String) -> ModelProfile? {
        [gemma, qwen, muse].first { text.lowercased().contains($0.name) }
    }
}

/// How a model is reached.
public enum ModelBackend: Sendable {
    /// LiteRT-LM in this process. `litertLib`/`dispatchDir` override the dylib
    /// and dispatch library locations.
    case litert(model: URL, litertLib: URL?, dispatchDir: URL?)
    /// An OpenAI-compatible server on this machine, such as llama-server.
    case openAI(endpoint: String, profile: ModelProfile?, apiKey: String?)

    /// The backend the environment asks for; nil when it asks for none.
    /// `SKYFALL_MODEL_ENDPOINT` is the base URL (`http://127.0.0.1:8080/v1`),
    /// `SKYFALL_MODEL_PROFILE` overrides the profile read from the model's
    /// name, `SKYFALL_MODEL_API_KEY` is sent as a bearer token.
    public static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ModelBackend? {
        guard let endpoint = environment["SKYFALL_MODEL_ENDPOINT"], !endpoint.isEmpty else { return nil }
        var profile: ModelProfile?
        if let name = environment["SKYFALL_MODEL_PROFILE"], !name.isEmpty {
            profile = ModelProfile.named(in: name)
            if profile == nil { throw SkyfallError("unknown SKYFALL_MODEL_PROFILE \(name); use qwen, muse or gemma") }
        }
        return .openAI(endpoint: endpoint, profile: profile, apiKey: environment["SKYFALL_MODEL_API_KEY"])
    }

    public func makeModel() throws -> any Model {
        switch self {
        case .litert(let model, let litertLib, let dispatchDir):
            return try FfiModel(model: model, libOverride: litertLib, dispatchOverride: dispatchDir)
        case .openAI(let endpoint, let profile, let apiKey):
            return try OpenAIModel(endpoint: endpoint, profile: profile, apiKey: apiKey)
        }
    }
}
