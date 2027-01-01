package com.bontecou.syncmd.automation

import android.content.Context
import com.bontecou.syncmd.services.automation.*
import dagger.hilt.android.qualifiers.ApplicationContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.attribute.BasicFileAttributes
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

/** Permission to run Sync all without asking again, for exactly these vaults, message and return destinations.
 * [digest] identifies an authorized link's bearer token; null is the launcher shortcut's own approval. */
data class SyncAllApproval(val id: String, val created: Long, val request: RepositoryCallbackRequest, val vaults: List<SyncAllVault>,
    val digest: String?)
data class IssuedSyncAllLink(val approval: SyncAllApproval, val link: String) {
    override fun toString() = "IssuedSyncAllLink(id=${approval.id}, link=<redacted>)"
}

/** Private and never backed up. Revoking deletes the record. One that can't be read grants nothing. */
@Singleton
class SyncAllApprovalStore @Inject constructor(@ApplicationContext context: Context) {
    private val prefs = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
    private val codec = RepositoryShortcutStore(context)

    fun records(): List<SyncAllApproval> = synchronized(lock) {
        prefs.all.values.mapNotNull { raw -> runCatching { decode(raw as String) }.getOrNull() }.sortedByDescending { it.created }
    }
    fun launcher(): SyncAllApproval? = records().firstOrNull { it.digest == null }
    fun links(): List<SyncAllApproval> = records().filter { it.digest != null }
    fun authorized(token: String): SyncAllApproval {
        val hash = RepositoryCallbackGrantStore.digest(token)
        return records().single { it.digest == hash }
    }
    fun isCurrent(approval: SyncAllApproval) = records().any { it == approval }

    /** Replaces any earlier launcher approval. */
    fun approveLauncher(vaults: List<SyncAllVault>, request: RepositoryCallbackRequest): SyncAllApproval = synchronized(lock) {
        val approval = approval(vaults, request.copy(success = null, error = null), null)
        save(records().filter { it.digest != null } + approval); approval
    }
    fun issueLink(vaults: List<SyncAllVault>, request: RepositoryCallbackRequest): IssuedSyncAllLink = synchronized(lock) {
        val token = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32).also { SecureRandom().nextBytes(it) })
        val approval = approval(vaults, request, RepositoryCallbackGrantStore.digest(token))
        val existing = records(); require(existing.size < 64)
        save(existing + approval)
        IssuedSyncAllLink(approval, "syncmd://authorized-callback/$token")
    }
    fun revoke(id: String) = synchronized(lock) { check(prefs.edit().remove(id).commit()) }

    /** Called only after a verified move, like [RepositoryShortcutStore.relocate]. */
    fun relocate(source: String, destination: String, sourceKey: String, sourceRegistration: String, destinationRegistration: String,
        sourceCredential: String?, destinationCredential: String?, destinationAccount: String) = synchronized(lock) {
        val key = Files.readAttributes(File(destination).toPath(), BasicFileAttributes::class.java, NOFOLLOW_LINKS).fileKey()?.toString()
        requireNotNull(key)
        val before = records()
        val next = before.map { approval -> approval.copy(vaults = approval.vaults.map { vault ->
            val plan = vault.plan
            val sameAccount = vault.account == destinationAccount ||
                vault.account == "saved:${sourceCredential.orEmpty()}" && destinationAccount == "saved:${destinationCredential.orEmpty()}"
            if (plan.target.path == source && plan.identity == sourceKey && plan.target.registration == sourceRegistration &&
                plan.credentialRevision == sourceCredential && sameAccount)
                SyncAllVault(plan.copy(target = plan.target.copy(path = destination, registration = destinationRegistration), identity = key,
                    credentialRevision = destinationCredential), destinationAccount)
            else vault
        }) }
        if (next != before) save(next)
    }

    private fun approval(vaults: List<SyncAllVault>, request: RepositoryCallbackRequest, digest: String?): SyncAllApproval {
        require(request.allVaults && request.problem == null && vaults.isNotEmpty())
        return SyncAllApproval(UUID.randomUUID().toString(), System.currentTimeMillis(), request, vaults, digest)
    }
    private fun save(approvals: List<SyncAllApproval>) {
        val edit = prefs.edit().clear()
        approvals.forEach { approval -> edit.putString(approval.id, encode(approval).also { require(decode(it) == approval) }) }
        check(edit.commit())
    }
    private fun encode(approval: SyncAllApproval): String = JSONObject().apply {
        put("schema", 1); put("id", approval.id); put("created", approval.created); put("digest", approval.digest ?: JSONObject.NULL)
        put("request", RepositoryCallbackProtocol.requestUrl(approval.request))
        put("vaults", JSONArray().apply { approval.vaults.forEach { put(codec.encode(record(approval.id, approval.created, approval.request.message, it))) } })
    }.toString()
    private fun decode(raw: String): SyncAllApproval {
        val json = JSONObject(raw)
        require(json.getInt("schema") == 1)
        val request = RepositoryCallbackProtocol.parse(json.getString("request")); require(request.allVaults && request.problem == null)
        val vaults = json.getJSONArray("vaults").let { list -> (0 until list.length()).map { codec.decode(list.getString(it)) } }
        require(vaults.isNotEmpty() && vaults.all { it.action == RepositoryAction.SYNC })
        return SyncAllApproval(json.getString("id"), json.getLong("created"), request, vaults.map { SyncAllVault(it.plan, it.account) },
            if (json.isNull("digest")) null else json.getString("digest"))
    }
    private fun record(id: String, created: Long, message: String, vault: SyncAllVault) =
        RepositoryShortcutRecord(id, created, vault.plan, RepositoryAction.SYNC, message, vault.account, background = true)

    companion object { const val PREFERENCES = "sync_all_approvals"; private val lock = Any() }
}
