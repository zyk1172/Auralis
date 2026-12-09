// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
@file:Suppress("unused")

package com.auralis.core.ai

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.intOrNull

// ---------------------------------------------------------------------------
// AgentTool 层：Swift `AgentToolkit / AgentToolRegistry / ToolLoop` 的语义对齐子集。
//
// 核心不变式（审计 §5.2/5.3）：
// - 唯一副作用边界在注册表 execute：先按 descriptor 校验参数，再执行；不存在两套执行系统；
// - 最小授权：SideEffectAuthorizationContext 只来自原始用户请求（lineage）解析出的
//   canonical operation；网页/搜索/模型文本永远不能产生授权；
// - 写操作未精确授权 → fail closed（抛 [ToolExecutionDenied]）；
// - 仅 `confirmationPolicy == Destructive` 的不可逆删除工具在副作用执行前挂起等待批准，
//   确认属于具体 runID（UI 层负责把确认绑到 run）。
// ---------------------------------------------------------------------------

/** 工具副作用边界。 */
enum class ToolSideEffect { ReadOnly, Write }

/** 二次确认策略：仅 Destructive 在副作用执行前挂起等待 UI 批准。 */
enum class ToolConfirmationPolicy { None, Destructive }

enum class ToolExecutionProfile(val timeoutMillis: Long) {
    LocalRead(30_000),
    LocalOperation(90_000),
    NetworkRead(150_000),
    NetworkWrite(240_000),
    Workflow(600_000),
}

/** 需要 UI 确认的不可逆操作描述（标题/正文，按钮「批准并执行」/「取消」）。 */
data class OperationConfirmation(
    val title: String,
    val detail: String,
)

/** 模型可见的确定性工具（name 即 canonical operation）。 */
data class AgentToolDescriptor(
    val name: String,
    val description: String,
    val parametersJson: String? = null,
    val sideEffect: ToolSideEffect = ToolSideEffect.ReadOnly,
    val confirmationPolicy: ToolConfirmationPolicy = ToolConfirmationPolicy.None,
    /** AI-12：结果回灌模型前按此披露类别投影（受限类别只回元信息/计数）。 */
    val disclosureCategory: AiPrivacyCategory? = null,
    val executionProfile: ToolExecutionProfile = if (sideEffect == ToolSideEffect.ReadOnly) {
        ToolExecutionProfile.LocalRead
    } else {
        ToolExecutionProfile.LocalOperation
    },
)

/** 最小授权上下文：来自原始用户请求的授权 canonical operation 集合。 */
class SideEffectAuthorizationContext(
    private val authorized: Set<String>,
) {
    fun allows(operation: String): Boolean = operation in authorized
}

class ToolExecutionDenied(val operation: String) :
    Exception("写操作未获授权，fail closed: $operation")

/** 拒绝用户确认时回灌给模型的结构化失败（跳过桥接层）。 */
class ToolExecutionFailure(
    val operation: String,
    reason: String,
) : Exception(reason)

class UnknownToolException(val operation: String) :
    Exception("未知工具: $operation")

class ToolExecutionTimedOut : Exception("操作超出工具等待上限，实际结果尚无法确认。")

enum class AgentOperationState(val statusText: String) {
    Submitted("已提交，正在核验"),
    Confirmed("已确认生效"),
    Failed("失败"),
    Unknown("结果未知"),
}

data class AgentOperationReceipt(
    val state: AgentOperationState,
    val summary: String,
    val payload: String? = null,
    val blocksRepeat: Boolean = state == AgentOperationState.Unknown,
) {
    val confirmed: Boolean get() = state == AgentOperationState.Confirmed
    val message: String get() = if (state == AgentOperationState.Unknown) "结果未知：$summary" else summary

    companion object {
        fun confirmed(summary: String, payload: String? = null) = AgentOperationReceipt(AgentOperationState.Confirmed, summary, payload)
        fun failed(summary: String, blocksRepeat: Boolean = false) =
            AgentOperationReceipt(AgentOperationState.Failed, summary, blocksRepeat = blocksRepeat)
        fun unknown(summary: String) = AgentOperationReceipt(AgentOperationState.Unknown, summary)
    }
}

data class AgentToolExecution(val result: String, val receipt: AgentOperationReceipt? = null)

class AgentOperationContext internal constructor(
    private val report: suspend (AgentOperationReceipt) -> Unit,
) {
    internal var wasSubmitted = false
        private set

    suspend fun submitted(summary: String) {
        currentCoroutineContext().ensureActive()
        if (!wasSubmitted) {
            wasSubmitted = true
            report(AgentOperationReceipt(AgentOperationState.Submitted, summary))
        }
        currentCoroutineContext().ensureActive()
    }
}

/** 注册表：模型可见工具在此集中登记，执行是唯一副作用边界。 */
class AgentToolRegistry {
    private val tools = LinkedHashMap<String, AgentToolDescriptor>()
    private val executors = LinkedHashMap<String, suspend (Map<String, JsonElement>) -> String>()
    private val operations = LinkedHashMap<String, suspend AgentOperationContext.(Map<String, JsonElement>) -> AgentOperationReceipt>()

    fun register(
        descriptor: AgentToolDescriptor,
        executor: suspend (Map<String, JsonElement>) -> String,
    ) {
        tools[descriptor.name] = descriptor
        executors[descriptor.name] = executor
        operations.remove(descriptor.name)
    }

    fun registerOperation(
        descriptor: AgentToolDescriptor,
        executor: suspend AgentOperationContext.(Map<String, JsonElement>) -> AgentOperationReceipt,
    ) {
        require(descriptor.sideEffect == ToolSideEffect.Write)
        tools[descriptor.name] = descriptor
        operations[descriptor.name] = executor
        executors.remove(descriptor.name)
    }

    fun descriptors(): List<AgentToolDescriptor> = tools.values.toList()

    fun descriptor(name: String): AgentToolDescriptor? = tools[name]

    fun contains(name: String): Boolean = tools.containsKey(name)

    /**
     * 执行工具（唯一副作用边界）。
     *
     * AI-07：先按 descriptor.parametersJson 校验参数（畸形参数抛 [MalformedToolArguments]，
     * 绝不静默降级为空对象执行）；写操作必须通过 [authorization] 授权；
     * Destructive 工具在写之前还须经 [confirm] 批准（由 UI 绑定到具体 runID）。
     */
    suspend fun execute(
        name: String,
        arguments: AiJsonValue,
        authorization: SideEffectAuthorizationContext,
        timeoutMillis: Long? = null,
        confirm: suspend (OperationConfirmation) -> Boolean = { true },
    ): String {
        val execution = executeWithReceipt(name, arguments, authorization, timeoutMillis, confirm = confirm)
        val receipt = execution.receipt
        if (receipt != null && !receipt.confirmed) throw ToolExecutionFailure(name, receipt.message)
        return execution.result
    }

    suspend fun executeWithReceipt(
        name: String,
        arguments: AiJsonValue,
        authorization: SideEffectAuthorizationContext,
        timeoutMillis: Long? = null,
        onSubmission: suspend (AgentOperationReceipt) -> Unit = {},
        confirm: suspend (OperationConfirmation) -> Boolean = { true },
    ): AgentToolExecution {
        val descriptor = tools[name] ?: throw UnknownToolException(name)
        ToolArgumentValidator.validate(name, descriptor.parametersJson, arguments)?.let { reason ->
            throw MalformedToolArguments(name, reason)
        }
        if (descriptor.sideEffect == ToolSideEffect.Write) {
            if (!authorization.allows(name)) throw ToolExecutionDenied(name)
            if (descriptor.confirmationPolicy == ToolConfirmationPolicy.Destructive) {
                val approved = confirm(
                    OperationConfirmation(
                        title = "执行「${descriptor.name}」",
                        detail = descriptor.description,
                    ),
                )
                if (!approved) {
                    throw ToolExecutionFailure(
                        operation = name,
                        reason = "用户取消了该操作",
                    )
                }
            }
        }
        // Waiting for the user's decision is outside the execution deadline.
        currentCoroutineContext().ensureActive()
        val args = (arguments as? JsonObject) ?: emptyMap()
        val limit = minOf(timeoutMillis ?: Long.MAX_VALUE, descriptor.executionProfile.timeoutMillis)
        val operation = operations[name]
        if (operation != null) {
            val context = AgentOperationContext(onSubmission)
            val receipt = try {
                withTimeoutOrNull(limit) { operation(context, args) } ?: if (context.wasSubmitted) {
                    AgentOperationReceipt.unknown("提交后未在该操作的等待上限内收到确认，请先查询核验。")
                } else {
                    AgentOperationReceipt.failed("准备阶段超出该操作的等待上限，操作未提交。")
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (context.wasSubmitted) {
                    AgentOperationReceipt.unknown("操作提交后未能核验，请先查询实际状态。")
                } else {
                    val reason = when (error) {
                        is ToolExecutionFailure, is IllegalArgumentException -> error.message
                        else -> null
                    }
                    AgentOperationReceipt.failed(reason ?: "操作准备失败，操作未提交。")
                }
            }
            return AgentToolExecution(receipt.payload ?: receipt.message, receipt)
        }
        val executor = executors[name] ?: throw UnknownToolException(name)
        val result = if (timeoutMillis == null) executor(args)
            else withTimeoutOrNull(limit) { executor(args) } ?: throw ToolExecutionTimedOut()
        return AgentToolExecution(result)
    }
}

// ---------------------------------------------------------------------------
// ToolLoop：普通聊天 / 确定性任务共用的工具循环。
// ---------------------------------------------------------------------------

/** 一次 Agent 运行的结果（工具循环收敛后）。 */
data class AgentRunResult(
    val finalAnswer: String,
    val rounds: Int,
    val model: String,
    /** 执行成功的写操作（供 AgentActionLog 记录/undo）。 */
    val writeOperations: List<AiToolCall> = emptyList(),
    val disclosureCategories: Set<AiPrivacyCategory> = emptySet(),
)

/** 运行期间逐轮下发的模型原生事件流。 */
sealed interface AgentRunEvent {
    /** 收敛后的完整正文（AI-08 流式下为增量 delta 之后的定稿信号）。 */
    data class AssistantText(val text: String) : AgentRunEvent

    /** AI-08：流式正文增量；Coordinator 端增量渲染，绝不落盘。 */
    data class AssistantTextDelta(val text: String) : AgentRunEvent

    data class Reasoning(val text: String) : AgentRunEvent

    /** AI-08：流式思考增量；只瞬态展示，绝不持久化。 */
    data class ReasoningDelta(val text: String) : AgentRunEvent
    data class ToolInvoked(val call: AiToolCall) : AgentRunEvent
    data class ToolCompleted(
        val call: AiToolCall, val result: String, val executed: Boolean = true, val receipt: AgentOperationReceipt? = null,
    ) : AgentRunEvent
    data class OperationReceipt(val call: AiToolCall, val receipt: AgentOperationReceipt) : AgentRunEvent
    data class ToolDenied(val call: AiToolCall, val reason: String) : AgentRunEvent
    data class Recovering(val reason: String) : AgentRunEvent
    data object Finished : AgentRunEvent
}

/**
 * 工具调用循环：
 * 1. 请求模型 → 若返回 tool_calls：逐个经注册表执行（fail-closed），
 *    assistant(tool_calls) + tool(结果) 回灌，再次请求；
 * 2. 无 tool_calls（finish_reason=stop）→ 收敛，返回最终文本；
 * 3. 新证据推进任务，重复或失败的工具结果触发替代路径，连续没有进展时结束。
 *
 * 注意：循环本身是纯逻辑、无 UI；运行权/会话隔离（迟到 runID 丢弃）
 * 由上层 AgentCoordinator 负责。
 */
class AgentToolLoop(
    private val provider: AiProvider,
    private val registry: AgentToolRegistry,
    private val maxRounds: Int = Int.MAX_VALUE,
    private val roundTimeoutMillis: Long = 600_000,
    private val toolTimeoutMillis: Long = ToolExecutionProfile.Workflow.timeoutMillis,
    /** AI-12：工具结果回灌模型前的披露权限（默认仅 metadata 开，与 Swift/设置一致）。 */
    private val privacyPermissions: AiPrivacyPermissions = AiPrivacyPermissions(),
) {
    private val json = Json { ignoreUnknownKeys = true }

    /**
     * @param history AI-05：会话历史投影（已按披露权限过滤），插在 system 之后、
     *   当前 user 之前；只含当前会话的用户消息与助手定稿正文。
     * @param authorizeOperations 授权来源。从原始用户请求解析授权的
     *   canonical 操作；不传表示仅执行只读工具。
     */
    suspend fun run(
        systemPrompt: String?,
        userText: String,
        model: String,
        history: List<AiMessage> = emptyList(),
        authorizeOperations: Set<String> = emptySet(),
        confirm: suspend (OperationConfirmation) -> Boolean = { true },
        onEvent: suspend (AgentRunEvent) -> Unit = {},
        reasoning: AiReasoningConfiguration? = null,
        expectedSideEffect: ToolSideEffect? = null,
        completingTools: Set<String> = emptySet(),
    ): AgentRunResult {
        val authorization = SideEffectAuthorizationContext(authorizeOperations)
        val messages = ArrayList<AiMessage>()
        val tools = registry.descriptors().map { d ->
            AiToolDefinition(d.name, d.description, d.parametersJson)
        }.takeIf { provider.supportsToolCalling && it.isNotEmpty() }
        // 调用方给的 system prompt 原样保留（AI-05 约定：它必须是第一条消息，
        // 且内容与调用方提交的一致），只在没有 system prompt 时补运行时约定，
        // 避免把「系统提示」和「运行时兜底说明」混成一条不可预期的文本。
        systemPrompt?.takeIf { it.isNotBlank() }?.let { messages += AiMessage(AiMessage.Role.System, it) }
        if (tools == null) {
            messages += AiMessage(
                AiMessage.Role.System,
                "当前接口没有可执行工具。请明确说明无法执行操作请求，不得声称完成。",
            )
        } else if (systemPrompt.isNullOrBlank()) {
            messages += AiMessage(
                AiMessage.Role.System,
                "写操作只有在回执为已确认生效时才能报告成功。回执结果未知时先查询状态，避免重复执行。",
            )
        }
        messages += history
        messages += AiMessage(AiMessage.Role.User, userText)
        val reads = HashSet<Pair<String, String>>()
        val writes = LinkedHashMap<String, Pair<AiToolCall, String>>()
        val receipts = LinkedHashMap<String, AgentOperationReceipt>()
        val failedCalls = HashSet<String>()
        val unverifiedWrites = HashSet<String>()
        val disclosed = history.flatMap { it.disclosureCategories }.toMutableSet()
        var rounds = 0
        var lastModel = model
        var lastFailure: String? = null
        var seenRelevantRead = false
        var attemptedWrite = false
        /** 写操作被授权层拒绝：这是明确结论，不算「声称完成却没执行」。 */
        var blockedWrites = false
        var askedForTool = false
        var stalledRounds = 0

        fun receiptFailures(): List<String> = receipts.values.filter { !it.confirmed }.map { it.message }

        fun receiptReply(): String? = if (receipts.isEmpty()) null else
            (writes.values.map { it.second } + receiptFailures()).joinToString("\n")

        fun finalAnswer(answer: String): String = if (answer.isEmpty()) {
            receiptReply().orEmpty()
        } else {
            (listOf(answer) + receiptFailures().filterNot { it in answer }).joinToString("\n")
        }

        suspend fun finish(answer: String): AgentRunResult {
            onEvent(AgentRunEvent.AssistantText(answer))
            onEvent(AgentRunEvent.Finished)
            return AgentRunResult(answer, rounds, lastModel, writes.values.map { it.first }, disclosed.toSet())
        }

        fun incomplete(reason: String): String = buildList {
            if (writes.isNotEmpty()) {
                add("已确认的操作：")
                addAll(writes.values.map { it.second })
            }
            if (unverifiedWrites.any { receipts[it]?.state != AgentOperationState.Failed }) {
                add("有写操作的实际结果尚无法确认，请先查询核验。")
            }
            add("无法完成本次请求。$reason")
        }.joinToString("\n")

        if (expectedSideEffect != null && tools == null) {
            return finish(incomplete("当前模型接口没有可用的操作工具，也没有可直接执行的本地替代路径。"))
        }

        while (rounds < maxRounds) {
            currentCoroutineContext().ensureActive()
            rounds += 1
            // Trim old tool calls and results together to preserve native protocol pairing.
            val contextBudget = provider.capabilities.maxContextTokens - provider.capabilities.maxOutputTokens
            if (contextBudget > 0) {
                ContextBudget.trimToolGroupsToBudget(
                    messages, ContextBudget.estimateTools(tools.orEmpty()), contextBudget,
                )
            }
            val request = AiCompletionRequest(
                model = model,
                messages = messages.toList(),
                tools = tools,
                toolChoice = AiToolChoice.Auto.takeIf { tools != null && provider.capabilities.supportsToolChoice },
                reasoning = reasoning,
                maxTokens = provider.capabilities.maxOutputTokens,
            )
            val response = try {
                requestModel(request, onEvent, showProvisionalText = expectedSideEffect == null)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // Preserve the provider error classification for the UI when
                // there are no completed operations to report.
                if (writes.isEmpty() && receipts.isEmpty() && unverifiedWrites.isEmpty()) throw error
                return finish(incomplete("模型服务未能继续处理剩余步骤。"))
            } ?: return finish(incomplete("模型的流式请求与更短规划的重试都未在规定时间内得到可用结果。"))

            lastModel = response.model
            if (response.termination.kind == AiStreamTerminationKind.Refused) {
                val reply = receiptReply()
                val refusal = response.content.trim()
                return finish(listOfNotNull(reply, refusal.takeIf { it.isNotEmpty() }).joinToString("\n")
                    .ifEmpty { incomplete("模型明确拒绝了这项请求。") })
            }
            val calls = response.toolCalls.orEmpty().takeIf { tools != null }.orEmpty()
            if (calls.isEmpty()) {
                val answer = response.content.trim()
                val missingResult = when (expectedSideEffect) {
                    ToolSideEffect.Write -> writes.isEmpty() || (completingTools.isNotEmpty() &&
                        writes.values.none { it.first.name in completingTools })
                    ToolSideEffect.ReadOnly -> !seenRelevantRead
                    // 被拒绝的写操作是确定结果：模型应当直接说明没权限，
                    // 不能再逼它「补一次工具调用」，否则会多绕一轮空转。
                    null -> attemptedWrite && writes.isEmpty() && !blockedWrites
                }
                val verifiedReply = receiptReply()
                if ((missingResult || (answer.isEmpty() && verifiedReply == null)) &&
                    !askedForTool && unverifiedWrites.isEmpty() && tools != null
                ) {
                    askedForTool = true
                    if (answer.isNotEmpty()) messages += AiMessage(AiMessage.Role.Assistant, answer)
                    messages += AiMessage(AiMessage.Role.User, RECOVERY_INSTRUCTION)
                    onEvent(AgentRunEvent.Recovering(lastFailure ?: "正在寻找可用工具或替代方法。"))
                    continue
                }
                if (missingResult || unverifiedWrites.isNotEmpty() || (answer.isEmpty() && verifiedReply == null)) {
                    return finish(incomplete(lastFailure ?: "没有取得所需的工具结果或可用答复。"))
                }
                return finish(finalAnswer(answer))
            }

            messages += AiMessage(
                role = AiMessage.Role.Assistant,
                content = response.content,
                toolCalls = calls,
                continuation = response.continuation,
            )
            var advanced = false
            var batchSucceeded = true
            for (call in calls) {
                currentCoroutineContext().ensureActive()
                val descriptor = registry.descriptor(call.name)
                val isWrite = descriptor?.sideEffect == ToolSideEffect.Write
                if (isWrite) attemptedWrite = true
                val signature = call.name + ":" + stableArguments(call.arguments)

                fun feedback(content: String) {
                    messages += AiMessage(AiMessage.Role.Tool, content, toolCallId = call.id, name = call.name)
                }

                suspend fun failure(reason: String, feedbackText: String = reason, receipt: AgentOperationReceipt? = null) {
                    lastFailure = reason
                    failedCalls += signature
                    batchSucceeded = false
                    if (receipt == null) onEvent(AgentRunEvent.ToolDenied(call, reason))
                    else onEvent(AgentRunEvent.OperationReceipt(call, receipt))
                    feedback(feedbackText)
                }

                onEvent(AgentRunEvent.ToolInvoked(call))
                if (signature in unverifiedWrites) {
                    failure("相同写操作结果未知，请先查询核验。", "tool_timeout: 上一次相同写操作结果未知，请先查询核验，不要重复执行。")
                    continue
                }
                val completed = writes[signature]
                if (completed != null) {
                    onEvent(AgentRunEvent.ToolCompleted(call, completed.second, executed = false))
                    feedback("相同操作已经执行成功，请根据已知结果继续。")
                    continue
                }
                if (signature in failedCalls) {
                    failure("相同调用已失败，请换用其它工具或方法。")
                    continue
                }
                try {
                    val execution = registry.executeWithReceipt(
                        call.name, call.arguments, authorization, toolTimeoutMillis,
                        onSubmission = { onEvent(AgentRunEvent.OperationReceipt(call, it)) },
                        confirm = confirm,
                    )
                    val receipt = execution.receipt
                    if (receipt != null) receipts[signature] = receipt
                    val category = descriptor?.disclosureCategory
                    val result = execution.result
                    val projected = AiPrivacyProjection.projectToolResult(category, result, privacyPermissions)
                    if (receipt != null && !receipt.confirmed) {
                        if (receipt.blocksRepeat) unverifiedWrites += signature
                        failure(receipt.message, "${receipt.state.statusText} - $projected", receipt)
                        continue
                    }
                    val summary = receipt?.summary ?: if (isWrite && objectResult(result) != null) {
                        "${descriptor?.description?.trimEnd('。')}已完成。"
                    } else result
                    if (isWrite) {
                        writes[signature] = call to summary
                        failedCalls.clear()
                        advanced = true
                    } else {
                        if (call.name !in discoveryTools && result.isNotBlank()) seenRelevantRead = true
                        val evidence = readEvidence(call.name, result)
                        if (evidence != null) {
                            if (reads.add(call.name to evidence)) advanced = true
                        }
                    }
                    onEvent(AgentRunEvent.ToolCompleted(call, result, receipt = receipt))
                    if (category != null && privacyPermissions.allows(category)) disclosed += category
                    feedback(if (receipt == null) projected else "${receipt.state.statusText} - $projected")
                } catch (timeout: ToolExecutionTimedOut) {
                    if (isWrite) unverifiedWrites += signature
                    val reason = if (isWrite) "操作超时，结果尚无法确认。请先查询核验。"
                        else "查询超出工具等待上限，请改用其它查询方式。"
                    failure(reason, "tool_timeout: $reason")
                } catch (malformed: MalformedToolArguments) {
                    failure(
                        "参数格式错误，未执行。",
                        "malformed_arguments: ${malformed.reason}。期望格式：${ToolArgumentValidator.expectedFormat(descriptor?.parametersJson)}。",
                    )
                } catch (denied: ToolExecutionDenied) {
                    blockedWrites = true
                    failure("该操作未获授权。")
                } catch (denied: ToolExecutionFailure) {
                    failure(denied.message ?: "操作未执行。")
                } catch (unknown: UnknownToolException) {
                    failure("当前没有模型请求的工具。", "工具 ${call.name} 不存在。请通过 tool_search 查找其它可用工具。")
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: IllegalArgumentException) {
                    failure(error.message ?: "工具参数或执行条件不满足。")
                } catch (error: Exception) {
                    failure("工具未能完成操作，请改用其它可用路径。")
                }
            }

            if (batchSucceeded && unverifiedWrites.isEmpty() &&
                completingTools.isNotEmpty() && writes.values.any { it.first.name in completingTools }
            ) {
                return finish(receiptReply() ?: writes.values.joinToString("\n") { it.second })
            }
            stalledRounds = if (advanced) 0 else stalledRounds + 1
            if (stalledRounds >= 3) {
                return finish(incomplete(lastFailure ?: "尝试其它方法后仍没有取得新结果。"))
            }
            if (stalledRounds == 1) {
                onEvent(AgentRunEvent.Recovering(lastFailure ?: "这一步没有取得新结果，正在尝试其它工具。"))
                messages += AiMessage(AiMessage.Role.User, RECOVERY_INSTRUCTION)
            }
        }
        return finish(incomplete("达到调用方设置的最大轮次，任务未收敛。"))
    }

    private fun objectResult(result: String): JsonObject? =
        runCatching { json.parseToJsonElement(result) as? JsonObject }.getOrNull()

    private fun stableArguments(value: JsonElement): String = when (value) {
        is JsonObject -> value.toSortedMap().entries.joinToString(",", "{", "}") {
            JsonPrimitive(it.key).toString() + ":" + stableArguments(it.value)
        }
        is JsonArray -> value.joinToString(",", "[", "]", transform = ::stableArguments)
        else -> value.toString()
    }

    private fun readEvidence(tool: String, result: String): String? {
        if (result.isBlank()) return null
        val obj = objectResult(result) ?: return result
        if ((obj["count"] as? JsonPrimitive)?.intOrNull == 0 ||
            (obj["returned"] as? JsonPrimitive)?.intOrNull == 0
        ) return null
        val items = obj["items"] ?: obj["matches"] ?: obj["tags"]
        if (items is JsonArray) {
            if (items.isEmpty()) return null
            return items.map { it.canonicalString() }.sorted().joinToString("\n")
        }
        // Tool catalog listings and identical results do not reset a stalled run.
        if (tool in discoveryTools && obj.isEmpty()) return null
        return obj.canonicalString()
    }

    /**
     * 请求一轮模型输出；超时或没有可用结果时用**更短的规划**再流式重试一次。
     *
     * 两条不能越过的约定：
     * - 始终走 `provider.stream`：端点禁用 SSE 时 provider 内部已把非流式投影成事件流，
     *   这里再切 `complete` 等于在同一个任务里换掉协议与超时语义。
     * - Provider 异常（截断、不可用）原样上抛：那是本轮请求的结论，不是「换个协议再试」的理由。
     */
    private suspend fun requestModel(
        request: AiCompletionRequest,
        onEvent: suspend (AgentRunEvent) -> Unit,
        showProvisionalText: Boolean,
    ): AiCompletionResponse? {
        val planningTimeout = if (request.reasoning?.enabled == true) 600_000L else 360_000L
        val budget = minOf(roundTimeoutMillis, planningTimeout)
        val response = withTimeoutOrNull(budget) {
            requestStreaming(request, onEvent, showProvisionalText)
        }
        if (response != null && (response.content.isNotBlank() || !response.toolCalls.isNullOrEmpty() ||
                response.termination.kind == AiStreamTerminationKind.Refused)
        ) return response

        onEvent(AgentRunEvent.Recovering("上一轮模型请求超时或没有可用结果，正在用更短的规划重试。"))
        val shorterPlan = request.copy(
            messages = request.messages + AiMessage(AiMessage.Role.User, TIMEOUT_RECOVERY_INSTRUCTION),
            reasoning = AiReasoningConfiguration(mode = AiReasoningMode.Disabled),
        )
        return withTimeoutOrNull(minOf(budget, 180_000L)) {
            requestStreaming(shorterPlan, onEvent, showProvisionalText)
        }
    }

    private companion object {
        val discoveryTools = setOf("tool_search", "capabilities_get")
        const val RECOVERY_INSTRUCTION = "上一步没有取得可用结果。使用不同的可用工具或方法，不要重复已失败或已完成的操作。没有工具或可靠替代路径时，明确说明无法执行和原因。"
        /** 超时恢复：明确告诉模型上一轮为什么没结果，并压制步骤数，避免再次撞同一时限。 */
        const val TIMEOUT_RECOVERY_INSTRUCTION = "上一轮模型请求超时或未返回可用结果。请改用更短的规划（减少步骤、缩小范围、直接给出结论）后重试；确实无法继续时说明原因。"
    }

    /**
     * AI-08：消费 provider.stream 聚合成一轮响应。
     * 正文/思考 delta 实时经 [onEvent] 下发（慢模型下用户尽快看到首文本），
     * 工具调用事件保持；UnknownDelta 不静默丢弃（计入正文并保持可见）。
     * 端点禁用 SSE 时 provider 内部以非流式投影为事件流，本函数无需分支。
     */
    private suspend fun requestStreaming(
        request: AiCompletionRequest,
        onEvent: suspend (AgentRunEvent) -> Unit,
        showProvisionalText: Boolean,
    ): AiCompletionResponse {
        val answer = StringBuilder()
        val reasoningBuf = StringBuilder()
        val calls = ArrayList<AiToolCall>()
        var responseModel = request.model
        var inputTokens: Int? = null
        var outputTokens: Int? = null
        var continuation: AiProviderContinuation? = null
        var termination: AiStreamTermination? = null
        provider.stream(request).firstOrNull { event ->
            when (event) {
                is AiStreamEvent.Started -> responseModel = event.model
                is AiStreamEvent.AnswerDelta -> {
                    answer.append(event.text)
                    if (showProvisionalText) onEvent(AgentRunEvent.AssistantTextDelta(event.text))
                }
                is AiStreamEvent.ReasoningDelta -> {
                    reasoningBuf.append(event.text)
                    onEvent(AgentRunEvent.ReasoningDelta(event.text))
                }
                is AiStreamEvent.UnknownDelta -> {
                    answer.append(event.text)
                    if (showProvisionalText) onEvent(AgentRunEvent.AssistantTextDelta(event.text))
                }
                is AiStreamEvent.ToolCall -> calls += event.call
                is AiStreamEvent.Usage -> {
                    inputTokens = event.input
                    outputTokens = event.output
                }
                is AiStreamEvent.WebCitations -> Unit
                is AiStreamEvent.Continuation -> continuation = event.value
                is AiStreamEvent.Terminated -> {
                    event.termination.requireComplete()
                    termination = event.termination
                }
                AiStreamEvent.Completed -> termination = AiStreamTermination.chat(if (calls.isEmpty()) "stop" else "tool_calls")
            }
            termination != null
        }
        val ended = termination ?: AiStreamTermination(AiStreamTerminationKind.Interrupted, "EOF")
        ended.requireComplete()
        return AiCompletionResponse(
            model = responseModel,
            content = answer.toString(),
            reasoning = reasoningBuf.toString().takeIf { it.isNotEmpty() },
            inputTokens = inputTokens,
            outputTokens = outputTokens,
            finishReason = if (calls.isEmpty()) "stop" else "tool_calls",
            toolCalls = calls.takeIf { it.isNotEmpty() },
            continuation = continuation,
            termination = ended,
        )
    }
}

/** SSE 片段拼装与 JSON 解析共用的 Json 实例。 */
internal fun agentJson(): Json = Json { ignoreUnknownKeys = true }
