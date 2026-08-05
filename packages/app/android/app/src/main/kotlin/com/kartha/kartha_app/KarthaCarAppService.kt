package com.kartha.kartha_app

import android.content.Intent
import androidx.car.app.CarAppService
import androidx.car.app.CarContext
import androidx.car.app.Screen
import androidx.car.app.Session
import androidx.car.app.SessionInfo
import androidx.car.app.model.Action
import androidx.car.app.model.CarIcon
import androidx.car.app.model.ItemList
import androidx.car.app.model.MessageTemplate
import androidx.car.app.model.Row
import androidx.car.app.model.Template
import androidx.car.app.model.DateTimeWithZone
import androidx.car.app.model.Distance
import androidx.car.app.navigation.model.Maneuver
import androidx.car.app.navigation.model.MessageInfo
import androidx.car.app.navigation.model.NavigationTemplate
import androidx.car.app.navigation.model.RoutingInfo
import androidx.car.app.navigation.model.Step
import androidx.car.app.navigation.model.TravelEstimate
import java.util.TimeZone
import androidx.car.app.navigation.model.RoutePreviewNavigationTemplate
import androidx.car.app.validation.HostValidator
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel

/**
 * Android Auto entry point.
 *
 * The car surface is a *view*, not a second brain: every decision — parsing,
 * planning, scoring, the disruption prompt — happens in the shared Dart core,
 * exactly as on the phone. That is the vision's "aucune logique métier
 * dupliquée" made structural rather than aspirational.
 *
 * Communication runs over a method channel to the cached Flutter engine, so
 * the car screen and the phone screen observe the same session.
 */
class KarthaCarAppService : CarAppService() {

    override fun createHostValidator(): HostValidator =
        // Debug builds must accept any host so the Desktop Head Unit and a
        // sideloaded install can connect. A release build for the Play Store
        // would use ALLOW_ALL_HOSTS_VALIDATOR only behind a debug check.
        HostValidator.ALLOW_ALL_HOSTS_VALIDATOR

    override fun onCreateSession(sessionInfo: SessionInfo): Session = KarthaSession()
}

class KarthaSession : Session() {
    override fun onCreateScreen(intent: Intent): Screen = KarthaCarScreen(carContext)
}

/**
 * One screen, two states: waiting for a destination, or navigating.
 *
 * Deliberately templated rather than a rendered map surface, because the map
 * needs the `androidx.car.app.NAVIGATION` permission and Play Store approval in
 * the navigation category.
 *
 * That does NOT make the templates sideloadable: Android's developer setting
 * for unknown sources explicitly does not cover Cars App Library apps, so
 * reaching a head unit means Internal App Sharing either way. An earlier
 * version of this comment claimed otherwise and it was wrong.
 */
class KarthaCarScreen(carContext: CarContext) : Screen(carContext) {

    private var summary: String = "Dites votre destination sur le téléphone"
    private var detail: String? = null

    /// Live guidance, or null when no trip is running. Held as a whole so the
    /// template never renders half of one update and half of the next.
    private var guidance: Guidance? = null

    /**
     * An incident question, while one is waiting for an answer.
     *
     * It existed on the phone only. On Android Auto the driver is looking at
     * the dashboard, so an accident prompt with big buttons on a screen in
     * their pocket is a prompt nobody answers.
     */
    private var question: Question? = null

    data class Question(val text: String, val choices: List<String>)

    data class Guidance(
        val maneuver: String,
        val distanceMetres: Double,
        val cue: String,
        val road: String?,
        val nextCue: String?,
        val nextManeuver: String?,
        val remainingSeconds: Long,
        val remainingMetres: Double,
        val arrivalEpochMillis: Long,
    )
    private val renderer = CarMapRenderer(carContext)

    init {
        renderer.attach()
        channel()?.setMethodCallHandler { call, result ->
            when (call.method) {
                "updateTrip" -> {
                    summary = call.argument<String>("summary") ?: summary
                    detail = call.argument<String>("detail")
                    invalidate()
                    result.success(null)
                }
                "updateRoute" -> {
                    // Flat [lat, lng, lat, lng, …] rather than a list of maps:
                    // a route is thousands of points and the channel copies
                    // every object across.
                    val flat = call.argument<List<Double>>("points").orEmpty()
                    renderer.route = flat.chunked(2)
                        .filter { it.size == 2 }
                        .map { it[0] to it[1] }
                    renderer.render()
                    result.success(null)
                }
                "updateGuidance" -> {
                    guidance = Guidance(
                        maneuver = call.argument<String>("maneuver") ?: "straight",
                        distanceMetres = call.argument<Double>("distanceMetres") ?: 0.0,
                        cue = call.argument<String>("cue") ?: "Continuez",
                        road = call.argument<String>("road"),
                        nextCue = call.argument<String>("nextCue"),
                        nextManeuver = call.argument<String>("nextManeuver"),
                        remainingSeconds = (call.argument<Number>("remainingSeconds") ?: 0).toLong(),
                        remainingMetres = call.argument<Double>("remainingMetres") ?: 0.0,
                        arrivalEpochMillis = (call.argument<Number>("arrivalEpochMillis") ?: 0L).toLong(),
                    )
                    invalidate()
                    result.success(null)
                }
                "askDriver" -> {
                    question = Question(
                        call.argument<String>("text").orEmpty(),
                        call.argument<List<String>>("choices").orEmpty(),
                    )
                    invalidate()
                    result.success(null)
                }
                "clearQuestion" -> {
                    question = null
                    invalidate()
                    result.success(null)
                }
                "clearGuidance" -> {
                    guidance = null
                    invalidate()
                    result.success(null)
                }
                "updatePosition" -> {
                    val lat = call.argument<Double>("lat")
                    val lng = call.argument<Double>("lng")
                    renderer.position = if (lat != null && lng != null) lat to lng else null
                    renderer.render()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun channel(): MethodChannel? {
        val engine = FlutterEngineCache.getInstance().get(ENGINE_ID) ?: return null
        return MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
    }

    /**
     * Our manoeuvre vocabulary to the car's.
     *
     * The head unit draws these itself, in its own style at its own size,
     * which is the whole point of a templated surface: the instruction looks
     * like every other navigation app in that car rather than like a phone
     * screen pushed onto a dashboard.
     *
     * Roundabouts use the counter-clockwise enter type — France drives on the
     * right — and the plain enter rather than enter-and-exit, because the exit
     * variants require an exit number the router does not give us and a wrong
     * exit number is worse than none.
     */
    private fun maneuverType(kind: String): Int = when (kind) {
        "turnLeft" -> Maneuver.TYPE_TURN_NORMAL_LEFT
        "turnRight" -> Maneuver.TYPE_TURN_NORMAL_RIGHT
        "slightLeft" -> Maneuver.TYPE_TURN_SLIGHT_LEFT
        "slightRight" -> Maneuver.TYPE_TURN_SLIGHT_RIGHT
        "sharpLeft" -> Maneuver.TYPE_TURN_SHARP_LEFT
        "sharpRight" -> Maneuver.TYPE_TURN_SHARP_RIGHT
        "uTurn" -> Maneuver.TYPE_U_TURN_LEFT
        "roundabout" -> Maneuver.TYPE_ROUNDABOUT_ENTER_CCW
        "merge" -> Maneuver.TYPE_MERGE_SIDE_UNSPECIFIED
        "exit" -> Maneuver.TYPE_OFF_RAMP_SLIGHT_RIGHT
        "arrive" -> Maneuver.TYPE_DESTINATION
        "depart" -> Maneuver.TYPE_DEPART
        else -> Maneuver.TYPE_STRAIGHT
    }

    private fun distance(metres: Double): Distance =
        if (metres < 1000) Distance.create(metres, Distance.UNIT_METERS)
        else Distance.create(metres / 1000.0, Distance.UNIT_KILOMETERS_P1)

    private fun step(cue: String, road: String?, kind: String): Step =
        Step.Builder(cue)
            .setManeuver(Maneuver.Builder(maneuverType(kind)).build())
            .apply { road?.let { setRoad(it) } }
            .build()

    override fun onGetTemplate(): Template {
        val asked = question
        if (asked != null) {
            // The car's own message screen: the head unit lays the buttons out
            // at the size its manufacturer decided is safe to press while
            // moving, which is the whole argument for a templated surface.
            val builder = MessageTemplate.Builder(asked.text).setTitle("Incident")
            asked.choices.take(2).forEachIndexed { index, label ->
                builder.addAction(
                    Action.Builder()
                        .setTitle(label)
                        .setOnClickListener {
                            channel()?.invokeMethod("carChoice", index)
                            question = null
                            invalidate()
                        }
                        .build()
                )
            }
            return builder.build()
        }

        val live = guidance
        if (live != null) {
            val routing = RoutingInfo.Builder()
                .setCurrentStep(
                    step(live.cue, live.road, live.maneuver),
                    distance(live.distanceMetres),
                )
                .apply {
                    // The turn after this one, which is how a driver takes the
                    // first correctly and still misses the second.
                    if (live.nextCue != null && live.nextManeuver != null) {
                        setNextStep(step(live.nextCue, null, live.nextManeuver))
                    }
                }
                .build()

            val estimate = TravelEstimate.Builder(
                distance(live.remainingMetres),
                DateTimeWithZone.create(live.arrivalEpochMillis, TimeZone.getDefault()),
            ).setRemainingTimeSeconds(live.remainingSeconds).build()

            return NavigationTemplate.Builder()
                .setNavigationInfo(routing)
                .setDestinationTravelEstimate(estimate)
                .setActionStrip(
                    androidx.car.app.model.ActionStrip.Builder()
                        .addAction(
                            Action.Builder()
                                .setTitle("Rafraîchir")
                                .setOnClickListener { invalidate() }
                                .build()
                        )
                        .build()
                )
                .build()
        }

        val info = MessageInfo.Builder(summary).apply {
            detail?.let { setText(it) }
        }.build()

        return NavigationTemplate.Builder()
            .setNavigationInfo(info)
            .setActionStrip(
                androidx.car.app.model.ActionStrip.Builder()
                    .addAction(
                        Action.Builder()
                            .setTitle("Rafraîchir")
                            .setOnClickListener { invalidate() }
                            .build()
                    )
                    .build()
            )
            .build()
    }

    companion object {
        const val ENGINE_ID = "kartha_engine"
        const val CHANNEL = "kartha/car"
    }
}
