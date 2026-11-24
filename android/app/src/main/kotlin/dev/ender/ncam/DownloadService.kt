package dev.ender.ncam

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Environment
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.provider.MediaStore
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL

/**
 * Downloads queued files over the camera link, one at a time, and keeps going with the
 * screen off or the app in the background.
 *
 * Each file is first written to a private ".part" file so an interrupted download resumes
 * with an HTTP Range request, then moved into the phone's gallery: clips to Movies/nCAM,
 * pictures to Pictures/nCAM.
 */
class DownloadService : Service() {
    private var worker: Thread? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    @Volatile private var currentConn: HttpURLConnection? = null
    @Volatile private var currentJob: Downloads.Job? = null
    private var lastNotify = 0L

    /** Not worth retrying: the camera answered, and the answer was "no". */
    private class FatalException(message: String) : IOException(message)

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        DiagLog.init(this)
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(
            NotificationChannel(
                CHANNEL,
                getString(R.string.notification_channel_downloads),
                NotificationManager.IMPORTANCE_LOW,
            )
        )
        Downloads.onCancel = { job ->
            if (job === currentJob) {
                worker?.interrupt()
                // Closing the connection unblocks a read that is waiting on the camera.
                Thread { try { currentConn?.disconnect() } catch (_: Exception) {} }.start()
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(
            NOTIFICATION_ID, buildNotification(null),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
        )
        synchronized(this) {
            if (worker == null) {
                acquireLocks()
                worker = Thread({ runQueue() }, "ncam-download").also { it.start() }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        Downloads.onCancel = null
        releaseLocks()
        super.onDestroy()
    }

    private fun acquireLocks() {
        if (wakeLock != null) return
        val pm = getSystemService(PowerManager::class.java)
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ncam:download").apply {
            setReferenceCounted(false)
            acquire(6 * 60 * 60 * 1000L)
        }
        val wm = applicationContext.getSystemService(WifiManager::class.java)
        @Suppress("DEPRECATION")
        wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "ncam:download").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    private fun releaseLocks() {
        try { wakeLock?.release() } catch (_: Exception) {}
        try { wifiLock?.release() } catch (_: Exception) {}
        wakeLock = null
        wifiLock = null
    }

    private fun runQueue() {
        try {
            var resumeTried = false
            while (true) {
                var job = Downloads.nextQueued()
                if (job == null) {
                    if (!resumeTried && FastMode.pausedByApp(this)) {
                        // Queue finished (or cancelled): recording goes back on before the
                        // service is allowed to stop.
                        resumeTried = true
                        showText("Restarting recording…")
                        FastMode.resume(this)
                        continue
                    }
                    job = synchronized(this) {
                        Downloads.nextQueued() ?: run {
                            // Decided under the lock: an enqueue arriving after this point
                            // sees no worker and starts a new one.
                            worker = null
                            releaseLocks()
                            stopForeground(STOP_FOREGROUND_REMOVE)
                            stopSelf()
                            null
                        }
                    } ?: break
                }
                resumeTried = false
                if (FastMode.isEnabled(this)) {
                    FastMode.pause(this)
                } else if (FastMode.pausedByApp(this)) {
                    // Fast download was switched off while the queue was running.
                    FastMode.resume(this)
                }
                currentJob = job
                Downloads.changed()
                DiagLog.add("download: start ${job.name}")
                try {
                    runJob(job)
                } catch (e: Exception) {
                    job.error = e.message ?: e.javaClass.simpleName
                    job.state = Downloads.FAILED
                }
                DiagLog.add(
                    "download: ${job.state} ${job.name} ${job.received}/${job.total}" +
                        (job.error?.let { " ($it)" } ?: "")
                )
                Thread.interrupted() // clear a late cancel signal before the next job
                currentJob = null
                job.bytesPerSecond = 0
                Downloads.changed()
            }
        } catch (e: Throwable) {
            synchronized(this) {
                worker = null
                releaseLocks()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
            throw e
        }
    }

    private fun partialFile(job: Downloads.Job): File {
        val dir = File(getExternalFilesDir(null) ?: filesDir, "partial").apply { mkdirs() }
        return File(dir, job.name + ".part")
    }

    private fun runJob(job: Downloads.Job) {
        val partial = partialFile(job)
        var failures = 0
        while (true) {
            if (job.cancelRequested) {
                partial.delete()
                job.state = Downloads.CANCELLED
                return
            }
            val before = partial.length()
            try {
                job.state = Downloads.RUNNING
                job.received = before
                notifyProgress(job, force = true)
                fetch(job, partial)
                break
            } catch (e: FatalException) {
                partial.delete()
                job.error = e.message
                job.state = Downloads.FAILED
                return
            } catch (e: Exception) {
                if (job.cancelRequested) continue
                // Any progress means the link works; start counting failures afresh.
                if (partial.length() > before) failures = 0
                failures++
                job.error =
                    if (CameraLink.blockedByVpn(e)) "a VPN on this phone is blocking the camera"
                    else e.message ?: e.javaClass.simpleName
                job.bytesPerSecond = 0
                if (failures > RETRY_DELAYS_MS.size) {
                    // The partial file is kept, so a manual retry resumes from here.
                    job.state = Downloads.FAILED
                    return
                }
                job.state = Downloads.WAITING
                Downloads.changed()
                try {
                    Thread.sleep(RETRY_DELAYS_MS[failures - 1])
                } catch (_: InterruptedException) {
                }
            }
        }
        job.error = null
        job.bytesPerSecond = 0
        publish(job, partial)
        job.state = Downloads.DONE
    }

    /** One attempt. Appends to [partial] from wherever it ends. */
    private fun fetch(job: Downloads.Job, partial: File) {
        var offset = partial.length()
        if (job.total in 1..offset) {
            if (offset == job.total) return
            partial.delete() // longer than the file on the camera: start over
            offset = 0
        }
        val network = CameraLink.network ?: throw IOException("not connected to the camera")
        val conn = network.openConnection(URL(job.url)) as HttpURLConnection
        currentConn = conn
        try {
            conn.connectTimeout = 10_000
            conn.readTimeout = 20_000
            conn.useCaches = false
            conn.setRequestProperty("Connection", "close")
            conn.setRequestProperty("Accept-Encoding", "identity")
            if (offset > 0) conn.setRequestProperty("Range", "bytes=$offset-")

            val code = conn.responseCode
            val type = conn.contentType.orEmpty()
            // The camera serves its "Page Not found" page with status 200.
            if (type.startsWith("text/")) throw FatalException("the camera no longer has this file")
            if (code == 416) throw FatalException("the file on the camera is shorter than expected")
            if (code != 200 && code != 206) throw IOException("HTTP $code")
            if (offset > 0 && code == 200) {
                // Range was ignored; the body starts from byte 0 again.
                offset = 0
            }
            val length = conn.contentLengthLong
            if (length >= 0) job.total = offset + length

            FileOutputStream(partial, offset > 0).use { out ->
                conn.inputStream.use { input ->
                    val buf = ByteArray(256 * 1024)
                    var windowStart = SystemClock.elapsedRealtime()
                    var windowBytes = 0L
                    var received = offset
                    while (true) {
                        if (job.cancelRequested) throw IOException("cancelled")
                        val n = input.read(buf)
                        if (n < 0) break
                        out.write(buf, 0, n)
                        received += n
                        windowBytes += n
                        job.received = received
                        val now = SystemClock.elapsedRealtime()
                        if (now - windowStart >= 1000) {
                            job.bytesPerSecond = windowBytes * 1000 / (now - windowStart)
                            windowStart = now
                            windowBytes = 0
                        }
                        notifyProgress(job, force = false)
                    }
                }
            }
            if (job.total > 0 && partial.length() < job.total) {
                throw IOException("connection closed early")
            }
        } finally {
            currentConn = null
            conn.disconnect()
        }
    }

    /** Moves the finished file into the gallery (see [saveToGallery]). */
    private fun publish(job: Downloads.Job, partial: File) {
        partial.inputStream().use { saveToGallery(this, job.name, it) }
        partial.delete()
    }

    private fun notifyProgress(job: Downloads.Job, force: Boolean) {
        val now = SystemClock.elapsedRealtime()
        if (!force && now - lastNotify < 400) return
        lastNotify = now
        Downloads.changed()
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, buildNotification(job))
    }

    private fun showText(text: String) {
        val n = Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentTitle(text)
            .setProgress(0, 0, true)
            .build()
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, n)
    }

    private fun buildNotification(job: Downloads.Job?): Notification {
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val builder = Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(open)
        if (job == null) {
            builder.setContentTitle(getString(R.string.notification_preparing)).setProgress(0, 0, true)
        } else {
            val position = Downloads.doneCount() + 1
            builder.setContentTitle(
                getString(R.string.notification_downloading, position, Downloads.totalCount())
            )
                .setContentText(
                    if (FastMode.phase == FastMode.PAUSED) {
                        getString(R.string.notification_recording_paused, job.name)
                    } else {
                        job.name
                    }
                )
            if (job.total > 0) {
                builder.setProgress(1000, (job.received * 1000 / job.total).toInt(), false)
            } else {
                builder.setProgress(0, 0, true)
            }
        }
        return builder.build()
    }

    companion object {
        private const val CHANNEL = "downloads"
        private const val NOTIFICATION_ID = 1
        private val RETRY_DELAYS_MS = longArrayOf(2_000, 4_000, 8_000, 15_000, 30_000, 30_000)

        private fun isVideo(name: String): Boolean {
            val lower = name.lowercase()
            return lower.endsWith(".ts") || lower.endsWith(".mp4") || lower.endsWith(".mov")
        }

        private fun isPicture(name: String): Boolean {
            val lower = name.lowercase()
            return lower.endsWith(".jpg") || lower.endsWith(".jpeg")
        }

        private fun mimeOf(name: String): String {
            val lower = name.lowercase()
            return when {
                lower.endsWith(".ts") -> "video/mp2t"
                lower.endsWith(".mp4") -> "video/mp4"
                lower.endsWith(".mov") -> "video/quicktime"
                isPicture(lower) -> "image/jpeg"
                else -> "application/octet-stream"
            }
        }

        private val videos get() = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        private val pictures get() = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        private val downloads get() = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        private val VIDEO_FOLDER = Environment.DIRECTORY_MOVIES + "/nCAM"
        private val PICTURE_FOLDER = Environment.DIRECTORY_PICTURES + "/nCAM"
        private val OTHER_FOLDER = Environment.DIRECTORY_DOWNLOADS + "/nCAM"

        /** The gallery collection and folder a file of this name is saved to. */
        private fun placeFor(name: String): Pair<Uri, String> = when {
            isVideo(name) -> videos to VIDEO_FOLDER
            isPicture(name) -> pictures to PICTURE_FOLDER
            else -> downloads to OTHER_FOLDER
        }

        /**
         * Everywhere this app saves to. Download/nCAM also holds the pictures saved before
         * they went to Pictures/nCAM (see [movePicturesToGallery]).
         */
        private fun places(): List<Pair<Uri, String>> = listOf(
            videos to "$VIDEO_FOLDER/",
            pictures to "$PICTURE_FOLDER/",
            downloads to "$OTHER_FOLDER/",
        )

        /**
         * Writes [source] into the phone's gallery as [name]: clips to Movies/nCAM,
         * pictures to Pictures/nCAM, anything else to Download/nCAM. An earlier copy of
         * the same file there is replaced instead of a "name (1)" being added.
         */
        @Throws(IOException::class)
        fun saveToGallery(context: Context, name: String, source: InputStream) {
            val (collection, folder) = placeFor(name)
            val resolver = context.contentResolver
            try {
                resolver.delete(
                    collection,
                    "${MediaStore.MediaColumns.DISPLAY_NAME}=? AND ${MediaStore.MediaColumns.RELATIVE_PATH}=?",
                    arrayOf(name, "$folder/"),
                )
            } catch (_: Exception) {
                // A copy this app does not own (e.g. from before a reinstall) stays; Android
                // then stores the new one under a numbered name.
            }
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mimeOf(name))
                put(MediaStore.MediaColumns.RELATIVE_PATH, folder)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = resolver.insert(collection, values)
                ?: throw IOException("could not create the gallery entry")
            try {
                resolver.openOutputStream(uri)?.use { out -> source.copyTo(out, 1024 * 1024) }
                    ?: throw IOException("could not open the gallery entry")
                resolver.update(
                    uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null,
                )
            } catch (e: Exception) {
                resolver.delete(uri, null, null)
                throw IOException("could not save to the gallery: ${e.message}")
            }
        }

        /**
         * Pictures used to be saved to Download/nCAM, where the gallery app does not show
         * them. Moves the ones this app saved there to Pictures/nCAM: each is copied, then
         * the old entry removed. Cheap when there is nothing to move. Blocking.
         */
        fun movePicturesToGallery(context: Context) {
            val resolver = context.contentResolver
            val old = ArrayList<Pair<Long, String>>()
            try {
                resolver.query(
                    downloads,
                    arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME),
                    "${MediaStore.MediaColumns.RELATIVE_PATH}=?",
                    arrayOf("$OTHER_FOLDER/"),
                    null,
                )?.use { c ->
                    while (c.moveToNext()) {
                        val name = c.getString(1) ?: continue
                        if (isPicture(name)) old.add(c.getLong(0) to name)
                    }
                }
            } catch (e: Exception) {
                DiagLog.add("gallery: could not look for pictures in Download/nCAM: ${e.message}")
                return
            }
            for ((id, name) in old) {
                val from = ContentUris.withAppendedId(downloads, id)
                try {
                    resolver.openInputStream(from)?.use { saveToGallery(context, name, it) }
                        ?: throw IOException("could not open it")
                    resolver.delete(from, null, null)
                    DiagLog.add("gallery: moved $name to $PICTURE_FOLDER")
                } catch (e: Exception) {
                    // Left where it is; the app still finds it there.
                    DiagLog.add("gallery: could not move $name: ${e.message}")
                }
            }
        }

        /** Names and sizes of files this app has saved to the gallery. */
        fun localFiles(context: Context): Map<String, Long> {
            val result = HashMap<String, Long>()
            for ((collection, folder) in places()) {
                context.contentResolver.query(
                    collection,
                    arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.SIZE),
                    "${MediaStore.MediaColumns.RELATIVE_PATH}=?",
                    arrayOf(folder),
                    null,
                )?.use { c ->
                    while (c.moveToNext()) {
                        val name = c.getString(0) ?: continue
                        // The first place found wins, as in [localUri].
                        if (name !in result) result[name] = c.getLong(1)
                    }
                }
            }
            return result
        }

        /** The gallery entry this app saved under [name], or null. */
        fun localUri(context: Context, name: String): Uri? {
            for ((collection, folder) in places()) {
                context.contentResolver.query(
                    collection,
                    arrayOf(MediaStore.MediaColumns._ID),
                    "${MediaStore.MediaColumns.DISPLAY_NAME}=? AND ${MediaStore.MediaColumns.RELATIVE_PATH}=?",
                    arrayOf(name, folder),
                    null,
                )?.use { c ->
                    if (c.moveToFirst()) return ContentUris.withAppendedId(collection, c.getLong(0))
                }
            }
            return null
        }

        /** The bytes of the phone's copy of [name] (a picture, to show), or null. */
        fun readLocal(context: Context, name: String): ByteArray? {
            val uri = localUri(context, name) ?: return null
            return context.contentResolver.openInputStream(uri)?.use { it.readBytes() }
        }

        /** Removes the phone's copy of [name]. The file on the camera is not touched. */
        fun deleteLocal(context: Context, name: String): Boolean {
            val uri = localUri(context, name) ?: return false
            return context.contentResolver.delete(uri, null, null) > 0
        }
    }
}
