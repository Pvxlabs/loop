import Foundation

// Canonical v1 wire models. Use JSONDecoder.keyDecodingStrategy = .convertFromSnakeCase.
// Open string states preserve forward compatibility; never decode unknown state as PASS.
// ISO-8601 timestamps stay Strings to preserve exact source precision and nullability.
public struct ObserverHealth: Codable, Sendable {
    public let schemaVersion: String
    public let status: String
    public let readOnly: Bool
    public let observedAt: String
    public let authorityLiveness: String
    public let authMode: String
    public let eventsTransport: String
    public var authority: String? = nil
    public var observationSource: String? = nil

    public init(
        schemaVersion: String,
        status: String,
        readOnly: Bool,
        observedAt: String,
        authorityLiveness: String,
        authMode: String,
        eventsTransport: String,
        authority: String? = nil,
        observationSource: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.status = status
        self.readOnly = readOnly
        self.observedAt = observedAt
        self.authorityLiveness = authorityLiveness
        self.authMode = authMode
        self.eventsTransport = eventsTransport
        self.authority = authority
        self.observationSource = observationSource
    }
}

public struct TaskPage: Codable, Sendable {
    public let schemaVersion: String
    public let observedAt: String
    public let items: [ObservedTask]
    public let nextOffset: Int?
    public let hasMore: Bool

    public init(
        schemaVersion: String,
        observedAt: String,
        items: [ObservedTask],
        nextOffset: Int?,
        hasMore: Bool
    ) {
        self.schemaVersion = schemaVersion
        self.observedAt = observedAt
        self.items = items
        self.nextOffset = nextOffset
        self.hasMore = hasMore
    }
}

private struct ReasoningEffortEnvelope: Decodable {
    let effort: String?
}

public struct WorkspaceIsolationInfo: Codable, Equatable, Sendable {
    public let isolated: Bool
    public let mode: String
    public let requestedMode: String?
    public let workspace: String?
    public let sourceWorkspace: String?
    public let worktreePath: String?
    public let worktreeBranch: String?

    public init(
        isolated: Bool,
        mode: String,
        requestedMode: String? = nil,
        workspace: String? = nil,
        sourceWorkspace: String? = nil,
        worktreePath: String? = nil,
        worktreeBranch: String? = nil
    ) {
        self.isolated = isolated
        self.mode = mode
        self.requestedMode = requestedMode
        self.workspace = workspace
        self.sourceWorkspace = sourceWorkspace
        self.worktreePath = worktreePath
        self.worktreeBranch = worktreeBranch
    }
}

public struct WebPreviewCommand: Codable, Equatable, Sendable {
    public let commandId: String
    public let action: String
    public let url: String?
    public let paneId: String?
    public let viewport: String?
    public let issuedAt: String?

    public init(
        commandId: String,
        action: String,
        url: String? = nil,
        paneId: String? = nil,
        viewport: String? = nil,
        issuedAt: String? = nil
    ) {
        self.commandId = commandId
        self.action = action
        self.url = url
        self.paneId = paneId
        self.viewport = viewport
        self.issuedAt = issuedAt
    }
}

public struct ObservedTask: Codable, Identifiable, Sendable {
    public var id: String { taskRef }
    public let schemaVersion: String
    public let taskRef: String
    public let executionRef: String?
    public let project: String?
    public let title: String?
    public let host: String?
    public let state: String
    public let stage: String
    public let executionState: String
    public let executionStage: String
    public let model: ModelIdentity
    public let reasoning: String? // effort setting only; never reasoning content
    public let currentActivity: CurrentActivity
    public let blocker: Blocker?
    public let timestamps: TaskTimestamps
    public let elapsedSeconds: Int?
    public let codexRunning: Bool
    public let retryRequired: Bool
    public let mutationBoundary: MutationBoundary
    public let routing: Routing
    public let phases: [Phase]
    public let progressPercent: Double?
    public let progressBasis: String
    public let recentEvents: EventPage
    public let hostOperations: [HostOperation]
    public let hostOperationsHasMore: Bool
    public let finalResult: FinalResult?
    public let artifacts: [ArtifactMetadata]
    public let artifactsStatus: String
    public let menuState: String
    /// Original v2 identity for read-only native session content; never an execution ref.
    public var observationId: String? = nil
    public var nativeConversation: NativeConversation? = nil
    public var codexUri: String? = nil
    public var observationFreshness: String? = nil
    public var observationLivenessReason: String? = nil
    public var observationLivenessValidUntil: Double? = nil
    /// Unified-engine execution surface (`tmux`, `stdio`, or `external`). Optional so
    /// older v1 projections and synthetic snapshots keep decoding unchanged.
    public var executionMode: String? = nil
    /// Attach metadata is presentation-only; the client never controls the session.
    public var tmuxSession: String? = nil
    public var attachCommand: String? = nil
    public var attachNewCommand: String? = nil
    /// Optional parent task link for continuous multi-turn conversations or upstream context.
    public var parentTaskId: String? = nil
    /// True only when this task continues the parent's conversation session (not merely referencing upstream context).
    public var continueSession: Bool? = nil
    /// Structured interactive question emitted when `stage == "WAITING_INPUT"` (e.g. `AskUserQuestion`).
    public var pendingQuestion: PendingQuestion? = nil
    /// Managed long-running child jobs. Only `GET /v1/tasks/{ref}` projects
    /// `jobs`; list pages and older servers omit the key, which decodes as `[]`.
    public let jobs: [ManagedJob]
    /// Resolved Memory Capsule identifier and display name.
    public var capsuleId: String? = nil
    public var capsuleName: String? = nil
    /// Optional originating Gemini Desktop conversation title for callback routing.
    public var callbackChat: String? = nil
    /// Whether the task runs under kernel-enforced read-only audit isolation (`LOOP_READONLY=1`).
    public var readOnly: Bool? = nil
    /// Structured workspace / Git worktree isolation state.
    public var workspaceIsolation: WorkspaceIsolationInfo? = nil
    /// Latest agent-driven Design Preview browser command (`loop-job preview`).
    public var webPreviewCommand: WebPreviewCommand? = nil

    public init(
        schemaVersion: String,
        taskRef: String,
        executionRef: String?,
        project: String?,
        title: String?,
        host: String?,
        state: String,
        stage: String,
        executionState: String,
        executionStage: String,
        model: ModelIdentity,
        reasoning: String?,
        currentActivity: CurrentActivity,
        blocker: Blocker?,
        timestamps: TaskTimestamps,
        elapsedSeconds: Int?,
        codexRunning: Bool,
        retryRequired: Bool,
        mutationBoundary: MutationBoundary,
        routing: Routing,
        phases: [Phase],
        progressPercent: Double?,
        progressBasis: String,
        recentEvents: EventPage,
        hostOperations: [HostOperation],
        hostOperationsHasMore: Bool,
        finalResult: FinalResult?,
        artifacts: [ArtifactMetadata],
        artifactsStatus: String,
        menuState: String,
        observationId: String? = nil,
        nativeConversation: NativeConversation? = nil,
        codexUri: String? = nil,
        observationFreshness: String? = nil,
        observationLivenessReason: String? = nil,
        observationLivenessValidUntil: Double? = nil,
        executionMode: String? = nil,
        tmuxSession: String? = nil,
        attachCommand: String? = nil,
        attachNewCommand: String? = nil,
        parentTaskId: String? = nil,
        continueSession: Bool? = nil,
        pendingQuestion: PendingQuestion? = nil,
        jobs: [ManagedJob] = [],
        capsuleId: String? = nil,
        capsuleName: String? = nil,
        callbackChat: String? = nil,
        readOnly: Bool? = nil,
        workspaceIsolation: WorkspaceIsolationInfo? = nil,
        webPreviewCommand: WebPreviewCommand? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.taskRef = taskRef
        self.executionRef = executionRef
        self.project = project
        self.title = title
        self.host = host
        self.state = state
        self.stage = stage
        self.executionState = executionState
        self.executionStage = executionStage
        self.model = model
        self.reasoning = reasoning
        self.currentActivity = currentActivity
        self.blocker = blocker
        self.timestamps = timestamps
        self.elapsedSeconds = elapsedSeconds
        self.codexRunning = codexRunning
        self.retryRequired = retryRequired
        self.mutationBoundary = mutationBoundary
        self.routing = routing
        self.phases = phases
        self.progressPercent = progressPercent
        self.progressBasis = progressBasis
        self.recentEvents = recentEvents
        self.hostOperations = hostOperations
        self.hostOperationsHasMore = hostOperationsHasMore
        self.finalResult = finalResult
        self.artifacts = artifacts
        self.artifactsStatus = artifactsStatus
        self.menuState = menuState
        self.observationId = observationId
        self.nativeConversation = nativeConversation
        self.codexUri = codexUri
        self.observationFreshness = observationFreshness
        self.observationLivenessReason = observationLivenessReason
        self.observationLivenessValidUntil = observationLivenessValidUntil
        self.executionMode = executionMode
        self.tmuxSession = tmuxSession
        self.attachCommand = attachCommand
        self.attachNewCommand = attachNewCommand
        self.parentTaskId = parentTaskId
        self.continueSession = continueSession
        self.pendingQuestion = pendingQuestion
        self.jobs = jobs
        self.capsuleId = capsuleId
        self.capsuleName = capsuleName
        self.callbackChat = callbackChat
        self.readOnly = readOnly
        self.workspaceIsolation = workspaceIsolation
        self.webPreviewCommand = webPreviewCommand
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, taskRef, executionRef, project, title, host, state, stage
        case executionState, executionStage, model, reasoning, currentActivity, blocker
        case timestamps, elapsedSeconds, codexRunning, retryRequired, mutationBoundary
        case routing, phases, progressPercent, progressBasis, recentEvents
        case hostOperations, hostOperationsHasMore, finalResult, artifacts, artifactsStatus
        case menuState, observationId, nativeConversation, codexUri, observationFreshness
        case observationLivenessReason, observationLivenessValidUntil
        case executionMode, tmuxSession, attachCommand, attachNewCommand
        case parentTaskId, continueSession, pendingQuestion, jobs, capsuleId, capsuleName, callbackChat, readOnly
        case workspaceIsolation, webPreviewCommand
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        taskRef = try c.decode(String.self, forKey: .taskRef)
        executionRef = try c.decodeIfPresent(String.self, forKey: .executionRef)
        project = try c.decodeIfPresent(String.self, forKey: .project)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        host = try c.decodeIfPresent(String.self, forKey: .host)
        state = try c.decode(String.self, forKey: .state)
        stage = try c.decode(String.self, forKey: .stage)
        executionState = try c.decode(String.self, forKey: .executionState)
        executionStage = try c.decode(String.self, forKey: .executionStage)
        model = try c.decode(ModelIdentity.self, forKey: .model)
        if let str = try? c.decodeIfPresent(String.self, forKey: .reasoning) {
            reasoning = str
        } else if let obj = try? c.decodeIfPresent(ReasoningEffortEnvelope.self, forKey: .reasoning) {
            reasoning = obj.effort
        } else {
            reasoning = nil
        }
        currentActivity = try c.decode(CurrentActivity.self, forKey: .currentActivity)
        blocker = try c.decodeIfPresent(Blocker.self, forKey: .blocker)
        timestamps = try c.decode(TaskTimestamps.self, forKey: .timestamps)
        elapsedSeconds = try c.decodeIfPresent(Int.self, forKey: .elapsedSeconds)
        codexRunning = try c.decode(Bool.self, forKey: .codexRunning)
        retryRequired = try c.decode(Bool.self, forKey: .retryRequired)
        mutationBoundary = try c.decode(MutationBoundary.self, forKey: .mutationBoundary)
        routing = try c.decode(Routing.self, forKey: .routing)
        phases = try c.decode([Phase].self, forKey: .phases)
        progressPercent = try c.decodeIfPresent(Double.self, forKey: .progressPercent)
        progressBasis = try c.decode(String.self, forKey: .progressBasis)
        recentEvents = try c.decode(EventPage.self, forKey: .recentEvents)
        hostOperations = try c.decode([HostOperation].self, forKey: .hostOperations)
        hostOperationsHasMore = try c.decode(Bool.self, forKey: .hostOperationsHasMore)
        finalResult = try c.decodeIfPresent(FinalResult.self, forKey: .finalResult)
        artifacts = try c.decode([ArtifactMetadata].self, forKey: .artifacts)
        artifactsStatus = try c.decode(String.self, forKey: .artifactsStatus)
        menuState = try c.decode(String.self, forKey: .menuState)
        observationId = try c.decodeIfPresent(String.self, forKey: .observationId)
        nativeConversation = try c.decodeIfPresent(NativeConversation.self, forKey: .nativeConversation)
        codexUri = try c.decodeIfPresent(String.self, forKey: .codexUri)
        observationFreshness = try c.decodeIfPresent(String.self, forKey: .observationFreshness)
        observationLivenessReason = try c.decodeIfPresent(String.self, forKey: .observationLivenessReason)
        observationLivenessValidUntil = try c.decodeIfPresent(Double.self, forKey: .observationLivenessValidUntil)
        executionMode = try c.decodeIfPresent(String.self, forKey: .executionMode)
        tmuxSession = try c.decodeIfPresent(String.self, forKey: .tmuxSession)
        attachCommand = try c.decodeIfPresent(String.self, forKey: .attachCommand)
        attachNewCommand = try c.decodeIfPresent(String.self, forKey: .attachNewCommand)
        parentTaskId = try? c.decodeIfPresent(String.self, forKey: .parentTaskId)
        continueSession = try? c.decodeIfPresent(Bool.self, forKey: .continueSession)
        pendingQuestion = try? c.decodeIfPresent(PendingQuestion.self, forKey: .pendingQuestion)
        jobs = try c.decodeIfPresent([ManagedJob].self, forKey: .jobs) ?? []
        capsuleId = try? c.decodeIfPresent(String.self, forKey: .capsuleId)
        capsuleName = try? c.decodeIfPresent(String.self, forKey: .capsuleName)
        callbackChat = try? c.decodeIfPresent(String.self, forKey: .callbackChat)
        readOnly = try? c.decodeIfPresent(Bool.self, forKey: .readOnly)
        workspaceIsolation = try? c.decodeIfPresent(WorkspaceIsolationInfo.self, forKey: .workspaceIsolation)
        webPreviewCommand = try? c.decodeIfPresent(WebPreviewCommand.self, forKey: .webPreviewCommand)
    }
}

public struct PendingQuestionOption: Codable, Sendable, Equatable, Identifiable {
    public var id: String { label }
    public let label: String
    public let description: String?

    public init(label: String, description: String? = nil) {
        self.label = label
        self.description = description
    }
}

public struct PendingQuestionItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(header ?? "")::\(question)" }
    public let question: String
    public let header: String?
    public let options: [PendingQuestionOption]
    public let multiSelect: Bool

    public init(question: String, header: String? = nil, options: [PendingQuestionOption] = [], multiSelect: Bool = false) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }

    private enum CodingKeys: String, CodingKey {
        case question, header, options, multiSelect
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        header = try c.decodeIfPresent(String.self, forKey: .header)
        options = try c.decodeIfPresent([PendingQuestionOption].self, forKey: .options) ?? []
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
    }
}

public struct PendingQuestion: Codable, Sendable, Equatable {
    public let toolUseId: String?
    public let question: String
    public let header: String?
    public let options: [PendingQuestionOption]
    public let multiSelect: Bool
    public let questions: [PendingQuestionItem]
    public let truncated: Bool
    public let source: String?

    public init(
        toolUseId: String? = nil,
        question: String,
        header: String? = nil,
        options: [PendingQuestionOption] = [],
        multiSelect: Bool = false,
        questions: [PendingQuestionItem] = [],
        truncated: Bool = false,
        source: String? = nil
    ) {
        self.toolUseId = toolUseId
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
        self.questions = questions
        self.truncated = truncated
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case toolUseId, question, header, options, multiSelect, questions, truncated, source
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        toolUseId = try c.decodeIfPresent(String.self, forKey: .toolUseId)
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        header = try c.decodeIfPresent(String.self, forKey: .header)
        options = try c.decodeIfPresent([PendingQuestionOption].self, forKey: .options) ?? []
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        questions = try c.decodeIfPresent([PendingQuestionItem].self, forKey: .questions) ?? []
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        source = try c.decodeIfPresent(String.self, forKey: .source)
    }

    public var effectiveQuestions: [PendingQuestionItem] {
        if !questions.isEmpty { return questions }
        guard !question.isEmpty || !options.isEmpty else { return [] }
        return [PendingQuestionItem(question: question, header: header, options: options, multiSelect: multiSelect)]
    }
}

public struct NativeConversation: Codable, Sendable {
    public let nodeId: String
    public let provider: String
    public let threadId: String

    public init(nodeId: String, provider: String, threadId: String) {
        self.nodeId = nodeId
        self.provider = provider
        self.threadId = threadId
    }
}

public struct ModelIdentity: Codable, Sendable {
    public let logical: String?
    public let resolved: String?

    public init(logical: String?, resolved: String?) {
        self.logical = logical
        self.resolved = resolved
    }
}

public struct CurrentActivity: Codable, Sendable {
    public let kind: String
    public let label: String
    public let observedAt: String?

    public init(kind: String, label: String, observedAt: String?) {
        self.kind = kind
        self.label = label
        self.observedAt = observedAt
    }
}

public struct Blocker: Codable, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct TaskTimestamps: Codable, Sendable {
    public let createdAt: String?
    public let updatedAt: String?
    public let lastProgressAt: String?
    public let startedAt: String?
    public let completedAt: String?
    public let observedAt: String

    public init(
        createdAt: String?,
        updatedAt: String?,
        lastProgressAt: String?,
        startedAt: String?,
        completedAt: String?,
        observedAt: String
    ) {
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastProgressAt = lastProgressAt
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.observedAt = observedAt
    }
}

public struct MutationBoundary: Codable, Sendable {
    public let observerReadOnly: Bool
    public let allowedActions: [String]
    public let executionOperationClasses: [String]?
    public let executionSurface: String?
    public let authorityStatus: String

    public init(
        observerReadOnly: Bool,
        allowedActions: [String],
        executionOperationClasses: [String]?,
        executionSurface: String?,
        authorityStatus: String
    ) {
        self.observerReadOnly = observerReadOnly
        self.allowedActions = allowedActions
        self.executionOperationClasses = executionOperationClasses
        self.executionSurface = executionSurface
        self.authorityStatus = authorityStatus
    }
}

public struct RouteComponent: Codable, Sendable {
    public let identifier: String?
    public let status: String

    public init(identifier: String?, status: String) {
        self.identifier = identifier
        self.status = status
    }
}

public struct Routing: Codable, Sendable {
    public let host: RouteComponent
    public let surface: RouteComponent
    public let provider: RouteComponent
    public let transport: RouteComponent

    public init(
        host: RouteComponent,
        surface: RouteComponent,
        provider: RouteComponent,
        transport: RouteComponent
    ) {
        self.host = host
        self.surface = surface
        self.provider = provider
        self.transport = transport
    }
}

public struct Phase: Codable, Identifiable, Sendable {
    public var id: String { phaseRef }
    public let phaseRef: String
    public let title: String
    public let state: String
    public let completedUnits: Int?
    public let totalUnits: Int?
    public let unit: String?
    public let evidenceRef: String
    public let progressPercent: Double?

    public init(
        phaseRef: String,
        title: String,
        state: String,
        completedUnits: Int?,
        totalUnits: Int?,
        unit: String?,
        evidenceRef: String,
        progressPercent: Double?
    ) {
        self.phaseRef = phaseRef
        self.title = title
        self.state = state
        self.completedUnits = completedUnits
        self.totalUnits = totalUnits
        self.unit = unit
        self.evidenceRef = evidenceRef
        self.progressPercent = progressPercent
    }
}

public struct EventPage: Codable, Sendable {
    public let schemaVersion: String? // present on endpoint, omitted on nested recent_events
    public let taskRef: String?
    public let observedAt: String?
    public let items: [ObserverEvent]
    public let nextCursor: String
    public let hasMore: Bool
    public let coverage: String

    public init(
        schemaVersion: String?,
        taskRef: String?,
        observedAt: String?,
        items: [ObserverEvent],
        nextCursor: String,
        hasMore: Bool,
        coverage: String
    ) {
        self.schemaVersion = schemaVersion
        self.taskRef = taskRef
        self.observedAt = observedAt
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.coverage = coverage
    }
}

public struct ObserverEvent: Codable, Identifiable, Sendable, Equatable {
    public var id: String { eventRef }
    public let cursor: String
    public let eventRef: String
    public let kind: String
    public let executionRef: String?
    public let occurredAt: String?
    public let recordedAt: String?

    public init(
        cursor: String,
        eventRef: String,
        kind: String,
        executionRef: String?,
        occurredAt: String?,
        recordedAt: String?
    ) {
        self.cursor = cursor
        self.eventRef = eventRef
        self.kind = kind
        self.executionRef = executionRef
        self.occurredAt = occurredAt
        self.recordedAt = recordedAt
    }
}

public struct HostOperation: Codable, Identifiable, Sendable, Equatable {
    public var id: String { hostExecutionRef }
    public let hostExecutionRef: String
    public let executionRef: String
    public let host: String
    public let surface: String
    public let operationClass: String
    public let capability: String
    public let operation: String
    public let startedAt: String?
    public let completedAt: String?
    public let durationMs: Int?
    public let exitCode: Int?
    public let resultState: String
    public let timedOut: Bool

    public init(
        hostExecutionRef: String,
        executionRef: String,
        host: String,
        surface: String,
        operationClass: String,
        capability: String,
        operation: String,
        startedAt: String?,
        completedAt: String?,
        durationMs: Int?,
        exitCode: Int?,
        resultState: String,
        timedOut: Bool
    ) {
        self.hostExecutionRef = hostExecutionRef
        self.executionRef = executionRef
        self.host = host
        self.surface = surface
        self.operationClass = operationClass
        self.capability = capability
        self.operation = operation
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.durationMs = durationMs
        self.exitCode = exitCode
        self.resultState = resultState
        self.timedOut = timedOut
    }
}
public struct FinalResult: Codable, Sendable, Equatable {
    public let executionRef: String?
    public let status: String
    public let summary: String?
    public let validation: String?
    public let blockers: String?
    public let nextState: String?
    public let receivedAt: String?
    public let changedFiles: [String]? // v1 server always null; raw paths omitted
    public let textTruncated: Bool
    public let redaction: String

    public init(
        executionRef: String?,
        status: String,
        summary: String?,
        validation: String?,
        blockers: String?,
        nextState: String?,
        receivedAt: String?,
        changedFiles: [String]?,
        textTruncated: Bool,
        redaction: String
    ) {
        self.executionRef = executionRef
        self.status = status
        self.summary = summary
        self.validation = validation
        self.blockers = blockers
        self.nextState = nextState
        self.receivedAt = receivedAt
        self.changedFiles = changedFiles
        self.textTruncated = textTruncated
        self.redaction = redaction
    }
}
public struct ArtifactMetadata: Codable, Identifiable, Sendable {
    public var id: String { artifactRef }
    public let artifactRef: String
    public let displayName: String
    public let mediaType: String
    public let byteSize: Int
    public let sha256: String
    public let createdAt: String
    public let executionRef: String
    public let classification: String
    // No file path, file URL, signed download URL or arbitrary open action.

    public init(
        artifactRef: String,
        displayName: String,
        mediaType: String,
        byteSize: Int,
        sha256: String,
        createdAt: String,
        executionRef: String,
        classification: String
    ) {
        self.artifactRef = artifactRef
        self.displayName = displayName
        self.mediaType = mediaType
        self.byteSize = byteSize
        self.sha256 = sha256
        self.createdAt = createdAt
        self.executionRef = executionRef
        self.classification = classification
    }
}

public struct ObserverError: Codable, Sendable {
    public let schemaVersion: String
    public let error: String

    public init(schemaVersion: String, error: String) {
        self.schemaVersion = schemaVersion
        self.error = error
    }
}

/// Server-side archive entry. The archive is a presentation preference owned by
/// the Observer; it never mutates task or execution state.
public struct RemoteArchiveEntry: Codable, Identifiable, Sendable, Equatable {
    public var id: String { taskRef }
    public let taskRef: String
    public let executionRef: String?
    public let title: String
    public let archivedAt: String

    public init(taskRef: String, executionRef: String?, title: String, archivedAt: String) {
        self.taskRef = taskRef
        self.executionRef = executionRef
        self.title = title
        self.archivedAt = archivedAt
    }
}

/// `GET|POST /v1/archives` envelope.
public struct ArchiveListPage: Codable, Sendable {
    public let schemaVersion: String
    public let items: [RemoteArchiveEntry]

    public init(schemaVersion: String, items: [RemoteArchiveEntry]) {
        self.schemaVersion = schemaVersion
        self.items = items
    }
}

/// `POST /v1/archives` request body.
public struct ArchiveWriteRequest: Encodable, Sendable {
    public let items: [RemoteArchiveEntry]
    public init(items: [RemoteArchiveEntry]) {
        self.items = items
    }
}

// MARK: - Memory Capsules (`GET /v1/capsules`)

public struct CapsulePreferences: Codable, Sendable, Equatable {
    public let liked: [String]
    public let disliked: [String]

    public init(liked: [String] = [], disliked: [String] = []) {
        self.liked = liked
        self.disliked = disliked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        liked = try c.decodeIfPresent([String].self, forKey: .liked) ?? []
        disliked = try c.decodeIfPresent([String].self, forKey: .disliked) ?? []
    }
}

public struct RepoFactsStatus: Codable, Sendable, Equatable, Identifiable {
    public var id: String { repo }
    public let repo: String
    public let path: String?
    public let exists: Bool
    public let lineCount: Int
    public let updatedAt: String?

    public init(
        repo: String,
        path: String? = nil,
        exists: Bool = false,
        lineCount: Int = 0,
        updatedAt: String? = nil
    ) {
        self.repo = repo
        self.path = path
        self.exists = exists
        self.lineCount = lineCount
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case repo, path, exists, lineCount, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repo = try c.decode(String.self, forKey: .repo)
        path = try c.decodeIfPresent(String.self, forKey: .path)
        exists = try c.decodeIfPresent(Bool.self, forKey: .exists) ?? false
        lineCount = try c.decodeIfPresent(Int.self, forKey: .lineCount) ?? 0
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

public struct CapsuleSkill: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let body: String
    public let paths: [String]
    public let alwaysOn: Bool
    public let hits: UInt64
    public let utilityScore: Int
    public let createdAt: String
    public let lastUsedAt: String
    public let sourceHint: String?

    public init(
        id: String,
        title: String,
        body: String,
        paths: [String] = [],
        alwaysOn: Bool = false,
        hits: UInt64 = 0,
        utilityScore: Int = 0,
        createdAt: String = "",
        lastUsedAt: String = "",
        sourceHint: String? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.paths = paths
        self.alwaysOn = alwaysOn
        self.hits = hits
        self.utilityScore = utilityScore
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.sourceHint = sourceHint
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, body, paths, alwaysOn, hits, utilityScore, createdAt, lastUsedAt, sourceHint
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        paths = try c.decodeIfPresent([String].self, forKey: .paths) ?? []
        alwaysOn = try c.decodeIfPresent(Bool.self, forKey: .alwaysOn) ?? false
        hits = try c.decodeIfPresent(UInt64.self, forKey: .hits) ?? 0
        utilityScore = try c.decodeIfPresent(Int.self, forKey: .utilityScore) ?? 0
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        lastUsedAt = try c.decodeIfPresent(String.self, forKey: .lastUsedAt) ?? createdAt
        sourceHint = try c.decodeIfPresent(String.self, forKey: .sourceHint)
    }

    public var lastUsedDate: Date? {
        TimestampParser.date(from: lastUsedAt) ?? TimestampParser.date(from: createdAt)
    }
}

public struct CapsuleLedger: Codable, Sendable, Equatable {
    public let capsuleId: String
    public let activeGoal: String
    public let verifiedArtifacts: [String]
    public let openBlockers: [String]
    public let nextStep: String?
    public let lastTaskRef: String?
    public let updatedAt: String

    public init(
        capsuleId: String,
        activeGoal: String = "",
        verifiedArtifacts: [String] = [],
        openBlockers: [String] = [],
        nextStep: String? = nil,
        lastTaskRef: String? = nil,
        updatedAt: String = ""
    ) {
        self.capsuleId = capsuleId
        self.activeGoal = activeGoal
        self.verifiedArtifacts = verifiedArtifacts
        self.openBlockers = openBlockers
        self.nextStep = nextStep
        self.lastTaskRef = lastTaskRef
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case capsuleId, activeGoal, verifiedArtifacts, openBlockers, nextStep, lastTaskRef, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        capsuleId = try c.decodeIfPresent(String.self, forKey: .capsuleId) ?? ""
        activeGoal = try c.decodeIfPresent(String.self, forKey: .activeGoal) ?? ""
        verifiedArtifacts = try c.decodeIfPresent([String].self, forKey: .verifiedArtifacts) ?? []
        openBlockers = try c.decodeIfPresent([String].self, forKey: .openBlockers) ?? []
        nextStep = try c.decodeIfPresent(String.self, forKey: .nextStep)
        lastTaskRef = try c.decodeIfPresent(String.self, forKey: .lastTaskRef)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }
}

public struct ExternalSourceSpec: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let kind: String
    public let target: String
    public var enabled: Bool
    public let maxItems: Int

    public init(
        id: String,
        label: String,
        kind: String,
        target: String,
        enabled: Bool = true,
        maxItems: Int = 4
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.target = target
        self.enabled = enabled
        self.maxItems = maxItems
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, kind, target, enabled, maxItems
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "atom_rss"
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        maxItems = try c.decodeIfPresent(Int.self, forKey: .maxItems) ?? 4
    }
}

public struct MemoryCapsule: Codable, Identifiable, Sendable, Equatable {
    public static let maxSkillsPerCapsule = 6

    public enum Origin: String, Codable, Sendable, Equatable {
        case builtin
        case auto
        case custom

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = (try? container.decode(String.self))?.lowercased() ?? "custom"
            self = Origin(rawValue: raw) ?? .custom
        }
    }

    public let id: String
    public let name: String
    public let icon: String
    public let origin: Origin
    public let description: String
    public let repos: [String]
    public let memoryProjects: [String]
    public let mcps: [String]
    public let skillsAndRunbooks: [String]
    public let learnedSkills: [CapsuleSkill]
    public let externalSources: [ExternalSourceSpec]
    public let routingHint: String
    public let keywords: [String]
    public let useCount: UInt64
    public let updatedAt: String
    public let preferenceSignals: CapsulePreferences
    public let repoFacts: [RepoFactsStatus]
    public let ledger: CapsuleLedger?

    public init(
        id: String,
        name: String,
        icon: String,
        origin: Origin,
        description: String,
        repos: [String] = [],
        memoryProjects: [String] = [],
        mcps: [String] = [],
        skillsAndRunbooks: [String] = [],
        learnedSkills: [CapsuleSkill] = [],
        externalSources: [ExternalSourceSpec] = [],
        routingHint: String = "",
        keywords: [String] = [],
        useCount: UInt64 = 0,
        updatedAt: String = "",
        preferenceSignals: CapsulePreferences = CapsulePreferences(),
        repoFacts: [RepoFactsStatus] = [],
        ledger: CapsuleLedger? = nil
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.origin = origin
        self.description = description
        self.repos = repos
        self.memoryProjects = memoryProjects
        self.mcps = mcps
        self.skillsAndRunbooks = skillsAndRunbooks
        self.learnedSkills = learnedSkills
        self.externalSources = externalSources
        self.routingHint = routingHint
        self.keywords = keywords
        self.useCount = useCount
        self.updatedAt = updatedAt
        self.preferenceSignals = preferenceSignals
        self.repoFacts = repoFacts
        self.ledger = ledger
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, origin, description, repos
        case memoryProjects, mcps, skillsAndRunbooks, learnedSkills, externalSources, routingHint, keywords, useCount, updatedAt
        case preferenceSignals, repoFacts, ledger
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? "sparkles"
        origin = try c.decodeIfPresent(Origin.self, forKey: .origin) ?? .custom
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        repos = try c.decodeIfPresent([String].self, forKey: .repos) ?? []
        memoryProjects = try c.decodeIfPresent([String].self, forKey: .memoryProjects) ?? []
        mcps = try c.decodeIfPresent([String].self, forKey: .mcps) ?? []
        skillsAndRunbooks = try c.decodeIfPresent([String].self, forKey: .skillsAndRunbooks) ?? []
        learnedSkills = try c.decodeIfPresent([CapsuleSkill].self, forKey: .learnedSkills) ?? []
        externalSources = try c.decodeIfPresent([ExternalSourceSpec].self, forKey: .externalSources) ?? []
        routingHint = try c.decodeIfPresent(String.self, forKey: .routingHint) ?? ""
        keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
        useCount = try c.decodeIfPresent(UInt64.self, forKey: .useCount) ?? 0
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        preferenceSignals = try c.decodeIfPresent(CapsulePreferences.self, forKey: .preferenceSignals) ?? CapsulePreferences()
        repoFacts = try c.decodeIfPresent([RepoFactsStatus].self, forKey: .repoFacts) ?? []
        ledger = try c.decodeIfPresent(CapsuleLedger.self, forKey: .ledger)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(icon, forKey: .icon)
        try c.encode(origin, forKey: .origin)
        try c.encode(description, forKey: .description)
        try c.encode(repos, forKey: .repos)
        try c.encode(memoryProjects, forKey: .memoryProjects)
        try c.encode(mcps, forKey: .mcps)
        try c.encode(skillsAndRunbooks, forKey: .skillsAndRunbooks)
        try c.encode(learnedSkills, forKey: .learnedSkills)
        try c.encode(externalSources, forKey: .externalSources)
        try c.encode(routingHint, forKey: .routingHint)
        try c.encode(keywords, forKey: .keywords)
        try c.encode(useCount, forKey: .useCount)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(preferenceSignals, forKey: .preferenceSignals)
    }

    /// Unified skills view matching Rust `MemoryCapsule::effective_skills()`.
    public var effectiveSkills: [CapsuleSkill] {
        if !learnedSkills.isEmpty {
            return Array(learnedSkills.prefix(Self.maxSkillsPerCapsule))
        }
        return skillsAndRunbooks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(Self.maxSkillsPerCapsule)
            .enumerated()
            .map { idx, raw in
                let parts = raw.split(separator: "：", maxSplits: 1, omittingEmptySubsequences: false)
                let title: String
                let body: String
                if parts.count == 2 {
                    title = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                    body = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    let asciiParts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    if asciiParts.count == 2, asciiParts[0].count <= 36 {
                        title = String(asciiParts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                        body = String(asciiParts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        title = String(raw.prefix(24))
                        body = raw
                    }
                }
                return CapsuleSkill(
                    id: "legacy-\(id)-\(idx)",
                    title: title,
                    body: body,
                    hits: 0,
                    createdAt: updatedAt,
                    lastUsedAt: updatedAt,
                    sourceHint: nil
                )
            }
    }

    /// Fallback built-in presets matching the kernel defaults before the first `/v1/capsules` poll.
    public static let builtinDefaults: [MemoryCapsule] = [
        MemoryCapsule(
            id: "strategy-dev",
            name: "策略研发",
            icon: "chart.line.uptrend.xyaxis",
            origin: .builtin,
            description: "量化策略研究、ORION/microfm 建模、回测与特征工程",
            repos: ["ORION", "orion-microfm"],
            memoryProjects: ["orion", "orion-hft", "orion-microfm", "regime_x"],
            mcps: ["orion-hft"]
        ),
        MemoryCapsule(
            id: "loop-dev",
            name: "Loop 开发",
            icon: "arrow.triangle.2.circlepath",
            origin: .builtin,
            description: "LOOP 引擎 Rust 内核、macOS SwiftUI 客户端与多 Agent 协作开发",
            repos: ["loop"],
            memoryProjects: ["loop"],
            mcps: ["github", "imac-loop", "loop"]
        ),
        MemoryCapsule(
            id: "infra-ops",
            name: "数据与运维",
            icon: "server.rack",
            origin: .builtin,
            description: "多节点基础设施拓扑、行情录制、存储同步与运维巡检",
            repos: ["orion-mkt-recorder", "infra"],
            memoryProjects: ["imac", "p620", "orion-mkt-recorder", "infra"],
            mcps: ["imac-loop", "loop"]
        ),
    ]
}

/// `GET /v1/capsules` envelope.
public struct CapsuleListPage: Codable, Sendable {
    public let schemaVersion: String
    public let items: [MemoryCapsule]

    public init(schemaVersion: String, items: [MemoryCapsule]) {
        self.schemaVersion = schemaVersion
        self.items = items
    }
}

// MARK: - Proactive Cruise (`/v1/cruise`)

public struct CruiseConfig: Codable, Sendable, Equatable {
    public var autoIdleEnabled: Bool
    public var frequency: String
    public var idleThresholdMinutes: Int
    public var maxProposalsPerRun: Int

    public static let defaultConfig = CruiseConfig(
        autoIdleEnabled: false,
        frequency: "manual",
        idleThresholdMinutes: 30,
        maxProposalsPerRun: 2
    )

    public init(
        autoIdleEnabled: Bool = false,
        frequency: String = "manual",
        idleThresholdMinutes: Int = 30,
        maxProposalsPerRun: Int = 2
    ) {
        self.autoIdleEnabled = autoIdleEnabled
        self.frequency = frequency
        self.idleThresholdMinutes = idleThresholdMinutes
        self.maxProposalsPerRun = maxProposalsPerRun
    }

    private enum CodingKeys: String, CodingKey {
        case autoIdleEnabled, frequency, idleThresholdMinutes, maxProposalsPerRun
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autoIdleEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoIdleEnabled) ?? false
        frequency = try c.decodeIfPresent(String.self, forKey: .frequency) ?? "manual"
        idleThresholdMinutes = try c.decodeIfPresent(Int.self, forKey: .idleThresholdMinutes) ?? 30
        maxProposalsPerRun = max(1, min(2, try c.decodeIfPresent(Int.self, forKey: .maxProposalsPerRun) ?? 2))
    }
}

public struct CruiseProposal: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let capsuleId: String
    public let capsuleName: String
    public let title: String
    public let proposalType: String?
    public let impact: String?
    public let whyNow: String
    public let actionPrompt: String
    public let demoHint: String?
    public let sourceUrl: String?
    public let sourceLabel: String?
    public let readOnly: Bool
    public let status: String
    public let createdAt: String
    public let decidedAt: String?
    public let dismissReason: String?

    public static let readOnlyMarker = "[LOOP_READONLY]"
    public static let criticReadOnlyHeader = "[Independent Read-Only Critic Audit"

    public static func inferReadOnly(proposalType: String?, actionPrompt: String) -> Bool {
        if actionPrompt.contains(Self.readOnlyMarker)
            || actionPrompt.contains(Self.criticReadOnlyHeader) {
            return true
        }
        if let pt = proposalType?.trimmingCharacters(in: .whitespacesAndNewlines),
           pt == "运维巡检" || pt == "外部预警" {
            return true
        }
        let readOnlyMarkers = [
            "不要修改任何文件",
            "不修改文件",
            "不要改代码",
            "不改代码",
            "全程只读",
            "禁止创建或修改",
            "不执行任何删除",
            "禁止修改任何文件",
        ]
        return readOnlyMarkers.contains { actionPrompt.contains($0) }
    }

    public init(
        id: String,
        capsuleId: String,
        capsuleName: String,
        title: String,
        proposalType: String? = nil,
        impact: String? = nil,
        whyNow: String,
        actionPrompt: String,
        demoHint: String? = nil,
        sourceUrl: String? = nil,
        sourceLabel: String? = nil,
        readOnly: Bool? = nil,
        status: String = "pending",
        createdAt: String = "",
        decidedAt: String? = nil,
        dismissReason: String? = nil
    ) {
        self.id = id
        self.capsuleId = capsuleId
        self.capsuleName = capsuleName
        self.title = title
        self.proposalType = proposalType
        self.impact = impact
        self.whyNow = whyNow
        self.actionPrompt = actionPrompt
        self.demoHint = demoHint
        self.sourceUrl = sourceUrl
        self.sourceLabel = sourceLabel
        self.readOnly = readOnly ?? Self.inferReadOnly(proposalType: proposalType, actionPrompt: actionPrompt)
        self.status = status
        self.createdAt = createdAt
        self.decidedAt = decidedAt
        self.dismissReason = dismissReason
    }

    private enum CodingKeys: String, CodingKey {
        case id, capsuleId, capsuleName, title, proposalType, impact, whyNow, actionPrompt
        case demoHint, sourceUrl, sourceLabel, readOnly, status, createdAt, decidedAt, dismissReason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        capsuleId = try c.decode(String.self, forKey: .capsuleId)
        capsuleName = try c.decode(String.self, forKey: .capsuleName)
        title = try c.decode(String.self, forKey: .title)
        let decodedType = try c.decodeIfPresent(String.self, forKey: .proposalType)
        proposalType = decodedType
        impact = try c.decodeIfPresent(String.self, forKey: .impact)
        whyNow = try c.decode(String.self, forKey: .whyNow)
        let decodedPrompt = try c.decode(String.self, forKey: .actionPrompt)
        actionPrompt = decodedPrompt
        demoHint = try c.decodeIfPresent(String.self, forKey: .demoHint)
        sourceUrl = try c.decodeIfPresent(String.self, forKey: .sourceUrl)
        sourceLabel = try c.decodeIfPresent(String.self, forKey: .sourceLabel)
        readOnly = (try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false)
            || Self.inferReadOnly(proposalType: decodedType, actionPrompt: decodedPrompt)
        status = try c.decode(String.self, forKey: .status)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        decidedAt = try c.decodeIfPresent(String.self, forKey: .decidedAt)
        dismissReason = try c.decodeIfPresent(String.self, forKey: .dismissReason)
    }

    /// Validated external HTTP(S) URL for Outer Loop proposals.
    public var validSourceURL: URL? {
        guard let raw = sourceUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }

    /// Concise source label for display next to the clickable link.
    public var displaySourceLabel: String {
        if let label = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        if let host = validSourceURL?.host, !host.isEmpty {
            return host
        }
        return "外部来源"
    }

    /// Concise 2-4 char category label for decision display.
    public var displayType: String {
        if let explicit = proposalType?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        let combined = "\(title) \(whyNow)".lowercased()
        if combined.contains("修复") || combined.contains("bug") || combined.contains("缺陷") || combined.contains("死锁") || combined.contains("竞态") || combined.contains("崩溃") || combined.contains("抖动") {
            return "缺陷修复"
        }
        if combined.contains("延迟") || combined.contains("性能") || combined.contains("内存") || combined.contains("缓存") || combined.contains("优化") {
            return "性能优化"
        }
        if capsuleId == "strategy-dev" || combined.contains("回测") || combined.contains("因子") || combined.contains("策略") || combined.contains("滑点") {
            return "策略验证"
        }
        if capsuleId == "infra-ops" || combined.contains("巡检") || combined.contains("磁盘") || combined.contains("同步") || combined.contains("运维") {
            return "运维巡检"
        }
        if combined.contains("架构") || combined.contains("重构") || combined.contains("协议") {
            return "架构演进"
        }
        let fallback = capsuleName.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? "演进建议" : fallback
    }

    /// Human-readable impact summary (never exposes raw `actionPrompt`).
    public var displayImpact: String {
        if let explicit = impact?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        let fallback = whyNow.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? "暂无影响说明" : fallback
    }
}

public struct CruiseLaneTelemetry: Codable, Sendable, Equatable {
    public let laneMode: String
    public let hygieneHealed: Int
    public let hygieneInvalidated: Int
    public let ruminationSkillsUpdated: Int
    public let ruminationGuardrailsAdded: Int
    public let ledgerRefreshed: Bool
    public let quotaRemainingPct: Double?

    public init(
        laneMode: String = "auto",
        hygieneHealed: Int = 0,
        hygieneInvalidated: Int = 0,
        ruminationSkillsUpdated: Int = 0,
        ruminationGuardrailsAdded: Int = 0,
        ledgerRefreshed: Bool = false,
        quotaRemainingPct: Double? = nil
    ) {
        self.laneMode = laneMode
        self.hygieneHealed = hygieneHealed
        self.hygieneInvalidated = hygieneInvalidated
        self.ruminationSkillsUpdated = ruminationSkillsUpdated
        self.ruminationGuardrailsAdded = ruminationGuardrailsAdded
        self.ledgerRefreshed = ledgerRefreshed
        self.quotaRemainingPct = quotaRemainingPct
    }

    private enum CodingKeys: String, CodingKey {
        case laneMode, hygieneHealed, hygieneInvalidated
        case ruminationSkillsUpdated, ruminationGuardrailsAdded
        case ledgerRefreshed, quotaRemainingPct
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        laneMode = try c.decodeIfPresent(String.self, forKey: .laneMode) ?? "auto"
        hygieneHealed = try c.decodeIfPresent(Int.self, forKey: .hygieneHealed) ?? 0
        hygieneInvalidated = try c.decodeIfPresent(Int.self, forKey: .hygieneInvalidated) ?? 0
        ruminationSkillsUpdated = try c.decodeIfPresent(Int.self, forKey: .ruminationSkillsUpdated) ?? 0
        ruminationGuardrailsAdded = try c.decodeIfPresent(Int.self, forKey: .ruminationGuardrailsAdded) ?? 0
        ledgerRefreshed = try c.decodeIfPresent(Bool.self, forKey: .ledgerRefreshed) ?? false
        quotaRemainingPct = try c.decodeIfPresent(Double.self, forKey: .quotaRemainingPct)
    }

    public var compactMetricsText: String? {
        var parts: [String] = []
        if hygieneHealed > 0 { parts.append("自愈 \(hygieneHealed)") }
        if hygieneInvalidated > 0 { parts.append("软失效 \(hygieneInvalidated)") }
        if ruminationSkillsUpdated > 0 { parts.append("技能 +\(ruminationSkillsUpdated)") }
        if ruminationGuardrailsAdded > 0 { parts.append("护栏 +\(ruminationGuardrailsAdded)") }
        if ledgerRefreshed { parts.append("台账✓") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

public struct CruiseRunStatus: Codable, Sendable, Equatable {
    public let ranAt: String
    public let status: String
    public let summary: String
    public let proposalCount: Int
    public let lanes: CruiseLaneTelemetry?

    public init(
        ranAt: String,
        status: String,
        summary: String,
        proposalCount: Int,
        lanes: CruiseLaneTelemetry? = nil
    ) {
        self.ranAt = ranAt
        self.status = status
        self.summary = summary
        self.proposalCount = proposalCount
        self.lanes = lanes
    }
}

public struct CruiseStateSnapshot: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let config: CruiseConfig
    public let proposals: [CruiseProposal]
    public let lastRuns: [String: CruiseRunStatus]

    public init(
        schemaVersion: String = "1",
        config: CruiseConfig = .defaultConfig,
        proposals: [CruiseProposal] = [],
        lastRuns: [String: CruiseRunStatus] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.config = config
        self.proposals = proposals
        self.lastRuns = lastRuns
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, config, proposals, lastRuns
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(String.self, forKey: .schemaVersion) ?? "1"
        config = try c.decodeIfPresent(CruiseConfig.self, forKey: .config) ?? .defaultConfig
        proposals = try c.decodeIfPresent([CruiseProposal].self, forKey: .proposals) ?? []
        lastRuns = try c.decodeIfPresent([String: CruiseRunStatus].self, forKey: .lastRuns) ?? [:]
    }
}

public struct CruiseRunRequest: Encodable, Sendable {
    public let capsuleId: String
    public let lane: String?
    public init(capsuleId: String, lane: String? = nil) {
        self.capsuleId = capsuleId
        self.lane = lane
    }
}

public struct CruiseDecideRequest: Encodable, Sendable {
    public let decision: String
    public let reason: String?
    public init(decision: String, reason: String?) {
        self.decision = decision
        self.reason = reason
    }
}

/// `GET /v1/app/latest` — the server-published app release manifest.
/// `build` is the monotonic `CFBundleVersion` used by the client updater.
public struct AppReleaseInfo: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let version: String
    public let build: Int64
    public let commit: String
    public let sha256: String
    public let sizeBytes: Int64
    public let publishedAt: String
    public let notes: String?

    public init(schemaVersion: String, version: String, build: Int64, commit: String,
                sha256: String, sizeBytes: Int64, publishedAt: String, notes: String?) {
        self.schemaVersion = schemaVersion
        self.version = version
        self.build = build
        self.commit = commit
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.publishedAt = publishedAt
        self.notes = notes
    }
}

// MARK: - Managed long-running jobs (stage == "WAITING_JOBS")

/// Arbitrary JSON carried by `jobs[].params|progress|metrics`. The server projects
/// whatever the agent wrote; nothing here is interpreted as canonical task state.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([JSONValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: JSONValue].self) { self = .object(value); return }
        throw DecodingError.dataCorruptedError(in: container,
                                               debugDescription: "Unsupported JSON value")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension JSONValue {
    /// One-line display text for grids and badges. Collections render as compact JSON.
    public var displayText: String {
        switch self {
        case .null: return "—"
        case .bool(let value): return value ? "true" : "false"
        case .number(let value):
            if value.isFinite, value.rounded() == value, abs(value) < 1e15 {
                return String(Int64(value))
            }
            return String(value)
        case .string(let value): return value
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(self),
                  let text = String(data: data, encoding: .utf8) else { return "…" }
            return text
        }
    }

    public var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        guard let value = doubleValue, value.isFinite, abs(value) < 1e15 else { return nil }
        return Int(value.rounded())
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

/// `jobs[].state` — STARTING/RUNNING are active, the rest are terminal.
public enum ManagedJobStatus: String, Sendable, Equatable {
    case starting = "STARTING"
    case running = "RUNNING"
    case completed = "COMPLETED"
    case failed = "FAILED"
    case cancelled = "CANCELLED"
    case unknown = "UNKNOWN"

    public init(rawState: String?) {
        switch rawState?.uppercased() {
        case "STARTING": self = .starting
        case "RUNNING": self = .running
        case "COMPLETED": self = .completed
        case "FAILED": self = .failed
        case "CANCELLED": self = .cancelled
        default: self = .unknown
        }
    }

    public var isActive: Bool { self == .starting || self == .running }
    public var isTerminal: Bool { self == .completed || self == .failed || self == .cancelled }
    public var label: String { rawValue }
}

/// One sorted key/value row from `jobs[].params` or `jobs[].metrics`.
public struct ManagedJobDisplayRow: Sendable, Equatable, Identifiable {
    public var id: String { key }
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

/// One verified entry of `expected_artifacts`.
public struct ManagedJobArtifact: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let exists: Bool
    public let bytes: Int64?
    public let ok: Bool

    public init(path: String, exists: Bool, bytes: Int64?, ok: Bool) {
        self.path = path
        self.exists = exists
        self.bytes = bytes
        self.ok = ok
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? ""
        exists = try container.decodeIfPresent(Bool.self, forKey: .exists) ?? false
        bytes = try container.decodeIfPresent(Int64.self, forKey: .bytes)
        // `ok` is server-derived (exists && bytes > 0); recompute for older payloads.
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok)
            ?? (exists && (bytes ?? 0) > 0)
    }

    public var displayName: String {
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    public var bytesText: String? { bytes.map(ManagedJob.formatBytes) }
}

/// Normalized state of one parallel lane (worker core, symbol, or plan arm)
/// reported inside `jobs[].progress.lanes`.
public enum ManagedJobLaneState: String, Sendable, Equatable {
    case running, queued, done, failed, cancelled, idle

    public init(raw: String?) {
        switch raw?.lowercased() {
        case "running", "active", "working", "starting": self = .running
        case "queued", "pending", "waiting": self = .queued
        case "done", "completed", "ok", "pass", "passed": self = .done
        case "failed", "error": self = .failed
        case "cancelled", "canceled": self = .cancelled
        default: self = .idle
        }
    }

    public var label: String { rawValue.uppercased() }
    public var isRunning: Bool { self == .running }
    public var isQueued: Bool { self == .queued }
    public var isDone: Bool { self == .done }
}

/// One parallel execution lane inside `progress.lanes` (e.g. a rayon worker
/// core, a symbol, or a backtest plan arm).
public struct ManagedJobLane: Sendable, Equatable, Identifiable {
    public let id: String
    public let group: String
    public let label: String
    public let state: ManagedJobLaneState
    public let current: String?
    public let done: Int?
    public let total: Int?
    public let fraction: Double?
    public let elapsedSeconds: Double?
    public let metrics: [ManagedJobDisplayRow]

    public var progressText: String? {
        var parts: [String] = []
        if let done, let total, total > 0 {
            parts.append("\(done)/\(total)")
        }
        if let fraction {
            parts.append("\(Int((fraction * 100).rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var elapsedText: String? {
        guard let elapsedSeconds, elapsedSeconds.isFinite, elapsedSeconds >= 0 else { return nil }
        if elapsedSeconds < 10 { return String(format: "%.1fs", elapsedSeconds) }
        return ManagedJob.formatElapsed(Int(elapsedSeconds.rounded()))
    }
}

/// A managed child job projected by `GET /v1/tasks/{ref}`.
public struct ManagedJob: Codable, Sendable, Equatable, Identifiable {
    public var id: String { jobRef }
    public let jobRef: String
    public let name: String
    public let command: String?
    public let cwd: String?
    public let state: String
    public let pid: Int?
    public let pgid: Int?
    public let exitCode: Int?
    public let cpuPct: Double?
    public let rssBytes: Int64?
    public let ioReadBps: Double?
    public let ioWriteBps: Double?
    public let diskIoBps: Double?
    public let elapsedSeconds: Int?
    public let etaSeconds: Int?
    public let params: JSONValue?
    public let progress: JSONValue?
    public let metrics: JSONValue?
    public let expectedArtifacts: [ManagedJobArtifact]
    public let logPath: String?
    public let logTail: String
    public let startedAt: String?
    public let updatedAt: String?
    public let completedAt: String?

    public init(
        jobRef: String,
        name: String,
        command: String? = nil,
        cwd: String? = nil,
        state: String,
        pid: Int? = nil,
        pgid: Int? = nil,
        exitCode: Int? = nil,
        cpuPct: Double? = nil,
        rssBytes: Int64? = nil,
        ioReadBps: Double? = nil,
        ioWriteBps: Double? = nil,
        diskIoBps: Double? = nil,
        elapsedSeconds: Int? = nil,
        etaSeconds: Int? = nil,
        params: JSONValue? = nil,
        progress: JSONValue? = nil,
        metrics: JSONValue? = nil,
        expectedArtifacts: [ManagedJobArtifact] = [],
        logPath: String? = nil,
        logTail: String = "",
        startedAt: String? = nil,
        updatedAt: String? = nil,
        completedAt: String? = nil
    ) {
        self.jobRef = jobRef
        self.name = name
        self.command = command
        self.cwd = cwd
        self.state = state
        self.pid = pid
        self.pgid = pgid
        self.exitCode = exitCode
        self.cpuPct = cpuPct
        self.rssBytes = rssBytes
        self.ioReadBps = ioReadBps
        self.ioWriteBps = ioWriteBps
        self.diskIoBps = diskIoBps
        self.elapsedSeconds = elapsedSeconds
        self.etaSeconds = etaSeconds
        self.params = params
        self.progress = progress
        self.metrics = metrics
        self.expectedArtifacts = expectedArtifacts
        self.logPath = logPath
        self.logTail = logTail
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
    }

    private enum CodingKeys: String, CodingKey {
        case jobRef, name, command, cwd, state, pid, pgid, exitCode
        case cpuPct, rssBytes, ioReadBps, ioWriteBps, diskIoBps, elapsedSeconds, etaSeconds, params, progress, metrics
        case expectedArtifacts, logPath, logTail, startedAt, updatedAt, completedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jobRef = try container.decodeIfPresent(String.self, forKey: .jobRef) ?? ""
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "job"
        command = try container.decodeIfPresent(String.self, forKey: .command)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        state = try container.decodeIfPresent(String.self, forKey: .state) ?? "UNKNOWN"
        pid = try container.decodeIfPresent(Int.self, forKey: .pid)
        pgid = try container.decodeIfPresent(Int.self, forKey: .pgid)
        exitCode = try container.decodeIfPresent(Int.self, forKey: .exitCode)
        cpuPct = try container.decodeIfPresent(Double.self, forKey: .cpuPct)
        rssBytes = try container.decodeIfPresent(Int64.self, forKey: .rssBytes)
        ioReadBps = try container.decodeIfPresent(Double.self, forKey: .ioReadBps)
        ioWriteBps = try container.decodeIfPresent(Double.self, forKey: .ioWriteBps)
        diskIoBps = try container.decodeIfPresent(Double.self, forKey: .diskIoBps)
        elapsedSeconds = try container.decodeIfPresent(Int.self, forKey: .elapsedSeconds)
        etaSeconds = try container.decodeIfPresent(Int.self, forKey: .etaSeconds)
        params = try container.decodeIfPresent(JSONValue.self, forKey: .params)
        progress = try container.decodeIfPresent(JSONValue.self, forKey: .progress)
        metrics = try container.decodeIfPresent(JSONValue.self, forKey: .metrics)
        expectedArtifacts = try container.decodeIfPresent([ManagedJobArtifact].self,
                                                          forKey: .expectedArtifacts) ?? []
        logPath = try container.decodeIfPresent(String.self, forKey: .logPath)
        logTail = try container.decodeIfPresent(String.self, forKey: .logTail) ?? ""
        startedAt = try container.decodeIfPresent(String.self, forKey: .startedAt)
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
        completedAt = try container.decodeIfPresent(String.self, forKey: .completedAt)
    }
}

extension ManagedJob {
    public var status: ManagedJobStatus { ManagedJobStatus(rawState: state) }
    public var isActive: Bool { status.isActive }
    public var isTerminal: Bool { status.isTerminal }

    private var progressObject: [String: JSONValue]? {
        if case .object(let object)? = progress { return object }
        return nil
    }

    private func firstInt(_ keys: [String]) -> Int? {
        for key in keys {
            if let value = progressObject?[key]?.intValue { return value }
        }
        return nil
    }

    private func firstDouble(_ keys: [String]) -> Double? {
        for key in keys {
            if let value = progressObject?[key]?.doubleValue, value.isFinite { return value }
        }
        return nil
    }

    private func firstString(_ keys: [String]) -> String? {
        for key in keys {
            if let value = progressObject?[key]?.stringValue,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        }
        return nil
    }

    /// Counter keys mirror `jobs::progress_counters` on the server.
    public var progressDone: Int? { firstInt(["done", "current", "completed", "step"]) }
    public var progressTotal: Int? { firstInt(["total", "steps"]) }

    /// `done/total` first, then `fraction` (0…1), then `pct`/`percent` (0…100).
    public var progressFraction: Double? {
        if let done = progressDone, let total = progressTotal, total > 0 {
            return min(1, max(0, Double(done) / Double(total)))
        }
        if let fraction = firstDouble(["fraction"]) {
            return min(1, max(0, fraction))
        }
        if let percent = firstDouble(["pct", "percent"]) {
            return min(1, max(0, percent / 100))
        }
        return nil
    }

    public var progressLabel: String? {
        firstString(["current", "label", "stage", "phase", "detail", "message"])
    }

    /// `1/3 · segA · 33%` when the job reported structured progress.
    public var progressText: String? {
        var parts: [String] = []
        if let done = progressDone, let total = progressTotal {
            parts.append("\(done)/\(total)")
        }
        if let label = progressLabel, label != name { parts.append(label) }
        if let fraction = progressFraction {
            parts.append("\(Int((fraction * 100).rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Effective ETA in seconds: server `eta_seconds` > `progress.eta_seconds` > rate estimate.
    public var effectiveEtaSeconds: Int? {
        guard isActive else { return nil }
        if let etaSeconds, etaSeconds >= 0 { return etaSeconds }
        if let explicit = firstDouble(["eta_seconds", "etaSeconds"]), explicit >= 0 {
            return Int(explicit.rounded())
        }
        if let elapsedSeconds, elapsedSeconds >= 2,
           let fraction = progressFraction, fraction > 0.001, fraction < 0.999 {
            let remaining = Double(elapsedSeconds) * (1.0 - fraction) / fraction
            if remaining.isFinite && remaining >= 0 {
                return Int(remaining.rounded())
            }
        }
        return nil
    }

    public var etaText: String? {
        effectiveEtaSeconds.map { "ETA \(Self.formatElapsed($0))" }
    }

    public var rateText: String? {
        guard let rate = firstDouble(["rate_per_sec", "ratePerSec"]), rate > 0 else { return nil }
        let unit = firstString(["unit"]) ?? "it"
        if rate >= 1 {
            return String(format: "%.1f %@/s", rate, unit)
        }
        return String(format: "%.1f %@/m", rate * 60, unit)
    }

    public var activeWorkers: Int? { firstInt(["active_workers", "activeWorkers"]) }
    public var maxWorkers: Int? { firstInt(["max_workers", "maxWorkers", "threads"]) }

    public var workersText: String? {
        if let active = activeWorkers, let max = maxWorkers, max > 0 {
            return "\(active)/\(max) thr"
        }
        if let max = maxWorkers, max > 0 {
            return "\(max) thr"
        }
        return nil
    }

    /// Parsed parallel execution lanes from `progress.lanes`.
    public var progressLanes: [ManagedJobLane] {
        guard case .array(let items)? = progressObject?["lanes"] else { return [] }
        return items.enumerated().compactMap { index, item -> ManagedJobLane? in
            guard case .object(let obj) = item else { return nil }
            let id = obj["id"]?.stringValue ?? "lane-\(index)"
            let group = (obj["group"]?.stringValue ?? "plan").lowercased()
            let label = obj["label"]?.stringValue ?? id
            let rawStateStr = obj["state"]?.stringValue
            let current = obj["current"]?.stringValue
            let done = obj["done"]?.intValue
            let total = obj["total"]?.intValue
            let fraction: Double?
            if let done, let total, total > 0 {
                fraction = min(1, max(0, Double(done) / Double(total)))
            } else if let f = obj["fraction"]?.doubleValue, f.isFinite {
                fraction = min(1, max(0, f))
            } else if let pct = obj["pct"]?.doubleValue ?? obj["percent"]?.doubleValue, pct.isFinite {
                fraction = min(1, max(0, pct / 100.0))
            } else {
                fraction = nil
            }
            let inferredState: ManagedJobLaneState = {
                if let rawStateStr, !rawStateStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return ManagedJobLaneState(raw: rawStateStr)
                }
                if let done, let total, total > 0, done >= total {
                    return .done
                }
                if let fraction, fraction >= 0.999 {
                    return .done
                }
                if isActive {
                    return .running
                }
                if status == .completed {
                    return .done
                }
                if status == .failed {
                    return .failed
                }
                return .idle
            }()
            let elapsed = obj["elapsed_s"]?.doubleValue ?? obj["elapsedSeconds"]?.doubleValue
            let laneMetrics = Self.rows(from: obj["metrics"])
            return ManagedJobLane(
                id: id,
                group: group,
                label: label,
                state: inferredState,
                current: current,
                done: done,
                total: total,
                fraction: fraction,
                elapsedSeconds: elapsed,
                metrics: laneMetrics
            )
        }
    }

    /// Time-weighted progress fraction:
    /// 1. Explicit backend `progress.time_fraction` / `progress.time_pct` / `weighted_done/weighted_total`
    /// 2. Wall-clock time ratio `elapsed / (elapsed + effectiveEta)` when active
    /// 3. Fallback to `progressFraction`.
    public var timeWeightedProgressFraction: Double? {
        if let tf = firstDouble(["time_fraction", "timeFraction", "weighted_fraction"]) {
            return min(1, max(0, tf))
        }
        if let tp = firstDouble(["time_pct", "timePct", "time_percent"]) {
            return min(1, max(0, tp / 100.0))
        }
        if let wd = firstDouble(["weighted_done", "done_bytes"]),
           let wt = firstDouble(["weighted_total", "total_bytes"]), wt > 0 {
            return min(1, max(0, wd / wt))
        }
        if isActive, let elapsed = elapsedSeconds, elapsed > 0, let eta = effectiveEtaSeconds, eta > 0 {
            let ratio = Double(elapsed) / Double(elapsed + eta)
            return min(0.99, max(0.01, ratio))
        }
        if status == .completed { return 1.0 }
        return progressFraction
    }

    /// True when progress is driven by time/compute-weight rather than naive task count.
    public var isTimeWeightedProgress: Bool {
        if firstDouble(["time_fraction", "timeFraction", "weighted_fraction", "time_pct", "timePct", "time_percent"]) != nil {
            return true
        }
        if firstDouble(["weighted_done", "done_bytes"]) != nil && firstDouble(["weighted_total", "total_bytes"]) != nil {
            return true
        }
        if isActive, let elapsed = elapsedSeconds, elapsed > 0, let eta = effectiveEtaSeconds, eta > 0 {
            return true
        }
        return false
    }

    /// Live-interpolated `(elapsed, remaining, fraction)` advancing smoothly between 2s polls.
    public func liveTimeEstimate(now: Date = Date(), smoothedEtaSeconds: Int? = nil) -> (elapsed: Int, remaining: Int?, fraction: Double?) {
        let baseElapsed = max(0, elapsedSeconds ?? 0)
        let pollDelta: Int = {
            guard isActive, let updatedAt, let updatedDate = TimestampParser.date(from: updatedAt) else { return 0 }
            return max(0, min(12, Int(now.timeIntervalSince(updatedDate).rounded())))
        }()
        let liveElapsed = baseElapsed + pollDelta
        let rawEta = smoothedEtaSeconds ?? effectiveEtaSeconds
        let liveRemaining = rawEta.map { max(1, $0 - pollDelta) }

        if status == .completed {
            return (liveElapsed, 0, 1.0)
        }
        if let explicitTimeFrac = firstDouble(["time_fraction", "timeFraction", "weighted_fraction"]) {
            let base = min(0.99, max(0.0, explicitTimeFrac))
            if let rem = liveRemaining, liveElapsed > 0 {
                let tickBoost = Double(pollDelta) / Double(max(1, liveElapsed + rem))
                return (liveElapsed, rem, min(0.99, max(base, base + tickBoost * 0.5)))
            }
            return (liveElapsed, liveRemaining, base)
        }
        if let rem = liveRemaining, liveElapsed > 0 {
            let ratio = Double(liveElapsed) / Double(liveElapsed + rem)
            return (liveElapsed, rem, min(0.99, max(0.02, ratio)))
        }
        return (liveElapsed, liveRemaining, progressFraction)
    }

    /// Ordered distinct lane groups present in `progressLanes` (`worker`, `symbol`, `arm`, ...).
    public var laneGroups: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        let preferred = ["worker", "symbol", "arm", "plan", "stage"]
        let present = Set(progressLanes.map(\.group))
        for key in preferred where present.contains(key) {
            seen.insert(key)
            ordered.append(key)
        }
        for lane in progressLanes where seen.insert(lane.group).inserted {
            ordered.append(lane.group)
        }
        return ordered
    }

    public var cpuText: String? {
        guard let cpuPct, cpuPct.isFinite else { return nil }
        if cpuPct >= 100 {
            return String(format: "%.1fc", cpuPct / 100.0)
        }
        return String(format: "%.0f%%", cpuPct)
    }

    public var rssText: String? { rssBytes.map(ManagedJob.formatBytes) }

    /// Effective disk read throughput in bytes/sec (top-level field > progress/metrics fallback).
    public var effectiveIoReadBps: Double? {
        if let ioReadBps, ioReadBps.isFinite, ioReadBps >= 0 { return ioReadBps }
        for dict in [progressObject, metricsObject].compactMap({ $0 }) {
            for key in ["io_read_bps", "disk_read_bps", "read_bps"] {
                if let v = dict[key]?.doubleValue, v.isFinite, v >= 0 { return v }
            }
            for key in ["io_read_mb_s", "disk_read_mb_s", "read_mb_s"] {
                if let v = dict[key]?.doubleValue, v.isFinite, v >= 0 { return v * 1_048_576.0 }
            }
        }
        return nil
    }

    /// Effective disk write throughput in bytes/sec (top-level field > progress/metrics fallback).
    public var effectiveIoWriteBps: Double? {
        if let ioWriteBps, ioWriteBps.isFinite, ioWriteBps >= 0 { return ioWriteBps }
        for dict in [progressObject, metricsObject].compactMap({ $0 }) {
            for key in ["io_write_bps", "disk_write_bps", "write_bps"] {
                if let v = dict[key]?.doubleValue, v.isFinite, v >= 0 { return v }
            }
            for key in ["io_write_mb_s", "disk_write_mb_s", "write_mb_s"] {
                if let v = dict[key]?.doubleValue, v.isFinite, v >= 0 { return v * 1_048_576.0 }
            }
        }
        return nil
    }

    /// Effective total disk I/O throughput in bytes/sec.
    public var effectiveDiskIoBps: Double? {
        if let diskIoBps, diskIoBps.isFinite, diskIoBps >= 0 { return diskIoBps }
        let read = effectiveIoReadBps
        let write = effectiveIoWriteBps
        if read != nil || write != nil {
            return (read ?? 0) + (write ?? 0)
        }
        for dict in [progressObject, metricsObject].compactMap({ $0 }) {
            for key in ["disk_io_bps", "io_bps"] {
                if let v = dict[key]?.doubleValue, v.isFinite, v >= 0 { return v }
            }
            for key in ["disk_io_mb_s", "io_mb_s"] {
                if let v = dict[key]?.doubleValue, v.isFinite, v >= 0 { return v * 1_048_576.0 }
            }
        }
        return nil
    }

    public var diskIoText: String? {
        effectiveDiskIoBps.map(ManagedJob.formatBytesPerSecond)
    }

    /// Compact R/W breakdown badge when both read and write rates are available.
    public var diskIoBreakdownText: String? {
        guard let read = effectiveIoReadBps, let write = effectiveIoWriteBps else { return nil }
        return "R \(ManagedJob.formatCompactRate(read)) · W \(ManagedJob.formatCompactRate(write))"
    }

    public var elapsedText: String? { elapsedSeconds.map(ManagedJob.formatElapsed) }

    /// Stable, sorted display rows for the Parameters/Metrics grids.
    public var paramRows: [ManagedJobDisplayRow] { Self.rows(from: params) }
    public var metricRows: [ManagedJobDisplayRow] { Self.rows(from: metrics) }

    private var isBuildOrUtilityName: Bool {
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let buildPrefixes = [
            "build-", "build_", "export-", "export_", "compile-", "compile_",
            "cargo-", "cargo_", "cargo ", "test-build", "diagnose_", "diag_",
        ]
        return buildPrefixes.contains { lowered.hasPrefix($0) }
    }

    /// True when this job is a first-class strategy experiment (`loop-exp run`,
    /// explicit `params.kind == "experiment"`, `exp_` ref, arm lanes, or carries experiment telemetry).
    /// Excludes pure build/export helper runs unless they carry arm lanes or HFT performance KPIs.
    public var isExperiment: Bool {
        let hasArmLanes = progressLanes.contains(where: { $0.group == "arm" })
        let hasPerfMetrics = !heroKPIs.isEmpty || !baselineDeltas.isEmpty || !equityCurve.isEmpty || advisoryGate != nil
        if isBuildOrUtilityName && !hasArmLanes && !hasPerfMetrics {
            return false
        }
        if jobRef.lowercased().hasPrefix("exp_") { return true }
        if let kind = paramsObject?["kind"]?.stringValue?.lowercased(), kind == "experiment" {
            return true
        }
        if fingerprint != nil { return true }
        if hasPerfMetrics || !anomalies.isEmpty || hasArmLanes {
            return true
        }
        return false
    }

    /// True when a non-experiment job is a short-lived or miscellaneous utility/build/diagnostic
    /// task (e.g., 10s `diagnose_snxx_nvdl`, `cargo build`, auto-adopted short scripts) that
    /// should stay hidden from the primary conversation top bar.
    public var isNoiseOrShortMiscJob: Bool {
        if isExperiment { return false }

        let loweredName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let loweredCmd = (command ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let miscNamePrefixes = [
            "diagnose_", "diag_", "debug_", "check_", "verify_", "inspect_", "probe_",
            "build-", "build_", "export-", "export_", "compile-", "compile_",
            "cargo", "rustc", "swift", "git", "pytest", "tmp_", "test_",
            "ls", "cat", "grep", "rg", "jq", "sed", "awk", "cp", "mv", "rm",
            "rsync", "scp", "ssh", "tar", "zstd", "gzip", "curl", "wget", "pip", "npm", "brew",
        ]
        let isMiscByName = miscNamePrefixes.contains { prefix in
            loweredName == prefix || loweredName.hasPrefix(prefix) || loweredName.hasPrefix("\(prefix) ")
        }
        let isMiscByCmd = loweredCmd.contains("cargo build")
            || loweredCmd.contains("cargo test")
            || loweredCmd.contains("cargo check")
            || loweredCmd.contains("swift test")
            || loweredCmd.contains("swift build")
            || loweredCmd.contains("diagnose_")

        let isAutoAdopted: Bool = {
            if case .bool(true)? = paramsObject?["adopted"] { return true }
            if let src = paramsObject?["source"]?.stringValue?.lowercased(), src == "auto_adopt" {
                return true
            }
            return false
        }()

        let hasRichTelemetry = !metricRows.isEmpty || !progressLanes.isEmpty
        let elapsed = elapsedSeconds ?? 0

        if isTerminal {
            if isMiscByName || isMiscByCmd { return true }
            if elapsed < 30 && !hasRichTelemetry { return true }
            if isAutoAdopted && !hasRichTelemetry && elapsed < 120 { return true }
            return false
        }

        // Active non-experiment job: hide trivial short utilities until they run >= 30s or report progress.
        if (isMiscByName || isMiscByCmd) && progressFraction == nil && !hasRichTelemetry && elapsed < 30 {
            return true
        }
        return false
    }

    /// True when this job warrants surfacing the top runtime / experiment panel.
    public var shouldDisplayInPanel: Bool {
        if isExperiment { return true }
        return !isNoiseOrShortMiscJob
    }

    /// Concise 1-line command summary for un-instrumented experiments (strips PATH / env boilerplate).
    public var compactCommandSummary: String? {
        guard let raw = command?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let cleaned = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= 110 { return cleaned }
        return String(cleaned.prefix(107)) + "…"
    }

    /// Last `maxLines` non-empty trimmed lines of `logTail` for un-instrumented fallback cards.
    public func logPreviewLines(maxLines: Int = 4) -> [String] {
        guard maxLines > 0 else { return [] }
        let lines = logTail
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }
        return Array(lines.suffix(maxLines))
    }

    /// High-contrast Hero KPI cards for the Experiment Board (up to 6 cards).
    public var heroKPIs: [ManagedJobHeroKPI] {
        guard let obj = metricsObject, !obj.isEmpty else { return [] }

        func lookupNumber(_ keys: [String]) -> Double? {
            for key in keys {
                if let v = obj[key]?.doubleValue, v.isFinite { return v }
                if let s = obj[key]?.stringValue, let v = Self.parseNumericMetric(s) { return v }
            }
            // Fallback to nested latency buckets (prefer 2.5ms, then 1.2ms, then first sorted).
            let preferredBuckets = ["2.5ms", "1.2ms", "5.0ms"]
            let nestedKeys = preferredBuckets.filter { obj[$0] != nil } + obj.keys.sorted()
            for bucket in nestedKeys {
                guard case .object(let sub)? = obj[bucket] else { continue }
                for key in keys {
                    if let v = sub[key]?.doubleValue, v.isFinite { return v }
                    if let s = sub[key]?.stringValue, let v = Self.parseNumericMetric(s) { return v }
                }
            }
            return nil
        }

        func lookupString(_ keys: [String]) -> String? {
            for key in keys {
                if let s = obj[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    return s
                }
            }
            return nil
        }

        var cards: [ManagedJobHeroKPI] = []

        if let netBp = lookupNumber(["net_bp", "mean_net_bp", "pnl_bp"]) {
            cards.append(ManagedJobHeroKPI(
                id: "net_bp",
                label: "NET BP",
                value: String(format: "%+.2f bp", netBp),
                detail: nil,
                polarity: netBp > 0 ? .positive : (netBp < 0 ? .negative : .neutral)
            ))
        }

        if let netUsd = lookupNumber(["net_usd", "pnl_usd", "total_pnl_usd", "mean_net_usd"]) {
            let formatted = netUsd >= 0
                ? String(format: "+$%.2f", netUsd)
                : String(format: "-$%.2f", abs(netUsd))
            cards.append(ManagedJobHeroKPI(
                id: "net_usd",
                label: "NET USD",
                value: formatted,
                detail: nil,
                polarity: netUsd > 0 ? .positive : (netUsd < 0 ? .negative : .neutral)
            ))
        }

        if let makerPct = lookupNumber(["maker_pct", "maker_fill_pct"]) {
            let pct = makerPct <= 1.0 && makerPct >= 0.0 ? makerPct * 100.0 : makerPct
            cards.append(ManagedJobHeroKPI(
                id: "maker_pct",
                label: "MAKER %",
                value: String(format: "%.1f%%", pct),
                detail: nil,
                polarity: pct >= 85.0 ? .positive : .neutral
            ))
        }

        if let fills = lookupNumber(["fills", "total_fills", "n_fills"]) {
            let intVal = Int64(fills.rounded())
            cards.append(ManagedJobHeroKPI(
                id: "fills",
                label: "FILLS",
                value: Self.formatGroupedInt(intVal),
                detail: lookupNumber(["n_symbols"]).map { "\(Int($0.rounded())) syms" },
                polarity: .neutral
            ))
        }

        if let bootP05 = lookupNumber(["boot_p05", "boot_p5"]) {
            cards.append(ManagedJobHeroKPI(
                id: "boot_p05",
                label: "BOOT P05",
                value: String(format: "%+.2f bp", bootP05),
                detail: nil,
                polarity: bootP05 > 0 ? .positive : .negative
            ))
        } else if let maxDd = lookupNumber(["max_dd", "max_drawdown", "max_dd_usd"]) {
            let formatted = maxDd < 0
                ? String(format: "-$%.2f", abs(maxDd))
                : String(format: "$%.2f", maxDd)
            let stopsDetail = lookupNumber(["stops", "stop_count"]).map { "\(Int($0.rounded())) stops" }
            cards.append(ManagedJobHeroKPI(
                id: "max_dd",
                label: "MAX DD",
                value: formatted,
                detail: stopsDetail,
                polarity: abs(maxDd) > 0 ? .negative : .neutral
            ))
        } else if let stops = lookupNumber(["stops", "stop_count"]) {
            let count = Int(stops.rounded())
            cards.append(ManagedJobHeroKPI(
                id: "stops",
                label: "STOPS",
                value: "\(count)",
                detail: nil,
                polarity: count == 0 ? .positive : .negative
            ))
        }

        if let bestArm = lookupString(["best_arm", "winner", "champion"]) {
            cards.append(ManagedJobHeroKPI(
                id: "best_arm",
                label: "BEST ARM",
                value: bestArm,
                detail: nil,
                polarity: .positive
            ))
        } else if let sharpe = lookupNumber(["sharpe"]) {
            cards.append(ManagedJobHeroKPI(
                id: "sharpe",
                label: "SHARPE",
                value: String(format: "%.2f", sharpe),
                detail: nil,
                polarity: sharpe > 0 ? .positive : (sharpe < 0 ? .negative : .neutral)
            ))
        } else if let inflight = lookupNumber(["inflight_pct"]) {
            cards.append(ManagedJobHeroKPI(
                id: "inflight_pct",
                label: "INFLIGHT",
                value: String(format: "%.1f%%", inflight),
                detail: nil,
                polarity: inflight >= 10.0 ? .negative : .positive
            ))
        }

        if !cards.isEmpty {
            return Array(cards.prefix(6))
        }

        // Generic scalar fallback for non-HFT experiments.
        return scalarMetricRows.prefix(6).map { row in
            let polarity: ManagedJobKPIPolarity = {
                let k = row.key.lowercased()
                guard k.contains("pnl") || k.contains("bp") || k.contains("usd")
                        || k.contains("return") || k.contains("sharpe") else {
                    return .neutral
                }
                if let n = Self.parseNumericMetric(row.value) {
                    if n > 0 { return .positive }
                    if n < 0 { return .negative }
                }
                return .neutral
            }()
            return ManagedJobHeroKPI(
                id: row.key,
                label: row.key.replacingOccurrences(of: "_", with: " ").uppercased(),
                value: row.value,
                detail: nil,
                polarity: polarity
            )
        }
    }

    /// Pivots `progressLanes` whose labels carry `@<lat>ms` (e.g. `"B0_Control @1.2ms"`,
    /// `"leadmm_v113_stage2_5 @2.5ms"`) into an Arm × Latency matrix table.
    public var armLatencyMatrix: ManagedJobArmMatrix? {
        let lanes = progressLanes
        guard !lanes.isEmpty else { return nil }

        var latencySet = Set<String>()
        var armOrder: [String] = []
        var cellsByArm: [String: [String: ManagedJobLane]] = [:]
        var fallbackLaneByArm: [String: ManagedJobLane] = [:]

        for lane in lanes {
            if let (armName, latency) = Self.splitArmLatencyLabel(lane.label) {
                latencySet.insert(latency)
                if cellsByArm[armName] == nil {
                    armOrder.append(armName)
                    cellsByArm[armName] = [:]
                }
                cellsByArm[armName]?[latency] = lane
            } else if lane.group == "arm" {
                let armName = lane.label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !armName.isEmpty {
                    if cellsByArm[armName] == nil {
                        armOrder.append(armName)
                        cellsByArm[armName] = [:]
                    }
                    fallbackLaneByArm[armName] = lane
                }
            }
        }

        guard !latencySet.isEmpty, !armOrder.isEmpty else { return nil }

        let sortedLatencies = latencySet.sorted { lhs, rhs in
            let lNum = Self.parseLatencyMs(lhs) ?? Double.greatestFiniteMagnitude
            let rNum = Self.parseLatencyMs(rhs) ?? Double.greatestFiniteMagnitude
            if lNum != rNum { return lNum < rNum }
            return lhs < rhs
        }

        let explicitBestArm = metricsObject?["best_arm"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? metricsObject?["winner"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        var draftRows: [ManagedJobArmMatrixRow] = armOrder.map { armName in
            let cells = cellsByArm[armName] ?? [:]
            let allLanes = Array(cells.values) + (fallbackLaneByArm[armName].map { [$0] } ?? [])

            let rowState: ManagedJobLaneState = {
                if allLanes.contains(where: \.state.isRunning) { return .running }
                if allLanes.contains(where: { $0.state == .failed }) { return .failed }
                if !allLanes.isEmpty && allLanes.allSatisfy(\.state.isDone) { return .done }
                if allLanes.contains(where: \.state.isQueued) { return .queued }
                return .idle
            }()

            let liveLane = fallbackLaneByArm[armName]
            let progressFraction: Double? = {
                if let f = liveLane?.fraction { return f }
                let fractions = cells.values.compactMap(\.fraction)
                if !fractions.isEmpty {
                    return fractions.reduce(0, +) / Double(fractions.count)
                }
                let doneCount = cells.values.filter(\.state.isDone).count
                return sortedLatencies.isEmpty ? nil : Double(doneCount) / Double(sortedLatencies.count)
            }()

            let progressText: String? = {
                if let text = liveLane?.progressText { return text }
                if rowState.isRunning {
                    let doneCount = cells.values.filter(\.state.isDone).count
                    return "\(doneCount)/\(sortedLatencies.count)"
                }
                return nil
            }()

            let primaryCell = cells["2.5ms"]
                ?? sortedLatencies.compactMap({ cells[$0] }).first
            let primaryNetBp = primaryCell.flatMap { Self.laneMetricDouble($0, keys: ["net_bp", "pnl_bp"]) }
            let primaryNetUsd = primaryCell.flatMap { Self.laneMetricDouble($0, keys: ["net_usd", "pnl_usd"]) }
            let fills = primaryCell.flatMap { Self.laneMetricDouble($0, keys: ["fills", "n_fills"]) }.map { Int($0.rounded()) }
            let gate = primaryCell?.advisoryGate ?? allLanes.compactMap(\.advisoryGate).first

            return ManagedJobArmMatrixRow(
                armName: armName,
                state: rowState,
                progressFraction: progressFraction,
                progressText: progressText,
                cellsByLatency: cells,
                primaryNetBp: primaryNetBp,
                primaryNetUsd: primaryNetUsd,
                fills: fills,
                advisoryGate: gate,
                isBest: false
            )
        }

        // Determine winning arm (explicit metrics.best_arm or highest primaryNetBp among done rows).
        var bestArmName: String? = nil
        if let explicit = explicitBestArm, !explicit.isEmpty,
           draftRows.contains(where: { $0.armName == explicit }) {
            bestArmName = explicit
        } else if draftRows.count >= 2 {
            bestArmName = draftRows
                .filter { $0.state.isDone && $0.primaryNetBp != nil }
                .max(by: { ($0.primaryNetBp ?? -.infinity) < ($1.primaryNetBp ?? -.infinity) })?
                .armName
        }

        if let bestArmName {
            draftRows = draftRows.map { row in
                ManagedJobArmMatrixRow(
                    armName: row.armName,
                    state: row.state,
                    progressFraction: row.progressFraction,
                    progressText: row.progressText,
                    cellsByLatency: row.cellsByLatency,
                    primaryNetBp: row.primaryNetBp,
                    primaryNetUsd: row.primaryNetUsd,
                    fills: row.fills,
                    advisoryGate: row.advisoryGate,
                    isBest: row.armName == bestArmName
                )
            }
        }

        return ManagedJobArmMatrix(latencies: sortedLatencies, rows: draftRows)
    }

    public static func splitArmLatencyLabel(_ label: String) -> (arm: String, latency: String)? {
        guard let atRange = label.range(of: "@", options: .backwards) else { return nil }
        let arm = label[..<atRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let latency = label[atRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !arm.isEmpty, !latency.isEmpty, parseLatencyMs(latency) != nil else { return nil }
        return (arm, latency)
    }

    public static func parseLatencyMs(_ raw: String) -> Double? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasSuffix("ms") {
            return Double(lower.dropLast(2).trimmingCharacters(in: .whitespaces))
        }
        if lower.hasSuffix("us") {
            return Double(lower.dropLast(2).trimmingCharacters(in: .whitespaces)).map { $0 / 1000.0 }
        }
        if lower.hasSuffix("s") {
            return Double(lower.dropLast(1).trimmingCharacters(in: .whitespaces)).map { $0 * 1000.0 }
        }
        return nil
    }

    public static func parseNumericMetric(_ raw: String) -> Double? {
        let cleaned = raw
            .replacingOccurrences(of: "bp", with: "")
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v = Double(cleaned), v.isFinite else { return nil }
        return v
    }

    public static func laneMetricDouble(_ lane: ManagedJobLane, keys: [String]) -> Double? {
        for key in keys {
            if let row = lane.metrics.first(where: { $0.key.lowercased() == key }),
               let v = parseNumericMetric(row.value) {
                return v
            }
        }
        return nil
    }

    private static func formatGroupedInt(_ value: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// Clean scalar KPI metric rows for the Experiment Card grid, flattening
    /// nested latency/sub-metric dicts (e.g. `1.2ms.net_bp`) while excluding
    /// structural visualization payloads (`equity_curve`, `anomalies`, `vs_champion`, `gates`).
    public var scalarMetricRows: [ManagedJobDisplayRow] {
        guard let obj = metricsObject else { return [] }
        let excluded: Set<String> = [
            "equity_curve", "pnl_curve", "sparkline", "anomalies", "warnings",
            "vs_champion", "vs_baseline", "baseline_deltas", "gates", "advisory_gate",
            "lanes", "arms", "workers",
        ]
        var flat: [ManagedJobDisplayRow] = []
        for key in obj.keys.sorted() {
            let lower = key.lowercased()
            if excluded.contains(lower) { continue }
            guard let val = obj[key] else { continue }
            switch val {
            case .string, .number, .bool:
                flat.append(ManagedJobDisplayRow(key: key, value: val.displayText))
            case .object(let sub):
                for subKey in sub.keys.sorted() {
                    guard let subVal = sub[subKey] else { continue }
                    switch subVal {
                    case .string, .number, .bool:
                        flat.append(ManagedJobDisplayRow(key: "\(key).\(subKey)", value: subVal.displayText))
                    default:
                        continue
                    }
                }
            default:
                continue
            }
        }
        let priority = [
            "net_bp", "net_usd", "boot_p05", "boot_p5", "fills",
            "max_dd", "sharpe", "maker_pct", "inflight_pct", "win_rate",
        ]
        let prioritized = priority.flatMap { pref in
            flat.filter {
                let k = $0.key.lowercased()
                return k == pref || k.hasSuffix(".\(pref)")
            }
        }
        var seen = Set<String>()
        var ordered: [ManagedJobDisplayRow] = []
        for row in prioritized + flat where seen.insert(row.key).inserted {
            ordered.append(row)
        }
        return Array(ordered.prefix(12))
    }

    private static func rows(from value: JSONValue?) -> [ManagedJobDisplayRow] {
        guard case .object(let object)? = value else { return [] }
        return object.keys.sorted().map { key in
            ManagedJobDisplayRow(key: key, value: object[key]?.displayText ?? "—")
        }
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let value = Double(bytes)
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1_048_576 { return String(format: "%.1f KB", value / 1024) }
        if bytes < 1_073_741_824 { return String(format: "%.1f MB", value / 1_048_576) }
        return String(format: "%.2f GB", value / 1_073_741_824)
    }

    public static func formatBytesPerSecond(_ bytesPerSec: Double) -> String {
        let value = max(0, bytesPerSec)
        if !value.isFinite { return "0 B/s" }
        if value < 1024 { return String(format: "%.0f B/s", value) }
        if value < 1_048_576 { return String(format: "%.1f KB/s", value / 1024.0) }
        if value < 1_073_741_824 { return String(format: "%.1f MB/s", value / 1_048_576.0) }
        return String(format: "%.2f GB/s", value / 1_073_741_824.0)
    }

    public static func formatCompactRate(_ bytesPerSec: Double) -> String {
        let value = max(0, bytesPerSec)
        if !value.isFinite { return "0B" }
        if value < 1024 { return String(format: "%.0fB", value) }
        if value < 1_048_576 { return String(format: "%.0fK", value / 1024.0) }
        if value < 1_073_741_824 { return String(format: "%.1fM", value / 1_048_576.0) }
        return String(format: "%.2fG", value / 1_073_741_824.0)
    }

    public static func formatElapsed(_ seconds: Int) -> String {
        let total = max(0, seconds)
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return String(format: "%dm %02ds", minutes, total % 60) }
        return String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }

    // MARK: - Strategy Research Telemetry (Passive & Zero-Config)

    /// Ordered numeric equity / cumulative PnL series for sparkline rendering.
    /// Reads `metrics.equity_curve`, `metrics.pnl_curve`, `progress.equity_curve`,
    /// or `progress.sparkline` (supports `[Double]` or `[{y|value|pnl}]`).
    public var equityCurve: [Double] {
        let candidates: [JSONValue?] = [
            metricsObject?["equity_curve"],
            metricsObject?["pnl_curve"],
            progressObject?["equity_curve"],
            progressObject?["pnl_curve"],
            progressObject?["sparkline"],
        ]
        for candidate in candidates {
            guard case .array(let items)? = candidate else { continue }
            var values: [Double] = []
            for item in items {
                if let d = item.doubleValue, d.isFinite {
                    values.append(d)
                } else if case .object(let obj) = item,
                          let d = (obj["y"] ?? obj["value"] ?? obj["pnl"] ?? obj["equity"])?.doubleValue,
                          d.isFinite {
                    values.append(d)
                }
            }
            if values.count >= 2 { return values }
        }
        return []
    }

    /// Process anomalies / risk warnings surfaced during or after a run
    /// (prevents "mean-hides-tail-risk" blind spots).
    public var anomalies: [ManagedJobAnomaly] {
        var out: [ManagedJobAnomaly] = []
        let sources: [JSONValue?] = [
            progressObject?["anomalies"],
            metricsObject?["anomalies"],
            progressObject?["warnings"],
            metricsObject?["warnings"],
        ]
        for source in sources {
            guard case .array(let items)? = source else { continue }
            for (idx, item) in items.enumerated() {
                switch item {
                case .string(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        out.append(ManagedJobAnomaly(
                            id: "anom-\(out.count)-\(idx)",
                            label: trimmed,
                            detail: nil,
                            severity: "warn",
                            pointIndex: nil
                        ))
                    }
                case .object(let obj):
                    let label = obj["label"]?.stringValue
                        ?? obj["title"]?.stringValue
                        ?? obj["message"]?.stringValue
                        ?? obj["code"]?.stringValue
                        ?? "Anomaly"
                    let detail = obj["detail"]?.stringValue ?? obj["at"]?.stringValue
                    let severity = obj["severity"]?.stringValue ?? "warn"
                    let pointIndex = obj["index"]?.intValue ?? obj["step"]?.intValue
                    out.append(ManagedJobAnomaly(
                        id: "anom-\(out.count)-\(idx)",
                        label: label,
                        detail: detail,
                        severity: severity,
                        pointIndex: pointIndex
                    ))
                default:
                    break
                }
            }
        }
        return out
    }

    /// Experiment provenance fingerprint (git SHA, branch, dirty flag, tag, hypothesis).
    public var fingerprint: ManagedJobFingerprint? {
        func lookupString(_ keys: [String]) -> String? {
            for dict in [paramsObject, metricsObject, progressObject].compactMap({ $0 }) {
                for key in keys {
                    if let s = dict[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !s.isEmpty {
                        return s
                    }
                }
            }
            return nil
        }
        let gitSha = lookupString(["git_sha", "gitSha", "commit", "sha"])
        let branch = lookupString(["git_branch", "gitBranch", "branch"])
        let tag = lookupString(["strategy_tag", "strategyTag", "tag"])
        let hypothesis = lookupString(["hypothesis"])
        let dirty: Bool? = [paramsObject, metricsObject, progressObject].compactMap { $0 }.lazy.compactMap { dict -> Bool? in
            if case .bool(let b)? = dict["git_dirty"] ?? dict["dirty"] { return b }
            return nil
        }.first

        guard gitSha != nil || tag != nil || hypothesis != nil else { return nil }
        return ManagedJobFingerprint(
            gitSha: gitSha,
            branch: branch,
            dirty: dirty ?? false,
            tag: tag,
            hypothesis: hypothesis
        )
    }

    /// Metric deltas against Champion / Baseline when reported in `metrics.vs_champion`,
    /// `metrics.vs_baseline`, or `metrics.baseline_delta`.
    public var baselineDeltas: [ManagedJobBaselineDelta] {
        let container = metricsObject?["vs_champion"]
            ?? metricsObject?["vs_baseline"]
            ?? metricsObject?["baseline_delta"]
        guard case .object(let obj)? = container else { return [] }
        if case .array(let deltas)? = obj["deltas"] {
            return deltas.compactMap { item -> ManagedJobBaselineDelta? in
                guard case .object(let d) = item,
                      let metric = d["metric"]?.stringValue,
                      let delta = d["delta"]?.doubleValue else { return nil }
                return ManagedJobBaselineDelta(
                    metric: metric,
                    delta: delta,
                    championName: obj["champion_name"]?.stringValue ?? obj["champion_exp_ref"]?.stringValue
                )
            }
        }
        return obj.keys.sorted().compactMap { key -> ManagedJobBaselineDelta? in
            guard let delta = obj[key]?.doubleValue else { return nil }
            return ManagedJobBaselineDelta(metric: key, delta: delta, championName: nil)
        }
    }

    /// Advisory gate badge derived either from explicit `metrics.gates` / `metrics.verdict`
    /// or passively from standard HFT metrics (`boot_p05`, `inflight_pct`, `fills`, `net_bp`).
    public var advisoryGate: ManagedJobAdvisoryGate? {
        if case .object(let gateObj)? = metricsObject?["gates"],
           let status = gateObj["status"]?.stringValue {
            let passed = gateObj["passed"]?.intValue
            let failed = gateObj["failed"]?.intValue
            let summary: String
            if let passed, let failed {
                summary = "\(status.uppercased()) (\(passed)/\(passed + failed))"
            } else {
                summary = status.uppercased()
            }
            return ManagedJobAdvisoryGate(status: status.uppercased(), summary: summary)
        }
        return ManagedJobAdvisoryGate.evaluate(from: metricRows)
    }

    private var metricsObject: [String: JSONValue]? {
        if case .object(let object)? = metrics { return object }
        return nil
    }

    private var paramsObject: [String: JSONValue]? {
        if case .object(let object)? = params { return object }
        return nil
    }
}

public enum ManagedJobKPIPolarity: String, Sendable, Equatable {
    case positive
    case negative
    case neutral
}

public struct ManagedJobHeroKPI: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let value: String
    public let detail: String?
    public let polarity: ManagedJobKPIPolarity

    public init(id: String, label: String, value: String, detail: String? = nil, polarity: ManagedJobKPIPolarity = .neutral) {
        self.id = id
        self.label = label
        self.value = value
        self.detail = detail
        self.polarity = polarity
    }
}

public struct ManagedJobArmMatrixRow: Sendable, Equatable, Identifiable {
    public var id: String { armName }
    public let armName: String
    public let state: ManagedJobLaneState
    public let progressFraction: Double?
    public let progressText: String?
    public let cellsByLatency: [String: ManagedJobLane]
    public let primaryNetBp: Double?
    public let primaryNetUsd: Double?
    public let fills: Int?
    public let advisoryGate: ManagedJobAdvisoryGate?
    public let isBest: Bool
}

public struct ManagedJobArmMatrix: Sendable, Equatable {
    public let latencies: [String]
    public let rows: [ManagedJobArmMatrixRow]
}

public struct ManagedJobAnomaly: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let detail: String?
    public let severity: String
    public let pointIndex: Int?
}

public struct ManagedJobFingerprint: Sendable, Equatable {
    public let gitSha: String?
    public let branch: String?
    public let dirty: Bool
    public let tag: String?
    public let hypothesis: String?

    public var shortSha: String? {
        guard let gitSha else { return nil }
        let short = String(gitSha.prefix(7))
        return dirty ? "\(short)*" : short
    }
}

public struct ManagedJobBaselineDelta: Sendable, Equatable, Identifiable {
    public var id: String { metric }
    public let metric: String
    public let delta: Double
    public let championName: String?

    public var formattedDelta: String {
        let lower = metric.lowercased()
        if lower.contains("bp") { return String(format: "%+.2f bp", delta) }
        if lower.contains("pct") || lower.contains("rate") { return String(format: "%+.1f%%", delta) }
        if lower.contains("usd") || lower.contains("pnl") {
            return delta >= 0 ? String(format: "+$%.2f", delta) : String(format: "-$%.2f", abs(delta))
        }
        if abs(delta.truncatingRemainder(dividingBy: 1)) < 1e-9 && abs(delta) < 1e12 {
            return String(format: "%+lld", Int64(delta.rounded()))
        }
        return String(format: "%+.3f", delta)
    }

    /// Lower-is-better metrics invert semantic coloring.
    public var isImprovement: Bool {
        let lower = metric.lowercased()
        if lower.contains("inflight") || lower.contains("dd") || lower.contains("drawdown") || lower.contains("loss") {
            return delta < 0
        }
        return delta > 0
    }
}

public struct ManagedJobAdvisoryGate: Sendable, Equatable {
    public let status: String // PASS | MARGINAL | FAIL | NO_GO
    public let summary: String

    public static func evaluate(from rows: [ManagedJobDisplayRow]) -> ManagedJobAdvisoryGate? {
        guard !rows.isEmpty else { return nil }
        let lookup = Dictionary(uniqueKeysWithValues: rows.map { ($0.key.lowercased(), $0.value) })
        if let explicit = lookup["verdict"] ?? lookup["gate"] {
            let up = explicit.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if ["PASS", "MARGINAL", "NO_GO", "FAIL"].contains(up) {
                return ManagedJobAdvisoryGate(status: up, summary: up)
            }
        }
        func num(_ keys: [String]) -> Double? {
            for k in keys {
                if let raw = lookup[k] {
                    let cleaned = raw.replacingOccurrences(of: "%", with: "")
                        .replacingOccurrences(of: "bp", with: "")
                        .replacingOccurrences(of: "$", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    if let v = Double(cleaned), v.isFinite { return v }
                }
            }
            return nil
        }
        let bootP05 = num(["boot_p05", "boot_p5", "2.5ms.boot_p05", "1.2ms.boot_p05"])
        let inflight = num(["inflight_pct", "2.5ms.inflight_pct"])
        let fills = num(["fills"])
        let netBp = num(["net_bp", "2.5ms.net_bp", "1.2ms.net_bp"])

        guard bootP05 != nil || inflight != nil || netBp != nil else { return nil }

        var fails = 0
        var warns = 0
        if let b = bootP05, b <= 0 { fails += 1 }
        if let inf = inflight, inf >= 10.0 { fails += 1 }
        if let nb = netBp, nb < 0 { fails += 1 }
        if let f = fills, f < 30 { warns += 1 }

        if fails > 0 {
            return ManagedJobAdvisoryGate(status: "FAIL", summary: "GATE FAIL")
        }
        if warns > 0 {
            return ManagedJobAdvisoryGate(status: "MARGINAL", summary: "MARGINAL")
        }
        return ManagedJobAdvisoryGate(status: "PASS", summary: "GATE PASS")
    }
}

extension ManagedJobLane {
    /// Passive advisory gate badge per lane (arm / symbol) in the multi-arm table.
    public var advisoryGate: ManagedJobAdvisoryGate? {
        ManagedJobAdvisoryGate.evaluate(from: metrics)
    }
}

// MARK: - Hot-Reloadable Model Routing Policy (`/v1/routing/policy`)

private struct RoutingAnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { self.stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private extension KeyedDecodingContainer where K == RoutingAnyKey {
    func decodeFirst<T: Decodable>(_ type: T.Type, keys: [String]) throws -> T? {
        for k in keys {
            let key = RoutingAnyKey(k)
            if contains(key), let val = try decodeIfPresent(type, forKey: key) {
                return val
            }
        }
        return nil
    }
}

public struct ProviderModelPolicy: Codable, Sendable, Equatable {
    public var defaultModel: String
    public var allowedModels: [String]
    public var allowCliDefault: Bool

    public init(defaultModel: String, allowedModels: [String], allowCliDefault: Bool = true) {
        self.defaultModel = defaultModel
        self.allowedModels = allowedModels
        self.allowCliDefault = allowCliDefault
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: RoutingAnyKey.self)
        defaultModel = try c.decodeFirst(String.self, keys: ["default_model", "defaultModel"]) ?? ""
        allowedModels = try c.decodeFirst([String].self, keys: ["allowed_models", "allowedModels"]) ?? []
        allowCliDefault = try c.decodeFirst(Bool.self, keys: ["allow_cli_default", "allowCliDefault"]) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: RoutingAnyKey.self)
        try c.encode(defaultModel, forKey: RoutingAnyKey("default_model"))
        try c.encode(allowedModels, forKey: RoutingAnyKey("allowed_models"))
        try c.encode(allowCliDefault, forKey: RoutingAnyKey("allow_cli_default"))
    }
}

public struct RoutingQuotaThresholds: Codable, Sendable, Equatable {
    public var opencode5hL0MinPct: Double
    public var opencode5hL2MinPct: Double

    public init(opencode5hL0MinPct: Double = 15.0, opencode5hL2MinPct: Double = 25.0) {
        self.opencode5hL0MinPct = opencode5hL0MinPct
        self.opencode5hL2MinPct = opencode5hL2MinPct
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: RoutingAnyKey.self)
        opencode5hL0MinPct = try c.decodeFirst(
            Double.self,
            keys: ["opencode_5h_l0_min_pct", "opencode5HL0MinPct", "opencode5hL0MinPct"]
        ) ?? 15.0
        opencode5hL2MinPct = try c.decodeFirst(
            Double.self,
            keys: ["opencode_5h_l2_min_pct", "opencode5HL2MinPct", "opencode5hL2MinPct"]
        ) ?? 25.0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: RoutingAnyKey.self)
        try c.encode(opencode5hL0MinPct, forKey: RoutingAnyKey("opencode_5h_l0_min_pct"))
        try c.encode(opencode5hL2MinPct, forKey: RoutingAnyKey("opencode_5h_l2_min_pct"))
    }
}

public struct RoutingTierTarget: Codable, Sendable, Equatable {
    public var provider: String
    public var model: String
    public var effort: String?
    public var wireModel: String?

    public init(provider: String, model: String, effort: String? = nil, wireModel: String? = nil) {
        self.provider = provider
        self.model = model
        self.effort = effort
        self.wireModel = wireModel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: RoutingAnyKey.self)
        provider = try c.decodeFirst(String.self, keys: ["provider"]) ?? "agy"
        model = try c.decodeFirst(String.self, keys: ["model"]) ?? ""
        effort = try c.decodeFirst(String.self, keys: ["effort"])
        wireModel = try c.decodeFirst(String.self, keys: ["wire_model", "wireModel"])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: RoutingAnyKey.self)
        try c.encode(provider, forKey: RoutingAnyKey("provider"))
        try c.encode(model, forKey: RoutingAnyKey("model"))
        try c.encodeIfPresent(effort, forKey: RoutingAnyKey("effort"))
        try c.encodeIfPresent(wireModel, forKey: RoutingAnyKey("wire_model"))
    }
}

public struct RoutingTiersConfig: Codable, Sendable, Equatable {
    public var l0Primary: RoutingTierTarget
    public var l0Fallback: RoutingTierTarget
    public var l1Default: RoutingTierTarget
    public var l1Bugfix: RoutingTierTarget
    public var l2EngPrimary: RoutingTierTarget
    public var l2EngFallback: RoutingTierTarget
    public var l2Research: RoutingTierTarget
    public var l3Primary: RoutingTierTarget
    public var l3Orchestrator: RoutingTierTarget

    public static let defaultTiers = RoutingTiersConfig(
        l0Primary: RoutingTierTarget(provider: "pi", model: "opencode-go/deepseek-v4.1-flash", wireModel: "opencode-go/deepseek-v4.1-flash"),
        l0Fallback: RoutingTierTarget(provider: "agy", model: "gemini-4-helium", effort: "medium", wireModel: "gemini-4-helium-medium"),
        l1Default: RoutingTierTarget(provider: "agy", model: "gemini-4-helium", effort: "medium", wireModel: "gemini-4-helium-medium"),
        l1Bugfix: RoutingTierTarget(provider: "agy", model: "gemini-4-helium", effort: "high", wireModel: "gemini-4-helium-high"),
        l2EngPrimary: RoutingTierTarget(provider: "pi", model: "opencode-go/deepseek-v4.1-flash", wireModel: "opencode-go/deepseek-v4.1-flash"),
        l2EngFallback: RoutingTierTarget(provider: "agy", model: "gemini-4-neon", effort: "high", wireModel: "gemini-4-neon-high"),
        l2Research: RoutingTierTarget(provider: "agy", model: "gemini-4-neon", effort: "high", wireModel: "gemini-4-neon-high"),
        l3Primary: RoutingTierTarget(provider: "agy", model: "gemini-4-carbon", effort: "high", wireModel: "gemini-4-carbon-high"),
        l3Orchestrator: RoutingTierTarget(provider: "agy", model: "gemini-pro-orchestrator", wireModel: "gemini-pro-orchestrator")
    )

    public init(
        l0Primary: RoutingTierTarget,
        l0Fallback: RoutingTierTarget,
        l1Default: RoutingTierTarget,
        l1Bugfix: RoutingTierTarget,
        l2EngPrimary: RoutingTierTarget,
        l2EngFallback: RoutingTierTarget,
        l2Research: RoutingTierTarget,
        l3Primary: RoutingTierTarget,
        l3Orchestrator: RoutingTierTarget
    ) {
        self.l0Primary = l0Primary
        self.l0Fallback = l0Fallback
        self.l1Default = l1Default
        self.l1Bugfix = l1Bugfix
        self.l2EngPrimary = l2EngPrimary
        self.l2EngFallback = l2EngFallback
        self.l2Research = l2Research
        self.l3Primary = l3Primary
        self.l3Orchestrator = l3Orchestrator
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: RoutingAnyKey.self)
        let d = Self.defaultTiers
        l0Primary = try c.decodeFirst(RoutingTierTarget.self, keys: ["l0_primary", "l0Primary"]) ?? d.l0Primary
        l0Fallback = try c.decodeFirst(RoutingTierTarget.self, keys: ["l0_fallback", "l0Fallback"]) ?? d.l0Fallback
        l1Default = try c.decodeFirst(RoutingTierTarget.self, keys: ["l1_default", "l1Default"]) ?? d.l1Default
        l1Bugfix = try c.decodeFirst(RoutingTierTarget.self, keys: ["l1_bugfix", "l1Bugfix"]) ?? d.l1Bugfix
        l2EngPrimary = try c.decodeFirst(RoutingTierTarget.self, keys: ["l2_eng_primary", "l2EngPrimary"]) ?? d.l2EngPrimary
        l2EngFallback = try c.decodeFirst(RoutingTierTarget.self, keys: ["l2_eng_fallback", "l2EngFallback"]) ?? d.l2EngFallback
        l2Research = try c.decodeFirst(RoutingTierTarget.self, keys: ["l2_research", "l2Research"]) ?? d.l2Research
        l3Primary = try c.decodeFirst(RoutingTierTarget.self, keys: ["l3_primary", "l3Primary"]) ?? d.l3Primary
        l3Orchestrator = try c.decodeFirst(RoutingTierTarget.self, keys: ["l3_orchestrator", "l3Orchestrator"]) ?? d.l3Orchestrator
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: RoutingAnyKey.self)
        try c.encode(l0Primary, forKey: RoutingAnyKey("l0_primary"))
        try c.encode(l0Fallback, forKey: RoutingAnyKey("l0_fallback"))
        try c.encode(l1Default, forKey: RoutingAnyKey("l1_default"))
        try c.encode(l1Bugfix, forKey: RoutingAnyKey("l1_bugfix"))
        try c.encode(l2EngPrimary, forKey: RoutingAnyKey("l2_eng_primary"))
        try c.encode(l2EngFallback, forKey: RoutingAnyKey("l2_eng_fallback"))
        try c.encode(l2Research, forKey: RoutingAnyKey("l2_research"))
        try c.encode(l3Primary, forKey: RoutingAnyKey("l3_primary"))
        try c.encode(l3Orchestrator, forKey: RoutingAnyKey("l3_orchestrator"))
    }
}

public struct RoutingAuditPolicy: Codable, Sendable, Equatable {
    public var provider: String
    public var model: String
    public var effort: String?
    public var readOnly: Bool
    public var capsuleId: String
    public var targetSliceLines: Int
    public var maxReadCalls: Int

    public static let defaultAudit = RoutingAuditPolicy(
        provider: "agy",
        model: "claude-opus-5-5-high",
        effort: "high",
        readOnly: true,
        capsuleId: "none",
        targetSliceLines: 300,
        maxReadCalls: 5
    )

    public init(
        provider: String = "agy",
        model: String = "claude-opus-5-5-high",
        effort: String? = "high",
        readOnly: Bool = true,
        capsuleId: String = "none",
        targetSliceLines: Int = 300,
        maxReadCalls: Int = 5
    ) {
        self.provider = provider
        self.model = model
        self.effort = effort
        self.readOnly = readOnly
        self.capsuleId = capsuleId
        self.targetSliceLines = targetSliceLines
        self.maxReadCalls = maxReadCalls
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: RoutingAnyKey.self)
        provider = try c.decodeFirst(String.self, keys: ["provider"]) ?? "agy"
        model = try c.decodeFirst(String.self, keys: ["model"]) ?? "claude-opus-5-5-high"
        effort = try c.decodeFirst(String.self, keys: ["effort"]) ?? "high"
        readOnly = try c.decodeFirst(Bool.self, keys: ["read_only", "readOnly"]) ?? true
        capsuleId = try c.decodeFirst(String.self, keys: ["capsule_id", "capsuleId"]) ?? "none"
        targetSliceLines = try c.decodeFirst(Int.self, keys: ["target_slice_lines", "targetSliceLines"]) ?? 300
        maxReadCalls = try c.decodeFirst(Int.self, keys: ["max_read_calls", "maxReadCalls"]) ?? 5
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: RoutingAnyKey.self)
        try c.encode(provider, forKey: RoutingAnyKey("provider"))
        try c.encode(model, forKey: RoutingAnyKey("model"))
        try c.encodeIfPresent(effort, forKey: RoutingAnyKey("effort"))
        try c.encode(readOnly, forKey: RoutingAnyKey("read_only"))
        try c.encode(capsuleId, forKey: RoutingAnyKey("capsule_id"))
        try c.encode(targetSliceLines, forKey: RoutingAnyKey("target_slice_lines"))
        try c.encode(maxReadCalls, forKey: RoutingAnyKey("max_read_calls"))
    }
}

public struct RoutingPolicy: Codable, Sendable, Equatable {
    public var schemaVersion: String
    public var updatedAt: String
    public var providers: [String: ProviderModelPolicy]
    public var blockedModelPatterns: [String]
    public var quotaThresholds: RoutingQuotaThresholds
    public var tiers: RoutingTiersConfig
    public var auditPolicy: RoutingAuditPolicy

    public static let defaultPolicy = RoutingPolicy(
        schemaVersion: "1",
        updatedAt: "",
        providers: [
            "pi": ProviderModelPolicy(
                defaultModel: "opencode-go/deepseek-v4.1-flash",
                allowedModels: ["opencode-go/deepseek-v4.1-flash"],
                allowCliDefault: true
            ),
            "agy": ProviderModelPolicy(
                defaultModel: "gemini-4-carbon",
                allowedModels: [
                    "gemini-4-helium",
                    "gemini-4-neon",
                    "gemini-4-carbon",
                    "gemini-pro-orchestrator",
                    "gemini-pro-orchestrator-neon",
                    "gemini-pro-orchestrator-argon",
                    "claude-opus-5-5",
                    "claude-sonnet-5-5",
                ],
                allowCliDefault: true
            ),
        ],
        blockedModelPatterns: ["hydrogen", "deepseek-v4-pro"],
        quotaThresholds: RoutingQuotaThresholds(),
        tiers: .defaultTiers,
        auditPolicy: .defaultAudit
    )

    public init(
        schemaVersion: String = "1",
        updatedAt: String = "",
        providers: [String: ProviderModelPolicy],
        blockedModelPatterns: [String] = ["hydrogen", "deepseek-v4-pro"],
        quotaThresholds: RoutingQuotaThresholds = RoutingQuotaThresholds(),
        tiers: RoutingTiersConfig = .defaultTiers,
        auditPolicy: RoutingAuditPolicy = .defaultAudit
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.providers = providers
        self.blockedModelPatterns = blockedModelPatterns
        self.quotaThresholds = quotaThresholds
        self.tiers = tiers
        self.auditPolicy = auditPolicy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: RoutingAnyKey.self)
        let d = Self.defaultPolicy
        schemaVersion = try c.decodeFirst(String.self, keys: ["schema_version", "schemaVersion"]) ?? "1"
        updatedAt = try c.decodeFirst(String.self, keys: ["updated_at", "updatedAt"]) ?? ""
        providers = try c.decodeFirst([String: ProviderModelPolicy].self, keys: ["providers"]) ?? d.providers
        blockedModelPatterns = try c.decodeFirst([String].self, keys: ["blocked_model_patterns", "blockedModelPatterns"]) ?? d.blockedModelPatterns
        quotaThresholds = try c.decodeFirst(RoutingQuotaThresholds.self, keys: ["quota_thresholds", "quotaThresholds"]) ?? d.quotaThresholds
        tiers = try c.decodeFirst(RoutingTiersConfig.self, keys: ["tiers"]) ?? d.tiers
        auditPolicy = try c.decodeFirst(RoutingAuditPolicy.self, keys: ["audit_policy", "auditPolicy"]) ?? d.auditPolicy
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: RoutingAnyKey.self)
        try c.encode(schemaVersion, forKey: RoutingAnyKey("schema_version"))
        try c.encode(updatedAt, forKey: RoutingAnyKey("updated_at"))
        try c.encode(providers, forKey: RoutingAnyKey("providers"))
        try c.encode(blockedModelPatterns, forKey: RoutingAnyKey("blocked_model_patterns"))
        try c.encode(quotaThresholds, forKey: RoutingAnyKey("quota_thresholds"))
        try c.encode(tiers, forKey: RoutingAnyKey("tiers"))
        try c.encode(auditPolicy, forKey: RoutingAnyKey("audit_policy"))
    }

    public static func stripAgyEffortSuffix(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["-xhigh", "-medium", "-high", "-low", "-max"] {
            if lower.count > suffix.count && lower.hasSuffix(suffix) {
                return String(raw.trimmingCharacters(in: .whitespacesAndNewlines).dropLast(suffix.count))
            }
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func isModelBlocked(_ modelID: String) -> Bool {
        let clean = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return false }
        return blockedModelPatterns.contains { pat in
            let p = pat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !p.isEmpty && clean.contains(p)
        }
    }

    public func isModelAllowed(provider: String, modelID: String) -> Bool {
        let prov = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let clean = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            return providers[prov]?.allowCliDefault ?? true
        }
        if isModelBlocked(clean) { return false }
        guard let cfg = providers[prov] else { return true }
        let candLower = clean.lowercased()
        let candBase = Self.stripAgyEffortSuffix(candLower).lowercased()
        return cfg.allowedModels.contains { allowed in
            let a = allowed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !a.isEmpty else { return false }
            if a == candLower { return true }
            if prov == "pi" && a == "opencode-go/\(candLower)" { return true }
            if prov == "agy" && Self.stripAgyEffortSuffix(a).lowercased() == candBase { return true }
            return false
        }
    }
}
