package com.kartha.kartha_app

import android.app.AlarmManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.view.WindowManager
import androidx.core.app.NotificationCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel

/**
 * Audio focus around spoken guidance.
 *
 * Without this the instruction plays *over* whatever the car is playing, and
 * the driver loses the first words to the music rather than to inattention.
 * Every navigation app requests transient focus with ducking: the media source
 * drops its volume, the instruction lands in the gap, and the music returns.
 *
 * There is no Flutter plugin for it — flutter_tts speaks but does not
 * negotiate with the system mixer — so this is a method channel by necessity
 * rather than by preference.
 */
class MainActivity : FlutterActivity() {

    private var focusRequest: AudioFocusRequest? = null

    private val audioManager: AudioManager
        get() = getSystemService(Context.AUDIO_SERVICE) as AudioManager

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Publish the engine so the car surface can reach the same isolate.
        //
        // Without this the car service looked up an engine nobody had ever
        // put there, so its method channel was always null and the head unit
        // could only ever show its placeholder. The whole Android Auto path
        // was wired on the Kotlin side and connected to nothing.
        //
        // The activity owns the engine and destroys it, so the cache entry is
        // removed in onDestroy rather than left pointing at a dead isolate.
        // The consequence is honest and worth stating: the car screen is live
        // while the phone app is running, and shows its placeholder if the
        // head unit is the only thing that started it.
        FlutterEngineCache.getInstance().put(KarthaCarScreen.ENGINE_ID, flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "duck" -> {
                        requestDuck()
                        result.success(null)
                    }
                    "release" -> {
                        abandon()
                        result.success(null)
                    }
                    // Screen-on, replacing wakelock_plus, whose published
                    // build no longer compiles. Five lines here beats a
                    // dependency for a window flag — and the foreground
                    // service's wake lock keeps the CPU alive, not the screen,
                    // so the two are not interchangeable.
                    // The turn-by-turn notification.
                    //
                    // Geolocator's foreground-service notification is fixed
                    // when the stream opens and cannot be rewritten, so it can
                    // say what the trip is but never where the next turn is.
                    // This is a second, ordinary notification that can — which
                    // is what lets a driver glance at the lock screen, or use
                    // another app, without losing the instruction.
                    //
                    // Not a foreground service of its own: geolocator already
                    // holds one, and a second would be process weight for a
                    // notification that only needs to be posted.
                    "guidanceNotice" -> {
                        showGuidance(
                            call.argument<String>("title").orEmpty(),
                            call.argument<String>("text").orEmpty(),
                        )
                        result.success(null)
                    }
                    "clearGuidanceNotice" -> {
                        notifications().cancel(GUIDANCE_NOTIFICATION)
                        result.success(null)
                    }
                    // A departure reminder, fired by the system at a set time
                    // even if the app is closed.
                    //
                    // AlarmManager, not a foreground timer: the whole point is
                    // that the phone is in a pocket when it goes off. No plugin
                    // — the ones for this dragged in the _plus family that does
                    // not build against AGP 9, and the platform does it in a
                    // dozen lines.
                    "scheduleDeparture" -> {
                        scheduleDeparture(
                            (call.argument<Number>("atMillis") ?: 0L).toLong(),
                            call.argument<String>("title").orEmpty(),
                            call.argument<String>("text").orEmpty(),
                        )
                        result.success(null)
                    }
                    "cancelDeparture" -> {
                        cancelDeparture()
                        result.success(null)
                    }
                    "keepAwake" -> {
                        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        result.success(null)
                    }
                    "allowSleep" -> {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        // Sharing an ETA is one ACTION_SEND. The plugin that used to do it
        // dragged in package_info_plus, which does not build against AGP 9 —
        // a transitive dependency failure for a feature the platform hands
        // over for free.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SHARE_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "text") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val body = call.argument<String>("body").orEmpty()
                val send = Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_TEXT, body)
                }
                startActivity(Intent.createChooser(send, null))
                result.success(null)
            }
    }

    /**
     * USAGE_ASSISTANCE_NAVIGATION_GUIDANCE rather than plain media: some head
     * units route guidance to the front speakers only, and Bluetooth stacks
     * treat it as a short interruption instead of a media takeover.
     */
    private fun requestDuck() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (focusRequest != null) return
            val attributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
            val request =
                AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                    .setAudioAttributes(attributes)
                    .setWillPauseWhenDucked(false)
                    .build()
            focusRequest = request
            audioManager.requestAudioFocus(request)
        } else {
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(
                null,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
            )
        }
    }

    private fun abandon() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
            focusRequest = null
        } else {
            @Suppress("DEPRECATION")
            audioManager.abandonAudioFocus(null)
        }
    }

    private fun notifications(): NotificationManager =
        getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    private fun showGuidance(title: String, text: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            notifications().createNotificationChannel(
                NotificationChannel(
                    GUIDANCE_CHANNEL,
                    "Guidage",
                    // Low: it updates every few seconds and must never buzz.
                    NotificationManager.IMPORTANCE_LOW,
                ).apply { setShowBadge(false) }
            )
        }
        val notice = NotificationCompat.Builder(this, GUIDANCE_CHANNEL)
            .setSmallIcon(android.R.drawable.ic_menu_directions)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_NAVIGATION)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setContentIntent(
                android.app.PendingIntent.getActivity(
                    this,
                    0,
                    Intent(this, MainActivity::class.java),
                    android.app.PendingIntent.FLAG_IMMUTABLE,
                )
            )
            .build()
        notifications().notify(GUIDANCE_NOTIFICATION, notice)
    }

    private fun departureIntent(title: String, text: String): PendingIntent {
        val intent = Intent(this, DepartureReceiver::class.java).apply {
            putExtra("title", title)
            putExtra("text", text)
        }
        return PendingIntent.getBroadcast(
            this,
            DEPARTURE_REQUEST,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun scheduleDeparture(atMillis: Long, title: String, text: String) {
        if (atMillis <= System.currentTimeMillis()) return;
        val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pi = departureIntent(title, text)
        // Exact when the system allows it — a "leave now" reminder five minutes
        // late has missed its point. Android 12 gates exact alarms behind a
        // permission the user may not have granted; fall back to an inexact but
        // Doze-proof alarm rather than throwing, and the reminder still fires,
        // just within a window.
        val canExact =
            Build.VERSION.SDK_INT < Build.VERSION_CODES.S || am.canScheduleExactAlarms()
        if (canExact) {
            am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMillis, pi)
        } else {
            am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMillis, pi)
        }
    }

    private fun cancelDeparture() {
        val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        am.cancel(departureIntent("", ""))
    }

    override fun onDestroy() {
        // Holding focus after the app is gone leaves the car's music quiet.
        abandon()
        notifications().cancel(GUIDANCE_NOTIFICATION)
        FlutterEngineCache.getInstance().remove(KarthaCarScreen.ENGINE_ID)
        super.onDestroy()
    }

    companion object {
        const val CHANNEL = "kartha/audio"
        const val GUIDANCE_CHANNEL = "kartha_guidance"
        const val GUIDANCE_NOTIFICATION = 4711
        const val SHARE_CHANNEL = "kartha/share"
        const val DEPARTURE_REQUEST = 4712
    }
}
