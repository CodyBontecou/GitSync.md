package com.bontecou.syncmd.debug

import android.content.Intent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.bontecou.syncmd.BuildConfig
import com.bontecou.syncmd.obsidian.ObsidianConnections
import com.bontecou.syncmd.security.RepositoryCredentialStore
import com.bontecou.syncmd.services.github.GitHubAuthManager
import com.bontecou.syncmd.services.github.GitHubUser
import com.bontecou.syncmd.services.obsidian.ObsidianHandoff
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.flow.MutableStateFlow
import org.json.JSONObject
import java.io.File
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.Base64

/**
 * DEBUG-only fixtures for the Obsidian connection confirmation e2e tests
 * (`.argent/e2e/android-obsidian-connect-*.yaml`). Handled before [QaFixtures]:
 *
 * - `syncmd://qa-fixture/obsidian-seed`: marks onboarding finished, signs a synthetic account in,
 *   creates an app-owned vault (`files/qa-obsidian/Notes`, origin on github.com, no network),
 *   prepares its Obsidian connection and writes a recipient.json for the request. Never touches a
 *   real repository or token.
 * - `syncmd://qa-fixture/obsidian-link?kind=connect|prepare`: delivers the matching
 *   `syncmd://obsidian/...` VIEW link through the same path an external link takes.
 *
 * While a seeded vault exists, [Status] shows whether its response.json exists, because the e2e
 * runner cannot read files.
 */
object ObsidianQaFixture {
    val vault = MutableStateFlow<File?>(null)

    fun handle(activity: android.app.Activity, intent: Intent?, connections: ObsidianConnections, auth: GitHubAuthManager,
               credentials: RepositoryCredentialStore, deliver: (Intent) -> Unit): Boolean {
        if (!BuildConfig.DEBUG || intent == null) return false
        val data = intent.data?.takeIf { it.scheme == "syncmd" && it.host == "qa-fixture" } ?: return false
        val scenario = data.lastPathSegment ?: return false
        if (!scenario.startsWith("obsidian-")) return false
        intent.data = null
        val context = activity.applicationContext
        when (scenario) {
            "obsidian-seed" -> {
                val root = File(context.filesDir, "qa-obsidian/Notes").apply { deleteRecursively(); mkdirs() }.canonicalFile
                val remote = "https://github.com/fixture/notes.git"
                com.bontecou.syncmd.services.git.SampleQaFixtures.createObsidianVault(root, remote)
                check(context.getSharedPreferences("app_guide", android.content.Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                QaFixtures.guideChanged.value += 1
                check(context.getSharedPreferences("sync_md_prefs", android.content.Context.MODE_PRIVATE).edit().putInt("repository_count", 1)
                    .putString("repo_0_name", "Notes").putString("repo_0_path", root.path).putString("repo_0_alias", "")
                    .putLong("repo_0_date", System.currentTimeMillis()).commit())
                auth.saveValidatedToken("synthetic-obsidian-qa-token", GitHubUser("fixture-owner", "Fixture Author", "fixture@example.invalid", null, 917))
                credentials.updateConnection(root.path, remote, RepositoryCredentialStore.Choice.GITHUB, null, credentials.recordVersion(root.path), "github:917") {}
                runBlocking { connections.forget(root.path) }
                val request = runBlocking { connections.prepare(root.path) }
                val pair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
                val key = pair.public as ECPublicKey
                fun coordinate(value: BigInteger) = value.toByteArray().takeLast(32).toByteArray().let { ByteArray(32 - it.size) + it }
                File(root, "${ObsidianHandoff.DIRECTORY}/recipient.json").writeText(JSONObject().put("version", 1).put("requestID", request.requestID)
                    .put("publicKey", Base64.getEncoder().encodeToString(byteArrayOf(4) + coordinate(key.w.affineX) + coordinate(key.w.affineY))).toString())
                vault.value = root
                QaFixtures.openSample.value = true
            }
            "obsidian-link" -> {
                val root = vault.value ?: File(context.filesDir, "qa-obsidian/Notes")
                val request = ObsidianHandoff.parseRequest(File(root, "${ObsidianHandoff.DIRECTORY}/request.json").readText())
                val prepare = data.getQueryParameter("kind") == "prepare"
                val link = "syncmd://obsidian/${if (prepare) "prepare" else "connect"}?repoID=${request.repoID}&vault=Notes" +
                    if (prepare) "" else "&requestID=${request.requestID}"
                deliver(Intent(Intent.ACTION_VIEW, android.net.Uri.parse(link)))
            }
        }
        return true
    }

    /** Whether the seeded vault's response.json exists, in a tiny corner label the e2e runner can read. */
    @Composable fun Status(state: Any?) {
        val root by vault.collectAsState()
        val dir = root ?: return
        // [state] changes whenever the Obsidian view model moves, which re-reads the file.
        @Suppress("UNUSED_EXPRESSION") state
        val written = File(dir, "${ObsidianHandoff.DIRECTORY}/response.json").exists()
        Box(Modifier.statusBarsPadding().testTag("qa-obsidian-response").padding(2.dp), contentAlignment = Alignment.TopStart) {
            Text(if (written) "qa-response:present" else "qa-response:absent", fontSize = 9.sp)
        }
    }
}
