// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.core.data.connector

import com.auralis.core.data.repository.RoomCatalogRepository
import com.auralis.core.domain.Album
import com.auralis.core.domain.ServerAccount
import com.auralis.core.domain.ServerId
import com.auralis.core.domain.Track
import com.auralis.core.opensubsonic.CredentialVault
import com.auralis.core.opensubsonic.OpenSubsonicClient
import com.auralis.core.opensubsonic.OpenSubsonicError
import com.auralis.core.opensubsonic.OpenSubsonicException
import com.auralis.core.opensubsonic.OpenSubsonicMapper
import com.auralis.core.opensubsonic.AlbumDetail
import com.auralis.core.opensubsonic.Child
import com.auralis.core.domain.AlbumId
import com.auralis.core.domain.ArtistId
import java.security.MessageDigest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import okhttp3.OkHttpClient

/** 端点探测原始结果。Apple 语义：Transport/5xx → 不可达；认证错误绝不当作断网。 */
enum class ProbeKind { Reachable, Unreachable, AuthenticationFailed, Failed }

data class ProbeResult(val kind: ProbeKind, val serverInfo: com.auralis.core.opensubsonic.ServerInfo? = null)

/**
 * 端点选择结果：成功后携带**实际被选中**的端点（内网或外网）。
 * 之后的一切远程操作都必须使用 `endpoint.client`，禁止再默认重建内网 client。
 */
sealed interface EndpointSelection {
    data class Reachable(
        val endpoint: ResolvedServerEndpoint,
        val serverInfo: com.auralis.core.opensubsonic.ServerInfo? = null,
    ) : EndpointSelection

    /** 认证/授权失败：绝不降级切外网。 */
    data object AuthenticationFailed : EndpointSelection

    /** 内外网均不可达（transport/408/5xx）。 */
    data object Unreachable : EndpointSelection

    /** 协议错误 / 未知失败。 */
    data class Failed(val message: String) : EndpointSelection
}

enum class ConnectionStage {
    Idle, Validating, StoringCredential, Authenticating,
    DetectingCapabilities, LoadingLibrary, SavingLibrary, Done,
}

sealed interface ConnectionOutcome {
    data class Success(val serverId: ServerId, val trackCount: Int) : ConnectionOutcome
    data class AuthFailed(val message: String) : ConnectionOutcome
    data class Unreachable(val message: String) : ConnectionOutcome
    data class Failed(val message: String) : ConnectionOutcome
}

/**
 * 连接测试结果（对齐 Apple `testConnection` 语义：**不保存凭据、不同步、不改变当前连接**）。
 * [Success] 只携带可安全展示的服务器信息，不含凭据。
 */
sealed interface TestConnectionResult {
    data class Success(
        val serverType: String?,
        val serverVersion: String?,
        val apiVersion: String?,
        val username: String?,
    ) : TestConnectionResult

    /** 认证/授权失败：绝不降级切外网。 */
    data object AuthenticationFailed : TestConnectionResult

    /** 内外网均不可达 / 协议错误 / 地址无效。 */
    data class Failed(val message: String) : TestConnectionResult
}

/**
 * 服务器连接编排层（对应 Apple `ProductionServerConnector`）。
 *
 * 语义对齐点：
 * 1. **凭据引用固定**为 `opensubsonic.{serverId}`（Apple credentialID），不再随机生成；
 *    连接前读取 previousSecret，失败时 store 回旧 secret；本次全新则 delete 新凭据。
 * 2. **端点选择**：`selectEndpoint` 只在「内网不可达」时才试外网；内网认证失败/
 *    协议错误直接失败（不偷偷切外网）。成功路径返回选中端点并由 [registry] 登记，
 *    之后 sync / resync / stream / download / cover / lyrics / star / rating /
 *    playlist / search / scrobble / similar 全部从注册表取 client。
 * 3. **失败补偿**：恢复凭据；账户和目录写入由同一个数据库事务提交或回滚。
 * 4. **目录提交**：必需数据全部拉取后提交；无法取得的可选分类保留旧数据。
 */
class ProductionServerConnector(
    private val vault: CredentialVault,
    private val repository: RoomCatalogRepository,
    private val http: OkHttpClient = ServerClientRegistry.defaultHttpClient(),
) {
    private val accountMutation = Mutex()
    private val _stage = MutableStateFlow(ConnectionStage.Idle)
    val stage: StateFlow<ConnectionStage> = _stage.asStateFlow()

    /** 进程级客户端注册表：成功后登记端点，所有消费者只从这里取 client。 */
    val registry = ServerClientRegistry(vault, http)

    // ------------------------------------------------------------------ 装配

    fun clientFor(account: ServerAccount, external: Boolean = false): OpenSubsonicClient =
        registry.run {
            (if (external) runCatching { makeExternalEndpoint(account) }.getOrNull()
            else runCatching { makeInternalEndpoint(account) }.getOrNull())
                ?.client
                ?: registry.makeInternalEndpoint(account).client
        }

    // ------------------------------------------------------------------ URL

    /** 归一化：scheme/host 小写、仅 path>1 去尾斜杠、剥掉 user/password/query/fragment。 */
    fun normalizedBaseUrl(input: String): String? {
        val raw = input.trim()
        if (raw.isEmpty()) return null
        val withScheme = if (raw.contains("://")) raw else "https://$raw"
        val uri = runCatching { java.net.URI(withScheme) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") return null
        val host = uri.host ?: return null
        var path = uri.path
        if (path.length > 1 && path.endsWith("/")) path = path.dropLast(1)
        val port = if (uri.port >= 0) ":${uri.port}" else ""
        return "$scheme://$host$port$path"
    }

    /** 稳定 ID：SHA256(normalizedURL + "\n" + username)，前缀 `server-`。 */
    fun stableServerId(baseUrl: String, username: String?): ServerId {
        val digest = MessageDigest.getInstance("SHA-256")
            .digest("$baseUrl\n${username.orEmpty()}".toByteArray(Charsets.UTF_8))
        val hex = digest.joinToString("") { "%02x".format(it) }
        return ServerId("server-$hex")
    }

    // ------------------------------------------------------------------ 探测

    /**
     * 端点选择（Apple `selectAuthenticatedClient`）：
     * - 内网可达 → 内网；
     * - 内网**认证/协议失败** → 直接失败，不切外网（避免「密码错」被当断网）；
     * - 内网不可达（transport/5xx/超时）且配置了外网 → 试外网。
     */
    suspend fun selectEndpoint(account: ServerAccount): EndpointSelection {
        val internalEndpoint = registry.makeInternalEndpoint(account)
        val internalResult = probe(internalEndpoint)
        when (internalResult.kind) {
            ProbeKind.Reachable -> {
                return EndpointSelection.Reachable(internalEndpoint, internalResult.serverInfo)
            }

            ProbeKind.AuthenticationFailed, ProbeKind.Failed -> {
                return if (internalResult.kind == ProbeKind.AuthenticationFailed) {
                    EndpointSelection.AuthenticationFailed
                } else {
                    EndpointSelection.Failed("内网连接失败（协议错误）")
                }
            }

            ProbeKind.Unreachable -> {
                val external = runCatching { registry.makeExternalEndpoint(account) }.getOrNull()
                    ?: return EndpointSelection.Unreachable
                val externalResult = probe(external)
                return when (externalResult.kind) {
                    ProbeKind.Reachable -> EndpointSelection.Reachable(external, externalResult.serverInfo)
                    ProbeKind.AuthenticationFailed, ProbeKind.Failed ->
                        if (externalResult.kind == ProbeKind.AuthenticationFailed) {
                            EndpointSelection.AuthenticationFailed
                        } else {
                            EndpointSelection.Failed("外网连接失败（协议错误）")
                        }

                    ProbeKind.Unreachable -> EndpointSelection.Unreachable
                }
            }
        }
    }

    suspend fun probeEndpoints(account: ServerAccount): ProbeResult = when (val s = selectEndpoint(account)) {
        is EndpointSelection.Reachable -> ProbeResult(ProbeKind.Reachable, s.serverInfo)
        EndpointSelection.AuthenticationFailed -> ProbeResult(ProbeKind.AuthenticationFailed)
        EndpointSelection.Unreachable -> ProbeResult(ProbeKind.Unreachable)
        is EndpointSelection.Failed -> ProbeResult(ProbeKind.Failed)
    }

    suspend fun probe(endpoint: ResolvedServerEndpoint): ProbeResult = try {
        val info = endpoint.client.ping()
        ProbeResult(ProbeKind.Reachable, info)
    } catch (e: OpenSubsonicException) {
        when (e.kind) {
            is OpenSubsonicError.AuthenticationFailed,
            is OpenSubsonicError.AuthorizationFailed,
            -> ProbeResult(ProbeKind.AuthenticationFailed)

            is OpenSubsonicError.Unreachable,
            is OpenSubsonicError.NetworkUnavailable,
            is OpenSubsonicError.TimedOut,
            -> ProbeResult(ProbeKind.Unreachable)

            else -> ProbeResult(ProbeKind.Failed)
        }
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        ProbeResult(ProbeKind.Unreachable)
    }

    // --------------------------------------------------------------- 连接主流程

    /** 连接新服务器，或以固定身份更新已有服务器。 */
    suspend fun connect(
        displayName: String,
        baseUrl: String,
        externalBaseUrl: String?,
        username: String?,
        secret: String,
        previousAccount: ServerAccount?,
        fixedServerId: ServerId? = null,
    ): ConnectionOutcome = accountMutation.withLock {
        connectLocked(displayName, baseUrl, externalBaseUrl, username, secret, fixedServerId ?: previousAccount?.id)
    }

    private suspend fun connectLocked(
        displayName: String,
        baseUrl: String,
        externalBaseUrl: String?,
        username: String?,
        secret: String,
        fixedServerId: ServerId?,
    ): ConnectionOutcome {
        _stage.value = ConnectionStage.Validating
        try {
            // 拒绝内嵌凭据和公网明文 HTTP，再访问凭据库。
            ServerURLPolicy.validate(baseUrl)?.let { return ConnectionOutcome.Failed(it.message) }
            if (!externalBaseUrl.isNullOrBlank()) {
                ServerURLPolicy.validate(externalBaseUrl)?.let { return ConnectionOutcome.Failed(it.message) }
            }
            val normalized = normalizedBaseUrl(baseUrl)
                ?: return ConnectionOutcome.Failed("内网地址无效（需要 http/https + 主机名）")
            val normalizedExternal = externalBaseUrl?.takeIf { it.isNotBlank() }?.let(::normalizedBaseUrl)
            if (externalBaseUrl?.isNotBlank() == true && normalizedExternal == null) {
                return ConnectionOutcome.Failed("外网地址无效")
            }
            val serverId = fixedServerId ?: stableServerId(normalized, username)
            val credentialRef = credentialReferenceFor(serverId)
            // 严格读取：读取失败时不能把已有凭据误当成不存在。
            val previousSecret = vault.retrieve(credentialRef)
            val candidate = ServerAccount(
                id = serverId,
                displayName = displayName,
                baseUrl = normalized,
                externalBaseUrl = normalizedExternal,
                username = username,
                credentialReference = credentialRef,
            )

            var committed = false
            try {
                _stage.value = ConnectionStage.StoringCredential
                vault.store(credentialRef, secret)
                return when (val selection = selectEndpoint(candidate)) {
                    is EndpointSelection.Reachable -> syncOnEndpoint(selection.endpoint, candidate).also {
                        committed = true
                    }
                    EndpointSelection.AuthenticationFailed ->
                        ConnectionOutcome.AuthFailed("认证失败：用户名或密码/API Key 不正确")
                    EndpointSelection.Unreachable ->
                        ConnectionOutcome.Unreachable("服务器不可达（内网与外网均无法连接）")
                    is EndpointSelection.Failed -> ConnectionOutcome.Failed(selection.message)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                return ConnectionOutcome.Failed("同步失败：${e.message ?: "未知错误"}")
            } finally {
                if (!committed) {
                    withContext(NonCancellable) {
                        runCatching {
                            if (previousSecret == null) vault.delete(credentialRef)
                            else vault.store(credentialRef, previousSecret)
                        }
                    }
                }
            }
        } finally {
            _stage.value = ConnectionStage.Done
        }
    }

    /**
     * 编辑既有服务器（对齐 Apple `updateServerConfiguration`）：
     * - 身份（serverId / 凭据引用）**保持不变**，改地址/用户名不会新建重复服务器，
     *   也不会删除本机已同步的音乐库；
     * - `secret` 为空/空白 = 沿用本机已存凭据（对应 Swift 「新密码留空则不修改」）。
     */
    suspend fun edit(
        account: ServerAccount,
        displayName: String,
        baseUrl: String,
        externalBaseUrl: String?,
        username: String?,
        secret: String?,
    ): ConnectionOutcome = accountMutation.withLock {
        val effectiveSecret = if (secret.isNullOrBlank()) {
            vault.retrieve(credentialReferenceFor(account.id))
        } else {
            secret
        }
        if (effectiveSecret == null) {
            return@withLock ConnectionOutcome.Failed("密码为空且本机没有已存凭据，请输入密码")
        }
        connectLocked(
            displayName = displayName,
            baseUrl = baseUrl,
            externalBaseUrl = externalBaseUrl,
            username = username,
            secret = effectiveSecret,
            fixedServerId = account.id,
        )
    }

    /**
     * 连接测试（对齐 Apple `testServerConnectionWithInput`）：
     * **不保存凭据、不同步、不改变当前连接**——用内存 Vault 构造客户端，探测后即弃。
     * 分类：认证失败 / 不可达 / 地址或协议错误；成功只带服务器公开信息。
     */
    suspend fun testConnection(
        displayName: String,
        baseUrl: String,
        externalBaseUrl: String?,
        username: String?,
        secret: String,
    ): TestConnectionResult {
        ServerURLPolicy.validate(baseUrl)?.let { return TestConnectionResult.Failed(it.message) }
        if (!externalBaseUrl.isNullOrBlank()) {
            ServerURLPolicy.validate(externalBaseUrl)?.let {
                return TestConnectionResult.Failed(it.message)
            }
        }
        val normalized = normalizedBaseUrl(baseUrl) ?: return TestConnectionResult.Failed("内网地址无效")
        val normalizedExternal = externalBaseUrl?.takeIf { it.isNotBlank() }?.let(::normalizedBaseUrl)
        if (externalBaseUrl?.isNotBlank() == true && normalizedExternal == null) {
            return TestConnectionResult.Failed("外网地址无效")
        }
        // 临时身份 + 内存凭据：探测结束后无任何持久化残留。
        val probeId = stableServerId(normalized, username)
        val memVault = object : CredentialVault {
            private val map = java.util.concurrent.ConcurrentHashMap<String, String>()
            override suspend fun store(reference: String, secret: String) { map[reference] = secret }
            override suspend fun retrieve(reference: String): String? = map[reference]
            override suspend fun delete(reference: String) { map.remove(reference) }
        }
        val ref = "opensubsonic.test.${probeId.value}"
        memVault.store(ref, secret)
        val candidate = ServerAccount(
            id = probeId,
            displayName = displayName,
            baseUrl = normalized,
            externalBaseUrl = normalizedExternal,
            username = username,
            credentialReference = ref,
        )
        fun endpoint(base: String, kind: EndpointKind): ResolvedServerEndpoint = ResolvedServerEndpoint(
            serverId = probeId,
            baseUrl = base,
            kind = kind,
            client = registry.makeClientWithVault(base, candidate, memVault),
        )

        val internal = endpoint(normalized, EndpointKind.Internal)
        val r1 = probe(internal)
        return when (r1.kind) {
            ProbeKind.Reachable -> {
                val info = r1.serverInfo
                TestConnectionResult.Success(
                    serverType = info?.type,
                    serverVersion = info?.serverVersion,
                    apiVersion = info?.version,
                    username = username,
                )
            }

            ProbeKind.AuthenticationFailed -> TestConnectionResult.AuthenticationFailed

            ProbeKind.Failed -> TestConnectionResult.Failed("服务器返回了无法识别的 OpenSubsonic 响应")

            ProbeKind.Unreachable -> {
                if (normalizedExternal == null) {
                    TestConnectionResult.Failed("无法访问服务器，请检查地址、网络和服务状态")
                } else {
                    val r2 = probe(endpoint(normalizedExternal, EndpointKind.External))
                    when (r2.kind) {
                        ProbeKind.Reachable -> {
                            val info = r2.serverInfo
                            TestConnectionResult.Success(
                                serverType = info?.type,
                                serverVersion = info?.serverVersion,
                                apiVersion = info?.version,
                                username = username,
                            )
                        }

                        ProbeKind.AuthenticationFailed -> TestConnectionResult.AuthenticationFailed
                        ProbeKind.Failed -> TestConnectionResult.Failed("服务器返回了无法识别的 OpenSubsonic 响应")
                        ProbeKind.Unreachable -> TestConnectionResult.Failed("无法访问服务器，请检查地址、网络和服务状态")
                    }
                }
            }
        }
    }

    /**
     * 全量同步 + 提交 + 登记客户端（以**已选中**端点执行）。
     * 成功获取的收藏集合（包括空集合）和目录一起提交。
     */
    private suspend fun syncOnEndpoint(
        endpoint: ResolvedServerEndpoint,
        account: ServerAccount,
    ): ConnectionOutcome.Success {
        val client = endpoint.client
        _stage.value = ConnectionStage.Authenticating
        client.ping()
        _stage.value = ConnectionStage.DetectingCapabilities
        optionalRequest { client.capabilities() }
        _stage.value = ConnectionStage.LoadingLibrary

        val artists = optionalRequest { client.artists() }.getOrNull()
        val albums = fetchAllAlbums(client)
        val tracks = ArrayList<Track>()
        val albumPage = ArrayList<Album>()
        albums.chunked(6).forEachIndexed { index, chunk ->
            // 保留 6 路并发；任何专辑最终失败都不得覆盖旧目录快照。
            val details = coroutineScope {
                chunk.map { album -> async { fetchRequiredAlbum(client, album.id.value) } }.awaitAll()
            }
            details.forEach { detail ->
                val albumDomain = dtoToAlbum(detail, account.id)
                albumPage.add(albumDomain)
                detail.song.forEach { child ->
                    tracks.add(dtoToTrack(child, account.id))
                }
            }
            if (index % 10 == 9) delay(1)
        }
        val genres = optionalRequest { client.genres() }.getOrNull()
        val playlists = optionalRequest { client.playlists() }.getOrNull()
        // 服务器收藏回流：失败不阻断主流程，保留本地现状。
        val starredIds = optionalRequest { client.starred().song.mapNotNull { it.id?.value } }.getOrNull()

        currentCoroutineContext().ensureActive()
        _stage.value = ConnectionStage.SavingLibrary
        // Once the database commit starts, finish registering that same snapshot and credential.
        return withContext(NonCancellable) {
            repository.commitCatalogSnapshot(
                serverId = account.id,
                artists = artists,
                albums = albumPage,
                tracks = tracks,
                genres = genres,
                playlists = playlists,
                account = account,
                favoriteTrackIds = starredIds,
            )
            registry.registerResolved(endpoint)
            ConnectionOutcome.Success(account.id, tracks.size)
        }
    }

    private suspend fun <T> optionalRequest(block: suspend () -> T): Result<T> =
        try {
            Result.success(block())
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Result.failure(e)
        }

    private suspend fun fetchRequiredAlbum(client: OpenSubsonicClient, id: String): AlbumDetail {
        repeat(3) { attempt ->
            try {
                val detail = client.album(id)
                check(detail != null && detail.id?.value == id) { "专辑详情缺失或 ID 不一致" }
                return detail
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val kind = (e as? OpenSubsonicException)?.kind
                val retryable = kind == OpenSubsonicError.NetworkUnavailable ||
                    kind == OpenSubsonicError.Unreachable || kind == OpenSubsonicError.TimedOut ||
                    (kind is OpenSubsonicError.Server && kind.code in setOf(408, 429))
                if (attempt == 2 || !retryable) {
                    throw IllegalStateException("专辑同步失败（$id），已停止提交不完整目录", e)
                }
                delay(250L * (attempt + 1))
            }
        }
        error("unreachable")
    }

    private suspend fun fetchAllAlbums(client: OpenSubsonicClient): List<Album> {
        val result = ArrayList<Album>()
        var offset = 0
        while (true) {
            val page = client.albums(offset = offset)
            result.addAll(page)
            check(result.size <= MAX_SYNC_ALBUMS) { "专辑数量超过同步上限，已停止提交不完整目录" }
            if (page.size < OpenSubsonicClient.DEFAULT_ALBUM_PAGE_SIZE) break
            offset += page.size
        }
        return result
    }

    /** 后台校验连接：只 ping 当前选中端点，不重建目录。 */
    suspend fun refreshAuxiliary(account: ServerAccount) {
        val client = registry.client(account.id) ?: runCatching {
            registry.makeInternalEndpoint(account).also { registry.registerResolved(it) }.client
        }.getOrNull() ?: return
        runCatching { client.ping() }
    }

    /** 重新同步：沿用注册表中当前选中端点（外网路由同样生效）。 */
    suspend fun resync(account: ServerAccount): ConnectionOutcome = accountMutation.withLock {
        val currentAccount = repository.server(account.id)
            ?: return@withLock ConnectionOutcome.Failed("服务器尚未连接")
        val endpoint = registry.resolve(currentAccount.id) ?: runCatching {
            registry.makeInternalEndpoint(currentAccount).also { registry.registerResolved(it) }
        }.getOrNull() ?: return@withLock ConnectionOutcome.Failed("服务器尚未连接")
        try {
            syncOnEndpoint(endpoint, currentAccount)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            ConnectionOutcome.Failed("同步失败：${e.message ?: "未知错误"}")
        } finally {
            _stage.value = ConnectionStage.Done
        }
    }

    /**
     * 忘记服务器：删除本地 server-scoped 目录 + 注销客户端 + 删除安全凭据。
     * 不触远端 Navidrome。active server 切换由调用方（UI/组合根）负责。
     */
    suspend fun forgetServer(serverId: ServerId) {
        accountMutation.withLock {
            repository.deleteServer(serverId)
            registry.remove(serverId)
            runCatching { vault.delete(credentialReferenceFor(serverId)) }
        }
    }

    companion object {
        private const val MAX_SYNC_ALBUMS = 20_000

        /** 凭据引用固定格式（对齐 Apple `opensubsonic.{serverID}`）。 */
        fun credentialReferenceFor(serverId: ServerId): String = "opensubsonic.${serverId.value}"
    }
}

/** 专辑详情 DTO → Domain。OpenSubsonic `getAlbum` 的 detail 结构。 */
private fun dtoToAlbum(detail: AlbumDetail, serverId: ServerId): Album = Album(
    id = AlbumId(detail.id?.value.orEmpty()),
    serverId = serverId,
    artistId = ArtistId(detail.artistId?.value.orEmpty()),
    title = detail.name,
    artistName = detail.artist.orEmpty(),
    year = detail.year,
    genre = detail.genre,
    artworkKey = detail.coverArt?.value,
    songCount = detail.songCount,
)

/** 曲目 Child DTO → Domain（复用以调试干净的 OpenSubsonicMapper）。 */
private fun dtoToTrack(child: Child, serverId: ServerId): Track =
    OpenSubsonicMapper.track(child, serverId)
