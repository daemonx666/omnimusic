package io.github.daemonx666.omnimusic

import android.app.*
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.MediaStore
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

// The Flutter engine can outlive an Activity, including across rotation.
private object PlatformState {
    var multicast: WifiManager.MulticastLock? = null
    var treeResult: MethodChannel.Result? = null
    var treeReadOnly = false
    var writeResult: MethodChannel.Result? = null
    val exportLock = Any()
    // One clip at a time, encoded away from the main thread.
    val clipWorker = Executors.newSingleThreadExecutor()
    var clip: ClipEncoder? = null
    var routes: AudioDeviceCallback? = null
}

/// The output that plays the music: the newest headset over the speaker.
private fun outputRoute(audio: AudioManager): Map<String, String> {
    val outputs = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
    fun kind(d: AudioDeviceInfo): Pair<Int, String>? = when (d.type) {
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> 4 to "bluetooth"
        AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_USB_DEVICE -> 3 to "usb"
        AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> 2 to "wired"
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> 1 to "speaker"
        else -> if (Build.VERSION.SDK_INT >= 31 && d.type == AudioDeviceInfo.TYPE_BLE_HEADSET) 4 to "bluetooth" else null
    }
    val best = outputs.mapNotNull { d -> kind(d)?.let { d to it } }.maxByOrNull { it.second.first }
        ?: return mapOf("kind" to "speaker", "name" to "")
    val name = if (best.second.second == "bluetooth" || best.second.second == "usb") best.first.productName?.toString() ?: "" else ""
    return mapOf("kind" to best.second.second, "name" to name)
}

class MainActivity : AudioServiceActivity() {
    companion object {
        private const val PICK_DOWNLOAD_TREE = 27186
        private const val WRITE_MEDIA = 27187
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "omni/platform")
        val audio = applicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        PlatformState.routes?.let { audio.unregisterAudioDeviceCallback(it) }
        PlatformState.routes = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>?) = report()
            override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>?) = report()
            fun report() {
                channel.invokeMethod("outputRoute", outputRoute(audio))
            }
        }.also { audio.registerAudioDeviceCallback(it, android.os.Handler(mainLooper)) }
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "sdk" -> result.success(Build.VERSION.SDK_INT)
                    "outputRoute" -> result.success(outputRoute(audio))
                    "space" -> result.success(StatFs(call.arguments as String).availableBytes)
                    "multicast" -> {
                        synchronized(PlatformState) {
                            if (call.arguments == true) {
                                if (PlatformState.multicast?.isHeld != true) {
                                    val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                                    PlatformState.multicast = wifi.createMulticastLock("omnimusic").apply {
                                        setReferenceCounted(false)
                                        acquire()
                                    }
                                }
                            } else {
                                if (PlatformState.multicast?.isHeld == true) PlatformState.multicast?.release()
                                PlatformState.multicast = null
                            }
                        }
                        result.success(null)
                    }
                    "pickMusicTree", "pickDownloadTree" -> {
                        if (PlatformState.treeResult != null) {
                            result.error("busy", "Directory selection already in progress", null)
                        } else {
                            val readOnly = call.method == "pickMusicTree"
                            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                    (if (readOnly) 0 else Intent.FLAG_GRANT_WRITE_URI_PERMISSION) or
                                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                            )
                            PlatformState.treeReadOnly = readOnly
                            PlatformState.treeResult = result
                            try { startActivityForResult(intent, PICK_DOWNLOAD_TREE) }
                            catch (e: Exception) { PlatformState.treeResult = null; throw e }
                        }
                    }
                    "forgetMusicTree" -> {
                        val tree = Uri.parse(call.arguments as? String ?: throw IllegalArgumentException("Missing music directory"))
                        if (!DocumentsContract.isTreeUri(tree)) throw IllegalArgumentException("Invalid music directory")
                        val hasRead = contentResolver.persistedUriPermissions.any { it.uri == tree && it.isReadPermission }
                        if (hasRead) contentResolver.releasePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        result.success(null)
                    }
                    "scanMusicTree" -> {
                        val tree = call.arguments as? String ?: throw IllegalArgumentException("Missing music directory")
                        val app = applicationContext
                        Thread {
                            try {
                                val scan = MusicTree.scan(app, tree)
                                runOnUiThread { result.success(scan) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("music_tree", e.message ?: "Unable to scan music directory", null) }
                            }
                        }.start()
                    }
                    "exportDownload" -> {
                        val args = call.arguments as? Map<*, *> ?: throw IllegalArgumentException("Invalid export arguments")
                        val tree = args["tree"] as? String ?: throw IllegalArgumentException("Missing destination")
                        val path = args["path"] as? String ?: throw IllegalArgumentException("Missing source")
                        val name = args["name"] as? String ?: throw IllegalArgumentException("Missing name")
                        val mime = args["mime"] as? String ?: throw IllegalArgumentException("Missing MIME type")
                        val app = applicationContext
                        Thread {
                            try {
                                val saved = synchronized(PlatformState.exportLock) { exportFile(app, tree, path, name, mime) }
                                runOnUiThread { result.success(saved.toString()) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("export", e.message ?: "Export failed", null) }
                            }
                        }.start()
                    }
                    "background" -> {
                        val intent = Intent(this, TransferService::class.java)
                        if (call.arguments == false) stopService(intent)
                        else if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent)
                        else startService(intent)
                        result.success(null)
                    }
                    "mediaRevision" -> {
                        val app = applicationContext
                        Thread {
                            val revision = if (Build.VERSION.SDK_INT >= 30) runCatching {
                                MediaStore.getExternalVolumeNames(app).sorted().joinToString("|") { volume ->
                                    "$volume:${MediaStore.getVersion(app, volume)}:${MediaStore.getGeneration(app, volume)}"
                                }.takeIf { it.isNotBlank() }
                            }.getOrNull() else null
                            runOnUiThread { result.success(revision) }
                        }.start()
                    }
                    "requestMediaWrite" -> {
                        val paths = (call.arguments as? List<*>)?.filterIsInstance<String>() ?: emptyList()
                        when {
                            Build.VERSION.SDK_INT < 30 -> result.success(false)
                            PlatformState.writeResult != null -> result.error("busy", "Permission request already in progress", null)
                            else -> {
                                val uris = mediaUris(paths)
                                if (uris.size != paths.toSet().size) result.success(false)
                                else {
                                    PlatformState.writeResult = result
                                    try {
                                        val request = MediaStore.createWriteRequest(contentResolver, uris)
                                        startIntentSenderForResult(request.intentSender, WRITE_MEDIA, null, 0, 0, 0)
                                    } catch (e: Exception) { PlatformState.writeResult = null; throw e }
                                }
                            }
                        }
                    }
                    "clipStart", "clipFrame", "clipFinish", "clipCancel" -> {
                        val method = call.method
                        val args = call.arguments
                        PlatformState.clipWorker.execute {
                            try {
                                val value: Any? = when (method) {
                                    "clipStart" -> {
                                        val a = args as Map<*, *>
                                        PlatformState.clip?.close()
                                        PlatformState.clip = null
                                        val encoder = ClipEncoder(a["out"] as String, a["width"] as Int,
                                            a["height"] as Int, a["fps"] as Int)
                                        try {
                                            encoder.audio(a["path"] as String, (a["start"] as Number).toLong() * 1000,
                                                (a["end"] as Number).toLong() * 1000)
                                        } catch (e: Exception) {
                                            encoder.close()
                                            throw e
                                        }
                                        PlatformState.clip = encoder
                                        null
                                    }
                                    "clipFrame" -> {
                                        (PlatformState.clip ?: error("No clip")).frame(args as ByteArray)
                                        null
                                    }
                                    "clipFinish" -> {
                                        val encoder = PlatformState.clip ?: error("No clip")
                                        PlatformState.clip = null
                                        try { encoder.finish() } catch (e: Exception) { encoder.close(); throw e }
                                    }
                                    else -> {
                                        PlatformState.clip?.close()
                                        PlatformState.clip = null
                                        null
                                    }
                                }
                                runOnUiThread { result.success(value) }
                            } catch (e: Exception) {
                                if (method != "clipCancel") {
                                    PlatformState.clip?.close()
                                    PlatformState.clip = null
                                }
                                runOnUiThread { result.error("clip", e.message ?: e.javaClass.simpleName, null) }
                            }
                        }
                    }
                    "media" -> Thread {
                        try {
                            val paths = mutableListOf<String>()
                            val audio = MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
                            val cursor = contentResolver.query(audio, arrayOf(MediaStore.Audio.Media.DATA),
                                MediaStore.Audio.Media.IS_MUSIC + " != 0", null, null)
                                ?: error("MediaStore unavailable")
                            cursor.use { while (it.moveToNext()) it.getString(0)?.let(paths::add) }
                            runOnUiThread { result.success(paths) }
                        } catch (e: Exception) { runOnUiThread { result.error("media", e.message, null) } }
                    }.start()
                    else -> result.notImplemented()
                }
            } catch (e: Exception) { result.error("platform", e.message, null) }
        }
    }

    private fun mediaUris(paths: List<String>): List<Uri> {
        val audio = MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        val found = mutableListOf<Uri>()
        for (part in paths.distinct().chunked(400)) {
            val marks = part.joinToString(",") { "?" }
            contentResolver.query(audio, arrayOf(MediaStore.Audio.Media._ID),
                "${MediaStore.Audio.Media.DATA} IN ($marks)", part.toTypedArray(), null)?.use {
                while (it.moveToNext()) found.add(ContentUris.withAppendedId(audio, it.getLong(0)))
            }
        }
        return found
    }

    @Deprecated("Activity result is delivered by the Flutter activity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == WRITE_MEDIA) {
            PlatformState.writeResult?.success(resultCode == RESULT_OK)
            PlatformState.writeResult = null
            return
        }
        if (requestCode != PICK_DOWNLOAD_TREE) return
        val callback = PlatformState.treeResult ?: return
        val readOnly = PlatformState.treeReadOnly
        PlatformState.treeResult = null
        if (resultCode != RESULT_OK) { callback.success(null); return }
        try {
            val uri = data?.data ?: throw IllegalArgumentException("Missing directory")
            val flags = data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            val required = Intent.FLAG_GRANT_READ_URI_PERMISSION or (if (readOnly) 0 else Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            if (!DocumentsContract.isTreeUri(uri) || (flags and required) != required) {
                throw SecurityException(if (readOnly) "Directory requires read access" else "Directory requires read and write access")
            }
            contentResolver.takePersistableUriPermission(uri, required)
            callback.success(uri.toString())
        } catch (e: Exception) { callback.error("directory", e.message ?: "Unable to save directory access", null) }
    }

    override fun onStop() {
        // AudioService retains the engine after the UI disappears. Let the
        // rasterizer release cached render targets while it still has a
        // surface. FlutterActivity.onStop hides the FlutterView.
        val engine = flutterEngine
        if (!isChangingConfigurations && engine?.renderer?.isDisplayingFlutterUi == true) {
            engine.dartExecutor.notifyLowMemoryWarning()
        }
        super.onStop()
    }

    override fun onDestroy() {
        if (isFinishing && !isChangingConfigurations) {
            PlatformState.treeResult?.error("cancelled", "Directory selection cancelled", null)
            PlatformState.treeResult = null
            PlatformState.writeResult?.success(false)
            PlatformState.writeResult = null
        }
        super.onDestroy()
    }
}

private fun exportFile(context: Context, treeValue: String, sourcePath: String, requestedName: String, mime: String): Uri {
    val tree = Uri.parse(treeValue)
    require(tree.scheme == "content" && DocumentsContract.isTreeUri(tree)) { "Invalid directory" }
    require(context.contentResolver.persistedUriPermissions.any { it.uri == tree && it.isReadPermission && it.isWritePermission }) {
        "Directory access expired; select it again"
    }
    require(requestedName.isNotBlank() && requestedName != "." && requestedName != ".." &&
        requestedName.length <= 255 && requestedName.none { it == '/' || it == '\\' || it.code < 32 }) { "Invalid name" }
    require(mime.matches(Regex("^[A-Za-z0-9!#$&^_.+*-]+/[A-Za-z0-9!#$&^_.+*-]+$"))) { "Invalid MIME type" }
    val source = File(sourcePath).canonicalFile
    val roots = mutableListOf(File(context.applicationInfo.dataDir).canonicalFile)
    context.getExternalFilesDirs(null).filterNotNull().forEach { roots.add(it.canonicalFile) }
    context.externalCacheDirs.filterNotNull().forEach { roots.add(it.canonicalFile) }
    require(source.isFile && roots.any { source.path.startsWith(it.path + File.separator) }) { "Source must be an app-private file" }

    val resolver = context.contentResolver
    val rootId = DocumentsContract.getTreeDocumentId(tree)
    val parent = DocumentsContract.buildDocumentUriUsingTree(tree, rootId)
    val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, rootId)
    val ids = mutableSetOf<String>()
    val names = mutableSetOf<String>()
    val projection = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME)
    val cursor = resolver.query(children, projection, null, null, null) ?: error("Unable to list destination")
    cursor.use {
        while (it.moveToNext()) {
            it.getString(0)?.let(ids::add)
            it.getString(1)?.lowercase(java.util.Locale.ROOT)?.let(names::add)
        }
    }
    val dot = requestedName.lastIndexOf('.')
    val stem = if (dot > 0) requestedName.substring(0, dot) else requestedName
    val extension = if (dot > 0) requestedName.substring(dot) else ""
    var chosen: String? = null
    for (n in 0 until 10000) {
        val candidate = if (n == 0) requestedName else "$stem ($n)$extension"
        if (candidate.lowercase(java.util.Locale.ROOT) !in names) { chosen = candidate; break }
    }
    val name = chosen ?: error("Too many files with this name")
    val document = DocumentsContract.createDocument(resolver, parent, mime, name) ?: error("Unable to create destination")
    if (DocumentsContract.getDocumentId(document) in ids) throw SecurityException("Provider returned an existing file")
    // A failed copy leaves this newly created document in place; existing files are never removed.
    resolver.openOutputStream(document, "w")?.use { out -> source.inputStream().use { it.copyTo(out) }; out.flush() }
        ?: error("Unable to write destination")
    return document
}

class TransferService : Service() {
    override fun onBind(intent: Intent?) = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val id = "omni.transfers"
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(id, "Downloads", NotificationManager.IMPORTANCE_LOW))
            Notification.Builder(this, id)
        } else Notification.Builder(this)
        startForeground(42, builder.setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("OmniMusic").setOngoing(true).setProgress(0,0,true).build())
        return START_NOT_STICKY
    }
    override fun onTimeout(startId: Int, fgsType: Int) { stopSelf() }
}
