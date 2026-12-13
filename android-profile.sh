# ChrootLinux Android bridge
for _cl_dir in /system/bin /system/xbin /vendor/bin; do
    case ":$PATH:" in *":$_cl_dir:"*) ;; *) PATH="${PATH:+$PATH:}$_cl_dir" ;; esac
done
unset _cl_dir
export PATH
[ "${ANDROID_DATA+set}" = set ] || ANDROID_DATA="/data"
export ANDROID_DATA
[ "${ANDROID_ROOT+set}" = set ] || ANDROID_ROOT="/system"
export ANDROID_ROOT
[ "${ANDROID_ART_ROOT+set}" = set ] || ANDROID_ART_ROOT="/apex/com.android.art"
export ANDROID_ART_ROOT
[ "${ANDROID_RUNTIME_ROOT+set}" = set ] || ANDROID_RUNTIME_ROOT="/apex/com.android.runtime"
export ANDROID_RUNTIME_ROOT
[ "${ANDROID_I18N_ROOT+set}" = set ] || ANDROID_I18N_ROOT="/apex/com.android.i18n"
export ANDROID_I18N_ROOT
[ "${ANDROID_TZDATA_ROOT+set}" = set ] || ANDROID_TZDATA_ROOT="/apex/com.android.tzdata"
export ANDROID_TZDATA_ROOT
[ "${BOOTCLASSPATH+set}" = set ] || BOOTCLASSPATH="/apex/com.android.art/javalib/core-oj.jar:/apex/com.android.art/javalib/core-libart.jar:/apex/com.android.art/javalib/okhttp.jar:/apex/com.android.art/javalib/bouncycastle.jar:/apex/com.android.art/javalib/apache-xml.jar:/system/framework/framework.jar:/system/framework/framework-graphics.jar:/system/framework/ext.jar:/system/framework/telephony-common.jar:/system/framework/voip-common.jar:/system/framework/ims-common.jar:/apex/com.android.i18n/javalib/core-icu4j.jar:/system/framework/telephony-ext.jar:/apex/com.android.appsearch/javalib/framework-appsearch.jar:/apex/com.android.conscrypt/javalib/conscrypt.jar:/apex/com.android.ipsec/javalib/android.net.ipsec.ike.jar:/apex/com.android.media/javalib/updatable-media.jar:/apex/com.android.mediaprovider/javalib/framework-mediaprovider.jar:/apex/com.android.os.statsd/javalib/framework-statsd.jar:/apex/com.android.permission/javalib/framework-permission.jar:/apex/com.android.permission/javalib/framework-permission-s.jar:/apex/com.android.scheduling/javalib/framework-scheduling.jar:/apex/com.android.sdkext/javalib/framework-sdkextensions.jar:/apex/com.android.tethering/javalib/framework-connectivity.jar:/apex/com.android.tethering/javalib/framework-tethering.jar:/apex/com.android.wifi/javalib/framework-wifi.jar"
export BOOTCLASSPATH
[ "${DEX2OATBOOTCLASSPATH+set}" = set ] || DEX2OATBOOTCLASSPATH="/apex/com.android.art/javalib/core-oj.jar:/apex/com.android.art/javalib/core-libart.jar:/apex/com.android.art/javalib/okhttp.jar:/apex/com.android.art/javalib/bouncycastle.jar:/apex/com.android.art/javalib/apache-xml.jar:/system/framework/framework.jar:/system/framework/framework-graphics.jar:/system/framework/ext.jar:/system/framework/telephony-common.jar:/system/framework/voip-common.jar:/system/framework/ims-common.jar:/apex/com.android.i18n/javalib/core-icu4j.jar:/system/framework/telephony-ext.jar"
export DEX2OATBOOTCLASSPATH
