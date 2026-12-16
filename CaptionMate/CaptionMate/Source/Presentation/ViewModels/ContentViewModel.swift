//
//  Copyright 2025 Harrison Cho
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//       http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

//
//  ContentViewModel.swift
//  CaptionMate
//
//  Created by 조형구 on 3/3/25.
//

import AppKit
import AVFoundation
import CaptionMateKit
import Combine
import CoreML
import SpeakerKit
import SwiftUI
import WhisperKit

// MARK: - ContentViewModel

struct AppLanguageOption: Identifiable, Equatable, Sendable {
    let code: String
    let displayName: String

    var id: String { code }
}

private enum StorageCleanupPolicy {
    static let staleTemporaryAudioAge: TimeInterval = 60 * 60 * 24
    static let appScopedCoreMLCacheSubpaths = [
        "com.apple.e5rt.e5bundlecache",
        "com.apple.CoreML",
        "CoreML",
    ]
}

enum AppLanguageResolver {
    static let fallbackLanguageCode = "en-US"
    static let appLanguageDefaultsKey = "appLanguage"
    static let legacyAppleLanguagesDefaultsKey = "AppleLanguages"

    private static let legacyLanguageAliases = [
        "en": fallbackLanguageCode,
        "pt": "pt-BR",
        "zh": "zh-Hans",
    ]

    static func preferredAppLanguage(
        from preferredLanguages: [String],
        supportedLanguages: [AppLanguageOption]
    ) -> String {
        guard let primaryLanguage = preferredLanguages.first else {
            return fallbackLanguageCode
        }

        return normalizedSupportedLanguage(
            primaryLanguage,
            supportedLanguages: supportedLanguages
        ) ?? fallbackLanguageCode
    }

    static func normalizedSupportedLanguage(
        _ language: String,
        supportedLanguages: [AppLanguageOption]
    ) -> String? {
        let normalizedPrimaryLanguage = normalizeLanguageCode(language)
        let primaryBaseLanguage = normalizedPrimaryLanguage.split(separator: "-").first.map(String.init)
        let supportedCodesByNormalizedCode = Dictionary(
            supportedLanguages.map { (normalizeLanguageCode($0.code), $0.code) },
            uniquingKeysWith: { first, _ in first }
        )

        for supportedLanguage in supportedLanguages {
            let normalizedSupportedLanguage = normalizeLanguageCode(supportedLanguage.code)
            if normalizedPrimaryLanguage == normalizedSupportedLanguage ||
                normalizedPrimaryLanguage.hasPrefix("\(normalizedSupportedLanguage)-") {
                return supportedLanguage.code
            }

            if let primaryBaseLanguage,
               normalizedSupportedLanguage == primaryBaseLanguage {
                return supportedLanguage.code
            }
        }

        if let aliasedLanguage = legacyLanguageAliases[normalizedPrimaryLanguage],
           supportedCodesByNormalizedCode[normalizeLanguageCode(aliasedLanguage)] != nil {
            return aliasedLanguage
        }

        if let primaryBaseLanguage,
           let aliasedLanguage = legacyLanguageAliases[primaryBaseLanguage],
           supportedCodesByNormalizedCode[normalizeLanguageCode(aliasedLanguage)] != nil {
            return aliasedLanguage
        }

        return nil
    }

    private static func normalizeLanguageCode(_ code: String) -> String {
        code.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    static func clearLegacyAppleLanguagesOverride(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: legacyAppleLanguagesDefaultsKey) != nil else {
            return
        }

        defaults.removeObject(forKey: legacyAppleLanguagesDefaultsKey)
        defaults.synchronize()
    }
}

@MainActor
class ContentViewModel: ObservableObject {
    // The manual count picker is limited to eight; automatic detection can find more.
    private static let supportedSpeakerIDRange = 0 ..< 256

    @Published private var isLoadingModel = false
    @Published private var isReleasingModel = false
    private var activeTranscribeTaskID: UUID?
    private var transcribeTask: Task<Void, Never>?
    private var activeSpeakerDiarizationTaskID: UUID?
    private var activeSpeakerDiarizationModelTaskID: UUID?
    private var speakerDiarizationModelTask: Task<Void, Never>?
    private var speakerDiarizationTask: Task<Void, Never>?
    private var previousSpeakerDiarizationStatus: SpeakerDiarizationState?
    private var activeModelLoadTaskID: UUID?
    private var modelLoadTask: Task<Void, Never>?
    private var modelCatalogTask: Task<Void, Never>?
    private var remoteModelSizeTask: Task<Void, Never>?
    private var languageChangeNotificationTask: Task<Void, Never>?
    private var waveformProcessingTask: Task<Void, Never>?
    private var waveformProcessingTaskID: UUID?
    private var normalizationTask: Task<Void, Never>?
    private var normalizationTaskID: UUID?
    private var speakerDiarizationDownloadProgress: Progress?
    private var speakerModelIntegrityFailure: SpeakerDiarizationModelFailure?
    private var modelDownloadTasks: [String: Task<Void, Never>] = [:]
    private var modelDownloadOperationIDs: [String: UUID] = [:]
    private var modelDownloadCancellationErrors: [String: String] = [:]
    private var modelDownloadProgressObjects: [String: Progress] = [:]
    private var modelDownloadLastProgressCallbackTime: [String: Date] = [:]
    private var modelDownloadLastProgressUIUpdateTime: [String: Date] = [:]
    private var pendingModelLoadAfterDownload: String?
    private var pendingModelLoadIsRepair = false
    private var activeSourceAudioAccess: MediaImportService.Source?
    private var projectMovieTask: Task<Void, Never>?
    private var pendingDrop: (urls: [URL?], loads: [Progress], remaining: Int)?
    private var activeAudioImportID: UUID?
    private var audioImportSnapshot: ProjectSnapshot?
    private var audioImportTask: Task<PreparedAudioImport, Error>?
    private let projectStore: CaptionMateProjectStore
    private let speakerModelRootURL: URL?
    typealias SpeakerAnalyzer = @Sendable (
        [Float], Int?, (@Sendable (Progress) -> Void)?
    ) async throws -> [SpeakerTimelineSegment]
    typealias AudioImportPreparer = @Sendable (URL, Bool) async throws -> PreparedAudioImport
    private let speakerAnalyzer: SpeakerAnalyzer?
    private let audioImportPreparer: AudioImportPreparer
    private var lastSavedProjectSnapshot: ProjectSnapshot?
    private var isConfirmingUnsavedChanges = false
    private var isResettingProject = false
    @Published private(set) var projectRecovery: ProjectDraftRecovery?
    weak var subtitleUndoManager: UndoManager?
    private var playbackSegmentEnd: TimeInterval?
    @Published private(set) var repeatingSegment: Range<TimeInterval>?
    private var speakerReanalysisBackup: (before: SubtitleEditSnapshot, after: SubtitleEditSnapshot)?

    var localProjectStorageURL: URL { projectStore.rootURL }

    func revealLocalProjectStorage() {
        do {
            try FileManager.default.createDirectory(at: projectStore.rootURL, withIntermediateDirectories: true)
            guard NSWorkspace.shared.open(projectStore.rootURL) else {
                throw CocoaError(.fileReadUnknown)
            }
        } catch {
            showUserMessage(.warning, title: "Could Not Open Project Folder", detail: error.localizedDescription)
        }
    }

    private struct ProjectSnapshot: Equatable {
        let sidecar: CaptionMateSidecar
        let sourceAudioPath: String?
        let sourceAudioBookmarkData: Data?
    }

#if DEBUG
    var activeModelDownloadTaskCountForTesting: Int {
        modelDownloadTasks.count
    }

    var activeModelDownloadProgressObjectCountForTesting: Int {
        modelDownloadProgressObjects.count
    }

    var activeModelDownloadProgressCallbackCountForTesting: Int {
        modelDownloadLastProgressCallbackTime.count
    }

    var hasActiveModelLoadTaskForTesting: Bool {
        modelLoadTask != nil
    }

    var hasActiveAudioProcessingTaskForTesting: Bool {
        waveformProcessingTask != nil || normalizationTask != nil
    }

    var projectMovieTaskForTesting: Task<Void, Never>? { projectMovieTask }

    func waitForProjectAudioForTesting() async {
        await projectMovieTask?.value
        await waveformProcessingTask?.value
    }

    func setModelLoadTaskForTesting(_ task: Task<Void, Never>) {
        modelLoadTask = task
    }

    @discardableResult
    func setSpeakerDiarizationModelTaskForTesting(_ task: Task<Void, Never>) -> UUID {
        speakerDiarizationModelTask = task
        let operationID = UUID()
        activeSpeakerDiarizationModelTaskID = operationID
        return operationID
    }

    func installSpeakerModelForTesting(
        from stagedRoot: URL,
        to destinationRoot: URL,
        operationID: UUID,
        checksums: [String: String]
    ) throws {
        try commitSpeakerDiarizationModelDownload(
            stagedRootURL: stagedRoot,
            destinationRootURL: destinationRoot,
            operationID: operationID,
            expectedFileSHA256: checksums
        )
    }

    func ownsSpeakerModelDownloadForTesting(operationID: UUID) -> Bool {
        activeSpeakerDiarizationModelTaskID == operationID && speakerDiarizationModelTask != nil
    }

    func finishSpeakerModelDownloadForTesting(operationID: UUID, errorMessage: String?) {
        finishSpeakerDiarizationModelDownload(
            operationID: operationID,
            didInstallModel: false,
            errorMessage: errorMessage,
            showSuccessMessage: false
        )
    }

    func beginModelLoadOperationForTesting() -> UUID {
        let operationID = UUID()
        activeModelLoadTaskID = operationID
        return operationID
    }

    func publishModelLoadCompletionForTesting(model: String, operationID: UUID) {
        publishModelLoadCompletion(
            model: model,
            modelState: .loaded,
            operationID: operationID
        )
    }

    var pendingModelRepairForTesting: String? {
        pendingModelLoadIsRepair ? pendingModelLoadAfterDownload : nil
    }

    func simulateWhisperPrewarmFailureForTesting(model: String, taskID: UUID) async {
        await handleWhisperPrewarmFailure(
            model: model,
            error: NSError(
                domain: "ContentViewModelTests.WhisperPrewarm",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Simulated prewarm runtime failure"]
            ),
            redownload: false,
            taskID: taskID,
            failedKit: nil
        )
    }

    func setModelDownloadRuntimeForTesting(
        model: String,
        task: Task<Void, Never>? = nil,
        progress: Progress? = nil,
        lastProgressCallbackTime: Date? = nil
    ) {
        modelDownloadTasks[model] = task
        modelDownloadOperationIDs[model] = task == nil ? nil : UUID()
        modelDownloadProgressObjects[model] = progress
        modelDownloadLastProgressCallbackTime[model] = lastProgressCallbackTime
        modelDownloadLastProgressUIUpdateTime[model] = lastProgressCallbackTime
    }

    func modelDownloadOperationIDForTesting(model: String) -> UUID? {
        modelDownloadOperationIDs[model]
    }

    func canCommitModelDownloadForTesting(model: String, operationID: UUID) -> Bool {
        canCommitModelDownload(model, operationID: operationID)
    }

    func setAudioProcessingTasksForTesting(
        waveformTask: Task<Void, Never>? = nil,
        normalizationTask: Task<Void, Never>? = nil
    ) {
        self.waveformProcessingTask = waveformTask
        waveformProcessingTaskID = waveformTask == nil ? nil : UUID()
        self.normalizationTask = normalizationTask
        normalizationTaskID = normalizationTask == nil ? nil : UUID()
    }

    var transcriptionTaskForTesting: Task<Void, Never>? { transcribeTask }

    func setTranscriptionTaskForTesting(_ task: Task<Void, Never>) {
        cancelActiveTranscriptionTask()
        transcribeTask = task
        activeTranscribeTaskID = UUID()
    }

    func decodingCallbackForTesting() -> TranscriptionCallback {
        makeDecodingCallback()
    }
#endif

    // MARK: - Published Properties

    @Published var whisperKit: WhisperKit?
    private var nanoEngine: NanoEngine?
    var isNanoLoaded: Bool { nanoEngine != nil }
    @Published private(set) var transcriptionProgress: Progress?

    // 현재 실제로 로드된 모델 추적
    @Published var currentLoadedModel: String = ""

    // Model 및 전사 관련 상태
    @Published var transcriptionState = TranscriptionState() {
        didSet { scheduleProjectRecovery() }
    }
    let modelManagementState = ModelManagementState()
    @Published var audioState = AudioState() {
        didSet {
            if audioState.isTranscribing != oldValue.isTranscribing ||
                audioState.audioFileName != oldValue.audioFileName ||
                audioState.sourceAudioURL != oldValue.sourceAudioURL ||
                audioState.sourceAudioBookmarkData != oldValue.sourceAudioBookmarkData {
                scheduleProjectRecovery()
            }
        }
    }
    @Published var uiState = UIState()
    @Published var projectLibraryState = ProjectLibraryState()

    /// 전사 결과
    @Published var transcriptionResult: TranscriptionResult?

    /// Export 진행 여부
    @Published var isExporting: Bool = false
    @Published private(set) var exportPreview: SubtitleExportPlan?
    @Published private var exportDraft: SubtitleExportOptions?
    @Published var batchQueue: [BatchImportItem] = []
    @Published var currentBatchIndex: Int?
    @Published private(set) var batchProgress: BatchTranscriptionProgress?
    @Published private var batchTask: Task<Void, Never>?

    @Published var audioPlayer: AVAudioPlayer?
    @Published var normalizedVolumeFactor: Float = 1.0

    let audioPlaybackState = AudioPlaybackState()

    let playbackRates: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    @Published var currentPlaybackRateIndex: Int = 3

    @AppStorage("audioVolume") var audioVolume: Double = 1.0
    @AppStorage("stagingVolume") var stagingVolume: Double = 1.0
    @AppStorage("isMuted") var isMuted: Bool = false

    // Combine 관련
    private var playbackTimerCancellable: AnyCancellable?
    private var lastDecoderPreviewUpdate: Date = .distantPast

    // MARK: - AppStorage (사용자 설정, UserDefaults 기반)

    let recommendedModel = WhisperKit.recommendedModels().default
    @AppStorage("selectedModel") var selectedModel: String = WhisperKit.recommendedModels().default
    var supportsTranslation: Bool {
        whisperKit?.modelVariant.isMultilingual == true &&
            ModelCatalogService.supportsTranslation(currentLoadedModel)
    }
    @AppStorage("selectedTask") var selectedTask: String = "transcribe"
    @AppStorage("selectedLanguage") var selectedLanguage: String = "english"
    @AppStorage("repoName") var repoName: String = "argmaxinc/whisperkit-coreml"

    @AppStorage("enableTimestamps") var enableTimestamps: Bool = true
    @AppStorage("enablePromptPrefill") var enablePromptPrefill: Bool =
        true
    @AppStorage("enableSpecialCharacters") var enableSpecialCharacters: Bool =
        false
    // Word-level export is a presentation choice, not a request to run extra inference next time.
    @AppStorage("collectWordTimings") var collectWordTimings: Bool = false
    var needsWordAlignment: Bool { collectWordTimings || enableSpeakerDiarization }
    @AppStorage("enableWordTimestamp") var enableWordTimestamp: Bool = false {
        willSet { if newValue != enableWordTimestamp { objectWillChange.send() } }
    }
    @AppStorage("enableSpeakerDiarization") var enableSpeakerDiarization: Bool = false
    // A headcount belongs to a recording. Opening a project restores its own override.
    @Published var speakerDiarizationSpeakerCount = 0 {
        didSet { if oldValue != speakerDiarizationSpeakerCount { scheduleProjectRecovery() } }
    }
    @AppStorage("temperatureStart") var temperatureStart: Double = 0.0
    @AppStorage("fallbackCount") var fallbackCount: Double = 5.0
    @AppStorage("sampleLength") var sampleLength: Int = 224
    @AppStorage("concurrentWorkerCount") var concurrentWorkerCount: Double = ContentViewModel.recommendedWorkers
    @AppStorage("chunkingStrategy") var chunkingStrategy: ChunkingStrategy =
        .vad

    // UI 전용 설정 - 전사 로직에 적용되지 않음
    @AppStorage("enableDecoderPreview") var enableDecoderPreview: Bool = true

    // Export 전용 설정
    // The save panel commits changes to these defaults only after the writer succeeds.
    @AppStorage("selectedExportFileType") var selectedExportFileType: SubtitleFileType = .srt {
        willSet { if newValue != selectedExportFileType { objectWillChange.send() } }
    }
    @AppStorage("frameRate") var frameRate: Double = 30.0 {
        willSet { if newValue != frameRate { objectWillChange.send() } }
        didSet { if oldValue != frameRate { scheduleProjectRecovery() } }
    }
    @AppStorage("includeSpeakerLabelsInExport") var includeSpeakerLabelsInExport: Bool = true {
        willSet { if newValue != includeSpeakerLabelsInExport { objectWillChange.send() } }
        didSet { if oldValue != includeSpeakerLabelsInExport { scheduleProjectRecovery() } }
    }
    @AppStorage("selectedExportPreset") private var selectedExportPresetRaw = SubtitleExportPreset.general.rawValue {
        willSet { if newValue != selectedExportPresetRaw { objectWillChange.send() } }
        didSet { if oldValue != selectedExportPresetRaw { scheduleProjectRecovery() } }
    }
    @AppStorage("revealExportInFinder") var revealExportInFinder = false {
        willSet { if newValue != revealExportInFinder { objectWillChange.send() } }
    }
    @AppStorage("speakerDiarizationModelManifestVersion")
    private var speakerDiarizationModelManifestVersion: Int = 0

    // 기타 설정
    @AppStorage("encoderComputeUnits") var encoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine
    @AppStorage("decoderComputeUnits") var decoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine
    @AppStorage("isAutoLanguageEnable") var isAutoLanguageEnable: Bool = true
    @Published var appLanguage: String = AppLanguageResolver.fallbackLanguageCode {
        didSet {
            guard oldValue != appLanguage else { return }
            UserDefaults.standard.set(appLanguage, forKey: AppLanguageResolver.appLanguageDefaultsKey)
        }
    }
    @AppStorage("appTheme") private var appThemeRaw: String = AppTheme.auto.rawValue

    /// 현재 선택된 테마
    var appTheme: AppTheme {
        get { AppTheme(rawValue: appThemeRaw) ?? .auto }
        set { appThemeRaw = newValue.rawValue }
    }

    var selectedExportPreset: SubtitleExportPreset {
        get { SubtitleExportPreset(rawValue: selectedExportPresetRaw) ?? .general }
        set { selectedExportPresetRaw = newValue.rawValue }
    }

    var isTranscriptionBusy: Bool { transcribeTask != nil }
    var isSpeakerDiarizationBusy: Bool { speakerDiarizationTask != nil }
    var isBatchTranscribing: Bool { batchTask != nil }
    var canChangeModel: Bool {
        !isBatchTranscribing && !audioState.isTranscribing && !isTranscriptionBusy && !isSpeakerDiarizationBusy &&
            !isLoadingModel && !isReleasingModel && modelLoadTask == nil
    }
    var canPlayImportedAudio: Bool {
        !audioState.isTranscribing && audioState.importedAudioURL != nil
    }

    var batchProgressText: String {
        guard let currentBatchIndex,
              batchQueue.indices.contains(currentBatchIndex) else {
            return "\(batchQueue.count) files"
        }
        return "\(currentBatchIndex + 1) of \(batchQueue.count)"
    }

    var hasUnsavedProjectChanges: Bool {
        guard canSaveCurrentProject else { return false }
        guard let saved = lastSavedProjectSnapshot else { return true }
        // Stop at the first edit without building a recovery document on each keystroke.
        let sidecar = saved.sidecar
        let cues = transcriptionState.confirmedSegments
        let assignments = transcriptionState.speakerAssignments
        guard cues.count == sidecar.segments.count,
              transcriptionState.speakerNames.count == sidecar.speakerNames.count,
              sidecar.version == CaptionMateSidecar.currentVersion,
              sidecar.audioFileName == projectMediaName,
              sidecar.language == (transcriptionResult?.language ?? selectedLanguage),
              sidecar.exportSettings == .init(
                  selectedExportPreset: selectedExportPreset.rawValue, frameRate: frameRate,
                  includeSpeakerLabelsInExport: includeSpeakerLabelsInExport,
                  speakerDiarizationSpeakerCount: speakerDiarizationSpeakerCount
              ),
              saved.sourceAudioPath == (audioState.sourceAudioURL ?? audioState.importedAudioURL)?.path,
              saved.sourceAudioBookmarkData == audioState.sourceAudioBookmarkData else { return true }
        for (id, name) in transcriptionState.speakerNames where sidecar.speakerNames[String(id)] != name {
            return true
        }
        for index in cues.indices {
            if sidecar.segments[index] != .init(cues[index], at: index, assignments: assignments) { return true }
        }
        return sidecar.speakerAnalysis != transcriptionState.speakerAnalysis
    }

    var canSaveCurrentProject: Bool {
        !audioState.isTranscribing &&
            (projectLibraryState.hasActiveProject || transcriptionResult != nil ||
                !transcriptionState.confirmedSegments.isEmpty)
    }

    enum UnsavedProjectDecision {
        case save, discard, cancel
    }

    func resolveUnsavedProjectChanges(_ decision: UnsavedProjectDecision) -> Bool {
        switch decision {
        case .save: return saveCurrentProject() != nil
        case .discard: return projectRecovery?.clearCurrentDraft() ?? true
        case .cancel: return false
        }
    }

    func confirmDiscardingUnsavedChanges() -> Bool {
        guard !isConfirmingUnsavedChanges else { return false }
        guard hasUnsavedProjectChanges else { return true }
        isConfirmingUnsavedChanges = true
        defer { isConfirmingUnsavedChanges = false }
        let language = appLanguage == "en-US" ? "en" : appLanguage
        let bundle = Bundle.main.path(forResource: language, ofType: "lproj")
            .flatMap(Bundle.init(path:)) ?? .main
        func text(_ key: String) -> String {
            bundle.localizedString(forKey: key, value: key, table: "Localizable")
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text("Save Changes?")
        alert.informativeText = text("Save your transcript before continuing.")
        alert.addButton(withTitle: text("Save Project"))
        alert.addButton(withTitle: text("Discard Changes"))
        alert.addButton(withTitle: text("Cancel")).keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return resolveUnsavedProjectChanges(.save)
        case .alertSecondButtonReturn: return resolveUnsavedProjectChanges(.discard)
        default: return resolveUnsavedProjectChanges(.cancel)
        }
    }

    var supportedAppLanguages: [AppLanguageOption] {
        Self.supportedAppLanguages
    }

    /// Model-dependent speaker analysis is available only after the local model passes validation.
    var isSpeakerDiarizationAvailable: Bool {
        modelManagementState.isSpeakerDiarizationModelReady
    }

    var canChangeSpeakerDiarization: Bool {
        enableSpeakerDiarization || isSpeakerDiarizationAvailable
    }

    // MARK: - Initialization

    private static let supportedAppLanguages: [AppLanguageOption] = [
        .init(code: "en-US", displayName: "English (US)"),
        .init(code: "en-GB", displayName: "English (UK)"),
        .init(code: "ko", displayName: "한국어"),
        .init(code: "ja", displayName: "日本語"),
        .init(code: "es", displayName: "Español"),
        .init(code: "de", displayName: "Deutsch"),
        .init(code: "fr", displayName: "Français"),
        .init(code: "pt-BR", displayName: "Português (Brasil)"),
        .init(code: "hi", displayName: "हिन्दी"),
        .init(code: "ar", displayName: "العربية"),
        .init(code: "zh-Hans", displayName: "简体中文"),
    ]

    private static let transcriptionLanguageCodes: [String: String] = [
        "afrikaans": "af",
        "arabic": "ar",
        "basque": "eu",
        "bengali": "bn",
        "cantonese": "yue",
        "catalan": "ca",
        "chinese": "zh",
        "czech": "cs",
        "danish": "da",
        "dutch": "nl",
        "english": "en",
        "finnish": "fi",
        "french": "fr",
        "galician": "gl",
        "german": "de",
        "greek": "el",
        "gujarati": "gu",
        "hebrew": "he",
        "hindi": "hi",
        "hungarian": "hu",
        "indonesian": "id",
        "italian": "it",
        "japanese": "ja",
        "kannada": "kn",
        "korean": "ko",
        "malay": "ms",
        "marathi": "mr",
        "norwegian": "no",
        "polish": "pl",
        "portuguese": "pt",
        "punjabi": "pa",
        "romanian": "ro",
        "russian": "ru",
        "spanish": "es",
        "swedish": "sv",
        "tamil": "ta",
        "telugu": "te",
        "thai": "th",
        "turkish": "tr",
        "ukrainian": "uk",
        "urdu": "ur",
        "vietnamese": "vi",
    ]

#if DEBUG
    private enum UITestArgument {
        static let resetDefaults = "-CaptionMateUITestResetDefaults"
        static let speakerFixture = "-CaptionMateUITestSpeakerFixture"
        static let modelReadinessFixture = "-CaptionMateUITestModelReadinessFixture"
        static let disableModelDownloads = "-CaptionMateUITestDisableModelDownloads"
    }

    private static var launchArguments: [String] {
        ProcessInfo.processInfo.arguments
    }

    private static var isUITesting: Bool {
        launchArguments.contains(UITestArgument.resetDefaults) ||
            launchArguments.contains(UITestArgument.speakerFixture) ||
            launchArguments.contains(UITestArgument.disableModelDownloads)
    }

    private static var shouldSimulateMissingSpeakerModelForUITesting: Bool {
        launchArguments.contains(UITestArgument.disableModelDownloads) &&
            !launchArguments.contains(UITestArgument.speakerFixture)
    }

    var shouldSkipModelSelectorAutoActionsForUITesting: Bool {
        Self.isUITesting
    }
#endif

    init(
        projectStore: CaptionMateProjectStore = .liveStore(),
        speakerAnalyzer: SpeakerAnalyzer? = nil,
        audioImportPreparer: AudioImportPreparer? = nil,
        speakerModelRootURL: URL? = SpeakerDiarizationModelStore.defaultRootURL()
    ) {
        self.projectStore = projectStore
        self.speakerModelRootURL = speakerModelRootURL
        self.speakerAnalyzer = speakerAnalyzer
        self.audioImportPreparer = audioImportPreparer ?? { url, scoped in
            try await Self.prepareAudioImport(from: url, needsSecurityScopedAccess: scoped)
        }
#if DEBUG
        if Self.launchArguments.contains(UITestArgument.resetDefaults) {
            Self.resetPersistentDefaultsForUITesting()
            configureBaseDefaultsForUITesting()
        }
#endif

        if UserDefaults.standard.object(forKey: "collectWordTimings") == nil {
            collectWordTimings = enableWordTimestamp
        }
        AppLanguageResolver.clearLegacyAppleLanguagesOverride()

        // 첫 실행 시에만 시스템 언어로 설정
        if let storedLanguage = UserDefaults.standard.string(
            forKey: AppLanguageResolver.appLanguageDefaultsKey
        ) {
            appLanguage = storedLanguage
            normalizeStoredAppLanguageIfNeeded()
        } else {
            appLanguage = ContentViewModel.detectSystemLanguage()
        }

#if DEBUG
        if Self.launchArguments.contains(UITestArgument.speakerFixture) {
            configureSpeakerFixtureForUITesting()
        }
#endif
    }

#if DEBUG
    private static func resetPersistentDefaultsForUITesting() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        UserDefaults.standard.synchronize()
    }

    private func configureBaseDefaultsForUITesting() {
        appLanguage = "en-US"
        enableSpeakerDiarization = false
        includeSpeakerLabelsInExport = true
        speakerDiarizationSpeakerCount = 0
        uiState.showAdvancedOptions = false
        uiState.isModelmanagerViewPresented = false
    }

    private func configureSpeakerFixtureForUITesting() {
        appLanguage = "en-US"
        enableSpeakerDiarization = true
        includeSpeakerLabelsInExport = true
        speakerDiarizationSpeakerCount = 2
        enableTimestamps = true
        modelManagementState.modelState = .loaded
        modelManagementState.speakerDiarizationModelState = .downloaded
        modelManagementState.speakerDiarizationModelProgress = 1
        modelManagementState.speakerDiarizationModelNeedsRepair = false
        modelManagementState.speakerDiarizationModelNeedsUpdate = false

        let segments = [
            TranscriptionSegment(start: 0, end: 1.8, text: "Welcome to CaptionMate."),
            TranscriptionSegment(start: 2.0, end: 3.8, text: "This segment already has a speaker."),
            TranscriptionSegment(start: 4.0, end: 5.4, text: "The same speaker continues."),
        ]
        transcriptionResult = TranscriptionResult(
            text: segments.map(\.text).joined(separator: " "),
            segments: segments,
            language: "en",
            timings: TranscriptionTimings()
        )
        transcriptionState.confirmedSegments = segments
        transcriptionState.speakerAssignments = [
            nil,
            SpeakerSegmentAssignment(speakerID: 0),
            SpeakerSegmentAssignment(speakerID: 0),
        ]
        transcriptionState.speakerNames = [:]
        transcriptionState.speakerDiarization = SpeakerDiarizationState(
            detectedSpeakerCount: 2
        )
        audioState.audioFileName = "UITest Speaker Fixture"
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CaptionMateUITestSpeakerFixture.wav")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480_000),
              let samples = buffer.floatChannelData?[0] else {
            fatalError("Could not create UI-test audio buffer")
        }
        buffer.frameLength = buffer.frameCapacity
        samples.initialize(repeating: 0, count: Int(buffer.frameLength))
        do {
            let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try file.write(from: buffer)
        } catch {
            fatalError("Could not write UI-test audio fixture: \(error)")
        }
        audioState.importedAudioURL = audioURL
        audioState.totalDuration = 30
        uiState.isTranscribingView = true
        uiState.isModelmanagerViewPresented = false
        refreshSubtitleQualityIssues()
        if Self.launchArguments.contains(UITestArgument.modelReadinessFixture) {
            enableSpeakerDiarization = false
            modelManagementState.modelState = .loading
            modelManagementState.speakerDiarizationModelState = .downloading
            uiState.isTranscribingView = false
        }
    }

    func activateSpeakerFixtureNavigationForUITestingIfNeeded() {
        guard Self.launchArguments.contains(UITestArgument.speakerFixture) else { return }
        if Self.launchArguments.contains(UITestArgument.modelReadinessFixture) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                self?.modelManagementState.modelState = .loaded
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                self?.modelManagementState.speakerDiarizationModelState = .downloaded
            }
            return
        }

        uiState.isTranscribingView = false
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.uiState.isTranscribingView = true
        }
    }
#endif

    func dismissUserMessage() {
        uiState.userMessage = nil
    }

    func showUserMessage(
        _ kind: UserMessage.Kind,
        title: String,
        detail: String? = nil,
        autoDismissAfter delay: TimeInterval? = 4.0
    ) {
        let message = UserMessage(kind: kind, title: title, detail: detail)
        uiState.userMessage = message

        guard let delay else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            await MainActor.run {
                if self?.uiState.userMessage?.id == message.id {
                    self?.uiState.userMessage = nil
                }
            }
        }
    }

    /// Offer setup only when a recording actually needs it. Opening subtitles never requires inference.
    var setupModel: String? {
        let state = modelManagementState
        guard audioState.importedAudioURL != nil, canChangeModel, !isExporting,
              state.modelState == .unloaded, !state.hasVisibleDownloadActivity else { return nil }
        if !state.localModels.isEmpty {
            if state.localModels.contains(selectedModel) { return selectedModel }
            return state.localModels.first { $0 != NanoModelStore.id }
        }
        guard state.catalogLoadState == .ready else { return nil }
        return ModelCatalogService.qualityChoices(
            available: state.availableModels, recommended: recommendedModel, translating: selectedTask == "translate"
        ).first?.model
    }

    func applySelectedExportPreset(showMessage: Bool = true) {
        frameRate = selectedExportPreset.frameRate
        guard showMessage else { return }
        showUserMessage(
            .success,
            title: "Export Preset Applied",
            detail: "\(selectedExportPreset.displayName) · \(String(format: "%.2f fps", frameRate))"
        )
    }

    // MARK: - Draft Recovery

    /// Only the live workspace opts in. Constructing a view model never reads or writes drafts.
    func enableProjectRecovery() {
        guard projectRecovery == nil else { return }
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        guard !Self.isUITesting, !Self.launchArguments.contains(UITestArgument.modelReadinessFixture),
              environment["XCTestConfigurationFilePath"] == nil,
              environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
#endif
        projectRecovery = ProjectDraftRecovery(
            projectRoot: projectStore.rootURL,
            capture: { [weak self] id in self?.makeProjectDraft(id: id) },
            report: { [weak self] failure in
                switch failure {
                case .read:
                    self?.showUserMessage(.warning, title: "Could Not Read Draft")
                case .save:
                    self?.showUserMessage(.warning, title: "Could Not Save Draft",
                                          detail: "Save your transcript before continuing.", autoDismissAfter: nil)
                case .discard:
                    self?.showUserMessage(.warning, title: "Could Not Discard Draft", autoDismissAfter: nil)
                }
            }
        )
    }

    private func scheduleProjectRecovery() {
        guard let projectRecovery, !isResettingProject, !audioState.isTranscribing,
              canSaveCurrentProject || projectRecovery.hasActiveDraft else { return }
        projectRecovery.schedule()
    }

    private func makeProjectDraft(id: String) -> CaptionMateProject? {
        guard let snapshot = makeCurrentProjectSnapshot(), snapshot != lastSavedProjectSnapshot else { return nil }
        let now = Date()
        return CaptionMateProject(
            id: id, displayName: projectDisplayName(from: snapshot.sidecar),
            createdAt: now, updatedAt: now,
            sourceAudioPath: snapshot.sourceAudioPath,
            sourceAudioBookmarkData: snapshot.sourceAudioBookmarkData,
            lastExportedAt: nil, sidecar: snapshot.sidecar
        )
    }

    var canRestoreProjectDraft: Bool {
        !canSaveCurrentProject && !audioState.isTranscribing && !isTranscriptionBusy &&
            !isSpeakerDiarizationBusy && activeAudioImportID == nil && !uiState.isFilePickerPresented &&
            !isExporting && audioState.importedAudioURL == nil && audioState.sourceAudioURL == nil &&
            batchQueue.isEmpty
    }

    func restoreProjectDraft(_ draft: CaptionMateProject, from recovery: ProjectDraftRecovery) {
        guard projectRecovery === recovery, canRestoreProjectDraft else { return }
        resetState()
        // Never adopt the draft's ID as a saved project ID. A future Save creates a new project.
        restoreTranscriptionSidecar(draft.sidecar)
        audioState.audioFileName = draft.sidecar.audioFileName
        audioState.sourceAudioURL = draft.sourceAudioPath.map { URL(fileURLWithPath: $0) }
        audioState.sourceAudioBookmarkData = draft.sourceAudioBookmarkData
        recovery.adopt(draft)
        restoreSourceAudio(showMessage: true)
    }

    // MARK: - Project Library

    func refreshProjectLibrary() {
        do {
            projectLibraryState.summaries = try projectStore.listSummaries()
            projectLibraryState.errorMessage = nil
        } catch {
            projectLibraryState.errorMessage = error.localizedDescription
            showUserMessage(
                .warning,
                title: "Project List Unavailable",
                detail: error.localizedDescription
            )
        }
    }

    @discardableResult
    func saveCurrentProject(showMessage: Bool = true) -> CaptionMateProjectSummary? {
        guard let projectSnapshot = makeCurrentProjectSnapshot() else {
            if showMessage {
                showUserMessage(.warning, title: "Nothing to Save", detail: "No subtitles are ready.")
            }
            return nil
        }
        let sidecar = projectSnapshot.sidecar

        projectLibraryState.isSaving = true
        defer {
            projectLibraryState.isSaving = false
        }

        do {
            let now = Date()
            let existingProject = projectLibraryState.activeProjectID.flatMap {
                try? projectStore.load(id: $0)
            }
            let projectID = existingProject?.id ?? UUID().uuidString
            let displayName = projectDisplayName(from: sidecar)
            let project = CaptionMateProject(
                id: projectID,
                displayName: displayName,
                createdAt: existingProject?.createdAt ?? now,
                updatedAt: now,
                sourceAudioPath: projectSnapshot.sourceAudioPath,
                sourceAudioBookmarkData: projectSnapshot.sourceAudioBookmarkData,
                lastExportedAt: existingProject?.lastExportedAt,
                sidecar: sidecar
            )

            try projectStore.save(project)
            lastSavedProjectSnapshot = Self.snapshot(for: project)
            refreshProjectLibrary()
            projectLibraryState.activeProjectID = project.id
            projectLibraryState.activeProjectDisplayName = project.displayName
            projectLibraryState.lastSavedAt = project.updatedAt
            projectLibraryState.errorMessage = nil

            if showMessage {
                showUserMessage(.success, title: "Project Saved", detail: project.displayName)
            }
            projectRecovery?.clearCurrentDraft()

            return projectLibraryState.summaries.first { $0.id == project.id }
        } catch {
            projectLibraryState.errorMessage = error.localizedDescription
            if showMessage {
                showUserMessage(.error, title: "Project Save Failed", detail: error.localizedDescription)
            }
            return nil
        }
    }

    func shouldConfirmOpeningProject(id _: String) -> Bool {
        hasUnsavedProjectChanges
    }

    @discardableResult
    func openProjectSavingCurrentChangesFirst(id: String, showMessage: Bool = true) -> Bool {
        guard !isBatchTranscribing else { return false }
        guard saveCurrentProject(showMessage: showMessage) != nil else {
            return false
        }
        openProject(id: id, showMessage: showMessage)
        return projectLibraryState.activeProjectID == id
    }

    func openProject(id: String, showMessage: Bool = true) {
        guard !isBatchTranscribing else { return }
        do {
            let project = try projectStore.load(id: id)
            // "Open Without Saving" discards only after the destination is readable.
            guard projectRecovery?.clearCurrentDraft() ?? true else { return }
            resetState()
            restoreTranscriptionSidecar(project.sidecar)
            audioState.audioFileName = project.sidecar.audioFileName
            audioState.sourceAudioBookmarkData = project.sourceAudioBookmarkData
            // A source reference can remain valid even while its drive is offline.
            audioState.sourceAudioURL = project.sourceAudioPath.map { URL(fileURLWithPath: $0) }

            projectLibraryState.activeProjectID = project.id
            projectLibraryState.activeProjectDisplayName = project.displayName
            projectLibraryState.lastSavedAt = project.updatedAt
            lastSavedProjectSnapshot = Self.snapshot(for: project)
            projectLibraryState.errorMessage = nil
            refreshProjectLibrary()

            restoreSourceAudio(showMessage: showMessage)
            if showMessage, projectMovieTask == nil {
                let audioDetail = audioState.importedAudioURL == nil ?
                    "Original audio is missing. You can still edit and export subtitles." :
                    "Project subtitles restored."
                showUserMessage(.success, title: "Project Opened", detail: audioDetail)
            }
        } catch {
            projectLibraryState.errorMessage = error.localizedDescription
            if showMessage {
                showUserMessage(.error, title: "Project Open Failed", detail: error.localizedDescription)
            }
        }
    }

    func deleteProject(id: String, showMessage: Bool = true) {
        guard !isBatchTranscribing else { return }
        do {
            let deletedActiveProject = projectLibraryState.activeProjectID == id
            try projectStore.delete(id: id)

            if deletedActiveProject {
                projectLibraryState.activeProjectID = nil
                projectLibraryState.activeProjectDisplayName = nil
                projectLibraryState.lastSavedAt = nil
                lastSavedProjectSnapshot = nil
            }

            refreshProjectLibrary()
            projectLibraryState.errorMessage = nil

            if showMessage {
                showUserMessage(.success, title: "Project Deleted")
            }
        } catch {
            projectLibraryState.errorMessage = error.localizedDescription
            if showMessage {
                showUserMessage(.error, title: "Project Delete Failed", detail: error.localizedDescription)
            }
        }
    }

    @discardableResult
    func renameProject(
        id: String,
        displayName: String,
        showMessage: Bool = true
    ) -> Bool {
        guard !isBatchTranscribing else { return false }
        do {
            let renamedProject = try projectStore.rename(
                id: id,
                displayName: displayName
            )
            if projectLibraryState.activeProjectID == id {
                projectLibraryState.activeProjectDisplayName = renamedProject.displayName
                projectLibraryState.lastSavedAt = renamedProject.updatedAt
                lastSavedProjectSnapshot = Self.snapshot(for: renamedProject)
                scheduleProjectRecovery()
            }

            refreshProjectLibrary()
            projectLibraryState.errorMessage = nil

            if showMessage {
                showUserMessage(.success, title: "Project Renamed", detail: renamedProject.displayName)
            }
            return true
        } catch {
            projectLibraryState.errorMessage = error.localizedDescription
            if showMessage {
                showUserMessage(.error, title: "Project Rename Failed", detail: error.localizedDescription)
            }
            return false
        }
    }

    @discardableResult
    func duplicateProject(
        id: String,
        showMessage: Bool = true
    ) -> CaptionMateProjectSummary? {
        do {
            let sourceProject = try projectStore.load(id: id)
            let duplicateName = Self.duplicateDisplayName(for: sourceProject.displayName)
            let duplicatedProject = try projectStore.duplicate(
                id: id,
                displayName: duplicateName
            )

            refreshProjectLibrary()
            projectLibraryState.errorMessage = nil

            if showMessage {
                showUserMessage(.success, title: "Project Duplicated", detail: duplicatedProject.displayName)
            }
            return projectLibraryState.summaries.first { $0.id == duplicatedProject.id }
        } catch {
            projectLibraryState.errorMessage = error.localizedDescription
            if showMessage {
                showUserMessage(.error, title: "Project Duplicate Failed", detail: error.localizedDescription)
            }
            return nil
        }
    }

    /// Movie requests are accepted synchronously, but only a successful extraction changes the link.
    @discardableResult
    func relinkProjectAudio(
        id: String,
        to sourceAudioURL: URL,
        needsSecurityScopedAccess: Bool,
        showMessage: Bool = true
    ) -> Bool {
        guard !isBatchTranscribing else { return false }
        let source = MediaImportService.Source(sourceAudioURL, needsSecurityScopedAccess: needsSecurityScopedAccess)
        do {
            try source.validateProjectSource()
            if source.isMovie {
                prepareProjectMovie(source, relinking: id, showMessage: showMessage)
            } else {
                try commitAudioRelink(id: id, source: source, preparedURL: nil, showMessage: showMessage)
                cancelAudioImport()
            }
            return true
        } catch {
            reportProjectAudioError(error, showMessage: showMessage)
            return false
        }
    }

    private func commitAudioRelink(
        id: String, source: MediaImportService.Source, preparedURL: URL?, showMessage: Bool
    ) throws {
        // Load the project at commit time so changes saved during extraction are not overwritten.
        let project = try projectStore.relinkSourceAudio(
            id: id, sourceAudioURL: source.url, bookmarkData: source.bookmarkData
        )
        if projectLibraryState.activeProjectID == id {
            audioState.sourceAudioURL = source.url
            attachProjectAudio(source, preparedURL: preparedURL)
            audioState.sourceAudioBookmarkData = project.sourceAudioBookmarkData
            projectLibraryState.lastSavedAt = project.updatedAt
            lastSavedProjectSnapshot = Self.snapshot(for: project)
        }
        refreshProjectLibrary()
        if showMessage {
            showUserMessage(.success, title: "Audio Relinked", detail: source.url.lastPathComponent)
        }
    }

    private func restoreSourceAudio(showMessage: Bool) {
        guard let source = resolveSourceAudio() else { return }
        // A bookmark can resolve /var as /private/var. Keep the stored spelling for the same file.
        if let original = audioState.sourceAudioURL, original.path != source.url.path,
           original.resolvingSymlinksInPath().path != source.url.resolvingSymlinksInPath().path {
            audioState.sourceAudioURL = source.url
        } else if audioState.sourceAudioURL == nil {
            audioState.sourceAudioURL = source.url
        }
        if source.isMovie {
            prepareProjectMovie(source, relinking: nil, showMessage: showMessage)
        } else {
            attachProjectAudio(source, preparedURL: nil)
        }
    }

    private func resolveSourceAudio() -> MediaImportService.Source? {
        if let bookmarkData = audioState.sourceAudioBookmarkData {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let source = MediaImportService.Source(url, needsSecurityScopedAccess: true)
                if (try? source.validateProjectSource()) != nil { return source }
            }
        }
        guard let url = audioState.sourceAudioURL else { return nil }
        let source = MediaImportService.Source(url, needsSecurityScopedAccess: false)
        return (try? source.validateProjectSource()) != nil ? source : nil
    }

    private func prepareProjectMovie(
        _ source: MediaImportService.Source, relinking projectID: String?, showMessage: Bool
    ) {
        cancelAudioImport()
        if showMessage { showUserMessage(.info, title: "Preparing Audio") }
        projectMovieTask = Task { [weak self] in
            defer {
                if !Task.isCancelled { self?.projectMovieTask = nil }
            }
            do {
                let localURL = try await MediaImportService.prepareAudio(from: source)
                defer {
                    // Also discard validation output when relinking a non-active project.
                    if self?.audioState.temporaryAudioURL != localURL {
                        try? FileManager.default.removeItem(at: localURL)
                    }
                }
                guard let self, !Task.isCancelled else { return }
                if let projectID {
                    try self.commitAudioRelink(
                        id: projectID, source: source, preparedURL: localURL, showMessage: showMessage
                    )
                } else {
                    self.attachProjectAudio(source, preparedURL: localURL)
                    if showMessage {
                        self.showUserMessage(.success, title: "Project Opened", detail: "Project subtitles restored.")
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.reportProjectAudioError(error, showMessage: showMessage, relinking: projectID != nil)
            }
        }
    }

    private func reportProjectAudioError(_ error: Error, showMessage: Bool, relinking: Bool = true) {
        projectLibraryState.errorMessage = error.localizedDescription
        if showMessage {
            showUserMessage(.error, title: relinking ? "Audio Relink Failed" : "Audio Playback Failed",
                            detail: error.localizedDescription)
        }
    }

    private func attachProjectAudio(_ source: MediaImportService.Source, preparedURL: URL?) {
        stopImportedAudio()
        cancelAudioProcessingTasks()
        audioPlayer = nil
        cleanupPreviousAudioFile()
        activeSourceAudioAccess = preparedURL == nil ? source : nil
        let playbackURL = preparedURL ?? source.url
        audioState.importedAudioURL = playbackURL
        audioState.temporaryAudioURL = preparedURL
        audioState.totalDuration = 0
        audioState.waveformSamples = []
        audioState.isWaveformProcessing = true
        normalizedVolumeFactor = 1
        updateNormalizationFactor(for: playbackURL)
        startWaveformProcessing(for: playbackURL)
    }

    private var projectMediaName: String {
        audioState.audioFileName.isEmpty ? "Untitled Project" : audioState.audioFileName
    }

    private func makeCurrentProjectSidecar(exportOptions: SubtitleExportOptions? = nil) -> CaptionMateSidecar? {
        guard canSaveCurrentProject else { return nil }
        return CaptionMateSidecar(
            segments: transcriptionState.confirmedSegments,
            language: transcriptionResult?.language ?? selectedLanguage,
            audioFileName: projectMediaName,
            speakerAssignments: transcriptionState.speakerAssignments,
            speakerNames: transcriptionState.speakerNames,
            selectedExportPreset: exportOptions?.preset ?? selectedExportPreset,
            frameRate: exportOptions?.frameRate ?? frameRate,
            includeSpeakerLabelsInExport: exportOptions?.includeLabels ?? includeSpeakerLabelsInExport,
            speakerDiarizationSpeakerCount: speakerDiarizationSpeakerCount,
            speakerAnalysis: transcriptionState.speakerAnalysis
        )
    }

    private func makeCurrentProjectSnapshot() -> ProjectSnapshot? {
        guard let sidecar = makeCurrentProjectSidecar() else { return nil }
        return ProjectSnapshot(
            sidecar: sidecar,
            sourceAudioPath: (audioState.sourceAudioURL ?? audioState.importedAudioURL)?.path,
            sourceAudioBookmarkData: audioState.sourceAudioBookmarkData
        )
    }

    private static func snapshot(for project: CaptionMateProject) -> ProjectSnapshot {
        ProjectSnapshot(
            sidecar: project.sidecar,
            sourceAudioPath: project.sourceAudioPath,
            sourceAudioBookmarkData: project.sourceAudioBookmarkData
        )
    }

    private func projectDisplayName(from sidecar: CaptionMateSidecar) -> String {
        let candidates = [
            projectLibraryState.activeProjectDisplayName ?? "",
            projectRecovery?.restoredName ?? "",
            audioState.audioFileName,
            sidecar.audioFileName,
        ]
        return candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "Untitled Project"
    }

    private static func duplicateDisplayName(for displayName: String) -> String {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmedName.isEmpty ? "Untitled Project" : trimmedName
        return "\(baseName) Copy"
    }

    nonisolated private static let recommendedWorkers: Double = {
        let activeCores = ProcessInfo.processInfo.activeProcessorCount
        let memoryGB = ProcessInfo.processInfo.physicalMemory / 1_073_741_824
        let limit = memoryGB >= 32 ? 8 : (memoryGB >= 16 ? 6 : 4)
        return Double(min(max(2, activeCores / 2), limit))
    }()

    func applyRecommendedPerformanceSettings(showMessage: Bool = true) {
        concurrentWorkerCount = Self.recommendedWorkers
        chunkingStrategy = .vad

        guard showMessage else { return }
        showUserMessage(
            .success,
            title: "Performance Tuned",
            detail: "\(Int(Self.recommendedWorkers)) workers · VAD chunking"
        )
    }

    struct PreparedAudioImport: Sendable {
        let localURL: URL
        let sourceURL: URL
        let sourceBookmarkData: Data?
        let displayName: String
        let sidecar: CaptionMateSidecar?
        let sidecarURL: URL?
        let sidecarRestoreError: String?
    }

    nonisolated private static func prepareAudioImport(
        from sourceURL: URL,
        needsSecurityScopedAccess: Bool
    ) async throws -> PreparedAudioImport {
        let source = MediaImportService.Source(sourceURL, needsSecurityScopedAccess: needsSecurityScopedAccess)
        let localURL = try await MediaImportService.prepareAudio(from: source)
        var prepared = false
        defer {
            if !prepared { try? FileManager.default.removeItem(at: localURL) }
        }
        try Task.checkCancellation()
        let sidecarResult = loadSidecarIfPresent(nextTo: sourceURL)
        let bookmark = source.bookmarkData
        try Task.checkCancellation()
        prepared = true
        return PreparedAudioImport(
            localURL: localURL,
            sourceURL: sourceURL,
            sourceBookmarkData: bookmark,
            displayName: sourceURL.deletingPathExtension().lastPathComponent,
            sidecar: sidecarResult.sidecar,
            sidecarURL: sidecarResult.url,
            sidecarRestoreError: sidecarResult.errorMessage
        )
    }

    nonisolated private static func loadSidecarIfPresent(
        nextTo mediaURL: URL
    ) -> (sidecar: CaptionMateSidecar?, url: URL?, errorMessage: String?) {
        let sidecarURL = CaptionMateSidecarService.sidecarURL(forMediaURL: mediaURL)
        guard FileManager.default.fileExists(atPath: sidecarURL.path) else {
            return (nil, nil, nil)
        }

        do {
            return (try CaptionMateSidecarService.read(from: sidecarURL), sidecarURL, nil)
        } catch {
            return (nil, sidecarURL, error.localizedDescription)
        }
    }

    nonisolated private static func normalizationFactor(for audioURL: URL) -> Float {
        do {
            let player = try AVAudioPlayer(contentsOf: audioURL)
            player.isMeteringEnabled = true

            let sampleCount = 50
            guard player.duration.isFinite, player.duration > 0 else { return 1.0 }

            var totalLevel: Float = 0
            var peakLevel: Float = -160
            let interval = player.duration / Double(sampleCount)

            player.volume = 0
            player.play()
            defer {
                player.stop()
                player.currentTime = 0
            }

            for i in 0 ..< sampleCount {
                if Task.isCancelled { return 1.0 }
                player.currentTime = Double(i) * interval
                Thread.sleep(forTimeInterval: 0.01)
                player.updateMeters()

                let avgPower = player.averagePower(forChannel: 0)
                let peakPower = player.peakPower(forChannel: 0)
                totalLevel += avgPower
                peakLevel = max(peakLevel, peakPower)
            }

            let avgLevel = totalLevel / Float(sampleCount)
            let estimatedLUFS = avgLevel + 10
            let targetLUFS: Float = -14.0
            let gainNeeded = targetLUFS - estimatedLUFS
            let factor = gainNeeded < 0 ? pow(10.0, gainNeeded / 20.0) : 1.0

            print(
                "Audio analysis - Average level: \(avgLevel) dB, Estimated LUFS: \(estimatedLUFS), Peak: \(peakLevel) dB"
            )
            print("Normalization factor: \(factor)")
            return factor
        } catch {
            print("Audio normalization analysis failed: \(error.localizedDescription)")
            return 1.0
        }
    }

    /// 시스템 언어 감지
    private static func detectSystemLanguage() -> String {
        AppLanguageResolver.preferredAppLanguage(
            from: Locale.preferredLanguages,
            supportedLanguages: supportedAppLanguages
        )
    }

    private func normalizeStoredAppLanguageIfNeeded() {
        guard let normalizedLanguage = AppLanguageResolver.normalizedSupportedLanguage(
            appLanguage,
            supportedLanguages: Self.supportedAppLanguages
        ) else {
            appLanguage = AppLanguageResolver.fallbackLanguageCode
            return
        }

        if normalizedLanguage != appLanguage {
            appLanguage = normalizedLanguage
        }
    }

    // MARK: - Methods

    /// 앱 언어 변경
    func changeAppLanguage(to language: String) {
        guard let languageCode = getLanguageCode(for: language) else {
            return
        }

        AppLanguageResolver.clearLegacyAppleLanguagesOverride()
        appLanguage = languageCode

        print("App language changed to: \(languageCode)")

        scheduleLanguageChangeNotification()
    }

    private func scheduleLanguageChangeNotification() {
        languageChangeNotificationTask?.cancel()
        languageChangeNotificationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                self?.uiState.isLanguageChanged.toggle()
                self?.languageChangeNotificationTask = nil
            }
        }
    }

    /// 언어 코드 변환
    private func getLanguageCode(for language: String) -> String? {
        AppLanguageResolver.normalizedSupportedLanguage(
            language,
            supportedLanguages: Self.supportedAppLanguages
        )
    }

    /// 현재 언어 표시명
    func getCurrentLanguageDisplayName() -> String {
        Self.supportedAppLanguages.first { $0.code == appLanguage }?.displayName ?? "English"
    }

    func transcriptionLanguageTitle(for language: String) -> String {
        let normalizedLanguage = language
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()

        if let languageCode = Self.transcriptionLanguageCodes[normalizedLanguage],
           let localizedName = Locale(identifier: appLanguage)
            .localizedString(forLanguageCode: languageCode) {
            return localizedName
        }

        if normalizedLanguage.count <= 8,
           let localizedName = Locale(identifier: appLanguage)
            .localizedString(forLanguageCode: normalizedLanguage) {
            return localizedName
        }

        return language.capitalized
    }

    /// 상태 초기화: 모든 상태 모델의 값을 초기값으로 재설정
    func resetState(preservingImportedAudio: Bool = false) {
        projectRecovery?.finishDocument()
        isResettingProject = true
        defer { isResettingProject = false }
        cancelAudioImport()
        cancelActiveTranscriptionTask()
        cancelActiveSpeakerDiarizationTask()
        stopImportedAudio()
        subtitleUndoManager?.removeAllActions(withTarget: self)
        uiState.isTranscribingView = false
        audioState.isTranscribing = false
        whisperKit?.audioProcessor.stopRecording()

        // 임시 파일 정리
        if !preservingImportedAudio {
            cancelAudioProcessingTasks()
            cleanupPreviousAudioFile()
            audioState.importedAudioURL = nil
            audioState.sourceAudioURL = nil
            audioState.sourceAudioBookmarkData = nil
            audioState.audioFileName = "Subtitle"
            audioState.waveformSamples = []
            audioState.isWaveformProcessing = false
            audioState.totalDuration = 0
            audioPlaybackState.currentPlayerTime = 0
            audioPlayer = nil
            activeSourceAudioAccess = nil
        }

        transcriptionState.currentText = ""
        transcriptionState.currentChunks = [:]
        lastDecoderPreviewUpdate = .distantPast
        transcriptionState.pipelineStart = Double.greatestFiniteMagnitude
        transcriptionState.firstTokenTime = Double.greatestFiniteMagnitude
        transcriptionState.effectiveRealTimeFactor = 0
        transcriptionState.effectiveSpeedFactor = 0
        transcriptionState.totalInferenceTime = 0
        transcriptionState.tokensPerSecond = 0
        transcriptionState.currentLag = 0
        transcriptionState.currentFallbacks = 0
        transcriptionState.currentEncodingLoops = 0
        transcriptionState.currentDecodingLoops = 0
        transcriptionState.lastConfirmedSegmentEndSeconds = 0
        transcriptionState.confirmedSegments = []
        transcriptionState.speakerAssignments = []
        transcriptionState.speakerNames = [:]
        transcriptionState.speakerDiarization = SpeakerDiarizationState()
        transcriptionState.speakerAnalysis = nil
        speakerReanalysisBackup = nil
        uiState.showSpeakerReanalysisConfirmation = false
        uiState.subtitleReviewIsForExport = false
        uiState.subtitleQualityIssues = []
        uiState.showSubtitleReview = false
        uiState.focusedSubtitleSegmentIndex = nil
        uiState.subtitleIssueFilter = .all
        uiState.subtitleSearchText = ""
        uiState.subtitleReplaceText = ""
        uiState.isSubtitleEditing = false
        projectLibraryState.activeProjectID = nil
        projectLibraryState.activeProjectDisplayName = nil
        projectLibraryState.lastSavedAt = nil
        lastSavedProjectSnapshot = nil
        transcriptionResult = nil
        speakerDiarizationSpeakerCount = 0
    }

    private func cancelActiveTranscriptionTask() {
        // The task owns its models until its terminal defer has run.
        transcribeTask?.cancel()
    }

    var isTranscriptionProgressVisible: Bool {
        guard let transcriptionProgress,
              audioState.isTranscribing,
              let transcribeTask,
              !transcribeTask.isCancelled else {
            return false
        }
        return transcriptionProgress.fractionCompleted < 1
    }

    func cancelTranscription() {
        if isBatchTranscribing {
            cancelBatchTranscription()
            return
        }
        cancelActiveTranscriptionTask()
        resetState()
    }

    private func cancelActiveSpeakerDiarizationTask() {
        guard let speakerDiarizationTask else { return }
        speakerDiarizationTask.cancel()
        // SpeakerKit 1.1.1 has no public operation-cancellation API. Keep the
        // worker slot until analysis and model cleanup have actually returned.
        transcriptionState.speakerDiarization.isCancelling = true
    }

    private func cancelAudioProcessingTasks() {
        waveformProcessingTask?.cancel()
        waveformProcessingTask = nil
        waveformProcessingTaskID = nil
        normalizationTask?.cancel()
        normalizationTask = nil
        normalizationTaskID = nil
    }

    func prepareForClose() {
        invalidateBatchTranscription()
        projectRecovery?.finishDocument()
        projectRecovery = nil
        cancelAudioImport()
        cancelActiveTranscriptionTask()
        cancelActiveSpeakerDiarizationTask()
        cancelAudioProcessingTasks()
        languageChangeNotificationTask?.cancel()
        languageChangeNotificationTask = nil

        let activeDownloadModels = Set(modelDownloadTasks.keys)
        for model in activeDownloadModels {
            modelDownloadCancellationErrors.removeValue(forKey: model)
            modelManagementState.currentDownloadingModels.remove(model)
            modelManagementState.cancellingModels.insert(model)
            modelDownloadProgressObjects[model]?.cancel()
            modelDownloadTasks[model]?.cancel()
        }
        modelManagementState.currentDownloadingModels.removeAll()
        modelManagementState.queuedDownloadModels.removeAll()
        modelManagementState.downloadBatchModels.removeAll {
            !activeDownloadModels.contains($0)
        }
        modelManagementState.downloadProgress = modelManagementState.downloadProgress.filter {
            activeDownloadModels.contains($0.key)
        }
        updateDownloadActivityState()
        modelCatalogTask?.cancel()
        modelCatalogTask = nil
        remoteModelSizeTask?.cancel()
        remoteModelSizeTask = nil
        if modelManagementState.catalogLoadState.isLoading {
            modelManagementState.catalogLoadState = .idle
        }
        modelManagementState.isRemoteModelSizeLoading = false
        if let speakerDiarizationModelTask {
            speakerDiarizationDownloadProgress?.cancel()
            speakerDiarizationModelTask.cancel()
            modelManagementState.speakerDiarizationModelState = .unloading
            modelManagementState.speakerDiarizationModelProgress = nil
        }
        modelLoadTask?.cancel()
        pendingModelLoadAfterDownload = nil
        pendingModelLoadIsRepair = false

        stopImportedAudio()
        audioPlayer = nil
        activeSourceAudioAccess = nil
        cleanupPreviousAudioFile()
        audioState.importedAudioURL = nil
        audioState.waveformSamples = []
        audioState.isWaveformProcessing = false
        audioState.totalDuration = 0
    }

    /// Compute 옵션 생성
    func getComputeOptions() -> ModelComputeOptions {
        return ModelComputeOptions(
            audioEncoderCompute: encoderComputeUnits,
            textDecoderCompute: decoderComputeUnits
        )
    }

    // MARK: - Model Management

    /// 앱 소유 CoreML 런타임 캐시만 정리한다.
    nonisolated func clearCoreMLRuntimeCache() {
        Self.clearCoreMLRuntimeCacheContents()
    }

    private nonisolated static func clearCoreMLRuntimeCacheContents() {
        let fileManager = FileManager.default

        guard let cachesDirectory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)
            .first else {
            print("Cache directory not found.")
            return
        }

        let bundleID = Bundle.main.bundleIdentifier ?? "com.CaptionMate"
        let appCacheDirectory = cachesDirectory.appendingPathComponent(bundleID, isDirectory: true)
        let cacheDirectories = StorageCleanupPolicy.appScopedCoreMLCacheSubpaths.map {
            appCacheDirectory.appendingPathComponent($0, isDirectory: true)
        }

        var removedItemCount = 0
        var removedBytes: Int64 = 0

        for cacheDirectory in cacheDirectories {
            do {
                let report = try StorageCleanupService.cleanupContents(
                    in: cacheDirectory,
                    fileManager: fileManager
                )
                removedItemCount += report.removedItemCount
                removedBytes += report.removedBytes
            } catch {
                print("Failed to clean CaptionMate runtime cache: \(error.localizedDescription)")
            }
        }

        guard removedItemCount > 0 else {
            print("No CaptionMate runtime cache files found to clean")
            return
        }

        let formattedSize = ByteCountFormatter.string(fromByteCount: removedBytes, countStyle: .file)
        print("CaptionMate runtime cache cleaned: \(removedItemCount) items, \(formattedSize)")
    }

    /// 디스크 여유 공간 확인 함수
    nonisolated func checkDiskSpace() -> (available: Int64, required: Int64, isEnough: Bool) {
        Self.diskSpaceStatus()
    }

    private nonisolated static func diskSpaceStatus() -> (
        available: Int64,
        required: Int64,
        isEnough: Bool
    ) {
        let fileManager = FileManager.default
        guard let cachesDirectory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)
            .first else {
            return (available: 0, required: 0, isEnough: false)
        }

        do {
            let resourceValues = try cachesDirectory
                .resourceValues(forKeys: [.volumeAvailableCapacityKey])
            guard let availableSpace = resourceValues.volumeAvailableCapacity else {
                return (available: 0, required: 0, isEnough: false)
            }

            let availableSpaceInt64 = Int64(availableSpace)

            // CoreML에 필요한 예상 캐싱 공간
            let requiredSpace: Int64 = 3_000_000_000

            return (
                available: availableSpaceInt64,
                required: requiredSpace,
                isEnough: availableSpaceInt64 > requiredSpace
            )
        } catch {
            print("Failed to check disk space: \(error.localizedDescription)")
            return (available: 0, required: 0, isEnough: false)
        }
    }

    /// 모델 해제
    func releaseModel() async {
        guard canChangeModel else { return }
        isReleasingModel = true
        defer { isReleasingModel = false }
        print("Starting model release: \(selectedModel)")
        modelManagementState.modelState = .unloading
        modelManagementState.hasModelLoadError = false
        modelManagementState.modelLoadError = nil
        cancelActiveTranscriptionTask()
        // Unloading inference resources must not discard the open document.
        await whisperKit?.unloadModels()
        whisperKit = nil
        nanoEngine = nil
        modelManagementState.modelState = .unloaded
        currentLoadedModel = ""
        print("Model release completed: \(selectedModel)")
    }

    func selectModel(_ model: String) {
        guard canChangeModel else { return }

        if modelManagementState.localModels.contains(model) {
            selectedModel = model
            pendingModelLoadAfterDownload = nil
            pendingModelLoadIsRepair = false
            loadModel(model)
        } else {
            pendingModelLoadAfterDownload = model
            pendingModelLoadIsRepair = false
            if modelManagementState.isDownloading(model: model) ||
                modelManagementState.isQueued(model: model) {
                return
            }
            downloadModel(model)
        }
    }

    private func loadPendingModelIfReady() {
        guard canChangeModel, let model = pendingModelLoadAfterDownload,
              modelManagementState.localModels.contains(model) else { return }
        let isRepair = pendingModelLoadIsRepair
        pendingModelLoadAfterDownload = nil
        pendingModelLoadIsRepair = false
        selectedModel = model
        loadModel(model, redownload: isRepair)
    }

    func loadModel(_ model: String, redownload: Bool = false) {
        guard canChangeModel else { return }
        if !modelManagementState.localModels.contains(model) {
            selectedModel = model
            pendingModelLoadAfterDownload = model
            pendingModelLoadIsRepair = redownload
            if !modelManagementState.isDownloading(model: model),
               !modelManagementState.isQueued(model: model) {
                downloadModel(model)
            }
            return
        }

        guard !isLoadingModel else { return }
        isLoadingModel = true
        modelLoadTask?.cancel()
        let taskID = UUID()
        activeModelLoadTaskID = taskID

        // 상태 초기화
        modelManagementState.modelState = whisperKit == nil && !isNanoLoaded ? .loading : .unloading

        // 다운로드 진행률 초기화
        if redownload || !modelManagementState.localModels.contains(model) {
            modelManagementState.downloadProgress[model] = 0.0
        }

        // 에러 상태 초기화
        modelManagementState.hasModelLoadError = false
        modelManagementState.modelLoadError = nil

        modelLoadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeModelLoadTaskID == taskID {
                    self.modelLoadTask = nil
                    self.activeModelLoadTaskID = nil
                    self.isLoadingModel = false
                }
            }
            // 디스크 공간 확인 및 캐시 정리
            let diskSpace = self.checkDiskSpace()
            if !diskSpace.isEnough {
                print(
                    "⚠️ Insufficient disk space: Available \(diskSpace.available / 1_000_000) MB, Required \(diskSpace.required / 1_000_000) MB"
                )
                self.clearCoreMLRuntimeCache()
            }

            // 기존 WhisperKit 인스턴스 해제
            if let kit = self.whisperKit {
                await kit.unloadModels()
                guard self.activeModelLoadTaskID == taskID else { return }
                print("Previous WhisperKit model released")
                self.whisperKit = nil
            }
            guard !Task.isCancelled,
                  self.activeModelLoadTaskID == taskID else {
                self.resetCancelledModelLoadState(operationID: taskID)
                return
            }
            self.modelManagementState.modelState = .loading

            self.nanoEngine = nil
            if model == NanoModelStore.id {
                await self.loadNano(operationID: taskID)
                return
            }

            print("Selected model: \(model)")
            let computeOptions = self.getComputeOptions()
            print("""
                연산 옵션:
                - Mel Spectrogram:  \(computeOptions.melCompute.description)
                - Audio Encoder:    \(computeOptions.audioEncoderCompute.description)
                - Text Decoder:     \(computeOptions.textDecoderCompute.description)
            """)

            // 2. WhisperKit 인스턴스 생성
            do {
                let config = WhisperTranscriptionService.configuration(compute: computeOptions)
                let initializedKit = try await WhisperKit(config)
                guard !Task.isCancelled,
                      self.activeModelLoadTaskID == taskID else {
                    await initializedKit.unloadModels()
                    self.resetCancelledModelLoadState(operationID: taskID)
                    return
                }
                self.whisperKit = initializedKit
            } catch is CancellationError {
                self.resetCancelledModelLoadState(operationID: taskID)
                return
            } catch {
                if Task.isCancelled {
                    self.resetCancelledModelLoadState(operationID: taskID)
                    return
                }
                guard self.activeModelLoadTaskID == taskID else { return }
                print("⚠️ WhisperKit initialization failed: \(error.localizedDescription)")
                await MainActor.run {
                    guard self.activeModelLoadTaskID == taskID else { return }
                    self.modelManagementState.modelState = .unloaded
                    self.modelManagementState.hasModelLoadError = true
                    self.modelManagementState
                        .modelLoadError =
                        "Model initialization failed: \(error.localizedDescription)"
                    self.isLoadingModel = false
                }
                return
            }

            guard let whisperKit = self.whisperKit else {
                await MainActor.run {
                    guard self.activeModelLoadTaskID == taskID else { return }
                    self.modelManagementState.modelState = .unloaded
                    self.modelManagementState.hasModelLoadError = true
                    self.modelManagementState.modelLoadError = "WhisperKit instance creation failed"
                    self.isLoadingModel = false
                }
                return
            }

            // 3. 모델 파일 설정 단계
            let folder: URL
            do {
                folder = try ModelCatalogService.modelFolderURL(
                    for: model,
                    in: self.modelManagementState.localModelPath
                )
                if self.modelManagementState.downloadProgress[model] == nil {
                    self.modelManagementState.downloadProgress[model] = 1.0
                }
            } catch {
                guard self.activeModelLoadTaskID == taskID else { return }
                print("⚠️ Model files unavailable: \(error.localizedDescription)")
                await MainActor.run {
                    guard self.activeModelLoadTaskID == taskID else { return }
                    self.modelManagementState.modelState = .unloaded
                    self.modelManagementState.hasModelLoadError = true
                    self.modelManagementState
                        .modelLoadError = "Model files unavailable: \(error.localizedDescription)"
                    self.isLoadingModel = false
                }
                return
            }

            let modelFolder = folder
                // 4. 모델 프리워밍 단계
                whisperKit.modelFolder = modelFolder

                // 프리워밍 시작
                await MainActor.run {
                    guard self.activeModelLoadTaskID == taskID else { return }
                    self.modelManagementState.modelState = .prewarming
                }
                guard !Task.isCancelled,
                      self.activeModelLoadTaskID == taskID else {
                    await whisperKit.unloadModels()
                    self.resetCancelledModelLoadState(operationID: taskID)
                    return
                }

                // 모델 프리워밍
                do {
                    try await whisperKit.prewarmModels()
                    guard !Task.isCancelled,
                          self.activeModelLoadTaskID == taskID else {
                        await whisperKit.unloadModels()
                        self.resetCancelledModelLoadState(operationID: taskID)
                        return
                    }
                } catch is CancellationError {
                    await whisperKit.unloadModels()
                    self.resetCancelledModelLoadState(operationID: taskID)
                    return
                } catch {
                    if Task.isCancelled {
                        await whisperKit.unloadModels()
                        self.resetCancelledModelLoadState(operationID: taskID)
                        return
                    }
                    guard self.activeModelLoadTaskID == taskID else { return }
                    await self.handleWhisperPrewarmFailure(
                        model: model,
                        error: error,
                        redownload: redownload,
                        taskID: taskID,
                        failedKit: whisperKit
                    )
                    return
                }

                // 5. 모델 로딩 단계
                await MainActor.run {
                    guard self.activeModelLoadTaskID == taskID else { return }
                    self.modelManagementState.modelState = .loading
                }
                guard !Task.isCancelled,
                      self.activeModelLoadTaskID == taskID else {
                    await whisperKit.unloadModels()
                    self.resetCancelledModelLoadState(operationID: taskID)
                    return
                }

                // 모델 로드 시도
                do {
                    try await WhisperTranscriptionService.load(whisperKit)
                    guard !Task.isCancelled,
                          self.activeModelLoadTaskID == taskID else {
                        await whisperKit.unloadModels()
                        self.resetCancelledModelLoadState(operationID: taskID)
                        return
                    }
                } catch is CancellationError {
                    await whisperKit.unloadModels()
                    self.resetCancelledModelLoadState(operationID: taskID)
                    return
                } catch {
                    if Task.isCancelled {
                        await whisperKit.unloadModels()
                        self.resetCancelledModelLoadState(operationID: taskID)
                        return
                    }
                    guard self.activeModelLoadTaskID == taskID else { return }
                    print("⚠️ Model load failed: \(error.localizedDescription)")

                    // MPSGraph 관련 에러인 경우 캐시 정리 후 한 번만 재시도
                    let errorString = error.localizedDescription
                    if errorString.contains("MPSGraph") || errorString
                        .contains("MPSGraphExecutable") || errorString
                        .contains("No space left on device") {
                        print(
                            "MPSGraph error or disk space shortage detected, retrying after cache cleanup..."
                        )
                        self.clearCoreMLRuntimeCache()

                        // 한 번 더 시도
                        do {
                            try await Task.sleep(nanoseconds: 500_000_000) // 500ms 대기
                            try await WhisperTranscriptionService.load(whisperKit)
                            guard !Task.isCancelled,
                                  self.activeModelLoadTaskID == taskID else {
                                await whisperKit.unloadModels()
                                self.resetCancelledModelLoadState(operationID: taskID)
                                return
                            }
                        } catch is CancellationError {
                            await whisperKit.unloadModels()
                            self.resetCancelledModelLoadState(operationID: taskID)
                            return
                        } catch {
                            if Task.isCancelled {
                                await whisperKit.unloadModels()
                                self.resetCancelledModelLoadState(operationID: taskID)
                                return
                            }
                            guard self.activeModelLoadTaskID == taskID else { return }
                            await MainActor.run {
                                guard self.activeModelLoadTaskID == taskID else { return }
                                self.modelManagementState.modelState = .unloaded
                                self.modelManagementState.hasModelLoadError = true
                                self.modelManagementState
                                    .modelLoadError =
                                    "Model load failed (after retry): \(error.localizedDescription)"
                                self.isLoadingModel = false
                            }
                            return
                        }
                    } else {
                        await MainActor.run {
                            guard self.activeModelLoadTaskID == taskID else { return }
                            self.modelManagementState.modelState = .unloaded
                            self.modelManagementState.hasModelLoadError = true
                            self.modelManagementState
                                .modelLoadError = "Model load failed: \(error.localizedDescription)"
                            self.isLoadingModel = false
                        }
                        return
                    }
                }

                // 모델 로딩 성공
                await MainActor.run {
                    guard self.activeModelLoadTaskID == taskID,
                          !Task.isCancelled else { return }
                    self.publishModelLoadCompletion(
                        model: model,
                        modelState: whisperKit.modelState,
                        operationID: taskID
                    )
                }
        }
    }

    private func loadNano(operationID: UUID) async {
        do {
            let directory = try ModelCatalogService.modelFolderURL(
                for: NanoModelStore.id, in: modelManagementState.localModelPath
            )
            let engine = try await CancellableAudioWork.run {
                try NanoModelStore.verify(at: directory)
                return try NanoEngine(directory: directory)
            }
            try Task.checkCancellation()
            guard activeModelLoadTaskID == operationID else { return }
            nanoEngine = engine
            publishModelLoadCompletion(model: NanoModelStore.id, modelState: .loaded, operationID: operationID)
        } catch {
            guard activeModelLoadTaskID == operationID else { return }
            resetCancelledModelLoadState(operationID: operationID)
            guard !Task.isCancelled else { return }
            modelManagementState.hasModelLoadError = true
            modelManagementState.modelLoadError = String(localized: "Could not load Nano. Delete it in Manage Models and download it again.")
        }
    }

    private func publishModelLoadCompletion(
        model: String,
        modelState: ModelState,
        operationID: UUID
    ) {
        guard activeModelLoadTaskID == operationID else { return }
        if model == NanoModelStore.id {
            // Whisper aliases (e.g. Mandarin and Chinese) share the same language token.
            modelManagementState.availableLanguages = Self.transcriptionLanguageCodes.compactMap { name, code in
                NanoModelStore.languages.contains(code) ? name : nil
            }.sorted()
        } else {
            modelManagementState.availableLanguages = Constants.languages.keys.sorted()
        }
        modelManagementState.modelState = modelState
        currentLoadedModel = model
        if selectedTask == "translate", !supportsTranslation { selectedTask = "transcribe" }
        modelManagementState.hasModelLoadError = false
        modelManagementState.modelLoadError = nil
        showUserMessage(
            .success,
            title: "Model Ready",
            detail: modelManagementState.displayName(for: model)
        )
    }

    private func resetCancelledModelLoadState(operationID: UUID) {
        guard activeModelLoadTaskID == operationID else { return }
        whisperKit = nil
        nanoEngine = nil
        currentLoadedModel = ""
        modelManagementState.modelState = .unloaded
    }

    private func handleWhisperPrewarmFailure(
        model _: String,
        error: Error,
        redownload _: Bool,
        taskID: UUID,
        failedKit: WhisperKit?
    ) async {
        guard activeModelLoadTaskID == taskID,
              !Task.isCancelled else {
            if activeModelLoadTaskID == taskID {
                resetCancelledModelLoadState(operationID: taskID)
            }
            return
        }
        print("⚠️ Model prewarm failed: \(error.localizedDescription)")

        await failedKit?.unloadModels()
        guard activeModelLoadTaskID == taskID,
              !Task.isCancelled else {
            if activeModelLoadTaskID == taskID {
                resetCancelledModelLoadState(operationID: taskID)
            }
            return
        }

        whisperKit = nil
        modelManagementState.modelState = .unloaded
        modelManagementState.hasModelLoadError = true
        modelManagementState.modelLoadError =
            "Model optimization failed: \(error.localizedDescription)"
        isLoadingModel = false
    }

    /// 모델 삭제
    func deleteModel(_ model: String) {
        guard canChangeModel, model != currentLoadedModel else { return }
        if modelManagementState.localModels.contains(model) {
            do {
                let modelFolder = try ModelCatalogService.modelFolderURL(
                    for: model,
                    in: modelManagementState.localModelPath
                )

                // 모델 크기 정보 백업
                let modelSize = modelManagementState.modelSizes[model]

                try FileManager.default.removeItem(at: modelFolder)
                if let index = modelManagementState.localModels.firstIndex(of: model) {
                    modelManagementState.localModels.remove(at: index)
                }

                // 선택된 모델이 삭제된 경우 모델 상태 업데이트
                if selectedModel == model {
                    modelManagementState.modelState = .unloaded
                }

                // 모델 크기 정보 유지
                if let size = modelSize {
                    modelManagementState.modelSizes[model] = size
                }

                print("Model deleted: \(model)")
                showUserMessage(
                    .success,
                    title: "Model Deleted",
                    detail: modelManagementState.displayName(for: model)
                )
            } catch {
                print("Error deleting model: \(error)")
                showUserMessage(.error, title: "Delete Failed", detail: error.localizedDescription)
            }
        }
    }

    func refreshSpeakerDiarizationModelState() {
        if speakerDiarizationModelTask != nil,
           modelManagementState.isSpeakerDiarizationModelPreparing {
            return
        }

#if DEBUG
        if Self.launchArguments.contains(UITestArgument.modelReadinessFixture) { return }
        if Self.shouldSimulateMissingSpeakerModelForUITesting {
            modelManagementState.speakerDiarizationModelState = .unloaded
            modelManagementState.speakerDiarizationModelPath = ""
            modelManagementState.speakerDiarizationModelProgress = nil
            modelManagementState.speakerDiarizationModelError = nil
            modelManagementState.speakerDiarizationModelNeedsRepair = false
            modelManagementState.speakerDiarizationModelNeedsUpdate = false
            modelManagementState.speakerDiarizationModelSize = SpeakerDiarizationModelStore
                .estimatedDownloadSize
            return
        }
#endif

        guard let modelRoot = speakerModelRootURL else {
            modelManagementState.speakerDiarizationModelState = .unloaded
            modelManagementState.speakerDiarizationModelPath = ""
            modelManagementState.speakerDiarizationModelError = "Document directory not found."
            modelManagementState.speakerDiarizationModelNeedsRepair = false
            modelManagementState.speakerDiarizationModelNeedsUpdate = false
            return
        }

        modelManagementState.speakerDiarizationModelPath = modelRoot.path

        if let failure = speakerModelIntegrityFailure {
            speakerModelIntegrityFailure = failure.rootURL == modelRoot ? failure.remainingFailure : nil
        }

        do {
            try SpeakerDiarizationModelStore.recoverBackupIfNeeded(for: modelRoot)
        } catch {
            modelManagementState.speakerDiarizationModelState = .unloaded
            modelManagementState.speakerDiarizationModelProgress = nil
            modelManagementState.speakerDiarizationModelError = error.localizedDescription
            modelManagementState.speakerDiarizationModelNeedsRepair = true
            modelManagementState.speakerDiarizationModelNeedsUpdate = false
            return
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: modelRoot.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            speakerModelIntegrityFailure = nil
            modelManagementState.speakerDiarizationModelState = .unloaded
            modelManagementState.speakerDiarizationModelProgress = nil
            modelManagementState.speakerDiarizationModelError = nil
            modelManagementState.speakerDiarizationModelNeedsRepair = false
            modelManagementState.speakerDiarizationModelNeedsUpdate = false
            modelManagementState.speakerDiarizationModelSize = SpeakerDiarizationModelStore
                .estimatedDownloadSize
            return
        }

        let report = SpeakerDiarizationModelStore.validationReport(for: modelRoot)
        let folderSize = ModelCatalogService.folderSize(url: modelRoot)
        modelManagementState.speakerDiarizationModelSize = max(
            folderSize,
            SpeakerDiarizationModelStore.estimatedDownloadSize
        )

        if report.isValid, speakerModelIntegrityFailure == nil {
            let needsUpdate = speakerDiarizationModelManifestVersion <
                SpeakerDiarizationModelStore.manifestVersion
            modelManagementState.speakerDiarizationModelState = .downloaded
            modelManagementState.speakerDiarizationModelProgress = 1.0
            modelManagementState.speakerDiarizationModelError = needsUpdate ? "Update available" : nil
            modelManagementState.speakerDiarizationModelNeedsRepair = false
            modelManagementState.speakerDiarizationModelNeedsUpdate = needsUpdate
        } else {
            modelManagementState.speakerDiarizationModelState = .unloaded
            modelManagementState.speakerDiarizationModelProgress = nil
            modelManagementState.speakerDiarizationModelError =
                SpeakerDiarizationServiceError.repairMessage
            modelManagementState.speakerDiarizationModelNeedsRepair = true
            modelManagementState.speakerDiarizationModelNeedsUpdate = false
        }
    }

    func prepareDefaultSpeakerDiarizationModelIfNeeded(
        forceRepair: Bool = false,
        showSuccessMessage: Bool = false
    ) {
#if DEBUG
        guard !Self.isUITesting else {
            refreshSpeakerDiarizationModelState()
            return
        }
#endif

        guard speakerDiarizationModelTask == nil,
              !modelManagementState.isSpeakerDiarizationModelPreparing else { return }

        refreshSpeakerDiarizationModelState()
        if !forceRepair,
           modelManagementState.isSpeakerDiarizationModelReady || speakerModelIntegrityFailure != nil {
            return
        }

        guard let modelRoot = speakerModelRootURL,
              let stagingDownloadBase = SpeakerDiarizationModelStore.stagingDownloadBaseURL() else {
            modelManagementState.speakerDiarizationModelError = "Document directory not found."
            return
        }

        speakerDiarizationDownloadProgress = nil
        modelManagementState.beginSpeakerDiarizationModelDownload(path: modelRoot.path)
        let operationID = UUID()
        activeSpeakerDiarizationModelTaskID = operationID

        speakerDiarizationModelTask = Task.detached(priority: .background) { [weak self] in
            let fileManager = FileManager.default
            var installedModel = false
            var downloadError: Error?

            do {
                if fileManager.fileExists(atPath: stagingDownloadBase.path) {
                    try fileManager.removeItem(at: stagingDownloadBase)
                }
                try Task.checkCancellation()
                let diskSpace = Self.diskSpaceStatus()
                if !diskSpace.isEnough {
                    Self.clearCoreMLRuntimeCacheContents()
                }

                let config = PyannoteConfig(
                    downloadBase: stagingDownloadBase.path,
                    modelRepo: SpeakerDiarizationModelStore.repoName,
                    download: true,
                    useBackgroundDownloadSession: false,
                    downloadRevision: SpeakerDiarizationModelStore.downloadRevision,
                    load: false,
                    verbose: false,
                    concurrentSegmenterWorkers: 1,
                    concurrentEmbedderWorkers: 1
                )
                let diarizer = SpeakerKitDiarizer.pyannote(config: config)
                let progressCallback: (Progress) -> Void = { [weak self] progress in
                    Task<Void, Never> { @MainActor [weak self] in
                        self?.updateSpeakerDiarizationDownloadProgress(
                            progress,
                            operationID: operationID
                        )
                    }
                }
                let resolvedModelPath = try await diarizer.loader.resolveModels(
                    downloader: diarizer.downloader,
                    progressCallback: progressCallback
                )
                try Task.checkCancellation()

                let stagedRoot = URL(fileURLWithPath: resolvedModelPath, isDirectory: true)
                    .standardizedFileURL
                let stagingPathPrefix = stagingDownloadBase.standardizedFileURL.path + "/"
                guard stagedRoot.path.hasPrefix(stagingPathPrefix) else {
                    throw CocoaError(.fileReadInvalidFileName)
                }

                let report = SpeakerDiarizationModelStore.validationReport(for: stagedRoot)
                guard report.isValid else {
                    throw CocoaError(.fileReadCorruptFile)
                }

                try await MainActor.run { [weak self] in
                    guard let self else { throw CancellationError() }
                    try self.commitSpeakerDiarizationModelDownload(
                        stagedRootURL: stagedRoot,
                        destinationRootURL: modelRoot,
                        operationID: operationID
                    )
                }
                installedModel = true
            } catch {
                downloadError = error
            }

            // The fixed staging directory belongs to this operation until cleanup returns.
            // Nothing may touch it after the MainActor releases the retry slot below.
            var downloadWasCancelled = !installedModel &&
                (downloadError is CancellationError || Task.isCancelled)
            do {
                if fileManager.fileExists(atPath: stagingDownloadBase.path) {
                    try fileManager.removeItem(at: stagingDownloadBase)
                }
            } catch {
                downloadError = error
                downloadWasCancelled = false
            }
            let didInstallModel = installedModel
            let errorMessage = downloadError.map {
                downloadWasCancelled ? "Download cancelled." : $0.localizedDescription
            }
            await MainActor.run { [weak self] in
                self?.finishSpeakerDiarizationModelDownload(
                    operationID: operationID,
                    didInstallModel: didInstallModel,
                    errorMessage: errorMessage,
                    showSuccessMessage: showSuccessMessage
                )
            }
        }
    }

    private func finishSpeakerDiarizationModelDownload(
        operationID: UUID,
        didInstallModel: Bool,
        errorMessage: String?,
        showSuccessMessage: Bool
    ) {
        guard activeSpeakerDiarizationModelTaskID == operationID else { return }
        if didInstallModel {
            speakerDiarizationModelManifestVersion = SpeakerDiarizationModelStore.manifestVersion
        }
        speakerDiarizationDownloadProgress = nil
        speakerDiarizationModelTask = nil
        activeSpeakerDiarizationModelTaskID = nil
        refreshSpeakerDiarizationModelState()
        if let errorMessage {
            modelManagementState.applySpeakerDiarizationDownloadFailure(
                message: errorMessage,
                modelIsValidAfterFailure: modelManagementState.isSpeakerDiarizationModelReady,
                modelExists: speakerModelRootURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
                updateIsRequired: speakerDiarizationModelManifestVersion < SpeakerDiarizationModelStore.manifestVersion
            )
        } else if showSuccessMessage {
            showUserMessage(
                .success,
                title: "Speaker Model Ready",
                detail: modelManagementState.formattedSpeakerDiarizationModelSize
            )
        }
    }

    private func commitSpeakerDiarizationModelDownload(
        stagedRootURL: URL,
        destinationRootURL: URL,
        operationID: UUID,
        expectedFileSHA256: [String: String] = SpeakerDiarizationModelStore.requiredFileSHA256
    ) throws {
        guard canCommitSpeakerDiarizationModelDownload(operationID: operationID) else {
            throw CancellationError()
        }

        try SpeakerDiarizationModelStore.installValidatedModel(
            from: stagedRootURL,
            to: destinationRootURL,
            expectedFileSHA256: expectedFileSHA256
        )
        speakerModelIntegrityFailure = nil
        modelManagementState.speakerDiarizationModelState = .loading
        modelManagementState.speakerDiarizationModelProgress = nil
    }

    private func canCommitSpeakerDiarizationModelDownload(operationID: UUID) -> Bool {
        guard activeSpeakerDiarizationModelTaskID == operationID,
              let task = speakerDiarizationModelTask,
              !task.isCancelled,
              modelManagementState.speakerDiarizationModelState != .unloading else {
            return false
        }
        return speakerDiarizationDownloadProgress?.isCancelled != true
    }

    func repairDefaultSpeakerDiarizationModel() {
        prepareDefaultSpeakerDiarizationModelIfNeeded(
            forceRepair: true,
            showSuccessMessage: true
        )
    }

    private func updateSpeakerDiarizationDownloadProgress(
        _ progress: Progress,
        operationID: UUID
    ) {
        guard activeSpeakerDiarizationModelTaskID == operationID,
              modelManagementState.speakerDiarizationModelState == .downloading else { return }
        speakerDiarizationDownloadProgress = progress
        modelManagementState.applySpeakerDiarizationDownloadProgress(progress)
    }

    func cancelDefaultSpeakerDiarizationModelDownload() {
        guard let task = speakerDiarizationModelTask else { return }
        speakerDiarizationDownloadProgress?.cancel()
        speakerDiarizationDownloadProgress = nil
        task.cancel()
        modelManagementState.speakerDiarizationModelState = .unloading
        modelManagementState.speakerDiarizationModelProgress = nil
        modelManagementState.speakerDiarizationModelError = "Cancelling download..."
    }

    // MARK: - 모델 다운로드 관리

    /// 모델 다운로드
    func downloadModel(_ model: String) {
        guard modelManagementState.canStartDownload(model: model) else {
            showUserMessage(.warning, title: "Download Unavailable")
            return
        }

        modelManagementState.beginDownloadBatchIfIdle()
        modelManagementState.trackDownloadRequest(model)

        if !modelManagementState.hasAvailableDownloadSlot {
            modelManagementState.queuedDownloadModels.append(model)
            modelManagementState.downloadProgress[model] = 0.0
            modelManagementState.downloadErrors.removeValue(forKey: model)
            showUserMessage(
                .info,
                title: "Download Queued",
                detail: modelManagementState.displayName(for: model)
            )
            return
        }

        startModelDownload(model)
    }

    private func startNextQueuedDownloadIfPossible() {
        while modelManagementState.hasAvailableDownloadSlot,
              !modelManagementState.queuedDownloadModels.isEmpty {
            let nextModel = modelManagementState.queuedDownloadModels.removeFirst()
            startModelDownload(nextModel)
        }
    }

    private func updateDownloadActivityState() {
        modelManagementState.isDownloading = modelManagementState.hasVisibleDownloadActivity
        modelManagementState.clearDownloadBatchIfIdle()
    }

    private func estimatedDownloadSize(for model: String) -> Int64 {
        max(
            modelManagementState.downloadDisplaySize(for: model),
            ModelCatalogService.estimatedDownloadSize(for: model)
        )
    }

    private func estimatedRequiredDownloadSpace(for model: String) -> Int64 {
        Int64(Double(estimatedDownloadSize(for: model)) * 1.2)
    }

    private func estimatedRemainingDownloadSpaceForOtherActiveDownloads(
        excluding model: String
    ) -> Int64 {
        modelManagementState.currentDownloadingModels
            .filter { $0 != model }
            .reduce(Int64(0)) { total, activeModel in
                let remainingProgress = 1.0 - Double(
                    modelManagementState.downloadProgressValue(for: activeModel)
                )
                let remainingSize = Double(estimatedDownloadSize(for: activeModel)) *
                    max(remainingProgress, 0)
                return total + Int64(remainingSize * 1.2)
            }
    }

    private func startModelDownload(_ model: String) {
        guard modelDownloadTasks[model] == nil,
              modelDownloadOperationIDs[model] == nil else { return }

        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .first else {
            print("Document directory not found")
            modelManagementState.untrackDownloadRequest(model)
            updateDownloadActivityState()
            showUserMessage(.error, title: "Download Failed", detail: "Document directory not found.")
            return
        }

        // 다운로드 상태 업데이트
        modelManagementState.trackDownloadRequest(model)
        modelManagementState.currentDownloadingModels.insert(model)
        modelManagementState.isDownloading = true
        modelManagementState.downloadProgress[model] = 0.0
        modelManagementState.downloadErrors.removeValue(forKey: model)
        modelDownloadProgressObjects.removeValue(forKey: model)
        modelDownloadLastProgressCallbackTime.removeValue(forKey: model)
        modelDownloadLastProgressUIUpdateTime.removeValue(forKey: model)
        modelDownloadCancellationErrors.removeValue(forKey: model)

        let repoName = repoName
        let operationID = UUID()
        modelDownloadOperationIDs[model] = operationID
        let estimatedSize = estimatedDownloadSize(for: model)
        let requiredSpace = estimatedRequiredDownloadSpace(for: model)
        let reservedSpaceForOtherDownloads =
            estimatedRemainingDownloadSpaceForOtherActiveDownloads(excluding: model)
        let localModelPath = modelManagementState.localModelPath

        let task = Task.detached(priority: .background) { [weak self] in
            // Only remove a folder created by this attempt. A retry may reuse
            // partial files, and a catalog refresh may not have finished yet.
            let target = try? ModelCatalogService.modelFolderURL(for: model, in: localModelPath)
            let canRemovePartial = target.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
            do {
                let resourceValues = try documents
                    .resourceValues(forKeys: [.volumeAvailableCapacityKey])
                guard let availableSpace = resourceValues.volumeAvailableCapacity else {
                    await MainActor.run { [weak self] in
                        self?.finishModelDownloadFailure(
                            model,
                            operationID: operationID,
                            message: "Cannot check disk space."
                        )
                    }
                    return
                }

                let totalRequiredSpace = requiredSpace + reservedSpaceForOtherDownloads

                if availableSpace < totalRequiredSpace {
                    let availableGB = Double(availableSpace) / 1_000_000_000.0
                    let requiredGB = Double(totalRequiredSpace) / 1_000_000_000.0
                    let errorMessage = String(
                        format: "Insufficient disk space. Required: %.1f GB, Available: %.1f GB",
                        requiredGB,
                        availableGB
                    )
                    await MainActor.run { [weak self] in
                        self?.finishModelDownloadFailure(
                            model,
                            operationID: operationID,
                            message: errorMessage
                        )
                    }
                    return
                }

                let progressUpdateInterval: TimeInterval = 0.5

                let modelFolder = try await Self.downloadModelFiles(
                    variant: model,
                    from: repoName,
                    localModelPath: localModelPath,
                    progressCallback: { [weak self] progress in
                        // Progress 콜백 활동 기록 (모든 콜백에서 기록)
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.modelDownloadOperationIDs[model] == operationID else { return }
                            self.modelDownloadLastProgressCallbackTime[model] = Date()

                            // Progress 객체 저장 (처음 한 번만)
                            if self.modelDownloadProgressObjects[model] == nil {
                                self.modelDownloadProgressObjects[model] = progress
                                print("Progress object stored: \(model)")
                            }

                            // 진행률 업데이트 최적화
                            let currentTime = Date()
                            let lastUpdateTime = self.modelDownloadLastProgressUIUpdateTime[model]
                                ?? .distantPast
                            guard currentTime
                                .timeIntervalSince(lastUpdateTime) >= progressUpdateInterval else {
                                return
                            }
                            self.modelDownloadLastProgressUIUpdateTime[model] = currentTime

                            // 취소 중인 상태라면 UI 업데이트 건너뛰기
                            if self.modelManagementState.cancellingModels.contains(model) {
                                print("Cancelling - skipping UI update: \(model)")
                                return
                            }

                            // 다운로드 중이 아니면 종료
                            guard self.modelManagementState.currentDownloadingModels
                                .contains(model) else {
                                return
                            }

                            self.modelManagementState
                                .downloadProgress[model] = Float(progress.fractionCompleted)

                            // 다운로드 중 디스크 공간 재확인 (50% 이상 다운로드된 경우에만)
                            if progress.fractionCompleted > 0.5 {
                                if let resourceValues = try? documents
                                    .resourceValues(forKeys: [.volumeAvailableCapacityKey]),
                                    let currentSpace = resourceValues.volumeAvailableCapacity,
                                    currentSpace <
                                    Int64(
                                        Double(estimatedSize) *
                                            max(1.0 - progress.fractionCompleted, 0) *
                                            1.2
                                    ) +
                                    self.estimatedRemainingDownloadSpaceForOtherActiveDownloads(
                                        excluding: model
                                    ) {
                                    self.requestModelDownloadCancellation(
                                        model,
                                        errorMessage: "Disk space became insufficient during download"
                                    )
                                    return
                                }
                            }
                        }
                    }
                )

                // 작업이 취소되었는지 확인
                if Task.isCancelled {
                    throw CancellationError()
                }

                guard ModelCatalogService.hasModelComponents(at: modelFolder) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let actualSize = ModelCatalogService.folderSize(url: modelFolder)
                try Task.checkCancellation()

                let didCommit = await MainActor.run { [weak self] in
                    guard let self,
                          self.canCommitModelDownload(model, operationID: operationID) else {
                        return false
                    }
                    self.modelManagementState.currentDownloadingModels.remove(model)
                    self.modelManagementState.cancellingModels.remove(model)
                    self.modelManagementState.downloadProgress[model] = 1.0
                    self.modelDownloadTasks[model] = nil
                    self.modelDownloadOperationIDs.removeValue(forKey: model)
                    self.modelDownloadCancellationErrors.removeValue(forKey: model)
                    self.modelDownloadProgressObjects.removeValue(forKey: model)
                    self.modelDownloadLastProgressCallbackTime.removeValue(forKey: model)
                    self.modelDownloadLastProgressUIUpdateTime.removeValue(forKey: model)

                    if !self.modelManagementState.localModels.contains(model) {
                        self.modelManagementState.localModels.append(model)
                    }

                    self.modelManagementState.modelSizes[model] = actualSize
                    self.modelManagementState.modelSizeSources[model] = .local

                    self.showUserMessage(
                        .success,
                        title: "Model Downloaded",
                        detail: self.modelManagementState.displayName(for: model)
                    )
                    self.startNextQueuedDownloadIfPossible()
                    self.updateDownloadActivityState()
                    self.loadPendingModelIfReady()
                    return true
                }
                guard didCommit else { throw CancellationError() }

            } catch is CancellationError {
                print("Model download cancelled: \(model)")
                let ownsOperation = await MainActor.run { [weak self] in
                    self?.modelDownloadOperationIDs[model] == operationID
                }
                if ownsOperation && canRemovePartial {
                    Self.cleanupPartialDownload(model, localModelPath: localModelPath)
                }
                await MainActor.run { [weak self] in
                    self?.finishModelDownloadCancellation(model, operationID: operationID)
                }
            } catch {
                print("Model download failed: \(error.localizedDescription)")
                let ownsOperation = await MainActor.run { [weak self] in
                    self?.modelDownloadOperationIDs[model] == operationID
                }
                if ownsOperation && canRemovePartial {
                    Self.cleanupPartialDownload(model, localModelPath: localModelPath)
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if self.modelManagementState.cancellingModels.contains(model) {
                        self.finishModelDownloadCancellation(model, operationID: operationID)
                    } else {
                        self.finishModelDownloadFailure(
                            model,
                            operationID: operationID,
                            message: "Download failed: \(error.localizedDescription)",
                            downloadError: DownloadError.from(error)
                        )
                    }
                }
            }
        }

        modelDownloadTasks[model] = task
    }

    private func canCommitModelDownload(_ model: String, operationID: UUID) -> Bool {
        guard modelDownloadOperationIDs[model] == operationID,
              let task = modelDownloadTasks[model],
              !task.isCancelled,
              !modelManagementState.cancellingModels.contains(model) else {
            return false
        }
        return modelDownloadProgressObjects[model]?.isCancelled != true
    }

    private func clearModelDownloadRuntime(_ model: String, operationID: UUID) -> Bool {
        guard modelDownloadOperationIDs[model] == operationID else { return false }

        modelDownloadTasks.removeValue(forKey: model)
        modelDownloadOperationIDs.removeValue(forKey: model)
        modelDownloadProgressObjects.removeValue(forKey: model)
        modelDownloadLastProgressCallbackTime.removeValue(forKey: model)
        modelDownloadLastProgressUIUpdateTime.removeValue(forKey: model)
        modelManagementState.currentDownloadingModels.remove(model)
        modelManagementState.cancellingModels.remove(model)
        modelManagementState.downloadProgress[model] = nil
        modelManagementState.untrackDownloadRequest(model)
        return true
    }

    private func finishModelDownloadCancellation(_ model: String, operationID: UUID) {
        let errorMessage = modelDownloadCancellationErrors[model]
        guard clearModelDownloadRuntime(model, operationID: operationID) else { return }
        modelDownloadCancellationErrors.removeValue(forKey: model)

        if let errorMessage {
            modelManagementState.downloadErrors[model] = errorMessage
            showUserMessage(.error, title: "Download Failed", detail: errorMessage)
        } else {
            modelManagementState.downloadErrors.removeValue(forKey: model)
            showUserMessage(
                .info,
                title: "Download Cancelled",
                detail: modelManagementState.displayName(for: model)
            )
        }
        if pendingModelLoadAfterDownload == model {
            pendingModelLoadAfterDownload = nil
            pendingModelLoadIsRepair = false
        }
        startNextQueuedDownloadIfPossible()
        updateDownloadActivityState()
    }

    private func finishModelDownloadFailure(
        _ model: String,
        operationID: UUID,
        message: String,
        downloadError: DownloadError? = nil
    ) {
        guard clearModelDownloadRuntime(model, operationID: operationID) else { return }
        modelDownloadCancellationErrors.removeValue(forKey: model)
        modelManagementState.downloadErrors[model] = message
        if let downloadError {
            uiState.downloadError = downloadError
            uiState.showDownloadErrorAlert = true
        }
        if pendingModelLoadAfterDownload == model {
            pendingModelLoadAfterDownload = nil
            pendingModelLoadIsRepair = false
        }
        showUserMessage(.error, title: "Download Failed", detail: message)
        startNextQueuedDownloadIfPossible()
        updateDownloadActivityState()
    }

    private nonisolated static func cleanupPartialDownload(
        _ model: String,
        localModelPath: String
    ) {
        // 부분적으로 다운로드된 파일 삭제
        guard let modelFolder = try? ModelCatalogService.modelFolderURL(
            for: model,
            in: localModelPath
        ) else {
            print("Skipped partial download cleanup for unsafe model name: \(model)")
            return
        }

        if FileManager.default.fileExists(atPath: modelFolder.path) {
            do {
                try FileManager.default.removeItem(at: modelFolder)
                print("Partial download file deleted: \(model)")
            } catch {
                print("Failed to delete partial download file: \(error.localizedDescription)")
            }
        }
    }

    /// 다운로드 취소
    func cancelDownload(_ model: String) {
        if let queuedIndex = modelManagementState.queuedDownloadModels.firstIndex(of: model) {
            modelManagementState.queuedDownloadModels.remove(at: queuedIndex)
            modelManagementState.downloadProgress[model] = nil
            modelManagementState.downloadErrors.removeValue(forKey: model)
            modelManagementState.untrackDownloadRequest(model)
            if pendingModelLoadAfterDownload == model {
                pendingModelLoadAfterDownload = nil
                pendingModelLoadIsRepair = false
            }
            updateDownloadActivityState()
            showUserMessage(
                .info,
                title: "Download Cancelled",
                detail: modelManagementState.displayName(for: model)
            )
            return
        }

        requestModelDownloadCancellation(model)
    }

    private nonisolated static func downloadModelFiles(
        variant: String, from repo: String, localModelPath: String, progressCallback: @escaping @Sendable (Progress) -> Void
    ) async throws -> URL {
        if variant == NanoModelStore.id {
            let folder = try ModelCatalogService.modelFolderURL(for: variant, in: localModelPath)
            return try await NanoModelStore.download(to: folder, report: progressCallback)
        }
        return try await WhisperKit.download(variant: variant, from: repo, progressCallback: progressCallback)
    }

    private func requestModelDownloadCancellation(
        _ model: String,
        errorMessage: String? = nil
    ) {
        guard let task = modelDownloadTasks[model],
              modelDownloadOperationIDs[model] != nil,
              !modelManagementState.cancellingModels.contains(model) else { return }

        if let errorMessage {
            modelDownloadCancellationErrors[model] = errorMessage
            modelManagementState.downloadErrors[model] = errorMessage
        }
        modelManagementState.cancellingModels.insert(model)
        modelManagementState.currentDownloadingModels.remove(model)
        modelManagementState.untrackDownloadRequest(model)
        updateDownloadActivityState()

        modelDownloadProgressObjects[model]?.cancel()
        task.cancel()
    }

    // MARK: - 파일 선택 및 처리

    var canImportFiles: Bool {
        !uiState.isFilePickerPresented && uiState.studioImport == nil && !isBatchTranscribing && !audioState.isTranscribing &&
            !isTranscriptionBusy && !isSpeakerDiarizationBusy && !isExporting
    }

    func importSubtitles(from url: URL, operationID requestedID: UUID? = nil) async {
        let operationID = requestedID ?? beginAudioImportOperation()
        guard activeAudioImportID == operationID else { return }
        defer { if activeAudioImportID == operationID { cancelAudioImport() } }
        guard canImportFiles, Self.isLocalFile(url) else { return }
        do {
            let cues = try await CancellableAudioWork.run { try SubtitleImport.read(url) }
            guard activeAudioImportID == operationID, canImportFiles, !Task.isCancelled else { return }
            guard makeCurrentProjectSnapshot() == audioImportSnapshot else {
                showUserMessage(.warning, title: "Import Failed",
                                detail: "The transcript changed during import. Your current work was kept.")
                return
            }
            guard confirmDiscardingUnsavedChanges() else { return }
            resetState()
            clearBatchQueue()
            audioState.audioFileName = url.deletingPathExtension().lastPathComponent
            transcriptionResult = TranscriptionResult(
                text: cues.map(\.text).joined(separator: " "), segments: cues,
                language: selectedLanguage, timings: TranscriptionTimings()
            )
            transcriptionState.confirmedSegments = cues
            transcriptionState.speakerAssignments = Array(repeating: nil, count: cues.count)
            refreshSubtitleQualityIssues()
            uiState.isTranscribingView = true
            beginSubtitleEditing()
        } catch {
            guard activeAudioImportID == operationID, !Task.isCancelled else { return }
            showUserMessage(.error, title: "Import Failed",
                            detail: "Choose a valid UTF-8 SRT or WebVTT file up to 16 MB.")
        }
    }

    func selectFile() {
        selectFile(subtitlesOnly: false)
    }

    func selectFile(subtitlesOnly: Bool) {
        guard let window = NSApp.mainWindow, window.attachedSheet == nil else { return }
        presentImportPanel(on: window, subtitlesOnly: subtitlesOnly)
    }

    func presentImportPanel(on window: NSWindow, subtitlesOnly: Bool) {
        guard canImportFiles else { return }
        uiState.isFilePickerPresented = true
        Task { @MainActor in
            await window.waitForSheetDismissal()
            let urls = window.isVisible ? await chooseFiles(on: window, subtitlesOnly: subtitlesOnly) : []
            uiState.isFilePickerPresented = false
            if !urls.isEmpty { importSelectedFiles(urls) }
        }
    }

    private func chooseFiles(on window: NSWindow, subtitlesOnly: Bool) async -> [URL] {
        let panel = NSOpenPanel()
        let subtitles = [SubtitleFileType.srt.utType, SubtitleFileType.vtt.utType]
        panel.allowedContentTypes = subtitlesOnly ? subtitles : [.audio, .movie] + subtitles
        panel.allowsMultipleSelection = !subtitlesOnly
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : []
    }

    private nonisolated static func isLocalFile(_ url: URL) -> Bool {
        let host = url.host(percentEncoded: false) ?? ""
        return url.isFileURL && (host.isEmpty || host == "localhost")
    }

    func importSelectedFiles(_ urls: [URL]) {
        guard canImportFiles, let first = urls.first else { return }
        guard urls.allSatisfy(Self.isLocalFile) else {
            showUserMessage(.error, title: "Import Failed", detail: "Choose a file on your Mac.")
            return
        }
        let hasSubtitles = urls.contains { url in
            let ext = url.pathExtension.lowercased()
            return ext == "srt" || ext == "vtt"
        }
        if hasSubtitles {
            guard urls.count == 1 else {
                showUserMessage(.error, title: "Import Failed",
                                detail: "Open one subtitle file at a time, separately from audio or video.")
                return
            }
            let operationID = beginAudioImportOperation()
            Task { [weak self] in
                await self?.importSubtitles(from: first, operationID: operationID)
            }
            return
        }
        guard confirmDiscardingUnsavedChanges() else { return }
        let isBatch = urls.count > 1
        if isBatch {
            setBatchQueue(urls, needsSecurityScopedAccess: true)
        } else {
            clearBatchQueue()
        }
        let operationID = beginAudioImportOperation()
        Task { [weak self] in
            await self?.processSelectedFile(
                first, needsSecurityScopedAccess: true,
                batchIndex: isBatch ? 0 : nil, operationID: operationID
            )
        }
    }

    func setBatchQueue(_ urls: [URL], needsSecurityScopedAccess: Bool) {
        invalidateBatchTranscription()
        cancelAudioImport()
        batchQueue = urls.map { url in
            BatchImportItem(
                url: url,
                displayName: url.deletingPathExtension().lastPathComponent,
                needsSecurityScopedAccess: needsSecurityScopedAccess
            )
        }
        currentBatchIndex = batchQueue.isEmpty ? nil : 0
        showUserMessage(
            .success,
            title: "Batch Queue Ready",
            detail: "\(batchQueue.count) files added."
        )
    }

    func clearBatchQueue() {
        invalidateBatchTranscription()
        cancelAudioImport()
        batchQueue = []
        currentBatchIndex = nil
    }

    func loadBatchItem(at index: Int, confirmingChanges: Bool = true) async {
        guard !isBatchTranscribing, batchQueue.indices.contains(index) else { return }
        guard !confirmingChanges || confirmDiscardingUnsavedChanges() else { return }
        let item = batchQueue[index]
        await processSelectedFile(
            item.url,
            needsSecurityScopedAccess: item.needsSecurityScopedAccess,
            batchIndex: index
        )
    }

    func loadNextBatchItem() {
        guard let currentBatchIndex,
              batchQueue.indices.contains(currentBatchIndex + 1) else {
            showUserMessage(.info, title: "End of Batch")
            return
        }

        Task {
            await loadBatchItem(at: currentBatchIndex + 1)
        }
    }

    func loadPreviousBatchItem() {
        guard let currentBatchIndex,
              batchQueue.indices.contains(currentBatchIndex - 1) else {
            showUserMessage(.info, title: "Start of Batch")
            return
        }

        Task {
            await loadBatchItem(at: currentBatchIndex - 1)
        }
    }

    func removeBatchItem(at index: Int) {
        guard batchQueue.indices.contains(index) else { return }
        invalidateBatchTranscription()
        cancelAudioImport()
        batchQueue.remove(at: index)

        if batchQueue.isEmpty {
            currentBatchIndex = nil
        } else if let currentBatchIndex {
            self.currentBatchIndex = min(currentBatchIndex, batchQueue.count - 1)
        }
    }

    private func cancelAudioImport() {
        pendingDrop?.loads.forEach { $0.cancel() }
        pendingDrop = nil
        projectMovieTask?.cancel()
        projectMovieTask = nil
        audioImportTask?.cancel()
        audioImportTask = nil
        activeAudioImportID = nil
        audioImportSnapshot = nil
    }

    func beginAudioImportOperation() -> UUID {
        cancelAudioImport()
        let operationID = UUID()
        activeAudioImportID = operationID
        audioImportSnapshot = makeCurrentProjectSnapshot()
        return operationID
    }

    /// Prepare off-main and publish a complete import only while it still owns the document.
    @discardableResult
    @MainActor
    func processSelectedFile(
        _ selectedFileURL: URL,
        needsSecurityScopedAccess: Bool,
        batchIndex: Int? = nil,
        operationID requestedOperationID: UUID? = nil
    ) async -> Bool {
        let operationID = requestedOperationID ?? beginAudioImportOperation()
        guard activeAudioImportID == operationID else { return false }
        let originalSnapshot = audioImportSnapshot
        let prepare = audioImportPreparer
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try await prepare(selectedFileURL, needsSecurityScopedAccess)
        }
        audioImportTask = task
        defer {
            if activeAudioImportID == operationID {
                activeAudioImportID = nil
                audioImportTask = nil
                audioImportSnapshot = nil
            }
        }
        do {
            let importedAudio = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            var committed = false
            defer {
                if !committed { try? FileManager.default.removeItem(at: importedAudio.localURL) }
            }
            guard activeAudioImportID == operationID, !task.isCancelled, !Task.isCancelled else { return false }
            let audioAsset = AVURLAsset(url: importedAudio.localURL)
            let duration = try? await audioAsset.load(.duration)
            guard activeAudioImportID == operationID, !task.isCancelled, !Task.isCancelled else { return false }
            guard makeCurrentProjectSnapshot() == originalSnapshot else {
                showUserMessage(.warning, title: "Import Failed",
                                detail: "The transcript changed during import. Your current work was kept.")
                return false
            }
            if let batchIndex {
                guard batchQueue.indices.contains(batchIndex),
                      batchQueue[batchIndex].url == selectedFileURL else { return false }
            }

            activeAudioImportID = nil
            audioImportTask = nil
            resetState()
            committed = true
            if let batchIndex { currentBatchIndex = batchIndex }

            // 임시 파일 URL 저장 (나중에 정리용)
            audioState.temporaryAudioURL = importedAudio.localURL
            audioState.audioFileName = importedAudio.displayName
            audioState.waveformSamples = []
            audioState.isWaveformProcessing = true
            normalizedVolumeFactor = 1.0

            // 파일을 임포트한 후 바로 총 재생 시간을 확인하고 업데이트
            do {
                let durationInSeconds = duration.map(CMTimeGetSeconds) ?? 0

                // 재생 시간 업데이트 (재생 시작 전에 미리 설정)
                audioState.totalDuration = durationInSeconds.isFinite ? max(0, durationInSeconds) : 0
                audioPlayer?.currentTime = 0.0
                print("Audio file duration: \(durationInSeconds) seconds")

                // 미리 AVAudioPlayer 생성하여 정보 준비
                let player = try AVAudioPlayer(contentsOf: importedAudio.localURL)
                audioPlayer = player
                audioPlayer?.prepareToPlay() // 버퍼링 미리 수행
                applyVolume()

                // 정확한 재생 시간 재확인
                if audioState.totalDuration == 0 {
                    audioState.totalDuration = player.duration
                }
            } catch {
                print("Audio file info reading error: \(error.localizedDescription)")
            }

            // 파일 URL 저장
            audioState.importedAudioURL = importedAudio.localURL
            audioState.sourceAudioURL = importedAudio.sourceURL
            audioState.sourceAudioBookmarkData = importedAudio.sourceBookmarkData

            if let sidecar = importedAudio.sidecar {
                restoreTranscriptionSidecar(sidecar, sourceURL: importedAudio.sidecarURL)
                let sidecarName = importedAudio.sidecarURL?.lastPathComponent ?? "sidecar"
                showUserMessage(
                    .success,
                    title: "Saved Subtitles Restored",
                    detail: "\(sidecar.segments.count) segment(s) restored from \(sidecarName). " +
                        "Review or transcribe again if the audio changed.",
                    autoDismissAfter: 6.0
                )
            } else if let sidecarRestoreError = importedAudio.sidecarRestoreError {
                showUserMessage(
                    .warning,
                    title: "Sidecar Restore Failed",
                    detail: sidecarRestoreError
                )
            } else {
                showUserMessage(
                    .success,
                    title: "Audio Ready",
                    detail: "\(importedAudio.displayName) is ready to transcribe."
                )
            }

            updateNormalizationFactor(for: importedAudio.localURL)
            startWaveformProcessing(for: importedAudio.localURL)
            return true
        } catch {
            guard activeAudioImportID == operationID,
                  !task.isCancelled, !Task.isCancelled, !(error is CancellationError) else { return false }
            showUserMessage(.error, title: "Import Failed", detail: error.localizedDescription)
            return false
        }
    }

    private func updateNormalizationFactor(for audioURL: URL) {
        normalizationTask?.cancel()
        let taskID = UUID()
        normalizationTaskID = taskID
        normalizationTask = Task { [weak self] in
            let calculationTask = Task.detached(priority: .utility) {
                Self.normalizationFactor(for: audioURL)
            }
            let normalizationFactor = await withTaskCancellationHandler(operation: {
                await calculationTask.value
            }, onCancel: {
                calculationTask.cancel()
            })

            guard let self,
                  !Task.isCancelled,
                  self.normalizationTaskID == taskID,
                  self.audioState.importedAudioURL == audioURL else { return }

            self.normalizedVolumeFactor = normalizationFactor
            self.applyVolume()
            self.clearNormalizationTaskIfCurrent(taskID)
        }
    }

    private func startWaveformProcessing(for url: URL) {
        waveformProcessingTask?.cancel()
        let taskID = UUID()
        waveformProcessingTaskID = taskID
        waveformProcessingTask = Task { [weak self] in
            await self?.processWaveform(for: url)
            await MainActor.run { [weak self] in
                self?.clearWaveformProcessingTaskIfCurrent(taskID)
            }
        }
    }

    private func clearWaveformProcessingTaskIfCurrent(_ taskID: UUID) {
        guard waveformProcessingTaskID == taskID else { return }
        waveformProcessingTask = nil
        waveformProcessingTaskID = nil
    }

    private func clearNormalizationTaskIfCurrent(_ taskID: UUID) {
        guard normalizationTaskID == taskID else { return }
        normalizationTask = nil
        normalizationTaskID = nil
    }

    /// 볼륨 적용 함수
    private func applyVolume() {
        guard let player = audioPlayer else { return }

        // 음소거 상태인 경우
        if isMuted {
            player.volume = 0.0
            return
        }

        // 노멀라이제이션 계수와 사용자 볼륨 설정을 곱해서 적용
        player.volume = normalizedVolumeFactor * Float(audioVolume)
    }

    var canStartBatchTranscription: Bool {
        guard canChangeModel, activeAudioImportID == nil, batchQueue.count > 1,
              let index = currentBatchIndex else { return false }
        return preparedBatchAudio(at: index) != nil
    }

    @discardableResult
    func startBatchTranscription() -> Task<Void, Never>? {
        guard canStartBatchTranscription, let first = currentBatchIndex else { return nil }
        let queue = batchQueue
        let analyzeSpeakers = enableSpeakerDiarization
        batchProgress = BatchTranscriptionProgress(firstIndex: first, total: queue.count - first)
        let task = Task { [weak self] in
            defer { self?.finishBatchTranscription() }
            for index in first ..< queue.count {
                guard !Task.isCancelled,
                      await self?.processBatchItem(
                          queue[index], at: index, needsImport: index != first,
                          analyzeSpeakers: analyzeSpeakers
                      ) == true else { return }
                self?.batchProgress?.saved += 1
            }
        }
        batchTask = task
        return task
    }

    private func finishBatchTranscription() {
        batchTask = nil
        defer { loadPendingModelIfReady() }
        guard let batchProgress else { return }
        if batchProgress.isComplete {
            showUserMessage(.success, title: "Batch Complete")
        } else if Task.isCancelled {
            showUserMessage(.info, title: "Transcription Cancelled")
        } else if uiState.userMessage?.kind != .warning, uiState.userMessage?.kind != .error {
            showUserMessage(.warning, title: "Batch Stopped")
        }
    }

    func cancelBatchTranscription() {
        guard let batchTask else { return }
        batchTask.cancel()
        batchProgress?.isCancelled = true
        cancelActiveSpeakerDiarizationTask()
    }

    private func invalidateBatchTranscription() {
        cancelBatchTranscription()
        batchProgress = nil
    }

    /// 파일 전사 시작
    func transcribeFile(path: String) {
        guard canChangeModel, confirmDiscardingUnsavedChanges() else { return }
        let taskID = prepareFileTranscription()
        transcribeTask = Task { [weak self] in
            _ = await self?.runFileTranscription(path: path, taskID: taskID)
        }
    }

    func transcribeBatchFile(path: String) async -> Bool {
        guard let batchTask, !batchTask.isCancelled else { return false }
        let taskID = prepareFileTranscription()
        // The queue owns the same worker during decoding, not a second detached task.
        transcribeTask = batchTask
        return await runFileTranscription(path: path, taskID: taskID)
    }

    private func prepareFileTranscription() -> UUID {
        resetState(preservingImportedAudio: true)
        stopImportedAudio()
        whisperKit?.audioProcessor = AudioProcessor()
        let taskID = UUID()
        activeTranscribeTaskID = taskID
        audioState.isTranscribing = true
        return taskID
    }

    private func runFileTranscription(path: String, taskID: UUID) async -> Bool {
        defer {
            if activeTranscribeTaskID == taskID {
                audioState.isTranscribing = false
                transcribeTask = nil
                activeTranscribeTaskID = nil
                loadPendingModelIfReady()
            }
        }
        guard !Task.isCancelled, activeTranscribeTaskID == taskID else { return false }
        showUserMessage(.info, title: "Transcribing", detail: audioState.audioFileName)
        do {
            try await transcribeCurrentFile(path: path)
            try Task.checkCancellation()
            return activeTranscribeTaskID == taskID
        } catch is CancellationError {
            if activeTranscribeTaskID == taskID, !isBatchTranscribing {
                showUserMessage(.info, title: "Transcription Cancelled")
            }
        } catch {
            if activeTranscribeTaskID == taskID, !Task.isCancelled {
                showUserMessage(.error, title: "Transcription Failed", detail: error.localizedDescription)
            }
        }
        return false
    }

    /// 오디오 파일 전사 진행
    func transcribeCurrentFile(path: String) async throws {
        let transcription = try await recognizeFile(path: path)
        try Task.checkCancellation()
        if isBatchTranscribing, transcription?.segments.contains(where: {
            $0.text.contains { !$0.isWhitespace }
        }) != true {
            transcriptionState.currentText = ""
            showUserMessage(.warning, title: "Batch Stopped", detail: "No subtitles are ready.")
            return
        }
        let shouldRunSpeakerDiarization = enableSpeakerDiarization &&
            isSpeakerDiarizationAvailable &&
            (transcription?.segments.isEmpty == false)

        transcriptionState.currentText = ""
        transcriptionResult = transcription
        if let segments = transcription?.segments {
            transcriptionState.tokensPerSecond = transcription?.timings.tokensPerSecond ?? 0
            transcriptionState.effectiveRealTimeFactor = transcription?.timings.realTimeFactor ?? 0
            transcriptionState.effectiveSpeedFactor = transcription?.timings.speedFactor ?? 0
            transcriptionState
                .currentEncodingLoops = Int(transcription?.timings.totalEncodingRuns ?? 0)
            transcriptionState.firstTokenTime = transcription?.timings.firstTokenTime ?? 0
            transcriptionState.modelLoadingTime = transcription?.timings.modelLoading ?? 0
            transcriptionState.pipelineStart = transcription?.timings.pipelineStart ?? 0
            transcriptionState.currentLag = transcription?.timings.decodingLoop ?? 0
            transcriptionState.confirmedSegments = segments
            transcriptionState.speakerAssignments = Array(repeating: nil, count: segments.count)
            transcriptionState.speakerNames = [:]
            transcriptionState.speakerDiarization = SpeakerDiarizationState()
            transcriptionState.speakerAnalysis = nil
            speakerReanalysisBackup = nil
            uiState.isSubtitleEditing = false
            refreshSubtitleQualityIssues()
            if !isBatchTranscribing {
                showUserMessage(
                    .success,
                    title: "Transcription Complete",
                    detail: "\(segments.count) segments are ready to edit and export."
                )
            }
            audioState.isTranscribing = false
        }

        try Task.checkCancellation()
        if shouldRunSpeakerDiarization {
            await runSpeakerDiarizationIfEnabled(path: path)
        }
    }

    private func runSpeakerDiarizationIfEnabled(path: String) async {
        guard let task = analyzeSpeakers(path: path) else { return }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @discardableResult
    func beginSpeakerDiarization(
        audioSamplesProvider: @escaping @Sendable () async throws -> [Float]
    ) -> Task<Void, Never>? {
        guard enableSpeakerDiarization,
              isSpeakerDiarizationAvailable,
              !transcriptionState.confirmedSegments.isEmpty else { return nil }

        guard !isSpeakerDiarizationBusy else { return nil }
        guard let modelRoot = speakerModelRootURL else { return nil }
        if speakerAnalyzer == nil { refreshSpeakerDiarizationModelState() }
        guard isSpeakerDiarizationAvailable else {
            showUserMessage(.warning, title: "Speaker Analysis Skipped", detail: "Speaker model is not ready.")
            return nil
        }

        let service = SpeakerDiarizationService(modelRootURL: modelRoot)
        let analyze: SpeakerAnalyzer = speakerAnalyzer ?? { samples, count, progress in
            try await service.diarize(audioSamples: samples, expectedSpeakerCount: count, progressHandler: progress)
        }
        let expectedSpeakerCount = speakerDiarizationExpectedSpeakerCount()
        let originalSnapshot = makeCurrentProjectSnapshot()
        let segments = transcriptionState.confirmedSegments
        let previousStatus = transcriptionState.speakerDiarization
        previousSpeakerDiarizationStatus = previousStatus
        let operationID = UUID()
        activeSpeakerDiarizationTaskID = operationID
        transcriptionState.speakerDiarization.isRunning = true
        transcriptionState.speakerDiarization.isCancelling = false
        transcriptionState.speakerDiarization.phase = .preparingAudio
        transcriptionState.speakerDiarization.errorMessage = nil
        showUserMessage(.info, title: "Analyzing Speakers", detail: audioState.audioFileName)

        let task = Task { [weak self] in
            defer {
                if self?.activeSpeakerDiarizationTaskID == operationID {
                    self?.transcriptionState.speakerDiarization.isRunning = false
                    self?.transcriptionState.speakerDiarization.isCancelling = false
                    self?.speakerDiarizationTask = nil
                    self?.activeSpeakerDiarizationTaskID = nil
                    self?.previousSpeakerDiarizationStatus = nil
                    self?.loadPendingModelIfReady()
                }
            }

            do {
                let audioSamples = try await audioSamplesProvider()
                try Task.checkCancellation()
                self?.transcriptionState.speakerDiarization.phase = .analyzing
                let timeline = try await analyze(audioSamples, expectedSpeakerCount) { [weak self] progress in
                    guard progress.fractionCompleted.isFinite, progress.fractionCompleted >= 1 else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.activeSpeakerDiarizationTaskID == operationID,
                              !self.transcriptionState.speakerDiarization.isCancelling else { return }
                        self.transcriptionState.speakerDiarization.phase = .finalizing
                    }
                }
                try Task.checkCancellation()
                self?.transcriptionState.speakerDiarization.phase = .finalizing
                self?.publishSpeakerDiarizationResult(
                    timeline, segments: segments, originalSnapshot: originalSnapshot,
                    operationID: operationID, previousStatus: previousStatus
                )
            } catch is CancellationError {
                guard self?.activeSpeakerDiarizationTaskID == operationID,
                      self?.makeCurrentProjectSnapshot() == originalSnapshot else { return }
                self?.transcriptionState.speakerDiarization = self?.previousSpeakerDiarizationStatus ?? previousStatus
            } catch {
                guard let self, self.activeSpeakerDiarizationTaskID == operationID,
                      self.makeCurrentProjectSnapshot() == originalSnapshot else { return }
                self.transcriptionState.speakerDiarization = self.previousSpeakerDiarizationStatus ?? previousStatus
                guard !Task.isCancelled else { return }
                var detail: String? = error.localizedDescription
                if case let .modelUnavailable(failure) = error as? SpeakerDiarizationServiceError {
                    if failure.rootURL == modelRoot, let remainingFailure = failure.remainingFailure {
                        self.speakerModelIntegrityFailure = remainingFailure
                        self.refreshSpeakerDiarizationModelState()
                    } else {
                        detail = nil
                    }
                }
                self.transcriptionState.speakerDiarization.errorMessage = detail
                self.showUserMessage(
                    .warning,
                    title: "Speaker Analysis Failed",
                    detail: detail
                )
            }
        }
        speakerDiarizationTask = task
        return task
    }

    private func publishSpeakerDiarizationResult(
        _ timelineSegments: [SpeakerTimelineSegment],
        segments: [TranscriptionSegment],
        originalSnapshot: ProjectSnapshot?,
        operationID: UUID,
        previousStatus: SpeakerDiarizationState
    ) {
        guard activeSpeakerDiarizationTaskID == operationID,
              enableSpeakerDiarization else { return }
        guard makeCurrentProjectSnapshot() == originalSnapshot else {
            let detail = "The transcript changed during speaker analysis. Previous speaker labels were kept."
            transcriptionState.speakerDiarization = previousSpeakerDiarizationStatus ?? previousStatus
            transcriptionState.speakerDiarization.errorMessage = detail
            showUserMessage(.warning, title: "Speaker Analysis Skipped", detail: detail)
            return
        }
        guard !timelineSegments.isEmpty,
              timelineSegments.allSatisfy({ Self.normalizedSpeakerID($0.speakerID) != nil }) else {
            let detail = timelineSegments.isEmpty ? "No speakers detected." :
                "Too many speakers detected. Previous speaker labels were kept."
            transcriptionState.speakerDiarization = previousSpeakerDiarizationStatus ?? previousStatus
            transcriptionState.speakerDiarization.errorMessage = detail
            showUserMessage(.warning, title: "Speaker Analysis Skipped", detail: detail)
            return
        }

        let assignments = SpeakerAssignmentMapper.assignments(
            for: segments,
            from: timelineSegments
        )
        let names = SpeakerAssignmentMapper.reconciledNames(
            from: transcriptionState.speakerAssignments,
            names: transcriptionState.speakerNames,
            to: assignments
        )
        let namesNeedReview = names.count < transcriptionState.speakerNames.count
        let before = makeSubtitleEditSnapshot(speakerStatus: previousStatus)
        let hadPreviousResult = hasSpeakerReviewContext
        registerSubtitleUndo(speakerStatus: previousStatus)
        let speakerCount = Set(timelineSegments.map(\.speakerID)).count
        transcriptionState.speakerAssignments = assignments
        transcriptionState.speakerNames = names
        transcriptionState.speakerAnalysis = SpeakerAnalysisRecord(
            timeline: timelineSegments,
            requestedSpeakerCount: speakerDiarizationExpectedSpeakerCount()
        )
        transcriptionState.speakerDiarization = SpeakerDiarizationState(
            isRunning: false,
            detectedSpeakerCount: speakerCount,
            errorMessage: namesNeedReview ? "Speaker names need review after reanalysis." : nil
        )
        speakerReanalysisBackup = hadPreviousResult ? (before, makeSubtitleEditSnapshot()) : nil
        refreshSubtitleQualityIssues()

        let assignedCount = assignments.compactMap { $0 }.count
        showUserMessage(
            speakerCount > 0 ? .success : .warning,
            title: speakerCount > 0 ? "Speakers Ready" : "No Speakers Detected",
            detail: speakerCount > 0
                ? "\(speakerCount) speaker(s), \(assignedCount) labeled segment(s)."
                : nil
        )
    }

    private struct SubtitleEditSnapshot {
        let segments: [TranscriptionSegment]
        let assignments: [SpeakerSegmentAssignment?]
        let names: [Int: String]
        let analysis: SpeakerAnalysisRecord?
        let status: SpeakerDiarizationState
        let focusedIndex: Int?
    }

    private func makeSubtitleEditSnapshot(
        speakerStatus: SpeakerDiarizationState? = nil
    ) -> SubtitleEditSnapshot {
        var status = speakerStatus ??
            (isSpeakerDiarizationBusy ? previousSpeakerDiarizationStatus : nil) ??
            transcriptionState.speakerDiarization
        status.isRunning = false
        status.isCancelling = false
        return SubtitleEditSnapshot(
            segments: transcriptionState.confirmedSegments,
            assignments: transcriptionState.speakerAssignments,
            names: transcriptionState.speakerNames,
            analysis: transcriptionState.speakerAnalysis,
            status: status,
            focusedIndex: validSubtitleFocus
        )
    }

    private func registerSubtitleUndo(speakerStatus: SpeakerDiarizationState? = nil) {
        guard let subtitleUndoManager else { return }
        let snapshot = makeSubtitleEditSnapshot(speakerStatus: speakerStatus)
        subtitleUndoManager.registerUndo(withTarget: self) { target in
            target.restoreSubtitleEdit(snapshot)
        }
    }

    private func restoreSubtitleEdit(_ snapshot: SubtitleEditSnapshot) {
        registerSubtitleUndo()
        transcriptionState.confirmedSegments = snapshot.segments
        transcriptionState.speakerAssignments = snapshot.assignments
        transcriptionState.speakerNames = snapshot.names
        transcriptionState.speakerAnalysis = snapshot.analysis
        if isSpeakerDiarizationBusy {
            previousSpeakerDiarizationStatus = snapshot.status
            transcriptionState.speakerDiarization.detectedSpeakerCount = snapshot.status.detectedSpeakerCount
            transcriptionState.speakerDiarization.errorMessage = snapshot.status.errorMessage
        } else {
            transcriptionState.speakerDiarization = snapshot.status
        }
        transcriptionResult?.segments = snapshot.segments
        transcriptionResult?.text = snapshot.segments.map(\.text).joined(separator: " ")
        uiState.focusedSubtitleSegmentIndex = snapshot.focusedIndex
        refreshSubtitleQualityIssues()
    }

    func updateTranscriptionSegmentText(at index: Int, text: String, continuingComposition: Bool = false) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        var cue = transcriptionState.confirmedSegments[index]
        guard cue.text != text else { return }
        cue.text = text
        cue.words = nil
        replaceSubtitleText(at: index, with: cue, recordUndo: !continuingComposition)
    }

    private func replaceSubtitleText(at index: Int, with cue: TranscriptionSegment, recordUndo: Bool = true) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        // Unlike a structural edit, typing only needs the previous cue (including its word timings).
        if recordUndo, let subtitleUndoManager {
            let previous = transcriptionState.confirmedSegments[index]
            subtitleUndoManager.registerUndo(withTarget: self) { target in
                target.replaceSubtitleText(at: index, with: previous)
                target.uiState.focusedSubtitleSegmentIndex = index
                target.transcriptionResult?.text = target.transcriptionState.confirmedSegments.lazy
                    .map(\.text).joined(separator: " ")
            }
        }
        transcriptionState.confirmedSegments[index] = cue
        transcriptionResult?.segments = transcriptionState.confirmedSegments
        refreshSubtitleQualityIssues()
    }

    func beginSubtitleEditing(at index: Int? = nil) {
        guard !audioState.isTranscribing, !transcriptionState.confirmedSegments.isEmpty else { return }
        if let index, !transcriptionState.confirmedSegments.indices.contains(index) { return }
        if !uiState.isSubtitleEditing { uiState.isSubtitleEditing = true }
        uiState.focusedSubtitleSegmentIndex = index
    }

    func applySubtitleEdits() {
        transcriptionResult?.text = transcriptionState.confirmedSegments
            .map(\.text)
            .joined(separator: " ")
        refreshSubtitleQualityIssues()
        uiState.isSubtitleEditing = false
    }

    @discardableResult
    func refreshSubtitleQualityIssues() -> [SubtitleQualityIssue] {
        var issues = SubtitleQualityChecker.check(segments: transcriptionState.confirmedSegments)
        issues.append(contentsOf: speakerLabelReviewIssues())
        uiState.subtitleQualityIssues = issues
        return issues
    }

    private func speakerLabelReviewIssues() -> [SubtitleQualityIssue] {
        guard hasSpeakerReviewContext,
              !transcriptionState.confirmedSegments.isEmpty else {
            return []
        }

        var issues: [SubtitleQualityIssue] = []
        var defaultNameSpeakerIDs: Set<Int> = []

        for index in transcriptionState.confirmedSegments.indices {
            let segment = transcriptionState.confirmedSegments[index]
            let trimmedText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedText.isEmpty else { continue }
            if let timeline = transcriptionState.speakerAnalysis?.timeline,
               SpeakerAssignmentMapper.speakerIDsNeedingReview(for: segment, from: timeline).count > 1 {
                issues.append(.init(
                    segmentIndex: index,
                    severity: .warning,
                    kind: .mixedSpeakers,
                    message: "Multiple speaker candidates in one subtitle",
                    suggestion: "Listen to this range and split at a speaker change when word timings are available."
                ))
            }

            guard let assignment = speakerAssignment(forSegmentAt: index) else {
                issues.append(.init(
                    segmentIndex: index,
                    severity: .warning,
                    kind: .missingSpeaker,
                    message: "Missing speaker label",
                    suggestion: "Listen to the original audio and assign a speaker if identifiable. Leave uncertain speech unassigned."
                ))
                continue
            }

            let customName = speakerName(for: assignment.speakerID)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if customName.isEmpty,
               !defaultNameSpeakerIDs.contains(assignment.speakerID) {
                defaultNameSpeakerIDs.insert(assignment.speakerID)
                issues.append(.init(
                    segmentIndex: index,
                    severity: .info,
                    kind: .defaultSpeakerName,
                    message: "\(defaultSpeakerName(for: assignment.speakerID)) uses a default name",
                    suggestion: "Rename this speaker if the exported file needs real names."
                ))
            }
        }

        return issues
    }

    func qualityIssues(forSegmentAt index: Int) -> [SubtitleQualityIssue] {
        uiState.subtitleQualityIssues.filter { $0.segmentIndex == index }
    }

    var hasSpeakerReviewContext: Bool {
        transcriptionState.speakerAnalysis != nil ||
            transcriptionState.speakerDiarization.detectedSpeakerCount > 0 ||
            transcriptionState.speakerAssignments.contains { $0 != nil }
    }

    var unassignedSpeakerSegmentCount: Int {
        uiState.subtitleQualityIssues.reduce(0) { $0 + ($1.kind == .missingSpeaker ? 1 : 0) }
    }

    var mixedSpeakerSegmentCount: Int {
        uiState.subtitleQualityIssues.reduce(0) { $0 + ($1.kind == .mixedSpeakers ? 1 : 0) }
    }

    func openSubtitleReview(forExport: Bool = false, filter: SubtitleIssueFilter = .all) {
        guard !isBatchTranscribing, !isExporting, !forExport || canExportTranscription else { return }
        if forExport { exportDraft = storedExportOptions }
        refreshSubtitleQualityIssues()
        uiState.subtitleIssueFilter = filter
        uiState.subtitleReviewIsForExport = forExport
        uiState.showSubtitleReview = true
    }

    var hasManualSpeakerCorrections: Bool {
        if !transcriptionState.speakerNames.isEmpty { return true }
        guard let analysis = transcriptionState.speakerAnalysis else {
            return transcriptionState.speakerAssignments.contains { $0 != nil }
        }
        return transcriptionState.speakerAssignments != SpeakerAssignmentMapper.assignments(
            for: transcriptionState.confirmedSegments, from: analysis.timeline
        )
    }

    var canRestorePreviousSpeakerAnalysis: Bool {
        guard !isSpeakerDiarizationBusy, let backup = speakerReanalysisBackup else { return false }
        return transcriptionState.confirmedSegments == backup.after.segments &&
            transcriptionState.speakerAssignments == backup.after.assignments &&
            transcriptionState.speakerNames == backup.after.names &&
            transcriptionState.speakerAnalysis == backup.after.analysis
    }

    func restorePreviousSpeakerAnalysis() {
        guard canRestorePreviousSpeakerAnalysis, let backup = speakerReanalysisBackup else { return }
        restoreSubtitleEdit(backup.before)
        speakerReanalysisBackup = nil
    }

    func representativeSpeakerRange(for speakerID: Int) -> ClosedRange<Float>? {
        let mixedIndices = Set(uiState.subtitleQualityIssues.lazy
            .filter { $0.kind == .mixedSpeakers }.map(\.segmentIndex))
        let candidates = transcriptionState.confirmedSegments.enumerated().lazy.filter {
            self.speakerAssignment(forSegmentAt: $0.offset)?.speakerID == speakerID &&
                !mixedIndices.contains($0.offset) && $0.element.start.isFinite &&
                $0.element.end.isFinite && $0.element.start >= 0 && $0.element.end > $0.element.start
        }
        guard let turn = candidates.max(by: {
            $0.element.end - $0.element.start < $1.element.end - $1.element.start
        })?.element else { return nil }
        return turn.start ... min(turn.end, turn.start + 8)
    }

    func playRepresentativeSpeaker(_ speakerID: Int) {
        guard let range = representativeSpeakerRange(for: speakerID) else { return }
        playAudioRange(start: range.lowerBound, end: range.upperBound)
    }

    func canSplitAtSpeakerChanges(at index: Int) -> Bool {
        guard transcriptionState.confirmedSegments.indices.contains(index),
              let timeline = transcriptionState.speakerAnalysis?.timeline else { return false }
        return SpeakerAssignmentMapper.splitAtSpeakerChanges(
            transcriptionState.confirmedSegments[index], from: timeline
        ) != nil
    }

    func splitAtSpeakerChanges(at index: Int) {
        guard !isSpeakerDiarizationBusy,
              transcriptionState.confirmedSegments.indices.contains(index),
              let timeline = transcriptionState.speakerAnalysis?.timeline,
              let parts = SpeakerAssignmentMapper.splitAtSpeakerChanges(
                  transcriptionState.confirmedSegments[index], from: timeline
              ) else {
            showUserMessage(.info, title: "Split Unavailable",
                            detail: "Speaker-boundary splitting needs matching word timings. Transcribe again with speaker diarization enabled.")
            return
        }
        let focused = validSubtitleFocus
        registerSubtitleUndo()
        normalizeSpeakerAssignmentCount()
        transcriptionState.confirmedSegments.replaceSubrange(index ... index, with: parts)
        for index in transcriptionState.confirmedSegments.indices {
            transcriptionState.confirmedSegments[index].id = index
        }
        transcriptionState.speakerAssignments.replaceSubrange(
            index ... index, with: SpeakerAssignmentMapper.assignments(for: parts, from: timeline)
        )
        transcriptionResult?.segments = transcriptionState.confirmedSegments
        transcriptionResult?.text = transcriptionState.confirmedSegments.map(\.text).joined(separator: " ")
        uiState.focusedSubtitleSegmentIndex = focused.map { $0 > index ? $0 + parts.count - 1 : $0 } ?? index
        refreshSubtitleQualityIssues()
    }

    func speakerAssignment(forSegmentAt index: Int) -> SpeakerSegmentAssignment? {
        guard transcriptionState.speakerAssignments.indices.contains(index) else { return nil }
        return transcriptionState.speakerAssignments[index]
    }

    func speakerDiarizationExpectedSpeakerCount() -> Int? {
        let clampedCount = min(max(speakerDiarizationSpeakerCount, 0), 8)
        return clampedCount > 0 ? clampedCount : nil
    }


    func speakerCountOptionTitleKey(for count: Int) -> LocalizedStringKey {
        guard count == 0 else { return LocalizedStringKey(String(count)) }
        return "Auto"
    }

    func availableSpeakerIDs() -> [Int] {
        var ids = Set(transcriptionState.speakerAssignments.lazy.compactMap { Self.normalizedSpeakerID($0?.speakerID) })
        for turn in transcriptionState.speakerAnalysis?.timeline ?? [] {
            if let id = Self.normalizedSpeakerID(turn.speakerID) { ids.insert(id) }
        }
        for id in transcriptionState.speakerNames.keys {
            if let id = Self.normalizedSpeakerID(id) { ids.insert(id) }
        }
        if transcriptionState.speakerAnalysis == nil {
            for id in 0 ..< (speakerDiarizationExpectedSpeakerCount() ?? 0) { ids.insert(id) }
        }
        return ids.sorted()
    }

    func defaultSpeakerName(for speakerID: Int) -> String {
        "Speaker \(speakerID + 1)"
    }

    func speakerName(for speakerID: Int) -> String {
        transcriptionState.speakerNames[speakerID] ?? ""
    }

    func speakerDisplayName(for speakerID: Int) -> String {
        let customName = transcriptionState.speakerNames[speakerID]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (customName?.isEmpty == false ? customName : nil) ??
            defaultSpeakerName(for: speakerID)
    }

    func speakerDisplayName(for assignment: SpeakerSegmentAssignment?) -> String? {
        assignment.map { speakerDisplayName(for: $0.speakerID) }
    }

    func restoreTranscriptionSidecar(
        _ sidecar: CaptionMateSidecar,
        sourceURL _: URL? = nil
    ) {
        cancelActiveSpeakerDiarizationTask()
        subtitleUndoManager?.removeAllActions(withTarget: self)
        speakerReanalysisBackup = nil
        uiState.showSpeakerReanalysisConfirmation = false
        let restoredSegments = sidecar.segments.map { segment in
            TranscriptionSegment(
                start: segment.start,
                end: segment.end,
                text: segment.text,
                words: segment.words
            )
        }
        let language = sidecar.language.isEmpty ? selectedLanguage : sidecar.language

        transcriptionResult = TranscriptionResult(
            text: restoredSegments.map(\.text).joined(separator: " "),
            segments: restoredSegments,
            language: language,
            timings: TranscriptionTimings()
        )
        transcriptionState.currentText = ""
        transcriptionState.confirmedSegments = restoredSegments
        uiState.isSubtitleEditing = false
        transcriptionState.speakerAssignments = sidecar.segments.map { segment in
            Self.normalizedSpeakerID(segment.speakerID).map(SpeakerSegmentAssignment.init)
        }
        var restoredSpeakerNames: [Int: String] = [:]
        for (key, value) in sidecar.speakerNames.sorted(by: { $0.key < $1.key }) {
            guard let speakerID = Self.normalizedSpeakerID(Int(key)) else { continue }
            if restoredSpeakerNames[speakerID] == nil || key == String(speakerID) {
                restoredSpeakerNames[speakerID] = value
            }
        }
        transcriptionState.speakerNames = restoredSpeakerNames
        if let record = sidecar.speakerAnalysis {
            let timeline = record.timeline.filter {
                Self.normalizedSpeakerID($0.speakerID) != nil &&
                    $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start
            }
            let count = record.requestedSpeakerCount.flatMap { (1 ... 8).contains($0) ? $0 : nil }
            transcriptionState.speakerAnalysis = timeline.isEmpty ? nil :
                SpeakerAnalysisRecord(timeline: timeline, requestedSpeakerCount: count)
        } else {
            transcriptionState.speakerAnalysis = nil
        }

        let preset = SubtitleExportPreset(rawValue: sidecar.exportSettings.selectedExportPreset)
        if let preset {
            selectedExportPreset = preset
        }
        frameRate = sidecar.exportSettings.frameRate
        includeSpeakerLabelsInExport = sidecar.exportSettings.includeSpeakerLabelsInExport

        let restoredSpeakerCount = min(max(sidecar.exportSettings.speakerDiarizationSpeakerCount, 0), 8)
        speakerDiarizationSpeakerCount = restoredSpeakerCount
        let restoredSpeakerIDs = Set(
            transcriptionState.speakerAssignments.compactMap { $0?.speakerID } +
                (transcriptionState.speakerAnalysis?.timeline.map(\.speakerID) ?? [])
        )
        let detectedCount = restoredSpeakerIDs.count
        transcriptionState.speakerDiarization = SpeakerDiarizationState(
            detectedSpeakerCount: detectedCount
        )
        if detectedCount > 0 {
            enableSpeakerDiarization = true
        }

        uiState.isTranscribingView = !restoredSegments.isEmpty
        refreshSubtitleQualityIssues()
    }

    private static func normalizedSpeakerID(_ speakerID: Int?) -> Int? {
        guard let speakerID,
              supportedSpeakerIDRange.contains(speakerID) else {
            return nil
        }
        return speakerID
    }

    func setSpeakerName(_ name: String, for speakerID: Int) {
        guard Self.normalizedSpeakerID(speakerID) != nil else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard speakerName(for: speakerID) != trimmedName else { return }
        registerSubtitleUndo()
        if trimmedName.isEmpty {
            transcriptionState.speakerNames.removeValue(forKey: speakerID)
        } else {
            transcriptionState.speakerNames[speakerID] = trimmedName
        }
        refreshSubtitleQualityIssues()
    }

    func setSpeakerAssignment(at index: Int, speakerID: Int?) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        guard speakerID == nil || Self.normalizedSpeakerID(speakerID) != nil else { return }
        guard speakerAssignment(forSegmentAt: index)?.speakerID != speakerID else { return }
        registerSubtitleUndo()
        normalizeSpeakerAssignmentCount()
        transcriptionState.speakerAssignments[index] = speakerID.map(SpeakerSegmentAssignment.init)
        refreshSubtitleQualityIssues()
    }

    func setSpeakerDiarizationEnabled(_ enabled: Bool) {
        if enabled {
            guard isSpeakerDiarizationAvailable else {
                enableSpeakerDiarization = false
                let detail = modelManagementState.isSpeakerDiarizationModelPreparing
                    ? "Speaker model is still preparing."
                    : (modelManagementState.speakerDiarizationModelError ??
                        "Speaker model is not ready.")
                showUserMessage(
                    .warning,
                    title: "Speaker Analysis Unavailable",
                    detail: detail
                )
                refreshSubtitleQualityIssues()
                return
            }

            enableSpeakerDiarization = true
        } else {
            enableSpeakerDiarization = false
            cancelActiveSpeakerDiarizationTask()
            if !isSpeakerDiarizationBusy {
                transcriptionState.speakerDiarization = SpeakerDiarizationState(
                    detectedSpeakerCount: transcriptionState.speakerDiarization.detectedSpeakerCount
                )
            }
        }
        refreshSubtitleQualityIssues()
    }

    @discardableResult
    func reanalyzeSpeakersForCurrentAudio(
        replacingManualCorrections: Bool = false
    ) -> Task<Void, Never>? {
        guard !transcriptionState.confirmedSegments.isEmpty else {
            showUserMessage(.warning, title: "Speaker Analysis Unavailable", detail: "No subtitles are ready.")
            return nil
        }

        guard let audioURL = audioState.importedAudioURL else {
            showUserMessage(.warning, title: "Speaker Analysis Unavailable", detail: "No imported audio file.")
            return nil
        }

        guard !isSpeakerDiarizationBusy else { return nil }

        guard isSpeakerDiarizationAvailable else {
            let detail = modelManagementState.isSpeakerDiarizationModelPreparing
                ? "Speaker model is still preparing."
                : (modelManagementState.speakerDiarizationModelError ??
                    "Speaker model is not ready.")
            showUserMessage(.warning, title: "Speaker Analysis Unavailable", detail: detail)
            return nil
        }
        if hasManualSpeakerCorrections, !replacingManualCorrections {
            uiState.showSpeakerReanalysisConfirmation = true
            return nil
        }
        uiState.showSpeakerReanalysisConfirmation = false

        enableSpeakerDiarization = true

        return analyzeSpeakers(path: audioURL.path)
    }

    private func analyzeSpeakers(path: String) -> Task<Void, Never>? {
        beginSpeakerDiarization {
            try await CancellableAudioWork.run {
                try autoreleasepool {
                    try AudioProcessor.loadAudioAsFloatArray(fromPath: path)
                }
            }
        }
    }

    func cancelSpeakerDiarization() {
        if isBatchTranscribing {
            cancelBatchTranscription()
        } else {
            cancelActiveSpeakerDiarizationTask()
        }
    }

    private var validSubtitleFocus: Int? {
        guard let index = uiState.focusedSubtitleSegmentIndex,
              transcriptionState.confirmedSegments.indices.contains(index) else { return nil }
        return index
    }

    private func prepareSubtitleSearch() -> String {
        if uiState.focusedSubtitleSegmentIndex != nil, validSubtitleFocus == nil {
            uiState.focusedSubtitleSegmentIndex = nil
        }
        return uiState.subtitleSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func nextSubtitleMatch(
        _ query: String,
        includingFocus: Bool
    ) -> (index: Int, range: Range<String.Index>)? {
        let segments = transcriptionState.confirmedSegments
        let start = validSubtitleFocus.map { includingFocus ? $0 : $0 + 1 } ?? 0
        func first(in indices: Range<Int>) -> (Int, Range<String.Index>)? {
            for index in indices {
                if let range = segments[index].text.range(
                    of: query, options: [.caseInsensitive, .diacriticInsensitive]
                ) {
                    return (index, range)
                }
            }
            return nil
        }
        return first(in: start ..< segments.count) ?? first(in: 0 ..< start)
    }

    func subtitleSearchMatchCount() -> Int {
        let query = uiState.subtitleSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return 0 }

        return transcriptionState.confirmedSegments.reduce(0) { count, segment in
            segment.text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) == nil
                ? count
                : count + 1
        }
    }

    func focusNextSubtitleSearchMatch() {
        let query = prepareSubtitleSearch()
        guard !query.isEmpty, !transcriptionState.confirmedSegments.isEmpty else {
            showUserMessage(.warning, title: "Search Unavailable")
            return
        }
        guard let match = nextSubtitleMatch(query, includingFocus: false) else {
            showUserMessage(.info, title: "No Matches")
            return
        }
        uiState.focusedSubtitleSegmentIndex = match.index
    }

    func replaceNextSubtitleMatch() {
        let query = prepareSubtitleSearch()
        guard !query.isEmpty else {
            showUserMessage(.warning, title: "Search Text Required")
            return
        }
        guard let match = nextSubtitleMatch(query, includingFocus: true) else {
            showUserMessage(.info, title: "No Matches")
            return
        }

        var segments = transcriptionState.confirmedSegments
        var text = segments[match.index].text
        text.replaceSubrange(match.range, with: uiState.subtitleReplaceText)
        if text != segments[match.index].text {
            segments[match.index].text = text
            segments[match.index].words = nil
            replaceTranscriptionSegments(segments)
        }
        uiState.focusedSubtitleSegmentIndex = match.index
    }

    func replaceAllSubtitleMatches() {
        let query = prepareSubtitleSearch()
        guard !query.isEmpty else {
            showUserMessage(.warning, title: "Search Text Required")
            return
        }

        var segments = transcriptionState.confirmedSegments
        var replacementCount = 0
        for index in segments.indices {
            let originalText = segments[index].text
            let updatedText = originalText.replacingOccurrences(
                of: query,
                with: uiState.subtitleReplaceText,
                options: [.caseInsensitive, .diacriticInsensitive]
            )
            guard updatedText != originalText else { continue }

            segments[index].text = updatedText
            segments[index].words = nil
            replacementCount += 1
        }

        if replacementCount > 0 {
            replaceTranscriptionSegments(segments)
        }

        showUserMessage(
            replacementCount > 0 ? .success : .info,
            title: replacementCount > 0 ? "Replace Complete" : "No Matches",
            detail: replacementCount > 0 ? "\(replacementCount) segment(s) updated." : nil
        )
    }

    func focusSubtitleIssue(_ issue: SubtitleQualityIssue) {
        guard transcriptionState.confirmedSegments.indices.contains(issue.segmentIndex) else { return }
        uiState.subtitleReviewIsForExport = false
        uiState.isSubtitleEditing = true
        selectSubtitle(at: issue.segmentIndex)
    }

    func selectSubtitle(at index: Int) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        uiState.focusedSubtitleSegmentIndex = index
        if repeatingSegment != nil {
            pauseImportedAudio()
            toggleSegmentRepeat(at: index)
        } else if canPlayImportedAudio {
            seekToPosition(TimeInterval(transcriptionState.confirmedSegments[index].start))
        }
    }

    @discardableResult
    func applyTranslation(_ draft: BilingualDraft) -> Bool {
        guard draft.document === transcriptionResult, draft.original == transcriptionState.confirmedSegments,
              !isTranscriptionBusy, !isBatchTranscribing, !isSpeakerDiarizationBusy, !isExporting,
              let segments = draft.merged() else { return false }
        replaceTranscriptionSegments(segments)
        return true
    }

    func applyDictionary(_ dictionary: CaptionDictionary) {
        var segments = transcriptionState.confirmedSegments
        for index in segments.indices {
            let corrected = dictionary.corrected(segments[index].text)
            guard corrected != segments[index].text else { continue }
            segments[index].text = corrected
            segments[index].words = nil
        }
        replaceTranscriptionSegments(segments)
    }

    private func subtitleQuickFixSource(_ scope: SubtitleQuickFixPlan.Scope) -> SubtitleQuickFixPlan.Source {
        SubtitleQuickFixPlan.Source(
            documentID: transcriptionResult.map { ObjectIdentifier($0) },
            segments: transcriptionState.confirmedSegments,
            assignments: transcriptionState.speakerAssignments,
            filter: scope == .currentFilter ? uiState.subtitleIssueFilter : nil,
            issues: scope == .currentFilter
                ? (uiState.subtitleReviewIsForExport ? exportReviewIssues : uiState.subtitleQualityIssues)
                : []
        )
    }

    func previewSubtitleQuickFixes(scope: SubtitleQuickFixPlan.Scope) -> SubtitleQuickFixPlan {
        SubtitleQuickFixPlan(source: subtitleQuickFixSource(scope))
    }

    func applySubtitleReviewQuickFixes(_ preview: SubtitleQuickFixPlan) -> Bool {
        guard applySubtitleQualityQuickFixes(preview) > 0 else { return false }
        showUserMessage(.success, title: "Subtitle Fixes Applied")
        return true
    }

    @discardableResult
    func applySubtitleQualityQuickFixes(_ preview: SubtitleQuickFixPlan? = nil) -> Int {
        guard !audioState.isTranscribing, !isSpeakerDiarizationBusy else { return 0 }
        let plan = preview ?? previewSubtitleQuickFixes(
            scope: uiState.subtitleIssueFilter == .all ? .all : .currentFilter
        )
        guard !plan.changes.isEmpty, plan.source == subtitleQuickFixSource(plan.scope) else { return 0 }
        let output = plan.materialize()
        replaceTranscriptionSegments(
            output.segments, assignments: output.assignments, remapFocus: plan.remappedFocus
        )
        return plan.fixCount
    }

    func splitTranscriptionSegment(at index: Int) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        let segment = transcriptionState.confirmedSegments[index]
        guard let parts = segment.splitForSubtitleEditing(automatic: false) else {
            showUserMessage(.warning, title: "Split Unavailable")
            return
        }
        replaceSubtitleRange(index ... index, with: parts, speaker: speakerAssignment(forSegmentAt: index))
    }

    func mergeTranscriptionSegment(at index: Int, withNext: Bool) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        let neighborIndex = withNext ? index + 1 : index - 1
        guard transcriptionState.confirmedSegments.indices.contains(neighborIndex) else {
            showUserMessage(.warning, title: "Merge Unavailable")
            return
        }

        let firstIndex = min(index, neighborIndex)
        let secondIndex = max(index, neighborIndex)
        let first = transcriptionState.confirmedSegments[firstIndex]
        let second = transcriptionState.confirmedSegments[secondIndex]
        let firstText = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let secondText = second.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let mergedText = [firstText, secondText].filter { !$0.isEmpty }.joined(separator: " ")
        var merged = TranscriptionSegment(
            id: first.id,
            start: min(first.start, second.start),
            end: max(first.end, second.end),
            text: mergedText
        )
        if firstText.isEmpty {
            merged.words = second.words
        } else if secondText.isEmpty {
            merged.words = first.words
        } else if let left = first.words, let right = second.words,
                  let last = left.last, let next = right.first, last.end <= next.start {
            merged.words = left + right
        }

        let left = speakerAssignment(forSegmentAt: firstIndex)
        let right = speakerAssignment(forSegmentAt: secondIndex)
        let speaker = left == right ? left : SpeakerAssignmentMapper.preservedAssignments(
            for: [merged], from: [first, second], assignments: [left, right]
        )[0]
        replaceSubtitleRange(firstIndex ... secondIndex, with: [merged], speaker: speaker)
    }

    func nudgeTranscriptionSegment(at index: Int, by seconds: Float) {
        let segments = transcriptionState.confirmedSegments
        guard segments.indices.contains(index) else { return }
        var segment = segments[index]
        let duration = max(0.1, segment.end - segment.start)
        let lowerBound = index == 0 ? Float(0) : segments[index - 1].end
        let upperBound = index < segments.count - 1 ?
            max(lowerBound, segments[index + 1].start - duration) :
            Float.greatestFiniteMagnitude
        segment.start = min(max(segment.start + seconds, lowerBound), upperBound)
        segment.end = segment.start + duration
        replaceSubtitleTiming(at: index, with: segment)
    }

    func adjustTranscriptionSegmentStart(at index: Int, by seconds: Float) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        setTranscriptionSegmentStart(at: index, to: transcriptionState.confirmedSegments[index].start + seconds)
    }

    func adjustTranscriptionSegmentEnd(at index: Int, by seconds: Float) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        setTranscriptionSegmentEnd(at: index, to: transcriptionState.confirmedSegments[index].end + seconds)
    }

    func setTranscriptionSegmentStart(at index: Int, to seconds: Float) {
        let segments = transcriptionState.confirmedSegments
        guard segments.indices.contains(index) else { return }
        var segment = segments[index]
        let lowerBound = index == 0 ? Float(0) : segments[index - 1].end
        segment.start = min(max(seconds, lowerBound), segment.end - 0.1)
        replaceSubtitleTiming(at: index, with: segment)
    }

    func setTranscriptionSegmentEnd(at index: Int, to seconds: Float) {
        let segments = transcriptionState.confirmedSegments
        guard segments.indices.contains(index) else { return }
        var segment = segments[index]
        let upperBound = index < segments.count - 1 ?
            segments[index + 1].start :
            Float.greatestFiniteMagnitude
        segment.end = min(max(seconds, segment.start + 0.1), upperBound)
        replaceSubtitleTiming(at: index, with: segment)
    }

    private func replaceSubtitleTiming(at index: Int, with cue: TranscriptionSegment) {
        var segments = transcriptionState.confirmedSegments
        guard cue.start != segments[index].start || cue.end != segments[index].end else { return }
        var updated = cue
        updated.discardClippedWordTimings()
        segments[index] = updated
        replaceTranscriptionSegments(segments)
    }

    func deleteTranscriptionSegment(at index: Int) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        replaceSubtitleRange(index ... index, with: [], speaker: nil)
    }

    private func replaceSubtitleRange(
        _ range: ClosedRange<Int>,
        with replacements: [TranscriptionSegment],
        speaker: SpeakerSegmentAssignment?
    ) {
        var segments = transcriptionState.confirmedSegments
        var assignments = Self.normalizedSpeakerAssignments(
            transcriptionState.speakerAssignments, count: segments.count
        )
        segments.replaceSubrange(range, with: replacements)
        assignments.replaceSubrange(range, with: repeatElement(speaker, count: replacements.count))
        if replacements.count > 1 {
            for index in segments.indices { segments[index].id = index }
        }
        replaceTranscriptionSegments(segments, assignments: assignments) { index in
            if index < range.lowerBound { return index }
            if range.contains(index) { return range.lowerBound }
            return index - range.count + replacements.count
        }
    }

    private func replaceTranscriptionSegments(
        _ segments: [TranscriptionSegment],
        assignments: [SpeakerSegmentAssignment?]? = nil,
        remapFocus: (Int) -> Int = { $0 }
    ) {
        guard segments != transcriptionState.confirmedSegments else { return }
        let focused = validSubtitleFocus.map(remapFocus)
        registerSubtitleUndo()
        transcriptionState.confirmedSegments = segments
        transcriptionState.speakerAssignments = assignments ?? Self.normalizedSpeakerAssignments(
            transcriptionState.speakerAssignments, count: segments.count
        )
        transcriptionResult?.segments = segments
        transcriptionResult?.text = segments.map(\.text).joined(separator: " ")
        // A deleted selection moves to its successor, or to the previous cue at the end.
        uiState.focusedSubtitleSegmentIndex = segments.isEmpty ? nil : focused.map { min($0, segments.count - 1) }
        refreshSubtitleQualityIssues()
    }

    private func normalizeSpeakerAssignmentCount() {
        let segmentCount = transcriptionState.confirmedSegments.count
        if transcriptionState.speakerAssignments.count == segmentCount {
            return
        }

        if transcriptionState.speakerAssignments.count > segmentCount {
            transcriptionState.speakerAssignments = Array(
                transcriptionState.speakerAssignments.prefix(segmentCount)
            )
        } else {
            transcriptionState.speakerAssignments.append(
                contentsOf: Array(
                    repeating: nil,
                    count: segmentCount - transcriptionState.speakerAssignments.count
                )
            )
        }
    }

    private static func normalizedSpeakerAssignments(
        _ assignments: [SpeakerSegmentAssignment?],
        count: Int
    ) -> [SpeakerSegmentAssignment?] {
        if assignments.count == count { return assignments }
        if assignments.count > count { return Array(assignments.prefix(count)) }
        return assignments + Array(repeating: nil, count: count - assignments.count)
    }

    nonisolated static func wrappedSubtitleText(
        _ text: String,
        maxLineLength: Int,
        maxLines: Int
    ) -> String {
        // Explicit breaks (including bilingual pairs) are authored layout, not wrapping hints.
        if text.contains(where: \.isNewline) {
            return text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
        guard text.contains(where: \.isWhitespace) else { return text }
        var wrapped = ""
        var length = 0
        var line = 1
        for word in text.split(whereSeparator: \.isWhitespace) {
            let count = word.count
            if length > 0 {
                if length + 1 + count > maxLineLength && (maxLines <= 0 || line < maxLines) {
                    wrapped.append("\n")
                    line += 1
                    length = 0
                } else {
                    // Keep overflow visible on the last line; review warns instead of truncating it.
                    wrapped.append(" ")
                    length += 1
                }
            }
            wrapped.append(contentsOf: word)
            length += count
        }
        return wrapped
    }

    func recognizeFile(path: String) async throws -> TranscriptionResult? {
        let progress = Progress(totalUnitCount: 0)
        transcriptionProgress = progress
        defer { transcriptionProgress = nil }
        if let nanoEngine {
            let code = Constants.languages[selectedLanguage]
            let language = isAutoLanguageEnable ? nil : code.flatMap { NanoModelStore.languages.contains($0) ? $0 : nil }
            progress.totalUnitCount = max(1, Int64(audioState.totalDuration * 16_000))
            return try await NanoTranscriptionService.transcribe(
                path: path, engine: nanoEngine, language: language,
                start: transcriptionState.lastConfirmedSegmentEndSeconds, progress: progress
            ) { [weak self] preview in
                guard let self, self.enableDecoderPreview, !Task.isCancelled else { return }
                self.transcriptionState.currentText = preview
            }
        }
        guard let whisperKit else {
            throw WhisperError.transcriptionFailed("Transcription model is not loaded.")
        }
        let languageCode = Constants.languages[
            selectedLanguage,
            default: Constants.defaultLanguageCode
        ]
        let task: DecodingTask = selectedTask == "translate" && supportsTranslation ? .translate : .transcribe
        let seekClip: [Float] = [transcriptionState.lastConfirmedSegmentEndSeconds]

        let options = DecodingOptions(
            verbose: false,
            task: task,
            language: isAutoLanguageEnable ? nil : languageCode,
            temperature: Float(temperatureStart),
            temperatureFallbackCount: Int(fallbackCount),
            sampleLength: min(max(sampleLength, 1), Constants.maxTokenContext),
            usePrefillPrompt: enablePromptPrefill,
            detectLanguage: isAutoLanguageEnable,
            skipSpecialTokens: !enableSpecialCharacters,
            withoutTimestamps: false,
            wordTimestamps: needsWordAlignment,
            clipTimestamps: seekClip,
            concurrentWorkerCount: min(max(Int(concurrentWorkerCount), 1), 8),
            chunkingStrategy: chunkingStrategy
        )
        let decodingCallback = makeDecodingCallback()
        return try await WhisperTranscriptionService.transcribeFile(
            path: path, using: whisperKit, options: options, progress: progress, callback: decodingCallback
        )
    }

    private func makeDecodingCallback() -> TranscriptionCallback {
        let operationID = activeTranscribeTaskID

        return { [weak self] progress in
            guard let self else { return false }

            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let operationID,
                      self.activeTranscribeTaskID == operationID,
                      self.transcribeTask?.isCancelled == false else { return }
                let now = Date()
                guard now.timeIntervalSince(self.lastDecoderPreviewUpdate) >= 0.12 else {
                    return
                }
                self.lastDecoderPreviewUpdate = now

                let fallbacks = Int(progress.timings.totalDecodingFallbacks)
                // Progress revises the current decoder window; shorter text is
                // not evidence that another sentence has completed.
                self.transcriptionState.currentChunks[progress.windowId] = progress.text
                let joinedChunks = self.transcriptionState.currentChunks.sorted { $0.key < $1.key }
                    .lazy.map(\.value)
                    .joined(separator: "\n")
                self.transcriptionState.currentText = joinedChunks
                self.transcriptionState.currentFallbacks = fallbacks
                self.transcriptionState.currentDecodingLoops += 1
            }

            // Preview confidence is provisional. Let WhisperKit finish the window
            // and apply its own quality thresholds and temperature fallback.
            return nil
        }
    }

    // MARK: - Audio Preview & Deletion

    private func prepareAudioPlayer() -> Bool {
        guard let url = audioState.importedAudioURL else { return false }
        if audioPlayer != nil { return true }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            audioPlayer = player
            audioState.totalDuration = player.duration
            return true
        } catch {
            showUserMessage(.error, title: "Audio Playback Failed", detail: error.localizedDescription)
            return false
        }
    }

    func playImportedAudio(until endTime: TimeInterval? = nil) {
        guard !audioState.isTranscribing, prepareAudioPlayer(), let player = audioPlayer else { return }
        playbackSegmentEnd = endTime
        player.enableRate = true
        player.rate = playbackRates[currentPlaybackRateIndex]
        applyVolume()
        audioState.isPlaying = player.play()
        if audioState.isPlaying { setupPlaybackTimeUpdater() }
    }

    func playAudioRange(start: Float, end: Float) {
        guard canPlayImportedAudio, start.isFinite, end.isFinite,
              prepareAudioPlayer(), let player = audioPlayer else { return }
        let startTime = max(0, min(Double(start), player.duration))
        let endTime = max(0, min(Double(end), player.duration))
        guard endTime > startTime else { return }
        seekToPosition(startTime)
        playImportedAudio(until: endTime)
    }

    func toggleSegmentRepeat(at index: Int) {
        if repeatingSegment != nil {
            pauseImportedAudio()
            return
        }
        guard canPlayImportedAudio, transcriptionState.confirmedSegments.indices.contains(index) else { return }
        if audioState.isPlaying { pauseImportedAudio() }
        playTranscriptionSegment(at: index)
        guard audioState.isPlaying, let end = playbackSegmentEnd else { return }
        let start = audioPlaybackState.currentPlayerTime
        if start < end { repeatingSegment = start ..< end }
    }

    func playTranscriptionSegment(at index: Int) {
        guard transcriptionState.confirmedSegments.indices.contains(index) else { return }
        let segment = transcriptionState.confirmedSegments[index]
        uiState.focusedSubtitleSegmentIndex = index
        playAudioRange(start: segment.start, end: segment.end)
    }

    // 재생 시간 업데이트를 위한 Combine 타이머 설정
    private func setupPlaybackTimeUpdater() {
        invalidatePlaybackTimer()

        // Combine 타이머 설정
        playbackTimerCancellable = Timer.publish(every: 0.05, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self = self, let player = self.audioPlayer else {
                    self?.invalidatePlaybackTimer()
                    return
                }
                if let end = self.playbackSegmentEnd, player.currentTime >= end || !player.isPlaying {
                    if let range = self.repeatingSegment {
                        player.currentTime = range.lowerBound
                        self.audioPlaybackState.currentPlayerTime = range.lowerBound
                        if player.isPlaying || player.play() { return }
                    }
                    self.pauseImportedAudio()
                    player.currentTime = end
                    self.audioPlaybackState.currentPlayerTime = end
                    return
                }

                // 재생 중일 때만 업데이트
                if self.audioState.isPlaying {
                    self.audioPlaybackState.currentPlayerTime = player.currentTime
                }

                // 재생이 끝났는지 확인
                if !player.isPlaying && self.audioState.isPlaying {
                    self.audioState.isPlaying = false
                    // 재생이 끝났을 때만 처음 위치로 리셋
                    if player.currentTime >= player.duration - 0.1 {
                        player.currentTime = 0.0
                        self.audioPlaybackState.currentPlayerTime = 0.0
                    }
                    self.invalidatePlaybackTimer()
                }
            }
    }

    private func invalidatePlaybackTimer() {
        audioState.playbackTimer?.invalidate()
        audioState.playbackTimer = nil
        playbackTimerCancellable?.cancel()
        playbackTimerCancellable = nil
    }

    /// 선택된 배속으로 재생
    func changePlaybackRate(faster: Bool) {
        selectPlaybackRate(at: currentPlaybackRateIndex + (faster ? 1 : -1))
    }

    func selectPlaybackRate(at index: Int) {
        currentPlaybackRateIndex = min(max(index, 0), playbackRates.count - 1)
        if let player = audioPlayer {
            player.enableRate = true
            player.rate = playbackRates[currentPlaybackRateIndex]
        }
    }

    /// 현재 재생 속도 텍스트 반환
    func currentPlaybackRateText() -> String {
        let rate = playbackRates[currentPlaybackRateIndex]
        return String(format: "%.2fx", rate)
    }

    /// 앞으로 이동 (5초)
    func skipForward() {
        seekToPosition((audioPlayer?.currentTime ?? audioPlaybackState.currentPlayerTime) + 5)
    }

    /// 뒤로 이동 (5초)
    func skipBackward() {
        seekToPosition((audioPlayer?.currentTime ?? audioPlaybackState.currentPlayerTime) - 5)
    }

    func pauseImportedAudio() {
        playbackSegmentEnd = nil
        if repeatingSegment != nil { repeatingSegment = nil }
        audioPlayer?.pause()
        audioState.isPlaying = false
        invalidatePlaybackTimer()
    }

    func stopImportedAudio() {
        playbackSegmentEnd = nil
        if repeatingSegment != nil { repeatingSegment = nil }
        audioPlayer?.stop()
        audioPlayer?.currentTime = 0
        audioPlaybackState.currentPlayerTime = 0
        audioState.isPlaying = false
        invalidatePlaybackTimer()
    }

    /// 재생 위치 이동
    func seekToPosition(_ position: Double) {
        guard position.isFinite, prepareAudioPlayer(), let player = audioPlayer else { return }
        playbackSegmentEnd = nil
        if repeatingSegment != nil { repeatingSegment = nil }
        let clampedPosition = max(0, min(position, player.duration))
        player.currentTime = clampedPosition
        audioPlaybackState.currentPlayerTime = clampedPosition
        if audioState.isPlaying { player.play() }
    }

    /// 라인 내에서 특정 비율 위치로 이동 (WaveFormView에서 사용)
    func seekToPositionInLine(lineIndex: Int, secondsPerLine: Double, ratio: Double,
                              totalDuration: Double) {
        let startTime = Double(lineIndex) * secondsPerLine
        let endTime = min(startTime + secondsPerLine, totalDuration)
        let seekTime = startTime + (endTime - startTime) * ratio

        // 범위 내 안전한 값으로 조정
        let safePosition = max(0, min(seekTime, totalDuration))

        // 기존 메소드 호출
        seekToPosition(safePosition)
    }

    /// 볼륨 조절 메서드
    func setVolume(_ volume: Double) {
        audioVolume = volume

        // 볼륨이 0이면 음소거 상태로 변경
        if volume == 0.0 {
            isMuted = true
        } else if isMuted {
            // 음소거 상태에서 볼륨을 올리면 음소거 해제
            isMuted = false
            stagingVolume = volume
        } else {
            stagingVolume = volume
        }

        // 간소화된 볼륨 적용
        applyVolume()
    }

    /// 음소거 토글
    func toggleMute() {
        if isMuted {
            // 음소거 해제 - 이전 볼륨으로 복원
            isMuted = false
            audioVolume = stagingVolume > 0.0 ? stagingVolume : 1.0
        } else {
            // 음소거 적용 - 현재 볼륨 저장
            isMuted = true
            stagingVolume = audioVolume
            audioVolume = 0.0
        }

        // 간소화된 볼륨 적용
        applyVolume()
    }

    func deleteImportedAudio() {
        cancelAudioImport()
        cancelActiveSpeakerDiarizationTask()
        // 재생 중이면 먼저 정지
        stopImportedAudio()
        cancelAudioProcessingTasks()

        // 임시 파일 정리
        cleanupPreviousAudioFile()

        // 파일 삭제 대신 앱에서만 초기화
        audioState.importedAudioURL = nil
        audioState.sourceAudioURL = nil
        audioState.sourceAudioBookmarkData = nil
        audioState.audioFileName = ""
        audioState.waveformSamples = []
        audioState.isWaveformProcessing = false
        audioState.totalDuration = 0
        audioPlaybackState.currentPlayerTime = 0
        audioPlayer = nil
        activeSourceAudioAccess = nil
    }

    /// 이전 오디오 임시 파일 정리
    private func cleanupPreviousAudioFile() {
        if let tempURL = audioState.temporaryAudioURL {
            do {
                if FileManager.default.fileExists(atPath: tempURL.path) {
                    try FileManager.default.removeItem(at: tempURL)
                    print("Previous temporary audio file deleted: \(tempURL.lastPathComponent)")
                }
            } catch {
                print(
                    "Failed to delete previous temporary audio file: \(error.localizedDescription)"
                )
            }
            audioState.temporaryAudioURL = nil
        }
    }

    /// 앱이 직접 만든 오래된 임시 오디오 파일만 정리
    private func cleanupStaleTemporaryAudioFiles() {
        let tempDirectoryURL = MediaImportService.temporaryDirectory
        let preservedURLs = audioState.temporaryAudioURL.map { Set([$0]) } ?? []

        do {
            let report = try StorageCleanupService.cleanupStaleItems(
                in: tempDirectoryURL,
                olderThan: StorageCleanupPolicy.staleTemporaryAudioAge,
                preserving: preservedURLs
            )

            if !report.isEmpty {
                print(
                    "CaptionMate temporary audio cleaned: \(ByteCountFormatter.string(fromByteCount: report.removedBytes, countStyle: .file))"
                )
            }
        } catch {
            print("Failed to clean CaptionMate temporary audio: \(error.localizedDescription)")
        }
    }

    /// 앱 시작 시 이전 세션의 오래된 임시 파일 정리
    func performStartupCleanup() async {
        cleanupStaleTemporaryAudioFiles()
        // A reopened window retains the document, not the old temporary file or access scope.
        if audioState.importedAudioURL == nil, audioState.sourceAudioURL != nil,
           projectMovieTask == nil, activeAudioImportID == nil {
            restoreSourceAudio(showMessage: false)
        }
    }

    /// 오디오 파일에서 파형 데이터를 생성 (RMS 기반 계산 예시)
    func processWaveform(for url: URL) async {
        guard audioState.importedAudioURL == url else { return }
        do {
            try Task.checkCancellation()
            // 현재 파형 샘플이 비어있지 않으면 초기화 (새 파일용)
            if !audioState.waveformSamples.isEmpty {
                audioState.waveformSamples = []
            }

            // 오디오 파일 정보 업데이트 (임포트 직후에도 실행)
            if audioState.totalDuration == 0 {
                let audioAsset = AVURLAsset(url: url)
                let duration = try await audioAsset.load(.duration)
                let durationInSeconds = CMTimeGetSeconds(duration)
                try Task.checkCancellation()
                guard audioState.importedAudioURL == url else { return }
                audioState.totalDuration = durationInSeconds
            }

            // 파형은 작은 버퍼 단위로 읽어 전체 오디오 샘플 배열을 추가로 만들지 않는다.
            let waveformSamples = try await CancellableAudioWork.run {
                try autoreleasepool {
                    try Self.computeWaveform(fromAudioURL: url)
                }
            }
            try Task.checkCancellation()

            guard audioState.importedAudioURL == url else { return }
            audioState.waveformSamples = waveformSamples
            audioState.isWaveformProcessing = false
            print(
                "Waveform update completed: \(waveformSamples.count) samples, total duration: \(audioState.totalDuration) seconds"
            )
        } catch is CancellationError {
            // Reset or the replacement worker owns the current loading state.
        } catch {
            guard !Task.isCancelled, audioState.importedAudioURL == url else { return }
            audioState.isWaveformProcessing = false
            print("Error processing waveform: \(error.localizedDescription)")
        }
    }

    private enum WaveformProcessingError: LocalizedError {
        case unsupportedAudioFormat

        var errorDescription: String? {
            switch self {
            case .unsupportedAudioFormat:
                return "The audio file could not be read as floating point PCM."
            }
        }
    }

    private nonisolated static let waveformReferenceSampleRate: Double = 16_000
    private nonisolated static let waveformReferenceChunkSize = 1024

    nonisolated static func computeWaveform(from samples: [Float]) -> [Float] {
        let chunkSize = waveformReferenceChunkSize
        var rmsValues = [Float]()
        rmsValues.reserveCapacity(samples.count / chunkSize + 1)
        var index = 0
        while index < samples.count {
            let endIndex = min(index + chunkSize, samples.count)
            var sumSquares: Float = 0
            var sampleIndex = index
            while sampleIndex < endIndex {
                let sample = samples[sampleIndex]
                sumSquares += sample * sample
                sampleIndex += 1
            }
            let rms = sqrt(sumSquares / Float(endIndex - index))
            rmsValues.append(rms)
            index += chunkSize
        }
        return rmsValues
    }

    nonisolated static func computeWaveform(fromAudioURL audioURL: URL) throws -> [Float] {
        let audioFile = try AVAudioFile(
            forReading: audioURL,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let format = audioFile.processingFormat
        let channelCount = Int(format.channelCount)
        guard channelCount > 0 else {
            throw WaveformProcessingError.unsupportedAudioFormat
        }

        let sampleRate = format.sampleRate > 0 ? format.sampleRate : waveformReferenceSampleRate
        let framesPerWaveformSample = max(
            1,
            Int((sampleRate / waveformReferenceSampleRate) * Double(waveformReferenceChunkSize))
        )
        let readFrameCapacity = AVAudioFrameCount(
            min(max(framesPerWaveformSample * 16, 4096), 65_536)
        )
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: readFrameCapacity
        ) else {
            throw WaveformProcessingError.unsupportedAudioFormat
        }

        var rmsValues = [Float]()
        if audioFile.length > 0 {
            rmsValues.reserveCapacity(
                Int(ceil(Double(audioFile.length) / Double(framesPerWaveformSample)))
            )
        }

        var sumSquares: Double = 0
        var sampleCountInChunk = 0

        while audioFile.framePosition < audioFile.length {
            try Task.checkCancellation()
            let remainingFrames = audioFile.length - audioFile.framePosition
            let framesToRead = AVAudioFrameCount(min(Int64(readFrameCapacity), remainingFrames))
            try audioFile.read(into: buffer, frameCount: framesToRead)

            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { break }
            guard let channelData = buffer.floatChannelData else {
                throw WaveformProcessingError.unsupportedAudioFormat
            }

            for frameIndex in 0 ..< frameLength {
                var mixedSample: Float = 0
                for channelIndex in 0 ..< channelCount {
                    mixedSample += channelData[channelIndex][frameIndex]
                }
                let sample = mixedSample / Float(channelCount)
                sumSquares += Double(sample * sample)
                sampleCountInChunk += 1

                if sampleCountInChunk == framesPerWaveformSample {
                    rmsValues.append(Float(sqrt(sumSquares / Double(sampleCountInChunk))))
                    sumSquares = 0
                    sampleCountInChunk = 0
                }
            }
        }

        if sampleCountInChunk > 0 {
            rmsValues.append(Float(sqrt(sumSquares / Double(sampleCountInChunk))))
        }

        return rmsValues
    }

    // MARK: - Export Service 호출

    var canExportTranscription: Bool {
        transcriptionResult != nil && !transcriptionState.confirmedSegments.isEmpty &&
            !isExporting && !audioState.isTranscribing && !isBatchTranscribing &&
            !isSpeakerDiarizationBusy && !transcriptionState.speakerDiarization.isRunning
    }

    private var storedExportOptions: SubtitleExportOptions {
        SubtitleExportOptions(
            format: selectedExportFileType, preset: selectedExportPreset, frameRate: frameRate,
            includeLabels: includeSpeakerLabelsInExport, wordOutput: enableWordTimestamp,
            revealInFinder: revealExportInFinder
        )
    }

    var exportOptions: SubtitleExportOptions {
        get { exportDraft ?? storedExportOptions }
        set { exportDraft = newValue }
    }

    private func rememberExportOptions(_ options: SubtitleExportOptions) {
        if selectedExportFileType != options.format { selectedExportFileType = options.format }
        if selectedExportPreset != options.preset { selectedExportPreset = options.preset }
        if frameRate != options.frameRate { frameRate = options.frameRate }
        if includeSpeakerLabelsInExport != options.includeLabels { includeSpeakerLabelsInExport = options.includeLabels }
        if enableWordTimestamp != options.wordOutput { enableWordTimestamp = options.wordOutput }
        if revealExportInFinder != options.revealInFinder { revealExportInFinder = options.revealInFinder }
    }

    var exportRequest: SubtitleExportRequest {
        let options = exportOptions
        return SubtitleExportRequest(
            segments: transcriptionState.confirmedSegments,
            assignments: transcriptionState.speakerAssignments,
            speakerNames: transcriptionState.speakerNames,
            documentIssues: uiState.subtitleQualityIssues,
            format: options.format, preset: options.preset,
            includeLabels: options.includeLabels, wordOutput: options.wordOutput
        )
    }

    var currentExportPreview: SubtitleExportPlan? {
        guard let exportPreview, exportPreview.request == exportRequest else { return nil }
        return exportPreview
    }

    var exportReviewIssues: [SubtitleQualityIssue] {
        currentExportPreview?.reviewIssues ?? uiState.subtitleQualityIssues
    }

    var exportPreviewBlocksExport: Bool {
        guard let preview = currentExportPreview else { return true }
        return preview.hasBlockingIssues || preview.cues.isEmpty || !exportOptions.frameRateIsValid ||
            !canExportTranscription
    }

    func prepareExportPreview(for request: SubtitleExportRequest) async {
        guard exportPreview?.request != request,
              let preview = await request.prepare(), !Task.isCancelled,
              request == exportRequest else { return }
        exportPreview = preview
    }

    func clearExportPreview() {
        exportPreview = nil
        exportDraft = nil
    }

    func exportTranscription(
        skipQualityReview: Bool = true,
        exporter: ((TranscriptionResult, String, Double) async -> ExportOutcome)? = nil
    ) async {
        guard !Task.isCancelled, !isExporting, !audioState.isTranscribing, !isBatchTranscribing else { return }
        guard !isSpeakerDiarizationBusy, !transcriptionState.speakerDiarization.isRunning else {
            showUserMessage(.info, title: "Analyzing Speakers")
            return
        }
        guard let result = transcriptionResult, !transcriptionState.confirmedSegments.isEmpty else {
            showUserMessage(.warning, title: "Nothing to Export")
            return
        }
        guard skipQualityReview else {
            openSubtitleReview(forExport: true)
            return
        }

        isExporting = true
        defer {
            clearExportPreview()
            isExporting = false
        }

        let name = audioState.audioFileName
        let write: (TranscriptionResult, String, Double) async -> ExportOutcome
        if let exporter {
            write = exporter
        } else {
            if exportDraft == nil { exportDraft = storedExportOptions }
            guard let url = await SubtitleSavePanel(viewModel: self).destination(defaultFileName: name) else { return }
            let options = exportOptions
            write = { snapshot, _, _ in
                await ExportService.exportTranscriptionResult(result: snapshot, to: url, options: options)
            }
        }

        let options = exportOptions
        guard options.frameRateIsValid else {
            showUserMessage(.warning, title: "Frame rate must be between 1 and 240.")
            return
        }
        let request = exportRequest
        let output: SubtitleExportPlan
        if let preview = currentExportPreview {
            output = preview
        } else {
            guard let prepared = await request.prepare() else { return }
            output = prepared
        }
        guard !Task.isCancelled, result === transcriptionResult, request == exportRequest,
              !audioState.isTranscribing, !isBatchTranscribing, !isSpeakerDiarizationBusy,
              !transcriptionState.speakerDiarization.isRunning else { return }
        guard !output.hasBlockingIssues else {
            showUserMessage(.error, title: "Fix Required Before Export",
                            detail: "Adjust the subtitle timing before export.", autoDismissAfter: nil)
            return
        }
        guard !output.segments.isEmpty else {
            showUserMessage(.warning, title: "Nothing to Export", detail: "All segments are empty.")
            return
        }

        let exportResult = TranscriptionResult(
            text: output.segments.lazy.map(\.text).joined(separator: " "),
            segments: output.segments, language: result.language,
            timings: result.timings, seekTime: result.seekTime
        )
        // A suspended writer must not capture a later document or its export preferences.
        let sidecar = makeCurrentProjectSidecar(exportOptions: options)
        switch await write(exportResult, name, options.frameRate) {
        case let .success(path):
            let exportURL = ExportService.outputURL(for: path)
            if exporter == nil {
                if result === transcriptionResult { rememberExportOptions(options) }
                if options.revealInFinder { NSWorkspace.shared.activateFileViewerSelecting([exportURL]) }
            }
            do {
                var detail = exportURL.path
                if let sidecar {
                    let url = try await ExportService.writeRecovery(sidecar, nextTo: exportURL)
                    detail += "\n\(url.lastPathComponent)"
                }
                showUserMessage(.success, title: "Export Complete", detail: detail)
                if exporter == nil, options.openInFinalCut, options.format == .fcpxml, !Task.isCancelled {
                    do {
                        guard let app = SubtitleExportOptions.finalCutURL else { throw CocoaError(.fileNoSuchFile) }
                        _ = try await NSWorkspace.shared.open([exportURL], withApplicationAt: app,
                                                               configuration: NSWorkspace.OpenConfiguration())
                    } catch {
                        showUserMessage(.warning, title: "Saved, but Final Cut Pro could not open the file.",
                                        detail: exportURL.path, autoDismissAfter: nil)
                    }
                }
            } catch {
                showUserMessage(
                    .warning,
                    title: "Export Complete, Sidecar Failed",
                    detail: error.localizedDescription, autoDismissAfter: nil
                )
            }
        case .cancelled:
            return
        case let .failure(error):
            showUserMessage(.error, title: "Export Failed", detail: error.localizedDescription)
        }
    }

    // MARK: - Drag and drop

    /// Start loading every provider during the drop; their callbacks may arrive in any order.
    func handleDroppedFiles(providers: [NSItemProvider]) {
        uiState.isTargeted = false
        guard canImportFiles, !providers.isEmpty else { return }
        let operationID = beginAudioImportOperation()
        pendingDrop = (Array(repeating: nil, count: providers.count), [], providers.count)
        for (index, provider) in providers.enumerated() {
            // Finder can also advertise public.url. Prefer its local representation.
            let isFile = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            let type = isFile ? UTType.fileURL : .url
            let load = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) {
                [weak self] data, _ in
                let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor [weak self] in
                    guard let self, self.activeAudioImportID == operationID else { return }
                    guard let url else {
                        self.cancelAudioImport()
                        self.showUserMessage(.error, title: "Import Failed", detail: "Choose a file on your Mac.")
                        return
                    }
                    self.pendingDrop?.urls[index] = url
                    self.pendingDrop?.remaining -= 1
                    guard self.pendingDrop?.remaining == 0, let drop = self.pendingDrop else { return }
                    self.pendingDrop = nil
                    guard self.makeCurrentProjectSnapshot() == self.audioImportSnapshot else {
                        self.cancelAudioImport()
                        self.showUserMessage(.warning, title: "Import Failed",
                                             detail: "The transcript changed during import. Your current work was kept.")
                        return
                    }
                    self.cancelAudioImport()
                    guard self.canImportFiles else { return }
                    if drop.urls.count == 1, !isFile {
                        guard YouTubeStudioLink.subtitlesURL(for: url.absoluteString) != nil else {
                            self.showUserMessage(.warning, title: "Import Failed",
                                                 detail: "Paste a video link from youtube.com or youtu.be.")
                            return
                        }
                        self.uiState.studioImport = .init(link: url.absoluteString)
                    } else {
                        self.importSelectedFiles(drop.urls.compactMap { $0 })
                    }
                }
            }
            pendingDrop?.loads.append(load)
        }
    }

    /// 로컬 및 원격 모델 목록 업데이트
    func fetchModels(forceRefresh: Bool = false) {
        if modelManagementState.catalogLoadState.isLoading, !forceRefresh {
            return
        }

        modelCatalogTask?.cancel()
        modelManagementState.catalogLoadState = .loadingLocal
        modelManagementState.hasModelLoadError = false
        modelManagementState.modelLoadError = nil

        let modelStorage = modelManagementState.modelStorage
        let activeRepoName = repoName

        modelCatalogTask = Task { [weak self] in
            guard let self else { return }

            do {
                let localSnapshot = try await Task.detached {
                    try ModelCatalogService.loadLocalModelFolders(modelStorage: modelStorage)
            }.value

                guard !Task.isCancelled else { return }

                let localFolders = ModelCatalogService.orderedLocalModelFolders(
                    localSnapshot.folders,
                    formattingNamesWith: ModelUtilities.formatModelFiles
                )
                let localNames = localFolders.map(\.name)
                self.modelManagementState.localModelPath = localSnapshot.directoryURL.path
                self.modelManagementState.localModels = localNames
                if !localNames.contains(NanoModelStore.id) {
                    self.modelManagementState.modelSizes[NanoModelStore.id] = NanoModelStore.bytes
                    self.modelManagementState.modelSizeSources[NanoModelStore.id] = .remote
                }

                for folder in localFolders {
                    self.modelManagementState.modelSizes[folder.name] = folder.size
                    self.modelManagementState.modelSizeSources[folder.name] = .local
                }

                self.modelManagementState.availableModels = self.mergedModelList(
                    localModels: localNames,
                    remoteModels: self.modelManagementState.availableModels
                )
                self.refreshSpeakerDiarizationModelState()
            } catch {
                self.modelManagementState.catalogLoadState = .failed(error.localizedDescription)
                self.modelManagementState.hasModelLoadError = true
                self.modelManagementState.modelLoadError = error.localizedDescription
                return
            }

#if DEBUG
            guard !Self.isUITesting else {
                self.modelManagementState.catalogLoadState = .ready
                return
            }
#endif

            self.modelManagementState.catalogLoadState = .loadingRemote
            let cachedSizes = forceRefresh ? [:] :
                ModelCatalogService.cachedRemoteSizes(repoName: activeRepoName)

            let modelSupport = await WhisperKit.recommendedRemoteModels()
            guard !Task.isCancelled else { return }

            self.modelManagementState.disabledModels = modelSupport.disabled
            self.applyRemoteModels(
                modelSupport.supported,
                cachedSizes: cachedSizes,
                forceRemoteSizeRefresh: forceRefresh
            )
            self.modelManagementState.catalogLoadState = .ready
            self.refreshRemoteModelSizes(for: modelSupport.supported, repoName: activeRepoName)
        }
    }

    private func applyRemoteModels(
        _ remoteModels: [String],
        cachedSizes: [String: Int64],
        forceRemoteSizeRefresh: Bool
    ) {
        modelManagementState.availableModels = mergedModelList(
            localModels: modelManagementState.localModels,
            remoteModels: remoteModels
        )

        for model in remoteModels where !modelManagementState.localModels.contains(model) {
            if !forceRemoteSizeRefresh,
               let cachedSize = cachedSizes[model],
               cachedSize > 0 {
                modelManagementState.modelSizes[model] = cachedSize
                modelManagementState.modelSizeSources[model] = .remote
            } else if forceRemoteSizeRefresh || modelManagementState.modelSizes[model] == nil {
                modelManagementState.modelSizes[model] = ModelCatalogService
                    .estimatedDownloadSize(for: model)
                modelManagementState.modelSizeSources[model] = .estimate
            }
        }
    }

    private func refreshRemoteModelSizes(for remoteModels: [String], repoName: String) {
        remoteModelSizeTask?.cancel()

        let modelsNeedingRemoteSize = remoteModels.filter { model in
            !modelManagementState.localModels.contains(model) &&
                modelManagementState.modelSizeSources[model] != .remote
        }

        guard !modelsNeedingRemoteSize.isEmpty else {
            modelManagementState.isRemoteModelSizeLoading = false
            return
        }

        modelManagementState.isRemoteModelSizeLoading = true
        remoteModelSizeTask = Task { [weak self] in
            await ModelCatalogService.fetchRemoteFolderSizes(
                repoName: repoName,
                models: modelsNeedingRemoteSize,
                maxConcurrentRequests: 3
            ) { [weak self] model, result in
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    switch result {
                    case let .success(size) where size > 0:
                        self.modelManagementState.modelSizes[model] = size
                        self.modelManagementState.modelSizeSources[model] = .remote
                    default:
                        if self.modelManagementState.modelSizes[model] == nil {
                            self.modelManagementState.modelSizes[model] = ModelCatalogService
                                .estimatedDownloadSize(for: model)
                            self.modelManagementState.modelSizeSources[model] = .estimate
                        }
                    }
                }
            }

            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self else { return }
                var cachedSizes = ModelCatalogService.cachedRemoteSizes(repoName: repoName)
                for model in modelsNeedingRemoteSize
                    where self.modelManagementState.modelSizeSources[model] == .remote {
                    cachedSizes[model] = self.modelManagementState.modelSizes[model]
                }
                ModelCatalogService.saveCachedRemoteSizes(cachedSizes, repoName: repoName)
                self.modelManagementState.isRemoteModelSizeLoading = false
                self.remoteModelSizeTask = nil
            }
        }
    }

    private func mergedModelList(localModels: [String], remoteModels: [String]) -> [String] {
        var seenModels: Set<String> = []
        #if arch(arm64)
        let additional = [NanoModelStore.id]
        #else
        let additional: [String] = []
        #endif
        return (localModels + additional + remoteModels).filter { model in
            seenModels.insert(model).inserted
        }
    }
}
