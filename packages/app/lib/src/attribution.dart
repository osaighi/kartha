/// On-map attribution required by the providers actually used.
///
/// Kept as a pure function so it can be unit-tested and cannot drift from the
/// providers wired in [Session]. It credits only real providers — never an
/// invented one:
///
/// - OpenStreetMap is always credited: the OSM base map (OpenFreeMap tiles) and
///   Nominatim reverse-geocoding (town names shown and spoken) both derive from
///   OSM data, whose ODbL requires attribution.
/// - TomTom is added when its own raster tiles are the displayed base map, as
///   its terms require whenever TomTom map data is shown.
String mapAttribution({required bool tomtomBasemap}) => tomtomBasemap
    ? '© TomTom · © OpenStreetMap contributors'
    : '© OpenStreetMap contributors';
