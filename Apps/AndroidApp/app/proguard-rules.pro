# Keep kotlinx.serialization serializers & companions on @Serializable types.
-keepattributes *Annotation*, InnerClasses, Signature, EnclosingMethod
-if @kotlinx.serialization.Serializable class com.momoagent.android.**
-keepclassmembers class <1> {
    *** Companion;
}
-keepclasseswithmembers class com.momoagent.android.** {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class com.momoagent.android.**$$serializer { *; }

# Keep WebView JavaScript bridges and their public host classes.
-keep,includedescriptorclasses public class com.momoagent.android.** {
    @android.webkit.JavascriptInterface <methods>;
}

# Keep WebRTC native JNI bindings (libjingle_peerconnection_so.so resolves org.jni_zero.JniInit via JNI).
-keep class org.webrtc.** { *; }
-keep class org.jni_zero.** { *; }
-dontwarn org.webrtc.**
-dontwarn org.jni_zero.**
-dontwarn javax.annotation.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**
