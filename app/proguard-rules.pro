# Proguard rules - shell loader should not be obfuscated
-keep class com.shell.loader.** { *; }
