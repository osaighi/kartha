//! Spike A — does the Ferrostar core actually work, driven from our own stack?
//!
//! End-to-end: a real route from the Kartha Valhalla server (Spike B) in OSRM
//! format -> Ferrostar's parser -> navigation controller -> a simulated GPS
//! trace along the route.
//!
//! Three questions, in order of how much they matter:
//!   1. does the state machine advance through maneuvers and reach arrival?
//!   2. does off-route detection fire when the location leaves the line?
//!   3. is the API shape sane to expose across an FFI boundary to Dart?
//!
//!     cargo run -- route.json

use std::sync::Arc;
use std::time::{Duration, SystemTime};

use ferrostar::deviation_detection::{RouteDeviation, RouteDeviationTracking};
use ferrostar::models::UserLocation;
use ferrostar::navigation_controller::models::{
    CourseFiltering, NavigationControllerConfig, TripState, WaypointAdvanceMode,
};
use ferrostar::navigation_controller::step_advance::conditions::DistanceToEndOfStepCondition;
use ferrostar::navigation_controller::{NavigationController, Navigator};
use ferrostar::routing_adapters::osrm::OsrmResponseParser;
use ferrostar::routing_adapters::RouteResponseParser;
use ferrostar::simulation::{
    advance_location_simulation, location_simulation_from_route, LocationBias,
};

fn config() -> NavigationControllerConfig {
    NavigationControllerConfig {
        waypoint_advance: WaypointAdvanceMode::WaypointWithinRange(100.0),
        step_advance_condition: Arc::new(DistanceToEndOfStepCondition {
            distance: 30,
            minimum_horizontal_accuracy: 25,
        }),
        arrival_step_advance_condition: Arc::new(DistanceToEndOfStepCondition {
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

/// Nudge a location off the route line by roughly `metres` to the east.
fn shove_east(mut loc: UserLocation, metres: f64) -> UserLocation {
    let lat_rad = loc.coordinates.lat.to_radians();
    loc.coordinates.lng += metres / (111_320.0 * lat_rad.cos());
    loc
}

fn describe(state: &TripState) -> (usize, Option<RouteDeviation>, bool) {
    match state {
        TripState::Navigating {
            remaining_steps,
            deviation,
            ..
        } => (remaining_steps.len(), Some(deviation.clone()), false),
        TripState::Complete { .. } => (0, None, true),
        TripState::Idle { .. } => (0, None, false),
    }
}

fn main() {
    let path = std::env::args().nth(1).unwrap_or_else(|| {
        eprintln!("usage: cargo run -- <valhalla-osrm-response.json>");
        std::process::exit(2);
    });
    let raw = std::fs::read(&path).expect("cannot read route file");

    // 1. Parse a real Valhalla response through Ferrostar's OSRM adapter.
    let parser = OsrmResponseParser::new(6);
    let routes = parser.parse_response(raw).expect("failed to parse route");
    let route = routes.into_iter().next().expect("no route in response");
    println!(
        "route parsed      : {:.2} km, {:.1} min, {} steps, {} geometry points",
        route.distance / 1000.0,
        route
            .steps
            .iter()
            .map(|s| s.duration)
            .sum::<f64>()
            / 60.0,
        route.steps.len(),
        route.geometry.len()
    );

    // 2. Build the navigator and a simulated drive along the route line.
    let navigator = NavigationController::new(route.clone(), config());
    let mut sim = location_simulation_from_route(&route, Some(10.0), LocationBias::None)
        .expect("cannot build simulation");

    let mut state = navigator.get_initial_state(sim.current_location);
    let (initial_steps, _, _) = describe(&state.trip_state());
    println!("initial state     : {} steps remaining", initial_steps);

    // 3. Drive it. Count maneuver transitions and watch for arrival.
    let mut ticks = 0u32;
    let mut transitions = 0u32;
    let mut last_remaining = initial_steps;
    let mut arrived = false;
    let mut deviations = 0u32;

    loop {
        let next = advance_location_simulation(&sim);
        // The simulation stops moving once the line is exhausted.
        if next.current_location.coordinates == sim.current_location.coordinates {
            break;
        }
        sim = next;
        ticks += 1;

        state = navigator.update_user_location(sim.current_location, state);
        let (remaining, deviation, complete) = describe(&state.trip_state());

        if matches!(deviation, Some(RouteDeviation::Deviation { .. })) {
            deviations += 1;
        }
        if remaining < last_remaining {
            transitions += 1;
            last_remaining = remaining;
        }
        if complete {
            arrived = true;
            break;
        }
        if ticks > 200_000 {
            println!("!! aborted: no arrival after {ticks} ticks");
            break;
        }
    }

    println!("ticks simulated   : {ticks}");
    println!("maneuvers advanced: {transitions} of {initial_steps}");
    println!("spurious off-route: {deviations}  (expected 0 on a clean trace)");
    println!("arrival reached   : {arrived}");

    // 4. Off-route detection: replay from the start, then shove the location
    //    200 m off the line and confirm the controller notices.
    let navigator2 = NavigationController::new(route.clone(), config());
    let mut sim2 = location_simulation_from_route(&route, Some(10.0), LocationBias::None).unwrap();
    let mut state2 = navigator2.get_initial_state(sim2.current_location);
    for _ in 0..40 {
        sim2 = advance_location_simulation(&sim2);
        state2 = navigator2.update_user_location(sim2.current_location, state2);
    }
    let (_, before, _) = describe(&state2.trip_state());

    println!("\noff-route test (threshold 50 m)");
    println!("  on route  : {before:?}");
    let mut detected = false;
    // Ferrostar computes deviation from the PREVIOUS state, not from the
    // location just supplied, so it lags one update. Feed each position twice
    // and report both ticks — the lag is the finding, not a failure.
    for metres in [50.0, 100.0, 200.0, 500.0] {
        let mut off = shove_east(sim2.current_location, metres);
        off.timestamp = SystemTime::now() + Duration::from_secs(1);
        off.horizontal_accuracy = 5.0;

        let s1 = navigator2.update_user_location(off, state2.clone());
        let (_, dev1, _) = describe(&s1.trip_state());
        let s2 = navigator2.update_user_location(off, s1);
        let (_, dev2, _) = describe(&s2.trip_state());

        let hit = matches!(dev2, Some(RouteDeviation::Deviation { .. }));
        println!("  +{metres:>5.0} m : tick1={dev1:?}  tick2={dev2:?}");
        detected |= hit;
    }

    let ok = arrived && transitions > 0 && deviations == 0 && detected;
    println!("\nRESULT: {}", if ok { "PASS" } else { "FAIL" });
    std::process::exit(if ok { 0 } else { 1 });
}
