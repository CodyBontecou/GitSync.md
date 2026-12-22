package com.bontecou.syncmd.services.git.lfs

import com.google.common.truth.Truth.assertThat
import com.sun.net.httpserver.HttpServer
import org.eclipse.jgit.api.Git
import org.junit.After
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.IOException
import java.net.InetSocketAddress
import java.net.URI
import java.security.MessageDigest

/** Loopback LFS object endpoint that can cut the connection partway through a body. */
class LfsResumableDownloadTest {
    @get:Rule val temporary = TemporaryFolder()
    private val data = ByteArray(300_000) { (it * 31 % 251).toByte() }
    private val expected = LfsPointer(MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }, data.size.toLong())
    private val ranges = mutableListOf<String?>()
    private var cutAfter: Int? = null
    private var ignoreRange = false
    private var body = data
    private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0).apply {
        createContext("/object") { exchange ->
            val range = exchange.requestHeaders.getFirst("Range"); ranges += range
            val start = if (range != null && !ignoreRange) range.removePrefix("bytes=").removeSuffix("-").toInt() else 0
            val slice = body.copyOfRange(start, body.size)
            if (start > 0) exchange.responseHeaders.add("Content-Range", "bytes $start-${body.size - 1}/${body.size}")
            exchange.sendResponseHeaders(if (start > 0) 206 else 200, slice.size.toLong())
            val cut = cutAfter
            if (cut != null) { exchange.responseBody.write(slice, 0, cut); exchange.responseBody.flush(); exchange.close() }
            else { exchange.responseBody.write(slice); exchange.close() }
        }
        start()
    }
    private val url = URI("http://127.0.0.1:${server.address.port}/object")
    @After fun stop() = server.stop(0)

    private fun <T> withStore(block: (LfsObjectStore) -> T): T =
        Git.init().setDirectory(temporary.newFolder()).call().use { block(LfsObjectStore(it.repository)) }

    @Test fun `interrupted download keeps its partial file and the next run resumes with a Range request`() = withStore { store ->
        val http = LfsHttp()
        cutAfter = 120_000
        assertThat(runCatching { http.download(url, emptyMap(), store, expected) }.exceptionOrNull()).isInstanceOf(IOException::class.java)
        val partial = store.incomplete(expected)
        assertThat(partial.length()).isEqualTo(120_000)
        assertThat(store.contains(expected)).isFalse()
        cutAfter = null
        var first = -1L; var reported = 0L
        http.download(url, emptyMap(), store, expected) { if (first < 0) first = it; else reported += it }
        assertThat(ranges).containsExactly(null, "bytes=120000-").inOrder()
        assertThat(first).isEqualTo(120_000)
        assertThat(first + reported).isEqualTo(data.size.toLong())
        assertThat(store.verified(expected)!!.readBytes()).isEqualTo(data)
        assertThat(partial.exists()).isFalse()
    }
    @Test fun `a server that ignores Range restarts the file from zero`() = withStore { store ->
        val http = LfsHttp()
        cutAfter = 50_000
        runCatching { http.download(url, emptyMap(), store, expected) }
        cutAfter = null; ignoreRange = true
        http.download(url, emptyMap(), store, expected)
        assertThat(store.verified(expected)!!.readBytes()).isEqualTo(data)
    }
    @Test fun `an oversized partial is discarded and corrupt content is deleted`() = withStore { store ->
        val http = LfsHttp()
        store.incomplete(expected).writeBytes(ByteArray(data.size + 5))
        http.download(url, emptyMap(), store, expected)
        assertThat(ranges.single()).isNull()
        assertThat(store.contains(expected)).isTrue()
        val other = withStoreCorrupt()
        assertThat(other).isTrue()
    }
    private fun withStoreCorrupt(): Boolean = withStore { store ->
        body = ByteArray(data.size) { 7 }
        val failure = runCatching { LfsHttp().download(url, emptyMap(), store, expected) }.exceptionOrNull()
        failure != null && !store.incomplete(expected).exists() && !store.contains(expected)
    }
    @Test fun `a body longer than advertised is refused and its partial removed`() = withStore { store ->
        body = data + ByteArray(10)
        val failure = runCatching { LfsHttp().download(url, emptyMap(), store, expected) }.exceptionOrNull()
        assertThat(failure).isNotNull()
        assertThat(store.incomplete(expected).exists()).isFalse()
    }
    @Test fun `downloads are ordered by size then oid`() {
        fun id(c: Char) = c.toString().repeat(64)
        val items = listOf(LfsPointer(id('b'), 5), LfsPointer(id('f'), 1), LfsPointer(id('a'), 5), LfsPointer(id('c'), 2))
        assertThat(items.sortedWith(LfsTransfers.DOWNLOAD_ORDER).map { it.oid }).containsExactly(id('f'), id('c'), id('a'), id('b')).inOrder()
    }
    @Test fun `a 416 for a stale partial deletes it so the next run starts over`() = withStore { store ->
        server.removeContext("/object")
        server.createContext("/object") { it.sendResponseHeaders(416, -1); it.close() }
        store.incomplete(expected).writeBytes(ByteArray(10))
        val failure = runCatching { LfsHttp().download(url, emptyMap(), store, expected) }.exceptionOrNull()
        assertThat(failure).isInstanceOf(LfsHttpStatusException::class.java)
        assertThat(store.incomplete(expected).exists()).isFalse()
    }
}
