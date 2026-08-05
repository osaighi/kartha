# Android for Cars App Library.
#
# The host instantiates CarAppService, Session and Screen reflectively from the
# manifest, so R8 sees no reference to them and strips them. The symptom is an
# app that installs fine and never appears in the car — miserable to diagnose
# on a car park, hence these rules rather than switching minification off.
-keep class androidx.car.app.** { *; }
-keep interface androidx.car.app.** { *; }
-keep class * extends androidx.car.app.CarAppService { *; }
-keep class * extends androidx.car.app.Session { *; }
-keep class * extends androidx.car.app.Screen { *; }
-keep class com.kartha.kartha_app.** { *; }

# Flutter plugins register through reflection in the same way.
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }

# MapLibre keeps its native bindings by name.
-keep class org.maplibre.** { *; }
-keepclassmembers class org.maplibre.** { *; }

-dontwarn androidx.car.app.**
-dontwarn org.maplibre.**

# Flutter references Play Core for deferred components, which this build does
# not use and does not bundle. R8 refuses to proceed with dangling references,
# so they are silenced explicitly rather than by disabling the whole check.
-dontwarn com.google.android.play.core.**
-dontwarn io.flutter.embedding.android.FlutterPlayStoreSplitApplication
-dontwarn io.flutter.embedding.engine.deferredcomponents.**
