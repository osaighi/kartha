package com.kartha.kartha_app

import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import androidx.car.app.AppManager
import androidx.car.app.CarContext
import androidx.car.app.SurfaceCallback
import androidx.car.app.SurfaceContainer

/**
 * Draws the route on the head unit.
 *
 * Android Auto hands a navigation app a raw [android.view.Surface] and expects
 * it to render its own map. This is that renderer: a deliberately plain
 * projection of the route polyline and the vehicle position, drawn from
 * geometry the Dart core already computed.
 *
 * It does *not* embed a second map engine. MapLibre renders on the phone; the
 * car gets a schematic drawn from the same route. That keeps the car surface a
 * view rather than a second application, and avoids running two GL contexts on
 * a phone that is also navigating.
 *
 * Note on distribution: declaring `androidx.car.app.ACCESS_SURFACE` is
 * necessary but not sufficient. Android Auto refuses car-app-library apps that
 * did not come from a trusted source, so this only renders once the build is
 * installed via Play or Internal App Sharing — sideloading never reaches here.
 */
class CarMapRenderer(private val carContext: CarContext) : SurfaceCallback {

    private var surfaceContainer: SurfaceContainer? = null
    private var visibleArea: Rect? = null

    /** Route polyline in WGS84, pushed from Dart. */
    @Volatile
    var route: List<Pair<Double, Double>> = emptyList()

    /** Current position, or null before the first fix. */
    @Volatile
    var position: Pair<Double, Double>? = null

    private val routePaint = Paint().apply {
        color = Color.parseColor("#2563EB")
        strokeWidth = 12f
        style = Paint.Style.STROKE
        isAntiAlias = true
        strokeJoin = Paint.Join.ROUND
        strokeCap = Paint.Cap.ROUND
    }

    private val vehiclePaint = Paint().apply {
        color = Color.WHITE
        style = Paint.Style.FILL
        isAntiAlias = true
    }

    private val backgroundPaint = Paint().apply { color = Color.parseColor("#111827") }

    fun attach() {
        carContext.getCarService(AppManager::class.java).setSurfaceCallback(this)
    }

    override fun onSurfaceAvailable(container: SurfaceContainer) {
        surfaceContainer = container
        render()
    }

    override fun onSurfaceDestroyed(container: SurfaceContainer) {
        surfaceContainer = null
    }

    override fun onVisibleAreaChanged(area: Rect) {
        // The host reserves space for its own chrome; drawing outside it puts
        // the route under buttons the driver cannot see past.
        visibleArea = area
        render()
    }

    override fun onStableAreaChanged(area: Rect) {
        if (visibleArea == null) visibleArea = area
        render()
    }

    fun render() {
        val container = surfaceContainer ?: return
        val surface = container.surface ?: return
        if (!surface.isValid) return

        val canvas: Canvas = surface.lockCanvas(null) ?: return
        try {
            canvas.drawPaint(backgroundPaint)
            val area = visibleArea ?: Rect(0, 0, container.width, container.height)
            drawRoute(canvas, area)
        } finally {
            surface.unlockCanvasAndPost(canvas)
        }
    }

    /**
     * Equirectangular projection fitted to the visible area.
     *
     * Adequate at the scale of one trip and far cheaper than a tiled map; the
     * longitude scale is corrected by the cosine of latitude so the drawing is
     * not stretched east-west.
     */
    private fun drawRoute(canvas: Canvas, area: Rect) {
        val pts = route
        if (pts.size < 2) return

        var minLat = pts[0].first; var maxLat = pts[0].first
        var minLng = pts[0].second; var maxLng = pts[0].second
        for ((lat, lng) in pts) {
            if (lat < minLat) minLat = lat
            if (lat > maxLat) maxLat = lat
            if (lng < minLng) minLng = lng
            if (lng > maxLng) maxLng = lng
        }

        val midLatRad = Math.toRadians((minLat + maxLat) / 2)
        val spanLat = (maxLat - minLat).coerceAtLeast(1e-6)
        val spanLng = ((maxLng - minLng) * Math.cos(midLatRad)).coerceAtLeast(1e-6)

        val padding = 32f
        val w = area.width() - 2 * padding
        val h = area.height() - 2 * padding
        val scale = minOf(w / spanLng, h / spanLat)

        fun project(lat: Double, lng: Double): Pair<Float, Float> {
            val x = area.left + padding +
                ((lng - minLng) * Math.cos(midLatRad) * scale).toFloat() +
                ((w - spanLng * scale) / 2).toFloat()
            // Screen y grows downwards; latitude grows north.
            val y = area.top + padding +
                ((maxLat - lat) * scale).toFloat() +
                ((h - spanLat * scale) / 2).toFloat()
            return x to y
        }

        val path = android.graphics.Path()
        val first = project(pts[0].first, pts[0].second)
        path.moveTo(first.first, first.second)
        for (i in 1 until pts.size) {
            val p = project(pts[i].first, pts[i].second)
            path.lineTo(p.first, p.second)
        }
        canvas.drawPath(path, routePaint)

        position?.let { (lat, lng) ->
            val p = project(lat, lng)
            canvas.drawCircle(p.first, p.second, 14f, vehiclePaint)
            canvas.drawCircle(p.first, p.second, 9f, routePaint)
        }
    }
}
