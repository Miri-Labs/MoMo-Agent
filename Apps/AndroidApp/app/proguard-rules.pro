# Keep kotlinx.serialization serializers & companions across all packages.
-keepattributes *Annotation*, InnerClasses, Signature, EnclosingMethod
-keepclassmembers class com.momoagent.android.** {
    *** Companion;
}
-keepclasseswithmembers class com.momoagent.android.** {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class com.momoagent.android.**$$serializer { *; }

# Keep WebView JavaScript bridges.
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}

# Keep WebRTC native JNI bindings.
-keep class org.webrtc.** { *; }
-dontwarn org.webrtc.**
-dontwarn javax.annotation.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**
