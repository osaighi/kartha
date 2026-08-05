//! The FFI surface `nav_ferrostar` would expose to Dart.
//!
//! The design being tested: **the navigation state stays in Rust**, behind an
//! opaque handle, and each GPS tick returns only a small fixed-size DTO.
//!
//! Ferrostar's controller is a pure `(location, state) -> state` type, so the
//! obvious binding would hand `NavState` to Dart and take it back each tick.
//! That is exactly what platform channels would force, and `NavState` carries
//! the remaining route geometry — so the obvious binding pays to serialise the
//! rest of the route on every location update. This module keeps the state on
//! the Rust side to avoid that, and the benchmark measures whether it matters.

use std::sync::Mutex;
use std::time::{Instant, SystemTime};

use ferrostar::deviation_detection::RouteDeviationTracking;
use ferrostar::models::UserLocation;
use ferrostar::navigation_controller::models::{
    CourseFiltering, NavState, NavigationControllerConfig, TripState, WaypointAdvanceMode,
};
use ferrostar::navigation_controller::step_advance::conditions::DistanceToEndOfStepCondition;
use ferrostar::navigation_controller::{NavigationController, Navigator};
use ferrostar::routing_adapters::osrm::OsrmResponseParser;
use ferrostar::routing_adapters::RouteResponseParser;
use ferrostar::simulation::{
    advance_location_simulation, location_simulation_from_route, LocationBias,
};
use flutter_rust_bridge::frb;

fn config() -> NavigationControllerConfig {
    NavigationControllerConfig {
        waypoint_advance: WaypointAdvanceMode::WaypointWithinRange(100.0),
        step_advance_condition: std::sync::Arc::new(DistanceToEndOfStepCondition {
            distance: 30,
            minimum_horizontal_accuracy: 25,
        }),
        arrival_step_advance_condition: std::sync::Arc::new(DistanceToEndOfStepCondition {
            distance: 30,
            minimum_horizontal_accuracy: 25,
        }),
        route_deviation_tracking: RouteDeviationTracking::StaticThreshold {
            minimum_horizontal_accuracy: 25,
            max_acceptable_deviation: 50.0,
        },
        snapped_location_course_filtering: CourseFiltering::SnapToRoute,
    }
}

/// What the UI actually needs each tick. Fixed size, no geometry.
pub struct Tick {
    pub remaining_steps: u32,
    pub distance_to_next_maneuver: f64,
    pub distance_remaining: f64,
    pub duration_remaining: f64,
    pub snapped_lat: f64,
    pub snapped_lng: f64,
    pub off_route: bool,
    pub complete: bool,
    pub visual_instruction: Option<String>,
}

/// A latitude/longitude pair, used only to ship a simulated trace to Dart so
/// that Dart drives the loop and the measurement includes the FFI crossing.
pub struct LatLng {
    pub lat: f64,
    pub lng: f64,
}

/// Route + config + current state, owned by Rust.
#[frb(opaque)]
pub struct NavSession {
    controller: NavigationController,
    state: Mutex<Option<NavState>>,
}

impl NavSession {
    fn tick_from(&self, state: &NavState) -> Tick {
        match state.trip_state() {
            TripState::Navigating {
                remaining_steps,
                progress,
                snapped_user_location,
                deviation,
                visual_instruction,
                ..
            } => Tick {
                remaining_steps: remaining_steps.len() as u32,
                distance_to_next_maneuver: progress.distance_to_next_maneuver,
                distance_remaining: progress.distance_remaining,
                duration_remaining: progress.duration_remaining,
                snapped_lat: snapped_user_location.coordinates.lat,
                snapped_lng: snapped_user_location.coordinates.lng,
                off_route: deviation.is_deviated_from_current_step(),
                complete: false,
                visual_instruction: visual_instruction
                    .map(|vi| vi.primary_content.text.clone()),
            },
            TripState::Complete { .. } => Tick {
                remaining_steps: 0,
                distance_to_next_maneuver: 0.0,
                distance_remaining: 0.0,
                duration_remaining: 0.0,
                snapped_lat: 0.0,
                snapped_lng: 0.0,
                off_route: false,
                complete: true,
                visual_instruction: None,
            },
            TripState::Idle { .. } => Tick {
                remaining_steps: 0,
                distance_to_next_maneuver: 0.0,
                distance_remaining: 0.0,
                duration_remaining: 0.0,
                snapped_lat: 0.0,
                snapped_lng: 0.0,
                off_route: false,
                complete: false,
                visual_instruction: None,
            },
        }
    }
}

/// Parse an OSRM-format route (as served by Valhalla with `"format": "osrm"`)
/// and open a navigation session at the given start location.
pub fn open_session(osrm_json: String, start_lat: f64, start_lng: f64) -> anyhow::Result<NavSession> {
    let routes = OsrmResponseParser::new(6)
        .parse_response(osrm_json.into_bytes())
        .map_err(|e| anyhow::anyhow!("parse failed: {e:?}"))?;
    let route = routes
        .into_iter()
        .next()
        .ok_or_else(|| anyhow::anyhow!("no route in response"))?;

    let controller = NavigationController::new(route, config());
    let start = user_location(start_lat, start_lng);
    let state = controller.get_initial_state(start);
    Ok(NavSession {
        controller,
        state: Mutex::new(Some(state)),
    })
}

/// Same work as [`session_tick`], but marked `sync` so frb calls it on the
/// calling isolate instead of handing off to a worker thread. For a call this
/// cheap the handoff dominates, which is what the benchmark demonstrates.
#[frb(sync)]
pub fn session_tick_sync(session: &NavSession, lat: f64, lng: f64) -> Tick {
    session_tick(session, lat, lng)
}

/// One GPS update. Returns only what the UI needs; state stays in Rust.
pub fn session_tick(session: &NavSession, lat: f64, lng: f64) -> Tick {
    let mut guard = session.state.lock().unwrap();
    let current = guard.take().expect("session state poisoned");
    let next = session
        .controller
        .update_user_location(user_location(lat, lng), current);
    let tick = session.tick_from(&next);
    *guard = Some(next);
    tick
}

/// The simulated trace for a route, so Dart can drive the loop tick by tick.
pub fn simulated_trace(osrm_json: String, resample_metres: f64) -> anyhow::Result<Vec<LatLng>> {
    let routes = OsrmResponseParser::new(6)
        .parse_response(osrm_json.into_bytes())
        .map_err(|e| anyhow::anyhow!("parse failed: {e:?}"))?;
    let route = routes
        .into_iter()
        .next()
        .ok_or_else(|| anyhow::anyhow!("no route"))?;

    let mut sim = location_simulation_from_route(&route, Some(resample_metres), LocationBias::None)
        .map_err(|e| anyhow::anyhow!("simulation failed: {e:?}"))?;
    let mut out = vec![LatLng {
        lat: sim.current_location.coordinates.lat,
        lng: sim.current_location.coordinates.lng,
    }];
    loop {
        let next = advance_location_simulation(&sim);
        if next.current_location.coordinates == sim.current_location.coordinates {
            break;
        }
        sim = next;
        out.push(LatLng {
            lat: sim.current_location.coordinates.lat,
            lng: sim.current_location.coordinates.lng,
        });
        if out.len() > 100_000 {
            break;
        }
    }
    Ok(out)
}

/// Baseline: run the whole drive inside Rust, no FFI per tick. Subtracting this
/// from the Dart-driven time gives the cost attributable to the boundary.
pub fn bench_all_in_rust(osrm_json: String, resample_metres: f64) -> anyhow::Result<f64> {
    let trace = simulated_trace(osrm_json.clone(), resample_metres)?;
    let session = open_session(osrm_json, trace[0].lat, trace[0].lng)?;
    let started = Instant::now();
    for p in &trace {
        let _ = session_tick(&session, p.lat, p.lng);
    }
    Ok(started.elapsed().as_secs_f64() * 1000.0)
}

fn user_location(lat: f64, lng: f64) -> UserLocation {
    UserLocation {
        coordinates: ferrostar::models::GeographicCoordinate { lat, lng },
        horizontal_accuracy: 5.0,
        course_over_ground: None,
        timestamp: SystemTime::now(),
        speed: None,
    }
}
