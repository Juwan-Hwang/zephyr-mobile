# kotlinx.serialization route classes for type-safe navigation
-keepclassmembers @kotlinx.serialization.Serializable class com.zephyr.** { *** Companion; }
-keepclasseswithmembers class com.zephyr.** { kotlinx.serialization.KSerializer serializer(...); }

# Glance 1.2.0 + R8 (Glance docs, 2026-12-16): actionRunCallback<T>() instantiates T by reflection through its no-arg
# constructor; R8 strips it, so release widget buttons (ToggleAction …) do nothing. Covers every ActionCallback.
-keep class * implements androidx.glance.appwidget.action.ActionCallback { <init>(); }
