package io.github.daemonx666.omnimusic

import android.content.Context
import android.net.Uri
import android.os.Environment
import android.os.StatFs
import android.provider.DocumentsContract
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID

// Persisted SAF trees may represent cloud documents without filesystem paths.
// Successful private copies are versioned and never overwrite an existing file.
internal object MusicTree {
    private val extensions = setOf("mp3", "m4a", "aac", "flac", "ogg", "opus", "wav", "alac")
    // Members-only downloads other players encrypt. Counted by name, never opened.
    private val encryptedExtensions = setOf("ncm", "qmc0", "qmc2", "qmc3", "qmc4", "qmc6", "qmc8",
        "qmcflac", "qmcogg", "tkm", "mflac", "mflac0", "mgg", "mgg0", "mgg1", "mmp4", "bkcmp3",
        "bkcflac", "kgm", "kgma", "vpr", "kwm", "uc!")
    private const val reserve = 16L * 1024 * 1024
    private const val maxEntries = 100000
    private const val maxDepth = 64
    private const val maxLrc = 2L * 1024 * 1024
    private data class Entry(val id: String, val parent: String, val name: String,
        val ext: String, val size: Long, val modified: Long, val uri: Uri)

    private fun hash(input: String): String = MessageDigest.getInstance("SHA-256")
        .digest(input.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it.toInt() and 255) }

    @Synchronized
    fun scan(context: Context, treeText: String): Map<String, Any> {
        val tree = Uri.parse(treeText)
        require(tree.scheme == "content" && DocumentsContract.isTreeUri(tree)) { "Invalid music directory" }
        if (context.contentResolver.persistedUriPermissions.none { it.uri == tree && it.isReadPermission }) {
            throw SecurityException("Music directory access expired; select it again")
        }
        val resolver = context.contentResolver
        val rootId = DocumentsContract.getTreeDocumentId(tree)
        val rootUri = DocumentsContract.buildDocumentUriUsingTree(tree, rootId)
        val treeHash = hash(tree.toString())
        val targetDir = File(context.noBackupFilesDir, "music_tree/$treeHash")
        val prefs = context.getSharedPreferences("omni_music_tree", Context.MODE_PRIVATE)
        val edits = prefs.edit()
        val entries = mutableListOf<Entry>()
        val pending = ArrayDeque<Pair<String, Int>>()
        val visited = mutableSetOf<String>()
        val documentIds = mutableSetOf<String>()
        var failed = 0
        var encrypted = 0
        var seen = 0
        var requiresManualRefresh = false
        pending.add(rootId to 0)
        val projection = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME, DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE, DocumentsContract.Document.COLUMN_LAST_MODIFIED)
        while (pending.isNotEmpty()) {
            val (parent, depth) = pending.removeFirst()
            if (!visited.add(parent)) { failed++; continue }
            if (depth > maxDepth) { failed++; continue }
            try {
                val childUri = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent)
                val cursor = resolver.query(childUri, projection, null, null, null)
                    ?: throw IllegalStateException("Directory is unavailable")
                cursor.use { c ->
                    while (c.moveToNext()) {
                        if (++seen > maxEntries) { failed++; pending.clear(); break }
                        try {
                            val id = c.getString(0) ?: throw IllegalArgumentException("Missing document ID")
                            val name = c.getString(1) ?: throw IllegalArgumentException("Missing name")
                            val mime = c.getString(2) ?: ""
                            if (id.length > 4096 || name.isBlank() || name.length > 255 || name == "." || name == ".." ||
                                name.any { it == '/' || it == '\\' || it.code < 32 }) {
                                throw IllegalArgumentException("Invalid document")
                            }
                            if (!documentIds.add(id)) throw IllegalArgumentException("Duplicate document")
                            val uri = DocumentsContract.buildDocumentUriUsingTree(tree, id)
                            if (!DocumentsContract.isChildDocument(resolver, rootUri, uri)) {
                                throw SecurityException("Document is outside the music directory")
                            }
                            if (mime == DocumentsContract.Document.MIME_TYPE_DIR) {
                                pending.add(id to depth + 1)
                            } else {
                                val ext = name.substringAfterLast('.', "").lowercase(Locale.ROOT)
                                if (ext in encryptedExtensions) encrypted++
                                if (ext in extensions || ext == "lrc" || ext == "cue") {
                                    val size = if (c.isNull(3)) -1L else c.getLong(3)
                                    val modified = if (c.isNull(4)) 0L else c.getLong(4)
                                    entries.add(Entry(id, parent, name, ext, size, modified, uri))
                                }
                            }
                        } catch (_: Exception) { failed++ }
                    }
                }
            } catch (_: Exception) { failed++ }
        }

        fun directPath(entry: Entry): String? {
            if (tree.authority != "com.android.externalstorage.documents") return null
            val rootParts = rootId.split(':', limit = 2)
            val childParts = entry.id.split(':', limit = 2)
            if (rootParts.size != 2 || childParts.size != 2 ||
                !rootParts[0].equals("primary", true) || !childParts[0].equals("primary", true)) return null
            val relRoot = rootParts[1].trimEnd('/')
            val rel = childParts[1]
            if (relRoot.isNotEmpty() && rel != relRoot && !rel.startsWith("$relRoot/")) return null
            val base = Environment.getExternalStorageDirectory().canonicalFile
            val selectedRoot = File(base, relRoot).canonicalFile
            val candidate = File(base, rel).canonicalFile
            if ((selectedRoot != base && !selectedRoot.path.startsWith(base.path + File.separator)) ||
                !candidate.path.startsWith(selectedRoot.path + File.separator) || !candidate.isFile || !candidate.canRead()) return null
            return candidate.path
        }
        fun materialize(entry: Entry): String {
            directPath(entry)?.let { return it }
            if (entry.size < 0 || entry.modified <= 0) requiresManualRefresh = true
            if ((entry.ext == "lrc" || entry.ext == "cue") && entry.size > maxLrc) throw IllegalArgumentException("Lyrics file too large")
            val key = treeHash + ":" + hash(entry.id)
            val old = prefs.getString(key, null)?.let { runCatching { JSONObject(it) }.getOrNull() }
            fun cachedFile(): File? {
                if (old == null) return null
                val file = File(old.optString("path")).canonicalFile
                return if (file.parentFile == targetDir.canonicalFile && file.isFile &&
                    file.length() == old.optLong("size", -1)) file else null
            }
            val cached = cachedFile()
            var expectedHash: String? = null
            if (entry.size >= 0 && entry.modified > 0 && cached != null &&
                old?.optLong("size", -2) == entry.size && old?.optLong("modified", -1) == entry.modified) {
                return cached.path
            }
            // Some providers omit timestamps. Hash first, so periodic scans do
            // not keep a new copy of unchanged data. A changed document is read
            // again into a fresh file and checked against this digest.
            if ((entry.size < 0 || entry.modified <= 0) && cached != null) {
                val digest = MessageDigest.getInstance("SHA-256")
                var read = 0L
                resolver.openInputStream(entry.uri)?.use { input ->
                    val buffer = ByteArray(128 * 1024)
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        if (count == 0) continue
                        read += count
                        if ((entry.ext == "lrc" || entry.ext == "cue") && read > maxLrc) throw IllegalArgumentException("Lyrics file too large")
                        digest.update(buffer, 0, count)
                    }
                } ?: throw IllegalStateException("Document cannot be read")
                expectedHash = digest.digest().joinToString("") { "%02x".format(it.toInt() and 255) }
                if (read == cached.length() && old?.optString("hash") == expectedHash) return cached.path
            }
            if (!targetDir.exists() && !targetDir.mkdirs() && !targetDir.isDirectory) throw IllegalStateException("Storage unavailable")
            val available = StatFs(targetDir.path).availableBytes
            if (entry.size >= 0 && entry.size > available - reserve) throw IllegalStateException("Insufficient storage")
            val temp = File(targetDir, ".${UUID.randomUUID()}.partial")
            if (!temp.createNewFile()) throw IllegalStateException("Unable to create private copy")
            var copied = 0L
            val digest = MessageDigest.getInstance("SHA-256")
            resolver.openInputStream(entry.uri)?.use { input ->
                FileOutputStream(temp).use { output ->
                    val buffer = ByteArray(128 * 1024)
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        if (count == 0) continue
                        copied += count
                        if ((entry.ext == "lrc" || entry.ext == "cue") && copied > maxLrc) throw IllegalArgumentException("Lyrics file too large")
                        if (StatFs(targetDir.path).availableBytes < reserve + count) throw IllegalStateException("Insufficient storage")
                        digest.update(buffer, 0, count)
                        output.write(buffer, 0, count)
                    }
                    output.fd.sync()
                }
            } ?: throw IllegalStateException("Document cannot be read")
            if (entry.size >= 0 && copied != entry.size) throw IllegalStateException("Incomplete document")
            if (entry.modified > 0) {
                val check = resolver.query(entry.uri, arrayOf(DocumentsContract.Document.COLUMN_SIZE,
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED), null, null, null)
                    ?: throw IllegalStateException("Document cannot be verified")
                check.use { c ->
                    if (!c.moveToFirst() || c.isNull(1) || c.getLong(1) != entry.modified ||
                        (entry.size >= 0 && (c.isNull(0) || c.getLong(0) != entry.size))) {
                        throw IllegalStateException("Document changed during copy")
                    }
                }
            }
            val actualHash = digest.digest().joinToString("") { "%02x".format(it.toInt() and 255) }
            if (expectedHash != null && expectedHash != actualHash) throw IllegalStateException("Document changed during copy")
            val saved = File(targetDir, "${UUID.randomUUID()}.${entry.ext}")
            if (saved.exists() || !temp.renameTo(saved)) throw IllegalStateException("Unable to finish private copy")
            edits.putString(key, JSONObject().put("path", saved.path).put("size", copied).put("modified", entry.modified).put("hash", actualHash).toString())
            return saved.path
        }

        val files = mutableListOf<String>()
        val sidecars = mutableMapOf<String, String>()
        val documents = mutableMapOf<String, String>()
        val names = mutableMapOf<String, String>()
        fun matchKey(e: Entry) = e.parent + "\u0000" + e.name.substringBeforeLast('.').lowercase(Locale.ROOT)
        val lyrics = entries.filter { it.ext == "lrc" }.groupBy { matchKey(it) }
        // Cue sheets split whole-album files. Every sheet in the folder is a
        // candidate; the app keeps the one that names the audio file.
        val sheets = entries.filter { it.ext == "cue" }.groupBy { it.parent }
        val cues = mutableMapOf<String, List<String>>()
        for (entry in entries.filter { it.ext in extensions }) {
            try {
                val audio = materialize(entry)
                files.add(audio)
                documents[audio] = treeHash + ":" + hash(entry.id)
                names[audio] = entry.name
                sheets[entry.parent]?.let { list ->
                    val ready = list.take(8).mapNotNull { sheet ->
                        try { materialize(sheet) } catch (_: Exception) { failed++; null }
                    }
                    if (ready.isNotEmpty()) cues[audio] = ready
                }
                val candidates = lyrics[matchKey(entry)] ?: emptyList()
                if (candidates.size == 1) {
                    try { sidecars[audio] = materialize(candidates.single()) }
                    catch (_: Exception) { failed++ }
                } else if (candidates.size > 1) failed++
            } catch (_: Exception) { failed++ }
        }
        if (!edits.commit()) failed++
        return mapOf("files" to files, "sidecars" to sidecars, "documents" to documents,
            "names" to names, "cues" to cues, "requiresManualRefresh" to requiresManualRefresh,
            "complete" to (failed == 0), "failed" to failed, "encrypted" to encrypted)
    }
}
