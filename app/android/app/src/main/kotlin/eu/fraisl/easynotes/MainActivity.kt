package eu.fraisl.easynotes

import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.IntentSender
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.view.WindowManager
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.mlkit.vision.documentscanner.GmsDocumentScannerOptions
import com.google.mlkit.vision.documentscanner.GmsDocumentScanning
import com.google.mlkit.vision.documentscanner.GmsDocumentScanningResult
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlin.concurrent.thread

class MainActivity : FlutterActivity() {
    private val methodChannel = "eu.fraisl.easynotes/deep_links"
    private val eventChannel = "eu.fraisl.easynotes/deep_links/events"
    private var pendingLink: String? = null
    private var linkSink: EventChannel.EventSink? = null
    private var pendingText: Map<String, String?>? = null
    private var textSink: EventChannel.EventSink? = null
    private var pendingSave: MethodChannel.Result? = null
    private var pendingScan: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        pendingLink = intent?.dataString
        // A relaunch after the process was killed replays the launching
        // intent; only a fresh launch is a new share.
        if (savedInstanceState == null) pendingText = sharedText(intent)
        super.onCreate(savedInstanceState)
    }

    /// The text and subject of an ACTION_SEND, or null for any other intent.
    private fun sharedText(intent: Intent?): Map<String, String?>? {
        if (intent?.action != Intent.ACTION_SEND) return null
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        if (text.isNullOrBlank()) return null
        return mapOf(
            "text" to text,
            "subject" to intent.getStringExtra(Intent.EXTRA_SUBJECT),
        )
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, methodChannel)
            .setMethodCallHandler { call, result ->
                if (call.method == "getInitialLink") {
                    result.success(pendingLink)
                    pendingLink = null
                } else {
                    result.notImplemented()
                }
            }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "eu.fraisl.easynotes/content_sharing",
        ).setMethodCallHandler { call, result ->
            if (call.method == "share") {
                val text = call.argument<String>("text")
                if (text == null) {
                    result.error("invalid_text", "Missing share text", null)
                } else {
                    val intent = Intent(Intent.ACTION_SEND).apply {
                        type = "text/plain"
                        putExtra(Intent.EXTRA_TEXT, text)
                    }
                    startActivity(Intent.createChooser(intent, null))
                    result.success(true)
                }
            } else {
                result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "eu.fraisl.easynotes/shared_text",
        ).setMethodCallHandler { call, result ->
            if (call.method == "getInitialText") {
                result.success(pendingText)
                pendingText = null
            } else {
                result.notImplemented()
            }
        }
        // A file the app writes as it is made, straight into the document the
        // person chose, instead of handing its bytes across this channel.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "eu.fraisl.easynotes/save_file",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "create" -> createDocument(
                    call.argument<String>("name"),
                    call.argument<String>("mime"),
                    result,
                )
                "delete" -> {
                    val uri = call.argument<String>("uri")
                    if (uri == null) {
                        result.error("invalid_argument", "Missing document", null)
                    } else {
                        offMainThread(result) {
                            DocumentsContract.deleteDocument(contentResolver, Uri.parse(uri))
                            null
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        // Screenshots and the Recents thumbnail of a screen showing the
        // recovery phrase or the transfer QR. iOS has no equivalent, so there
        // the same screen can still be captured; that gap is not covered here.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "eu.fraisl.easynotes/secure_screen",
        ).setMethodCallHandler { call, result ->
            if (call.method == "setSecure") {
                val secure = call.argument<Boolean>("secure")
                if (secure == null) {
                    result.error("invalid_argument", "Missing secure flag", null)
                    return@setMethodCallHandler
                }
                runOnUiThread {
                    if (secure) {
                        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    } else {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    }
                    result.success(null)
                }
            } else {
                result.notImplemented()
            }
        }
        // Paper to a PDF, with Google's scanner. The PDF waits in this app's
        // cache until the core has sealed it; see lib/core/attachment_files.dart.
        clearScansOnce()
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "eu.fraisl.easynotes/document_scanner",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "available" -> result.success(
                    GoogleApiAvailability.getInstance()
                        .isGooglePlayServicesAvailable(this) == ConnectionResult.SUCCESS,
                )
                "scan" -> scanDocument(result)
                "discard" -> {
                    val scan = call.argument<String>("path")?.let(::File)
                    if (scan?.parentFile == scans()) scan.delete()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        // The mail app, the browser and this app's page in Google Play; see
        // lib/core/external_links.dart.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "eu.fraisl.easynotes/external_links",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "open" -> {
                    val link = call.argument<String>("link")?.let(Uri::parse)
                    result.success(
                        when (link?.scheme) {
                            "https" -> open(Intent(Intent.ACTION_VIEW, link))
                            "mailto" -> open(Intent(Intent.ACTION_SENDTO, link))
                            else -> false
                        },
                    )
                }
                "installedFromPlay" -> result.success(installer() == PLAY_STORE)
                "openPlayListing" -> result.success(
                    open(
                        Intent(
                            Intent.ACTION_VIEW,
                            Uri.parse("market://details?id=$packageName"),
                        ).setPackage(PLAY_STORE),
                    ),
                )
                else -> result.notImplemented()
            }
        }
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "eu.fraisl.easynotes/shared_text/events",
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                textSink = events
                pendingText?.let {
                    events?.success(it)
                    pendingText = null
                }
            }

            override fun onCancel(arguments: Any?) {
                textSink = null
            }
        })
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, eventChannel)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    linkSink = events
                    pendingLink?.let {
                        events?.success(it)
                        pendingLink = null
                    }
                }

                override fun onCancel(arguments: Any?) {
                    linkSink = null
                }
            })
    }

    /// Whether some app took [intent]. Asked by trying: looking first would
    /// need every such app declared in the manifest's queries.
    private fun open(intent: Intent): Boolean = try {
        startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    }

    /// The package that installed this copy, or null when nothing says.
    private fun installer(): String? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            packageManager.getInstallSourceInfo(packageName).installingPackageName
        } else {
            @Suppress("DEPRECATION")
            packageManager.getInstallerPackageName(packageName)
        }

    private fun createDocument(name: String?, mime: String?, result: MethodChannel.Result) {
        if (name == null || mime == null) {
            result.error("invalid_argument", "Missing name or type", null)
            return
        }
        if (pendingSave != null) {
            result.error("already_active", "A save dialog is already open", null)
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mime
            putExtra(Intent.EXTRA_TITLE, name)
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, CREATE_DOCUMENT)
            pendingSave = result
        } catch (e: ActivityNotFoundException) {
            result.error("no_picker", "This device has no app to save files with", null)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == SCAN_DOCUMENT) {
            scanned(resultCode, data)
            return
        }
        if (requestCode != CREATE_DOCUMENT) {
            @Suppress("DEPRECATION")
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        // Null when the process was killed behind the dialog: whoever asked is
        // gone, and the document stays empty.
        val result = pendingSave ?: return
        pendingSave = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        // Detached, so that the core owns it and closes it.
        offMainThread(result) {
            val opened = try {
                openForWriting(uri)
            } catch (e: Exception) {
                // The dialog made it, and nothing will be written to it.
                runCatching { DocumentsContract.deleteDocument(contentResolver, uri) }
                throw e
            }
            mapOf("fd" to opened.detachFd(), "uri" to uri.toString())
        }
    }

    /// Emptied as it is opened, where the app that keeps the document can do
    /// that; the core empties it too where it can.
    private fun openForWriting(uri: Uri): ParcelFileDescriptor {
        val opened = try {
            contentResolver.openFileDescriptor(uri, "wt")
        } catch (e: Exception) {
            contentResolver.openFileDescriptor(uri, "w")
        }
        return opened ?: throw IOException("The chosen file could not be opened")
    }

    private fun scanDocument(result: MethodChannel.Result) {
        if (pendingScan != null) {
            result.error("already_active", "The scanner is already open", null)
            return
        }
        pendingScan = result
        val options = GmsDocumentScannerOptions.Builder()
            .setScannerMode(GmsDocumentScannerOptions.SCANNER_MODE_FULL)
            .setResultFormats(GmsDocumentScannerOptions.RESULT_FORMAT_PDF)
            // So that a long scan stays within the 50 MB a PDF may have.
            .setPageLimit(MAX_SCAN_PAGES)
            .build()
        GmsDocumentScanning.getClient(options).getStartScanIntent(this)
            .addOnSuccessListener { scanner ->
                try {
                    @Suppress("DEPRECATION")
                    startIntentSenderForResult(scanner, SCAN_DOCUMENT, null, 0, 0, 0)
                } catch (e: IntentSender.SendIntentException) {
                    scanFailed(e)
                }
            }
            .addOnFailureListener(::scanFailed)
    }

    private fun scanFailed(e: Exception) {
        pendingScan?.error("scan_failed", e.message, null)
        pendingScan = null
    }

    private fun scanned(resultCode: Int, data: Intent?) {
        val result = pendingScan
        pendingScan = null
        val pdf = if (resultCode == RESULT_OK) {
            GmsDocumentScanningResult.fromActivityResultIntent(data)?.pdf?.uri
        } else {
            null
        }
        if (pdf == null) {
            result?.success(null)
        } else if (result == null) {
            // The process was killed behind the scanner: whoever asked is gone.
            deleteScanned(pdf)
        } else {
            offMainThread(result, "scan_failed") {
                try {
                    val kept = File(scans().apply { mkdirs() }, "${UUID.randomUUID()}.pdf")
                    val from = contentResolver.openInputStream(pdf)
                        ?: throw IOException("The scan could not be opened")
                    from.use { source -> kept.outputStream().use { source.copyTo(it) } }
                    kept.path
                } finally {
                    deleteScanned(pdf)
                }
            }
        }
    }

    /// The scanner leaves its PDF in this app's cache and never removes it.
    private fun deleteScanned(pdf: Uri) {
        if (pdf.scheme == "file") pdf.path?.let { File(it).delete() }
    }

    private fun scans() = File(cacheDir, "scans")

    /// Scans a killed process left behind. Once per process, since a new
    /// activity may start while the core still reads one.
    private fun clearScansOnce() {
        if (scansCleared) return
        scansCleared = true
        scans().deleteRecursively()
    }

    /// Run [work] on a thread of its own, since the app that keeps a document
    /// may go to the network for it, and answer [result] on this one.
    private fun offMainThread(
        result: MethodChannel.Result,
        code: String = "save_failed",
        work: () -> Any?,
    ) {
        thread {
            val answer = runCatching(work)
            runOnUiThread {
                answer.fold(
                    { result.success(it) },
                    { result.error(code, it.message, null) },
                )
            }
        }
    }

    private companion object {
        const val CREATE_DOCUMENT = 0x4541
        const val SCAN_DOCUMENT = 0x4542
        const val MAX_SCAN_PAGES = 50
        var scansCleared = false
        const val PLAY_STORE = "com.android.vending"
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        sharedText(intent)?.let { shared ->
            textSink?.success(shared) ?: run { pendingText = shared }
            return
        }
        val link = intent.dataString ?: return
        if (link.startsWith("easynotes://join#")) {
            linkSink?.success(link) ?: run { pendingLink = link }
        }
    }
}
