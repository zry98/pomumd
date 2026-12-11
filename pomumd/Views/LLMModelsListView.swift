import SwiftUI

/// LLM model selection view.
struct LLMModelsListView: View {
  @ObservedObject var settingsManager: SettingsManager
  @ObservedObject var llmService: LLMService
  @State private var models: [String] = []
  @State private var sortedModels: [String] = []
  @State private var downloadedModels: Set<String> = []
  @State private var downloadingModel: String?
  @State private var downloadTask: Task<Void, Never>?
  @State private var showDeleteAlert = false
  @State private var modelToDelete: String?
  @State private var customModelID = ""
  @State private var customModelError: String?

  var body: some View {
    List {
      Section("Download any Hugging Face model by ID") {
        HStack {
          TextField("e.g. mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit", text: $customModelID)
            .autocorrectionDisabled()
          Button("Download") {
            downloadCustomModel()
          }
          .disabled(customModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }

      Section("Tap a model to set it as default, swipe to download / delete") {
        ForEach(sortedModels, id: \.self) { model in
          modelRow(for: model)
        }
      }
    }
    .navigationTitle("LLM Models")
    .onAppear {
      models = llmService.getAvailableModelNames()
      updateSortedModels()
      updateDownloadedModels()
    }
    .onChange(of: models) {
      updateSortedModels()
      updateDownloadedModels()
    }
    .alert("Delete Model", isPresented: $showDeleteAlert) {
      Button("Cancel", role: .cancel) {}
      Button("Delete", role: .destructive) {
        if let model = modelToDelete {
          deleteModel(model)
        }
      }
    } message: {
      if let model = modelToDelete {
        Text("Are you sure you want to delete \(model)? This will remove all downloaded files.")
      }
    }
    .alert(
      "Cannot Download Model",
      isPresented: Binding(get: { customModelError != nil }, set: { if !$0 { customModelError = nil } })
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(customModelError ?? "")
    }
  }

  @ViewBuilder
  private func modelRow(for model: String) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 4) {
        Text(model)

        if downloadingModel == model {
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
              ProgressView(value: llmService.downloadProgress, total: 1.0)
                .frame(maxWidth: 150)
              Text("\(Int(llmService.downloadProgress * 100))%")
                .font(.caption)
                .foregroundColor(.secondary)
                .monospacedDigit()
              Button {
                cancelDownload(model)
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .foregroundColor(.red)
                  .font(.caption)
              }
              .buttonStyle(.plain)
            }
          }
        } else if downloadedModels.contains(model) {
          HStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill")
              .font(.caption)
              .foregroundColor(.green)
            Text("Downloaded")
              .font(.caption)
              .foregroundColor(.secondary)
          }
        }
      }

      Spacer()

      if settingsManager.defaultLLMModel == model {
        Image(systemName: "checkmark")
          .foregroundColor(.blue)
      }

      #if os(macOS)
        Menu {
          if downloadedModels.contains(model) {
            Button(role: .destructive) {
              modelToDelete = model
              showDeleteAlert = true
            } label: {
              Label("Delete", systemImage: "trash")
            }
          } else {
            Button {
              downloadModel(model)
            } label: {
              Label("Download", systemImage: "arrow.down.circle")
            }
          }
        } label: {
          Image(systemName: "ellipsis.circle")
            .foregroundColor(.blue)
        }
        .buttonStyle(.plain)
      #endif
    }
    .padding(.vertical, 4)
    .contentShape(Rectangle())
    .onTapGesture {
      // only allow setting as default if the model is downloaded
      guard downloadedModels.contains(model) else {
        return
      }

      if settingsManager.defaultLLMModel == model {
        settingsManager.defaultLLMModel = ""
      } else {
        settingsManager.defaultLLMModel = model
      }
    }
    #if os(iOS)
      .swipeActions(edge: .trailing, allowsFullSwipe: false) {
        if downloadedModels.contains(model) {
          Button(role: .destructive) {
            modelToDelete = model
            showDeleteAlert = true
          } label: {
            Label("Delete", systemImage: "trash")
          }
        } else {
          Button {
            downloadModel(model)
          } label: {
            Label("Download", systemImage: "arrow.down.circle")
          }
          .tint(.blue)
        }
      }
    #endif
  }

  private func updateSortedModels() {
    sortedModels = models.sorted { m1, m2 in
      return m1.localizedCaseInsensitiveCompare(m2) == .orderedAscending
    }
  }

  private func updateDownloadedModels() {
    downloadedModels = Set(models.filter { llmService.isModelDownloaded($0) })
  }

  private func downloadModel(_ modelName: String) {
    downloadingModel = modelName
    downloadTask = Task {
      do {
        _ = try await llmService.loadModel(modelName, allowDownload: true)
        await MainActor.run {
          downloadingModel = nil
          downloadTask = nil
          updateDownloadedModels()
        }
      } catch {
        await MainActor.run {
          downloadingModel = nil
          downloadTask = nil
        }
        print("Failed to download model: \(error.localizedDescription)")
      }
    }
  }

  /// Checks that the model can be run, then downloads it like a listed one.
  private func downloadCustomModel() {
    let modelName = customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
    Task {
      do {
        try await llmService.checkModelSupported(modelName)
        customModelID = ""
        if !models.contains(modelName) {
          models.append(modelName)
        }
        downloadModel(modelName)
      } catch {
        customModelError = error.localizedDescription
      }
    }
  }

  private func cancelDownload(_ modelName: String) {
    llmService.cancelDownload(modelName)

    downloadTask?.cancel()
    downloadTask = nil
    downloadingModel = nil

    // delete partially downloaded files
    Task {
      do {
        try await llmService.deleteModel(modelName)
        await MainActor.run {
          // a model that is not a preset is only listed while its folder exists
          models = llmService.getAvailableModelNames()
          updateDownloadedModels()
        }
      } catch {
        print("Failed to delete partial download: \(error.localizedDescription)")
      }
    }
  }

  private func deleteModel(_ modelName: String) {
    Task {
      do {
        // unset as default
        if settingsManager.defaultLLMModel == modelName {
          await MainActor.run {
            settingsManager.defaultLLMModel = ""
          }
        }

        try await llmService.deleteModel(modelName)
        await MainActor.run {
          // a model that is not a preset is only listed while its folder exists
          models = llmService.getAvailableModelNames()
          updateDownloadedModels()
          modelToDelete = nil
        }
      } catch {
        print("Failed to delete model: \(error.localizedDescription)")
      }
    }
  }
}
