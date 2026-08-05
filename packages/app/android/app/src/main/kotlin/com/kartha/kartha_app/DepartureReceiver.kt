package com.kartha.kartha_app

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat

/**
 * Fires the departure reminder scheduled by [MainActivity.scheduleDeparture].
 *
 * A broadcast receiver rather than anything held by the app, because the whole
 * point is that the app is closed and the phone pocketed when the time to
 * leave arrives. AlarmManager wakes this, it posts one high-priority
 * notification, and tapping it opens the app.
 */
class DepartureReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val nm =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL,
                    "Départ",
                    // High: this one is meant to interrupt — it is the reminder
                    // the driver asked to be given.
                    NotificationManager.IMPORTANCE_HIGH,
                )
            )
        }

        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE,
        )

        val notice = NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_menu_directions)
            .setContentTitle(intent.getStringExtra("title") ?: "C'est l'heure de partir")
            .setContentText(intent.getStringExtra("text").orEmpty())
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setAutoCancel(true)
            .setContentIntent(open)
            .build()
        nm.notify(NOTIFICATION_ID, notice)
    }

    companion object {
        const val CHANNEL = "kartha_departure"
        const val NOTIFICATION_ID = 4713
    }
}
