# R8 keep rules for release builds.
#
# Release builds shrink and obfuscate the DEX (see buildTypes.release in
# build.gradle.kts). The Flutter Gradle plugin adds Flutter's own rules and most
# plugins ship consumer rules, so everything below exists because something
# would break without it. Do not add blanket keeps for our own packages: the DEX
# obfuscation ratio is what Google Play measures.
#
# When a release build fails with "Missing class ...", R8 writes the exact rules
# it wants to:
#   build/app/outputs/mapping/<variant>/missing_rules.txt
# Copy from there rather than guessing, and say which dependency needed it.

# ---------------------------------------------------------------------------
# FFmpegKit — ffmpeg_kit_flutter_new_full
# ---------------------------------------------------------------------------
# The AAR (com.antonkarpenko:ffmpeg-kit-*) ships no proguard.txt of its own, so
# nothing keeps it unless we do. It bundles native libraries under jni/ and the
# C side resolves Java by name over JNI in both directions: FFmpegKitConfig and
# AbiDetect declare native methods, and native code constructs and calls back
# into the session, log and statistics classes. Renaming any of them breaks
# media work at runtime, in release builds only — the failure a debug build
# never shows.
-keep class com.antonkarpenko.ffmpegkit.** { *; }

# ---------------------------------------------------------------------------
# Flutter embedding
# ---------------------------------------------------------------------------
# The embedding references Play Core for deferred components, which this app
# does not use and does not depend on.
-dontwarn com.google.android.play.core.**
-dontwarn io.flutter.embedding.**

# ---------------------------------------------------------------------------
# Plugins
# ---------------------------------------------------------------------------
# solana_mobile_client talks to wallet apps over intents and a bound service;
# the adapter resolves its scenario classes reflectively.
-dontwarn com.solanamobile.**

# Keep annotated JNI entry points anywhere in the app.
-keepclasseswithmembernames,includedescriptorclasses class * {
    native <methods>;
}
