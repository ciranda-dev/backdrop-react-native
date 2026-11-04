# The C engine's entry points (backdrop.c), found by name
-keep class dev.ciranda.backdrop.BackdropNative { native <methods>; }
# LiteRT's runtime classes, which its JNI library looks up by name when it loads
-keep class org.tensorflow.lite.** { *; }
