import Combine
import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

/// On-device LLM service using mlx-swift-lm.
@MainActor
class LLMService: ObservableObject {

  // MARK: - Published Properties

  @Published var isModelLoaded: Bool = false
  @Published var currentModelName: String?
  @Published var isDownloading: Bool = false
  @Published var downloadProgress: Double = 0.0
  @Published var errorMessage: String?

  // MARK: - Private Properties

  private var modelContainer: ModelContainer?
  /// The session of the last generation, with the prompt it processed. The next request forks it, so
  /// the start of its prompt that matches (the system prompt, the tools, and the earlier messages of
  /// the conversation) is reused instead of processed again.
  private var chatSession: (container: ModelContainer, session: ChatSession)?
  private let modelCache = NSCache<NSString, ModelContainer>()
  private var cancellables = Set<AnyCancellable>()
  private var ongoingDownloads: [String: Task<ModelContainer, Error>] = [:]
  private let metricsCollector: MetricsCollector

  // MARK: - Model Management

  private func getModelConfiguration(_ modelID: String) -> ModelConfiguration? {
    LLMRegistry.shared.configuration(id: modelID)
  }

  // MARK: - Initialization

  init(metricsCollector: MetricsCollector) {
    self.metricsCollector = metricsCollector
    // set GPU memory limit to prevent out of memory issues
    Memory.cacheLimit = 20 * 1024 * 1024  // 20 MB
    modelCache.countLimit = 1  // keep max 1 model in memory
  }

  // MARK: - Public Methods

  /// Registry presets, followed by every other model in the download folder.
  func getAvailableModelNames() -> [String] {
    let presets = LLMRegistry.shared.models.map { $0.name }
    // the cache names model folders "models--<org>--<repo>"; Hugging Face repo IDs cannot contain
    // "--", so each folder name maps back to exactly one ID
    let folders =
      HubClient.appDefault.cache.flatMap {
        try? FileManager.default.contentsOfDirectory(atPath: $0.cacheDirectory.path)
      } ?? []
    let downloaded = folders
      .filter { $0.hasPrefix("models--") }
      .map { $0.dropFirst("models--".count).replacingOccurrences(of: "--", with: "/") }
      .filter { !presets.contains($0) }
      .sorted()
    return presets + downloaded
  }

  /// Checks that a model can be run before downloading it, from its `config.json` alone.
  ///
  /// Registry presets are known to work. For any other model, `config.json` is fetched without the
  /// cache, so the check does not leave a model folder behind that would count as a download.
  func checkModelSupported(_ modelName: String) async throws {
    guard !LLMRegistry.shared.models.contains(where: { $0.name == modelName }) else { return }
    guard let repo = Repo.ID(rawValue: modelName) else {
      throw LLMError.invalidInput("'\(modelName)' is not a valid Hugging Face model ID")
    }

    let configURL = try await HubClient(cache: nil).downloadContentsOfFile(
      at: "config.json",
      from: repo,
      to: FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    )
    defer { try? FileManager.default.removeItem(at: configURL) }
    let configuration = try Data(contentsOf: configURL)

    let json = (try? JSONSerialization.jsonObject(with: configuration)) as? [String: Any]
    let modelType = json?["model_type"] as? String ?? ""
    guard await LLMModelFactory.shared.typeRegistry.contains(modelType, configuration: configuration) else {
      throw LLMError.invalidInput("Model type '\(modelType)' of '\(modelName)' is not supported")
    }
  }

  func isModelDownloaded(_ modelName: String) -> Bool {
    guard let configuration = getModelConfiguration(modelName) else {
      llmLogger.debug("Cannot check download status for '\(modelName)': model not found in registry")
      return false
    }

    guard let repo = Repo.ID(rawValue: configuration.name), let cache = HubClient.appDefault.cache else {
      return false
    }
    let localPath = cache.repoDirectory(repo: repo, kind: .model)

    return FileManager.default.fileExists(atPath: localPath.path)
  }

  func deleteModel(_ modelName: String) async throws {
    guard let configuration = getModelConfiguration(modelName) else {
      llmLogger.error("Cannot delete '\(modelName)': model not found in registry")
      throw LLMError.modelNotFound(modelName)
    }

    guard let repo = Repo.ID(rawValue: configuration.name), let cache = HubClient.appDefault.cache else {
      llmLogger.error("Cannot delete '\(modelName)': invalid repository ID")
      throw LLMError.modelNotFound(modelName)
    }
    let localPath = cache.repoDirectory(repo: repo, kind: .model)

    guard FileManager.default.fileExists(atPath: localPath.path) else {
      llmLogger.notice("Model '\(modelName)' is not downloaded, nothing to delete")
      return
    }
    llmLogger.info("Deleting model: \(modelName)")

    // delete from cache
    modelCache.removeObject(forKey: modelName as NSString)

    // remove from current
    if currentModelName == modelName {
      modelContainer = nil
      chatSession = nil
      currentModelName = nil
      isModelLoaded = false
    }

    // delete files
    do {
      try FileManager.default.removeItem(at: localPath)
      llmLogger.notice("Model '\(modelName)' deleted successfully")
    } catch {
      llmLogger.error("Failed to delete model '\(modelName)': \(error.localizedDescription)")
      throw error
    }
  }

  /// Preload a model on app startup for faster first request.
  func preloadModel(_ modelName: String) async {
    guard !modelName.isEmpty else {
      llmLogger.debug("No model specified for preloading, skipping")
      return
    }

    llmLogger.info("Preloading model '\(modelName)' on startup")
    do {
      _ = try await loadModel(modelName)
      llmLogger.notice("Model '\(modelName)' preloaded successfully")
    } catch {
      llmLogger.error("Failed to preload model '\(modelName)': \(error.localizedDescription)")
    }
  }

  /// Unload the currently loaded model to free memory.
  func unloadModel() {
    guard let currentModel = currentModelName else {
      llmLogger.debug("No model currently loaded, nothing to unload")
      return
    }

    llmLogger.info("Unloading model: \(currentModel)")
    // the model cache holds the loaded model too; without this its memory is never freed
    modelCache.removeObject(forKey: currentModel as NSString)
    modelContainer = nil
    chatSession = nil
    currentModelName = nil
    isModelLoaded = false
    llmLogger.notice("Model '\(currentModel)' unloaded successfully")
  }

  func getServiceInfo() -> LLMServiceInfo {
    return LLMServiceInfo(
      status: isModelLoaded ? "ready" : "not_loaded",
      currentModel: currentModelName,
      isModelLoaded: isModelLoaded,
      availableModels: LLMRegistry.shared.models.map { $0.name }
    )
  }

  /// Whether the model is being downloaded or loaded right now.
  func isModelDownloading(_ modelName: String) -> Bool {
    ongoingDownloads[modelName] != nil
  }

  func cancelDownload(_ modelName: String) {
    llmLogger.info("Cancelling download for model: \(modelName)")

    if let task = ongoingDownloads[modelName] {
      task.cancel()
      ongoingDownloads.removeValue(forKey: modelName)
      llmLogger.notice("Download task for '\(modelName)' cancelled")
    }

    isDownloading = false
    downloadProgress = 0.0
  }

  /// Loads a model into memory.
  ///
  /// - Parameters:
  ///   - modelName: Model ID
  ///   - allowDownload: Whether to download the model files if they are not in the local cache.
  ///     When `false`, loading a model that is not downloaded throws `LLMError.modelNotDownloaded`.
  func loadModel(_ modelName: String, allowDownload: Bool = false) async throws -> ModelContainer {
    llmLogger.info("Loading model: \(modelName)")

    if let cached = modelCache.object(forKey: modelName as NSString) {
      llmLogger.info("Model '\(modelName)' found in cache, using cached version")
      self.modelContainer = cached
      self.currentModelName = modelName
      self.isModelLoaded = true
      return cached
    }

    if let ongoingTask = ongoingDownloads[modelName] {
      llmLogger.info("Model '\(modelName)' download already in progress, waiting for completion")
      do {
        let container = try await ongoingTask.value
        self.modelContainer = container
        self.currentModelName = modelName
        self.isModelLoaded = true
        return container
      } catch {
        llmLogger.error("Ongoing download for '\(modelName)' failed: \(error.localizedDescription)")
        throw error
      }
    }

    guard let configuration = getModelConfiguration(modelName) else {
      llmLogger.error("Model '\(modelName)' not found in registry")
      throw LLMError.modelNotFound(modelName)
    }
    llmLogger.info("Model configuration loaded for '\(modelName)': \(configuration.name)")

    let downloadTask = Task<ModelContainer, Error> {
      // keeps macOS from throttling the app (App Nap) while downloading or loading the model, as it
      // does when the app window is not in front
      let activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiated, reason: "Downloading or loading a model")
      defer { ProcessInfo.processInfo.endActivity(activity) }

      await MainActor.run {
        self.isDownloading = true
        self.downloadProgress = 0.0
        self.errorMessage = nil
      }

      llmLogger.info("Starting model download/load for '\(modelName)'")

      do {
        let container = try await LLMModelFactory.shared.loadContainer(
          from: HubDownloader(client: .appDefault, localFilesOnly: !allowDownload),
          using: #huggingFaceTokenizerLoader(),
          configuration: configuration,
          progress: .download { progress in
            Task { @MainActor in
              self.downloadProgress = progress.fractionCompleted
              if progress.fractionCompleted > 0 && progress.fractionCompleted < 1.0 {
                llmLogger.debug("Model '\(modelName)' download progress: \(Int(progress.fractionCompleted * 100))%")
              }
            }
          }
        )

        await MainActor.run {
          self.modelCache.setObject(container, forKey: modelName as NSString)
          self.modelContainer = container
          self.currentModelName = modelName
          self.isModelLoaded = true
          self.isDownloading = false
        }

        llmLogger.notice("Model '\(modelName)' loaded successfully and cached")

        return container
      } catch {
        var error = error
        if let hubError = error as? HubCacheError, case .cachedPathResolutionFailed = hubError {
          error = LLMError.modelNotDownloaded(modelName)
        }
        await MainActor.run {
          self.isDownloading = false
          self.errorMessage = error.localizedDescription
        }
        llmLogger.error("Failed to load model '\(modelName)': \(error.localizedDescription)")
        throw error
      }
    }

    ongoingDownloads[modelName] = downloadTask

    do {
      let container = try await downloadTask.value
      ongoingDownloads.removeValue(forKey: modelName)
      return container
    } catch {
      ongoingDownloads.removeValue(forKey: modelName)
      throw error
    }
  }

  func generateSync(
    messages: [ChatMessage],
    temperature: Float? = nil,
    maxTokens: Int? = nil,
    topP: Float? = nil,
    topK: Int? = nil,
    repetitionPenalty: Float? = nil,
    additionalContext: [String: any Sendable]? = nil,
    tools: [[String: any Sendable]]? = nil
  ) async throws -> (String, [ToolCallInfo]) {
    guard let container = modelContainer else {
      llmLogger.error("Generation failed: no model loaded")
      throw LLMError.modelNotLoaded
    }
    llmLogger.info("Starting synchronous generation with \(messages.count) messages")

    let chat = messages.map { message -> Chat.Message in
      let content = message.content ?? ""
      switch message.role {
      case "assistant":
        // keep the tool calls the model made, so the chat template shows them before their results
        let toolCalls = message.toolCalls?.map { toolCall in
          MLXLMCommon.ToolCall(
            function: MLXLMCommon.ToolCall.Function(
              name: toolCall.function.name,
              arguments: (try? JSONDecoder().decode(
                [String: MLXLMCommon.JSONValue].self, from: Data(toolCall.function.arguments.utf8))) ?? [:]
            ),
            id: toolCall.id
          )
        }
        return .assistant(content, toolCalls: toolCalls)
      case "user":
        return .user(content)
      case "system":
        return .system(content)
      case "tool":
        return .tool(content, id: message.toolCallId)
      default:
        return .user(content)
      }
    }

    let toolSpecs: [ToolSpec]? = tools
    let parameters = GenerateParameters(
      // fallbacks for requests that do not set them; sampling is only configured per request
      maxTokens: maxTokens ?? 512,
      temperature: temperature ?? 0.7,
      topP: topP ?? 1.0,
      topK: topK ?? 0,  // 0 disables top-k sampling
      repetitionPenalty: repetitionPenalty
    )

    llmLogger.debug(
      "Generation parameters - temp: \(parameters.temperature), maxTokens: \(parameters.maxTokens ?? -1), topP: \(parameters.topP), topK: \(parameters.topK)"
    )
    if let context = additionalContext, !context.isEmpty {
      llmLogger.debug("Additional context: \(context)")
    }

    do {
      let startTime = Date()
      var firstTokenTime: Date?

      // the conversation before the last message is the history; the session keeps the part of the
      // previous session's cache that the prompt starts with, and processes the rest
      let baseSession =
        chatSession.flatMap { $0.container === container ? $0.session : nil } ?? ChatSession(container)
      let session = await baseSession.fork(history: Array(chat.dropLast()))
      session.generateParameters = parameters
      session.tools = toolSpecs
      session.additionalContext = additionalContext
      let stream = session.streamDetails(to: Array(chat.suffix(1)))

      var response = ""
      var toolCalls: [ToolCallInfo] = []
      var completionInfo: GenerateCompletionInfo?
      for try await generation in stream {
        switch generation {
        case .chunk(let chunk):
          if firstTokenTime == nil {
            firstTokenTime = Date()
            let ttft = firstTokenTime!.timeIntervalSince(startTime)
            metricsCollector.recordLLMTimeToFirstToken(duration: ttft)
            llmLogger.debug("Time to first token: \(String(format: "%.3f", ttft))s")
          }
          llmLogger.info("chunk: \(chunk)")
          response += chunk
        case .toolCall(let tc):
          llmLogger.info("toolCall: \(tc)")
          let info = self.convertToolCall(tc)
          toolCalls.append(info)
        case .reasoning(let reasoning):
          llmLogger.debug("reasoning: \(reasoning)")
        case .rejectedToolCall(let rejected):
          llmLogger.notice("rejectedToolCall: \(String(describing: rejected))")
        case .info(let info):
          completionInfo = info
        case .steering:
          break
        }
      }

      chatSession = (container, session)

      let duration = Date().timeIntervalSince(startTime)
      // token counts and timings as measured by mlx-swift-lm
      let promptTokens = completionInfo?.promptTokenCount ?? 0
      let promptTime = completionInfo?.promptTime ?? 0
      let promptTokensPerSecond = promptTime > 0 ? Double(promptTokens) / promptTime : 0
      let generatedTokens = completionInfo?.generationTokenCount ?? 0
      let generateTime = completionInfo?.generateTime ?? 0
      let tokensPerSecond = generateTime > 0 ? Double(generatedTokens) / generateTime : 0
      func format(_ value: Double) -> String { String(format: "%.2f", value) }

      metricsCollector.recordLLMTokensPerSecond(tokensPerSecond)
      if !toolCalls.isEmpty {
        metricsCollector.recordLLMToolCalls(toolCalls.count)
      }

      llmLogger.info("Generation completed successfully")
      llmLogger.info(
        "Statistics: duration=\(format(duration))s, "
          + "prompt=\(promptTokens) tokens in \(format(promptTime))s (\(format(promptTokensPerSecond)) tokens/sec), "
          + "generated=\(generatedTokens) tokens in \(format(generateTime))s (\(format(tokensPerSecond)) tokens/sec), "
          + "stop=\(completionInfo.map { String(describing: $0.stopReason) } ?? "unknown"), response_length=\(response.count) chars"
      )
      if !toolCalls.isEmpty {
        llmLogger.info("Tool calls generated: \(toolCalls.count)")
      }
      llmLogger.debug("Generated response: \(response)")
      return (response, toolCalls)
    } catch {
      llmLogger.error("Generation failed: \(error.localizedDescription)")
      throw error
    }
  }

  // MARK: - Tool Call Helpers

  private func convertToolCall(_ tc: MLXLMCommon.ToolCall) -> ToolCallInfo {
    let argsDict = tc.function.arguments.mapValues { $0.anyValue }
    let argsString: String
    if let data = try? JSONSerialization.data(withJSONObject: argsDict, options: [.sortedKeys]),
      let str = String(data: data, encoding: .utf8)
    {
      argsString = str
    } else {
      argsString = "{}"
    }

    return ToolCallInfo(
      id: "call_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))",
      type: "function",
      function: ToolCallInfo.FunctionInfo(
        name: tc.function.name,
        arguments: argsString
      )
    )
  }
}

// MARK: - Error Types

enum LLMError: LocalizedError {
  case modelNotFound(String)
  case modelNotDownloaded(String)
  case modelNotLoaded
  case generationFailed(String)
  case invalidInput(String)

  var errorDescription: String? {
    switch self {
    case .modelNotFound(let name):
      return "Model not found: \(name)"
    case .modelNotDownloaded(let name):
      return "Model not downloaded: \(name)"
    case .modelNotLoaded:
      return "No model is currently loaded"
    case .generationFailed(let reason):
      return "Generation failed: \(reason)"
    case .invalidInput(let reason):
      return "Invalid input: \(reason)"
    }
  }
}

// MARK: - Downloader

/// Downloads models from the Hugging Face Hub, or only resolves them from the local cache.
///
/// The HubClient adapter from mlx-swift-lm's "Implementing Protocols" guide, plus `localFilesOnly`,
/// which the `#hubDownloader` macro does not expose. With `localFilesOnly`, a model that is not in
/// the cache throws `HubCacheError.cachedPathResolutionFailed` instead of being downloaded.
struct HubDownloader: MLXLMCommon.Downloader {
  let client: HubClient
  let localFilesOnly: Bool

  func download(
    id: String,
    revision: String?,
    matching patterns: [String],
    useLatest: Bool,
    progressHandler: @Sendable @escaping (Progress) -> Void
  ) async throws -> URL {
    guard let repoID = Repo.ID(rawValue: id) else {
      throw HuggingFaceDownloaderError.invalidRepositoryID(id)
    }
    return try await client.downloadSnapshot(
      of: repoID,
      revision: revision ?? "main",
      matching: patterns,
      localFilesOnly: localFilesOnly,
      progressHandler: { @MainActor progress in
        progressHandler(progress)
      }
    )
  }
}

// MARK: - Extensions

/// Extension providing the HubClient instance used for downloading model files.
extension HubClient {
  /// HubClient instance configured to download models to the user's Downloads directory (macOS)
  /// or the Caches directory (iOS), under a 'huggingface' subdirectory.
  #if os(macOS)
    static let appDefault = HubClient(
      cache: HubCache(cacheDirectory: URL.downloadsDirectory.appending(path: "huggingface"))
    )
  #else
    static let appDefault = HubClient(
      cache: HubCache(cacheDirectory: URL.cachesDirectory.appending(path: "huggingface"))
    )
  #endif
}
