package com.bontecou.syncmd.milestones

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.net.HttpURLConnection
import java.net.URL
import javax.net.ssl.HttpsURLConnection

/** Delivers one batch body. Returns the HTTP status, or [NETWORK_FAILURE] when there was no response. */
fun interface MilestoneSender {
    suspend fun post(body: String): Int

    companion object {
        const val NETWORK_FAILURE = -1
    }
}

/** Asks the website's consent rule for this region. Null when there is no answer. */
fun interface RegionSource {
    suspend fun fetch(): RegionRule?
}

object MilestoneEndpoints {
    const val APP_EVENTS = "https://gitsync.md/_i/v1/app-events"
    const val REGION = "https://gitsync.md/_i/region"
}

private fun open(url: String): HttpsURLConnection = (URL(url).openConnection() as HttpsURLConnection).apply {
    instanceFollowRedirects = false
    useCaches = false
    connectTimeout = 15_000
    readTimeout = 15_000
}

/** Release builds: a plain HTTPS POST. No cookies, identifiers or extra headers. */
class HttpsMilestoneSender(private val url: String = MilestoneEndpoints.APP_EVENTS) : MilestoneSender {
    override suspend fun post(body: String): Int = withContext(Dispatchers.IO) {
        runCatching {
            val connection = open(url)
            try {
                connection.requestMethod = "POST"
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", "application/json")
                connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                connection.responseCode
            } finally { connection.disconnect() }
        }.getOrDefault(MilestoneSender.NETWORK_FAILURE)
    }
}

class HttpsRegionSource(private val url: String = MilestoneEndpoints.REGION) : RegionSource {
    override suspend fun fetch(): RegionRule? = withContext(Dispatchers.IO) {
        runCatching {
            val connection = open(url)
            try {
                if (connection.responseCode != HttpURLConnection.HTTP_OK) return@runCatching null
                val text = connection.inputStream.use { stream -> String(stream.readNBytesCompat(4096), Charsets.UTF_8) }
                RegionRule.parseResponse(text)
            } finally { connection.disconnect() }
        }.getOrNull()
    }
}

/** Reads at most [limit] bytes (InputStream.readNBytes needs API 33). */
private fun java.io.InputStream.readNBytesCompat(limit: Int): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    val buffer = ByteArray(1024)
    while (out.size() < limit) {
        val count = read(buffer, 0, minOf(buffer.size, limit - out.size()))
        if (count < 0) break
        out.write(buffer, 0, count)
    }
    return out.toByteArray()
}
