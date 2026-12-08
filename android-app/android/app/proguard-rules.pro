# Flutter wrapper and engine bindings
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.plugins.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.embedding.** { *; }

# Preserve Kotlin metadata for reflection and plugin interop
-keep class kotlin.Metadata { *; }
-keepattributes RuntimeVisibleAnnotations, RuntimeVisibleParameterAnnotations, RuntimeVisibleTypeAnnotations

# Preserve foreground service plugin classes and callbacks
-keep class com.pravera.flutter_foreground_task.** { *; }

# Preserve MobileScanner and Google ML Kit barcode scanning classes
-keep class dev.steenbakker.mobile_scanner.** { *; }
-keep class com.google.mlkit.** { *; }
-keep class com.google.android.libraries.barhopper.** { *; }
-keep class com.google.android.gms.internal.mlkit_vision_barcode.** { *; }
-keep class com.google.android.gms.internal.mlkit_vision_common.** { *; }

# Avoid build failures from optional reflection targets inside third-party SDKs and Flutter Play Store deferred components
-dontwarn com.google.android.play.core.**
-dontwarn com.google.mlkit.**
-dontwarn dev.steenbakker.mobile_scanner.**
-dontwarn com.pravera.flutter_foreground_task.**
