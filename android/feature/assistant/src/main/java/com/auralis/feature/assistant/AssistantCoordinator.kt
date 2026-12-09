// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.feature.assistant

import androidx.annotation.StringRes
import com.auralis.core.ai.AgentOperationState
import com.auralis.core.ai.AgentRunEvent
import com.auralis.core.ai.AgentToolLoop
import com.auralis.core.ai.AiProvider
import com.auralis.core.ai.AiProviderConfiguration
import com.auralis.core.ai.AiProviderException
import com.auralis.core.ai.AiProviderFactory
import com.auralis.core.ai.AiProviderFailureKind
import com.auralis.core.ai.AiToolCall
import com.auralis.core.ai.SideEffectAuthorizationContext
import com.auralis.core.ai.ToolExecutionFailure
import com.auralis.core.ai.ToolExecutionTimedOut
import com.auralis.core.ai.ToolSideEffect
import com.auralis.core.data.graph.AuralisGraph
import com.auralis.core.data.prefs.AiConnectionSettings
import com.auralis.core.designsystem.R as AuralisR
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject

/** AI 可用状态（Header 绿/黄标的数据源）。 */
data class AssistantAiStatus(
    val enabled: Boolean = true,
    val complete: Boolean = false,
    val model: String = "",
) {
    val isLive: Boolean get() = enabled && complete
}

/** 首次外发的用户选择。 */
enum class ConsentChoice { AllowOnce, AllowAndRemember, Cancel }

/**
 * Agent 编排层（对齐 Swift `AgentCoordinator` + `AgentMemoryStore` 的会话职责）。
 *
 * 铁律：
 * - 全局单运行（运行期间发送按钮为「停止」）；runID 迟到结果直接丢弃；
 * - 会话历史回灌只取 text 消息（reasoning/tool 进度/错误/确认均 transient，不入上下文）；
 * - 写操作授权 = 用户 consent（remembered 或 per-run once）；Destructive 工具逐次弹窗、
 *   确认绑定具体 runID（未批准 → fail closed 并如实回灌给模型）；
 * - 流式增量不写盘，仅最终 assistant 文本定稿落盘（agent-sessions.json）。
 */
class AssistantCoordinator(
    private val graph: AuralisGraph,
    private val scope: CoroutineScope,
) {
    private val store = AssistantSessionStore(graph.appContext)
    private val host = AssistantToolHost(graph)
    private val vault get() = graph.vault
    private val prefs get() = graph.preferences

    /** 模块资源取值（非 Composable / 协程上下文统一入口）。 */
    private fun stringRes(@StringRes res: Int, vararg args: Any): String =
        graph.appContext.getString(res, *args)

    /** 工具显示名（UI 工具行 / 操作日志摘要）；未知工具回退原名。 */
    private fun toolLabel(name: String): String =
        AssistantToolHost.toolLabelRes(name)?.let { stringRes(it) } ?: name

    private val writeToolNames: Set<String> =
        host.registry().descriptors().filter { it.sideEffect == ToolSideEffect.Write }.map { it.name }.toSet()

    // ------------------------------------------------------------- 状态

    private val _sessions = MutableStateFlow<List<AssistantSession>>(emptyList())
    val sessions: StateFlow<List<AssistantSession>> = _sessions.asStateFlow()

    private val _activeSessionId = MutableStateFlow<String?>(null)
    val activeSessionId: StateFlow<String?> = _activeSessionId.asStateFlow()

    private val _activeMessages = MutableStateFlow<List<StoredAssistantMessage>>(emptyList())
    val activeMessages: StateFlow<List<StoredAssistantMessage>> = _activeMessages.asStateFlow()

    val showArchived = MutableStateFlow(false)

    private val _aiStatus = MutableStateFlow(AssistantAiStatus())
    val aiStatus: StateFlow<AssistantAiStatus> = _aiStatus.asStateFlow()

    private val _run = MutableStateFlow(AssistantRunPresentation())
    val run: StateFlow<AssistantRunPresentation> = _run.asStateFlow()

    private val _consent = MutableStateFlow<ConsentRequest?>(null)
    val consent: StateFlow<ConsentRequest?> = _consent.asStateFlow()

    private val _confirm = MutableStateFlow<OperationConfirmRequest?>(null)
    val confirm: StateFlow<OperationConfirmRequest?> = _confirm.asStateFlow()

    private val _actions = MutableStateFlow<List<AssistantActionRecord>>(emptyList())
    val actions: StateFlow<List<AssistantActionRecord>> = _actions.asStateFlow()

    private val _lastError = MutableStateFlow<String?>(null)
    val lastError: StateFlow<String?> = _lastError.asStateFlow()

    private var consentDeferred: CompletableDeferred<ConsentChoice>? = null
    private var confirmDeferred: CompletableDeferred<Boolean>? = null
    private var currentRunId: String? = null
    private var runJob: Job? = null

    init {
        // 冷启动恢复：载入会话 + 操作日志，并持续观察 AI 开关/配置。
        scope.launch {
            val loaded = store.loadSessions().sortedWith(compareByDescending<AssistantSession> { it.isPinned }
                .thenByDescending { it.updatedAtMillis })
            _sessions.value = loaded
            _actions.value = store.loadActions()
            val first = loaded.firstOrNull { !it.isArchived } ?: loaded.firstOrNull()
            if (first != null) selectSession(first.id)
        }
        scope.launch {
            prefs.aiEnabledFlow.collect { enabled ->
                val settings = prefs.aiConnectionValue()
                _aiStatus.value = AssistantAiStatus(enabled = enabled, complete = settings.isComplete, model = settings.model)
            }
        }

    }

    // ------------------------------------------------------------- 会话管理

    fun visibleSessions(): List<AssistantSession> {
        val showAll = showArchived.value
        return _sessions.value
            .filter { showAll || !it.isArchived }
            .sortedWith(compareByDescending<AssistantSession> { it.isPinned }.thenByDescending { it.updatedAtMillis })
    }

    fun selectSession(id: String) {
        _activeSessionId.value = id
        pushActiveMessages()
    }

    fun newSession() {
        val now = System.currentTimeMillis()
        val session = AssistantSession(
            id = UUID.randomUUID().toString(),
            title = "",
            createdAtMillis = now,
            updatedAtMillis = now,
        )
        scope.launch {
            store.insertSession(session)
            _sessions.value = listOf(session) + _sessions.value
            selectSession(session.id)
        }
    }

    fun renameSession(id: String, title: String) {
        val trimmed = title.trim()
        scope.launch {
            updateSession(id) { it.copy(title = trimmed) }
        }
    }

    fun togglePin(id: String) = scope.launch { updateSession(id) { it.copy(isPinned = !it.isPinned) } }

    fun toggleArchived(id: String) = scope.launch { updateSession(id) { it.copy(isArchived = !it.isArchived) } }

    fun clearSessionMessages(id: String) = scope.launch {
        store.clearMessages(id)
        updateSession(id) { it.copy(messages = emptyList()) }
        pushActiveMessages()
    }

    fun deleteSession(id: String) = scope.launch {
        store.deleteSession(id)
        _sessions.value = _sessions.value.filterNot { it.id == id }
        if (_activeSessionId.value == id) {
            val next = visibleSessions().firstOrNull()
            if (next != null) selectSession(next.id) else {
                _activeSessionId.value = null
                _activeMessages.value = emptyList()
            }
        }
    }

    private suspend fun updateSession(id: String, transform: (AssistantSession) -> AssistantSession) {
        val current = _sessions.value.firstOrNull { it.id == id } ?: return
        val updated = transform(current).let { it.copy(updatedAtMillis = System.currentTimeMillis()) }
        store.saveSession(updated)
        _sessions.value = _sessions.value.map { if (it.id == id) updated else it }
        pushActiveMessages()
    }

    private fun pushActiveMessages() {
        val id = _activeSessionId.value
        _activeMessages.value = _sessions.value.firstOrNull { it.id == id }?.messages ?: emptyList()
    }

    // ------------------------------------------------------------- 发送 / 停止

    val isRunning: Boolean get() = _run.value.isRunning

    fun send(draft: String) {
        val text = draft.trim()
        if (text.isEmpty() || isRunning) return
        startRun(text, newSession = false)
    }

    private fun startRun(text: String, newSession: Boolean) {
        val runId = UUID.randomUUID().toString()
        val selectedSession = _activeSessionId.value
        currentRunId = runId
        _lastError.value = null
        _run.value = AssistantRunPresentation(running = true, runId = runId)
        runJob = scope.launch {
            runSend(text, runId, if (newSession) null else selectedSession)
        }
    }

    fun stop() {
        if (currentRunId == null) return
        currentRunId = null
        runJob?.cancel()
        _run.value = AssistantRunPresentation()
        _consent.value = null
        _confirm.value = null
        consentDeferred?.complete(ConsentChoice.Cancel)
        confirmDeferred?.complete(false)
        consentDeferred = null
        confirmDeferred = null
        _lastError.value = stringRes(R.string.assistant_stopped)
    }

    /** A guided request owns the same cancellable job as a typed request. */
    fun startGuidedSession(seed: String) {
        if (isRunning) stop()
        startRun(seed, newSession = true)
    }

    fun clearLastError() {
        _lastError.value = null
    }

    private suspend fun runSend(text: String, runId: String, selectedSession: String?) {
        var sessionId: String? = null
        try {
            val targetSession = selectedSession?.takeIf { id -> _sessions.value.any { it.id == id } }
                ?: createSessionFor(text)
            sessionId = targetSession
            if (_sessions.value.firstOrNull { it.id == targetSession }?.title?.isBlank() == true) {
                updateSession(targetSession) { it.copy(title = text.take(28)) }
            }
            val userMessage = StoredAssistantMessage(StoredAssistantMessage.Role.User, text, System.currentTimeMillis())
            store.appendMessage(targetSession, userMessage)
            _sessions.value = _sessions.value.map { session ->
                if (session.id == targetSession) {
                    session.copy(messages = session.messages + userMessage, updatedAtMillis = System.currentTimeMillis())
                } else session
            }
            pushActiveMessages()

            if (isRecommendationIndexRequest(text)) {
                appendAssistantMessage(targetSession, stringRes(R.string.assistant_index_in_settings))
                return
            }
            if (!_aiStatus.value.enabled) {
                appendAssistantMessage(targetSession, stringRes(R.string.assistant_err_disabled))
                return
            }

            val localTool = directPlaybackTool(text)
            if (localTool != null) {
                val descriptor = host.registry().descriptor(localTool)
                if (descriptor != null) {
                    val call = AiToolCall("local-$runId", localTool, JsonObject(emptyMap()))
                    handleRunEvent(runId, AgentRunEvent.ToolInvoked(call))
                    val execution = host.registry().executeWithReceipt(
                        call.name,
                        call.arguments,
                        SideEffectAuthorizationContext(setOf(localTool)),
                        timeoutMillis = descriptor.executionProfile.timeoutMillis,
                        onSubmission = { handleRunEvent(runId, AgentRunEvent.OperationReceipt(call, it)) },
                    )
                    val receipt = execution.receipt
                    val event = if (receipt != null && !receipt.confirmed) {
                        AgentRunEvent.OperationReceipt(call, receipt)
                    } else AgentRunEvent.ToolCompleted(call, execution.result, receipt = receipt)
                    handleRunEvent(runId, event)
                    if (currentRunId == runId) appendAssistantMessage(targetSession, receipt?.message ?: execution.result)
                    return
                }
            }

            val settings = prefs.aiConnectionValue()
            if (!settings.isComplete) {
                appendAssistantMessage(targetSession, stringRes(
                    R.string.assistant_unable_to_complete, stringRes(R.string.assistant_err_config_incomplete),
                ))
                return
            }
            if (!prefs.aiConsentGivenValue()) {
                val choice = requestConsent(
                    ConsentRequest(modelName = settings.model, detail = stringRes(R.string.assistant_consent_detail)),
                )
                when (choice) {
                    ConsentChoice.Cancel -> {
                        if (currentRunId == runId) {
                            appendAssistantMessage(targetSession, stringRes(R.string.assistant_err_no_permission))
                        }
                        return
                    }
                    ConsentChoice.AllowAndRemember -> prefs.setAiConsentGiven(true)
                    ConsentChoice.AllowOnce -> Unit
                }
            }

            val provider = buildProvider(settings)
            val permissions = with(AssistantHistoryProjection) {
                prefs.aiPrivacyPermissionsValue().toAiPermissions()
            }
            val historySource = _sessions.value.firstOrNull { it.id == targetSession }?.messages.orEmpty()
            val history = AssistantHistoryProjection.modelMessages(historySource.dropLast(1), permissions)
            val (expectedSideEffect, completingTools) = requestedTools(text)
            val loop = AgentToolLoop(provider, host.registry(), privacyPermissions = permissions)
            val result = loop.run(
                systemPrompt = SYSTEM_PROMPT,
                userText = text,
                model = settings.model,
                history = history,
                authorizeOperations = if (expectedSideEffect == ToolSideEffect.ReadOnly) emptySet() else writeToolNames,
                reasoning = if (settings.reasoningEnabled) com.auralis.core.ai.AiReasoningConfiguration() else null,
                expectedSideEffect = expectedSideEffect,
                completingTools = completingTools,
                confirm = { confirmation ->
                    requestConfirm(runId, confirmation.title, confirmation.detail, destructive = true)
                },
                onEvent = { event -> handleRunEvent(runId, event) },
            )
            if (currentRunId == runId) {
                appendAssistantMessage(targetSession, result.finalAnswer, result.disclosureCategories)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (currentRunId == runId) {
                val reason = when (error) {
                    is AiProviderException -> describeProviderFailure(error)
                    is ToolExecutionFailure, is ToolExecutionTimedOut, is IllegalArgumentException ->
                        error.message ?: stringRes(R.string.assistant_err_request_failed)
                    else -> stringRes(R.string.assistant_err_request_failed)
                }
                val reply = stringRes(R.string.assistant_unable_to_complete, reason)
                val targetSession = sessionId
                if (targetSession == null) {
                    _lastError.value = reply
                } else {
                    try {
                        appendAssistantMessage(targetSession, reply)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        _lastError.value = reply
                    }
                }
            }
        } finally {
            if (currentRunId == runId) {
                currentRunId = null
                _run.value = AssistantRunPresentation()
                _consent.value = null
                _confirm.value = null
                consentDeferred = null
                confirmDeferred = null
            }
        }
    }

    private fun directPlaybackTool(text: String): String? = when (
        text.lowercase().trim().trimEnd('。', '！', '!', '.')
    ) {
        "暂停", "暂停播放", "请暂停", "请暂停播放", "pause", "pause playback" -> "pause"
        "继续播放", "请继续播放", "resume", "resume playback" -> "resume"
        "下一首", "播放下一首", "请播放下一首", "next track", "next song" -> "next"
        "上一首", "播放上一首", "请播放上一首", "previous track", "previous song" -> "previous"
        else -> null
    }

    /** Recognize explicit requests for real tool evidence and simple terminal writes. */
    private fun requestedTools(text: String): Pair<ToolSideEffect?, Set<String>> {
        val command = text.lowercase()
        if (instructionalQuestion.containsMatchIn(command)) return null to emptySet()
        val groups = writeRequests.filter { it.first.containsMatchIn(command) }
        if (groups.isNotEmpty()) {
            val completingTools = if (groups.size == 1 && !compoundRequest.containsMatchIn(command)) {
                groups.first().second
            } else emptySet()
            return ToolSideEffect.Write to completingTools
        }
        return if (readRequest.containsMatchIn(command)) ToolSideEffect.ReadOnly to emptySet() else null to emptySet()
    }

    private suspend fun createSessionFor(text: String): String {
        val now = System.currentTimeMillis()
        val session = AssistantSession(
            id = UUID.randomUUID().toString(),
            title = text.take(28),
            createdAtMillis = now,
            updatedAtMillis = now,
        )
        store.insertSession(session)
        _sessions.value = listOf(session) + _sessions.value
        _activeSessionId.value = session.id
        pushActiveMessages()
        return session.id
    }

    private suspend fun appendAssistantMessage(sessionId: String, answer: String, categories: Set<com.auralis.core.ai.AiPrivacyCategory> = emptySet()) {
        val trimmed = answer.trim()
        if (trimmed.isEmpty()) return
        val assistantMessage = StoredAssistantMessage(
            StoredAssistantMessage.Role.Assistant,
            trimmed,
            System.currentTimeMillis(),
            disclosureCategories = categories,
        )
        store.appendMessage(sessionId, assistantMessage)
        _sessions.value = _sessions.value.map { session ->
            if (session.id == sessionId) {
                session.copy(messages = session.messages + assistantMessage, updatedAtMillis = System.currentTimeMillis())
            } else {
                session
            }
        }
        pushActiveMessages()
    }

    private fun isRecommendationIndexRequest(text: String): Boolean {
        val normalized = text.lowercase()
        val mentionsIndex = normalized.contains("标签分类") || normalized.contains("推荐索引") ||
            normalized.contains("推荐分类") ||
            normalized.contains("recommendation index") ||
            normalized.contains("recommendation categories")
        val asksToBuild = normalized.contains("建立") ||
            normalized.contains("生成") ||
            normalized.contains("构建") ||
            normalized.contains("重建") ||
            normalized.contains("开始分类") || normalized.contains("开始标签分类") ||
            normalized.contains("继续分类") || normalized.contains("继续标签分类") ||
            normalized.contains("暂停分类") || normalized.contains("更新分类") ||
            normalized.contains("build") ||
            normalized.contains("classify")
        return mentionsIndex && asksToBuild
    }

    // ------------------------------------------------------------- run 事件

    private suspend fun handleRunEvent(runId: String, event: AgentRunEvent) {
        if (currentRunId != runId) return
        val current = _run.value
        when (event) {
            is AgentRunEvent.AssistantText -> _run.value = current.copy(
                phase = AssistantRunPhase.Responding,
                detail = null,
                // 收敛定稿：移除流式半成品（定稿由 appendAssistantMessage 落盘并展示）。
                liveItems = current.liveItems.filterNot { it is AssistantLiveItem.PartialText },
            )
            // AI-08：流式正文增量 —— 更新 PartialText 瞬态条目（不落盘）。
            is AgentRunEvent.AssistantTextDelta -> {
                val items = current.liveItems.toMutableList()
                val index = items.indexOfFirst { it is AssistantLiveItem.PartialText }
                if (index >= 0) {
                    val existing = (items[index] as AssistantLiveItem.PartialText).text
                    items[index] = AssistantLiveItem.PartialText(existing + event.text)
                } else {
                    items += AssistantLiveItem.PartialText(event.text)
                }
                _run.value = current.copy(phase = AssistantRunPhase.Responding, liveItems = items)
            }
            is AgentRunEvent.Reasoning -> _run.value = current.copy(phase = AssistantRunPhase.Thinking)
            // AI-08：流式思考增量 —— 只瞬态展示，绝不持久化、绝不进上下文。
            is AgentRunEvent.ReasoningDelta -> {
                val items = current.liveItems.toMutableList()
                val index = items.indexOfFirst { it is AssistantLiveItem.Reasoning }
                if (index >= 0) {
                    val existing = (items[index] as AssistantLiveItem.Reasoning).text
                    items[index] = AssistantLiveItem.Reasoning(existing + event.text)
                } else {
                    items += AssistantLiveItem.Reasoning(event.text)
                }
                _run.value = current.copy(phase = AssistantRunPhase.Thinking, liveItems = items)
            }
            is AgentRunEvent.ToolInvoked -> {
                _run.value = current.copy(
                    phase = AssistantRunPhase.Working,
                    detail = null,
                    // 新一轮工具执行：上一轮的正文/思考半成品作废。
                    liveItems = current.liveItems.filterNot {
                        it is AssistantLiveItem.PartialText || it is AssistantLiveItem.Reasoning
                    } + AssistantLiveItem.ToolStatus(
                        toolName = event.call.name,
                        label = toolLabel(event.call.name),
                        state = AssistantLiveItem.ToolStatus.State.Running,
                    ),
                )
            }
            is AgentRunEvent.ToolCompleted -> {
                updateToolStatus(runId, event.call.name, AssistantLiveItem.ToolStatus.State.Succeeded, event.receipt?.message)
                if (event.executed && event.call.name in writeToolNames) logActions(listOf(event.call), event.receipt?.summary)
            }
            is AgentRunEvent.OperationReceipt -> {
                val status = when (event.receipt.state) {
                    AgentOperationState.Submitted -> AssistantLiveItem.ToolStatus.State.Submitted
                    AgentOperationState.Confirmed -> AssistantLiveItem.ToolStatus.State.Succeeded
                    AgentOperationState.Failed -> AssistantLiveItem.ToolStatus.State.Denied
                    AgentOperationState.Unknown -> AssistantLiveItem.ToolStatus.State.Unknown
                }
                updateToolStatus(runId, event.call.name, status, event.receipt.message)
            }
            is AgentRunEvent.Recovering -> _run.value = current.copy(
                phase = AssistantRunPhase.Thinking,
                detail = event.reason,
                liveItems = current.liveItems.filterNot {
                    it is AssistantLiveItem.PartialText || it is AssistantLiveItem.Reasoning
                },
            )
            is AgentRunEvent.ToolDenied -> updateToolStatus(runId, event.call.name, AssistantLiveItem.ToolStatus.State.Denied, event.reason)
            AgentRunEvent.Finished -> _run.value = _run.value.copy(phase = AssistantRunPhase.Responding)
        }
    }

    private fun updateToolStatus(runId: String, toolName: String, state: AssistantLiveItem.ToolStatus.State, detail: String? = null) {
        if (currentRunId != runId) return
        val current = _run.value
        val items = current.liveItems.mapIndexed { _, item ->
            if (item is AssistantLiveItem.ToolStatus && item.toolName == toolName &&
                (item.state == AssistantLiveItem.ToolStatus.State.Running || item.state == AssistantLiveItem.ToolStatus.State.Submitted)) {
                AssistantLiveItem.ToolStatus(item.toolName, item.label, state, detail ?: item.detail)
            } else {
                item
            }
        }
        _run.value = current.copy(liveItems = items)
    }

    private suspend fun logActions(operations: List<com.auralis.core.ai.AiToolCall>, confirmedSummary: String? = null) {
        if (operations.isEmpty()) return
        val records = operations.map { call ->
            AssistantActionRecord(
                id = UUID.randomUUID().toString(),
                operation = call.name,
                summary = confirmedSummary ?: toolLabel(call.name),
                createdAtMillis = System.currentTimeMillis(),
                reversible = call.name in AssistantToolHost.INVERSE_TOOL,
                argumentsJson = call.rawArguments,
            )
        }
        records.forEach { store.appendAction(it) }
        _actions.value = records + _actions.value
    }

    // ------------------------------------------------------------- consent / confirm

    private suspend fun requestConsent(request: ConsentRequest): ConsentChoice {
        _consent.value = request
        val deferred = CompletableDeferred<ConsentChoice>()
        consentDeferred = deferred
        return try {
            deferred.await()
        } finally {
            if (consentDeferred === deferred) {
                _consent.value = null
                consentDeferred = null
            }
        }
    }

    fun allowOnce() {
        consentDeferred?.complete(ConsentChoice.AllowOnce)
    }

    fun allowAndRemember() {
        consentDeferred?.complete(ConsentChoice.AllowAndRemember)
    }

    fun cancelConsent() {
        consentDeferred?.complete(ConsentChoice.Cancel)
    }

    private suspend fun requestConfirm(runId: String, title: String, detail: String, destructive: Boolean): Boolean {
        if (currentRunId != runId) return false
        _confirm.value = OperationConfirmRequest(runId = runId, title = title, detail = detail, destructive = destructive)
        val deferred = CompletableDeferred<Boolean>()
        confirmDeferred = deferred
        return try {
            deferred.await()
        } finally {
            if (confirmDeferred === deferred) {
                _confirm.value = null
                confirmDeferred = null
            }
        }
    }

    fun approveConfirm() {
        confirmDeferred?.complete(true)
    }

    fun rejectConfirm() {
        confirmDeferred?.complete(false)
    }

    // ------------------------------------------------------------- 操作日志撤销

    fun undoAction(record: AssistantActionRecord) {
        scope.launch {
            runCatching {
                val result = host.undo(record)
                store.removeAction(record.id)
                _actions.value = _actions.value.filterNot { it.id == record.id }
                val sessionId = _activeSessionId.value ?: return@runCatching
                val message = StoredAssistantMessage(
                    StoredAssistantMessage.Role.Assistant,
                    "已撤销「${record.summary}」：$result",
                    System.currentTimeMillis(),
                )
                store.appendMessage(sessionId, message)
                _sessions.value = _sessions.value.map { s ->
                    if (s.id == sessionId) s.copy(messages = s.messages + message, updatedAtMillis = System.currentTimeMillis()) else s
                }
                pushActiveMessages()
            }.onFailure { e ->
                _lastError.value = stringRes(R.string.assistant_undo_failed, e.message ?: stringRes(AuralisR.string.unknown_error))
            }
        }
    }

    // ------------------------------------------------------------- 组装 Provider

    /**
     * apiPath 是协议选择的一部分，不能无条件构造 Chat Completions provider。
     * `/v1/responses` 与设置页测试连接共用 [AiProviderFactory]，确保“测试成功”与真正
     * Assistant run 使用完全一致的 wire protocol。
     */
    private suspend fun buildProvider(settings: AiConnectionSettings): AiProvider {
        val apiKey = vault.retrieve(AiConnectionSettings.API_KEY_REFERENCE)
        val configuration = AiProviderConfiguration(
            id = "ai.provider",
            name = "OpenAI 兼容",
            baseUrl = settings.baseUrl,
            apiPath = settings.apiPath,
            credentialId = AiConnectionSettings.API_KEY_REFERENCE,
            model = settings.model,
            maxTokens = settings.maxOutputTokens,
            maxContextTokens = settings.maxContextTokens,
            hasKnownContextWindow = false,
            usesStreaming = true,
            timeoutMillis = 600_000,
            supportsToolCalling = settings.supportsToolCalling,
            supportsReasoningControl = true,
            reasoningDialect = runCatching { com.auralis.core.ai.AiReasoningDialect.valueOf(settings.reasoningDialect) }.getOrDefault(com.auralis.core.ai.AiReasoningDialect.Manual),
            assumesImplicitStreamTermination = settings.assumesImplicitStreamTermination,
            supportsParallelTools = false,
            supportsToolChoice = false,
        )
        return AiProviderFactory.create(configuration, apiKeyProvider = { apiKey })
    }

    private fun describeProviderFailure(e: AiProviderException): String {
        val label = when (e.kind) {
            AiProviderFailureKind.Authentication -> stringRes(R.string.assistant_provider_error_auth)
            AiProviderFailureKind.ModelRouting, AiProviderFailureKind.UpstreamRouting -> stringRes(R.string.assistant_provider_error_routing)
            AiProviderFailureKind.RateLimited -> stringRes(R.string.assistant_provider_error_rate_limited)
            AiProviderFailureKind.IncompatibleRequest -> stringRes(R.string.assistant_provider_error_incompatible)
            AiProviderFailureKind.ProviderUnavailable -> stringRes(R.string.assistant_provider_error_unavailable)
            AiProviderFailureKind.Unknown -> stringRes(R.string.assistant_provider_error_unknown)
        }
        val detail = e.message?.takeIf { it.isNotBlank() }?.let { stringRes(R.string.assistant_error_detail_colon, it) } ?: ""
        return stringRes(R.string.assistant_provider_error_fmt, label, detail)
    }

    companion object {
        private val instructionalQuestion = Regex("怎么|如何|怎样|是什么|how to|how do|what does")
        private val compoundRequest = Regex("然后|之后|接着|同时|分别|以及|和|、|另外|并(?:且|播放|解释|说明|推荐|列出|告诉|总结|介绍|查询|展示)|再播|再将|再把|两次|三次|\\band\\b|\\bthen\\b|after that|twice")
        private val readRequest = Regex(
            "正在播放什么|我的收藏|当前队列|播放队列|(?:列出|查看|查找|搜索|查询|推荐|有哪些).*(?:歌曲|专辑|歌单|曲库|音乐库|歌手|歌词)|" +
                "list (?:my )?(?:songs|tracks|playlists)|search (?:my library|for (?:a song|a track))|now playing",
        )
        private val writeRequests = listOf(
            Regex("^(?:请|帮我|给我|please )? *(?:播放(?!队列|列表|状态)|放一首|来一首|play )") to
                setOf("playTrack", "playAlbum", "playPlaylist"),
            Regex("暂停播放|继续播放|切到下一首|切到上一首|^pause\\b|^resume\\b") to
                setOf("pause", "resume", "next", "previous"),
            Regex("替换.*队列|覆盖.*队列|replace .*queue") to setOf("queue_replace"),
            Regex("加入.*队列|追加.*队列|add .*to .*queue") to setOf("addToQueue"),
            Regex("从.*队列移除|remove .*from .*queue") to setOf("queue_remove"),
            Regex("保存.*队列.*歌单|队列.*存为歌单|save .*queue .*playlist") to setOf("queue_save_as_playlist"),
            Regex("(?:新建|创建|生成).*歌单|create .*playlist") to setOf("createPlaylist", "recommendation_create_playlist"),
            Regex("(?:重命名|改名).*歌单|rename .*playlist") to setOf("renamePlaylist"),
            Regex("(?:删除|删掉).*歌单|delete .*playlist") to setOf("deletePlaylist"),
            Regex("(?:添加|加入|放进|放到).*歌单|add .*to .*playlist") to setOf("addTracksToPlaylist"),
            Regex("移除.*歌单|从.*歌单移除|remove .*from .*playlist") to setOf("removeTracksFromPlaylist"),
            Regex("^(?:请|帮我)? *(?:收藏|取消收藏)|(?:un)?favorite (?:this|the)") to
                setOf("likeTrack", "unlikeTrack", "favoriteAlbum", "unfavoriteAlbum"),
            Regex("给.*(?:评分|打分)|设置评分|清除评分|rate (?:this|the)") to setOf("setRating", "clearRating"),
        )

        private val SYSTEM_PROMPT = """
            你是 Auralis（本地音乐库）的 AI 助手，通过工具操作真实的音乐库数据。
            规则：
            1. 回答前优先调用工具查询真实数据，绝不编造不存在的歌曲/专辑/艺人/歌单；
            2. 只读工具（搜索/查询/歌词）可随时调用；
            3. 用户明确要求操作时应调用真实工具，不能仅用文字承诺或声称已完成。缺少工具时如实说明，并在有可靠替代方法时使用它。工具失败后依据反馈改走其它路径，仍不可行时直接回复无法执行和原因。
            4. 破坏性操作（删除歌单等）会弹窗让用户批准；若工具返回"用户取消"或"未获授权"，如实告知用户结果，不要重试绕过；
            5. 涉及歌曲请标注歌手与专辑；列表过长时只展示前几条并说明总数；
            6. 使用简体中文，简洁直接。
            7. 标签分类由设置中的独立后台任务管理。用户要求建立、继续、暂停或重建分类时，指引到设置的标签分类，不在聊天中操作或声称已经完成分类；助手可读取已有标签用于推荐。
            8. 开放语义推荐（例如“深夜独自开车、有城市霓虹感但不要太丧”）优先走撞库：先根据音乐知识生成目标数量约 3-5 倍的 title+artist 候选，再一次调用 recommendation_ground_candidates；只有工具真实命中的歌曲才能展示、播放或加入歌单。同时用 recommendation_taxonomy_search 将用户多维意图解析为 preferTags，并传入撞库工具；不足时 Runtime 自动按同意图标签补足。includeTags、excludeTags、numericRanges 为两阶段硬约束；不得把未命中候选直接当成本地存在。
            9. 纯年份、格式、收藏、离线、明确流派等确定性筛选直接使用本地查询/筛选工具，不要为了“撞库”额外生成开放世界候选。
            10. 用户要求按推荐分类推荐歌曲或生成推荐歌单时，指定本地标签推荐时直接用 recommend_by_tags，跳过撞库。必需标签放includeTags（AND）、偏好放preferTags、不要的放excludeTags。同义词归一到同一ID；组合条件用anyTagGroups，组内AND、组间OR，例如[[scene.study,instrument.piano],[scene.late_night,instrument.acoustic_guitar]]。至少命中N个不同偏好用minimumPreferredMatches=N。一首歌可命中多个标签/组合但只推荐一次；组合与最少命中数在撞库和回退中都必须执行，不把“或”改成“且”。继续推荐带excludeTrackIDs。tempo等分类数值并非BPM。单分类浏览可用 recommendation_category_tracks；分类歌单用 recommendation_create_playlist。数量不足如实说明，不随机凑数，不擅自放宽硬约束；分类是元数据推断，非音频实测。
        """.trimIndent()
    }
}
