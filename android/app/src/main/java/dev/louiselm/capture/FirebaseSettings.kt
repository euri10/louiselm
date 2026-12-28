package dev.louiselm.capture

import android.annotation.SuppressLint
import android.content.Context
import android.util.Log
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import org.json.JSONException
import org.json.JSONObject
import java.io.IOException

/**
 * Client settings of the operator's own Firebase project, sent by the paired laptop.
 * Google treats them as identifiers, not secrets. They let this phone register, never send.
 */
internal data class FirebaseSettings(
    val projectId: String,
    val senderId: String,
    val appId: String,
    val apiKey: String,
) {
    override fun toString() = "FirebaseSettings(redacted)"

    fun json(): String = JSONObject().put("v", 1).put("project_id", projectId).put("sender_id", senderId)
        .put("app_id", appId).put("api_key", apiKey).toString()

    companion object {
        /** Refuse malformed settings before Firebase starts: it throws on some and fails later on others. */
        fun parse(text: String): FirebaseSettings {
            val json = JSONObject(text)
            require(json.get("v") == 1) { "unsupported notification settings" }
            fun field(name: String, pattern: String) = (json.get(name) as? String)
                ?.takeIf { Regex(pattern).matches(it) }
                ?: throw IllegalArgumentException("invalid notification settings")
            val sender = field("sender_id", "[0-9]{1,20}")
            return FirebaseSettings(
                projectId = field("project_id", "[a-z][a-z0-9-]{4,28}[a-z0-9]"),
                senderId = sender,
                appId = field("app_id", "1:$sender:android:[0-9a-fA-F]{1,64}"),
                apiKey = field("api_key", "[A-Za-z0-9_-]{20,128}"),
            )
        }
    }
}

/** What the paired laptop answered. */
internal sealed interface FirebaseReply {
    data class Settings(val settings: FirebaseSettings) : FirebaseReply
    /** The laptop has no settings for this app, or its Capture is too old to have them. */
    data object Missing : FirebaseReply
    data class Failed(val attempt: UploadAttempt) : FirebaseReply
}

private fun preferences(context: Context) = context.getSharedPreferences("firebase-app", Context.MODE_PRIVATE)

/** Settings in use, or null when there are none or they are damaged. The laptop can send them again. */
internal fun savedFirebaseSettings(context: Context): FirebaseSettings? {
    val text = preferences(context).getString("settings", null) ?: return null
    return try {
        FirebaseSettings.parse(text)
    } catch (_: JSONException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }
}

/** Save first: Android can start a new process for the next message at any time. */
@SuppressLint("UseKtx") // The commit result decides whether registration may continue.
internal fun useFirebaseSettings(context: Context, settings: FirebaseSettings) {
    if (!preferences(context).edit().putString("settings", settings.json()).commit()) {
        throw IOException("notification settings could not be saved")
    }
    startFirebase(context, settings)
}

/** Start or switch the one Firebase app of this process. */
internal fun startFirebase(context: Context, settings: FirebaseSettings) = synchronized(FirebaseSettings) {
    val options = FirebaseOptions.Builder()
        .setProjectId(settings.projectId)
        .setGcmSenderId(settings.senderId)
        .setApplicationId(settings.appId)
        .setApiKey(settings.apiKey)
        .build()
    val current = activeFirebase(context)
    if (current?.options != options) {
        current?.delete()
        FirebaseApp.initializeApp(context, options)
    }
}

internal fun activeFirebase(context: Context): FirebaseApp? =
    FirebaseApp.getApps(context).firstOrNull { it.name == FirebaseApp.DEFAULT_APP_NAME }

/** Android may start the process only to deliver a message, so this runs before any other component. */
internal fun startSavedFirebase(context: Context) {
    val settings = savedFirebaseSettings(context) ?: return
    try {
        startFirebase(context, settings)
    } catch (error: IllegalStateException) {
        // Recording and Sessions must still open. The worker reports the problem when it retries.
        Log.w("LouiseLM", "notifications could not start: ${error.javaClass.simpleName}")
    }
}
