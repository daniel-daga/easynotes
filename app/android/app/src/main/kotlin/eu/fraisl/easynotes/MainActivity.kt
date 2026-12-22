package eu.fraisl.easynotes

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val methodChannel = "eu.fraisl.easynotes/deep_links"
    private val eventChannel = "eu.fraisl.easynotes/deep_links/events"
    private var pendingLink: String? = null
    private var linkSink: EventChannel.EventSink? = null
    private var pendingText: Map<String, String?>? = null
    private var textSink: EventChannel.EventSink? = null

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

    private companion object {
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
