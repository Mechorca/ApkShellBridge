package com.shell.loader;

import android.app.Application;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.res.AssetManager;
import android.content.res.Resources;
import android.os.Build;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.lang.ref.WeakReference;
import java.lang.reflect.Array;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.Map;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

import dalvik.system.DexClassLoader;

public class ShellApp extends Application {

    private static final String TAG = "ShellLoader";
    private static final String ASSET_NAME = "libcore_jni.so";
    private static final String TARGET_APP_CLASS = "android.app.Application";
    private static final byte[] XOR_KEY = {
        0x4A, 0x6F, (byte)0xB3, 0x17, (byte)0xE2, 0x5C, (byte)0x9A, 0x38,
        (byte)0xD1, 0x7E, 0x24, (byte)0xF6, 0x0B, (byte)0xC5, 0x63, (byte)0xA8
    };

    private String apkPath;
    private String nativeLibDir;

    @Override
    protected void attachBaseContext(Context base) {
        super.attachBaseContext(base);
        try {
            apkPath = extractApk(base);
            nativeLibDir = extractNativeLibs(base, apkPath);
            replaceClassLoader(apkPath, nativeLibDir);
            injectResources(apkPath);
            if (hasNativeLibs(nativeLibDir)) {
                patchNativeLibraryPath(nativeLibDir);
            }
        } catch (Exception e) {
            Log.e(TAG, "Shell load failed", e);
            throw new RuntimeException(e);
        }
    }

    @Override
    public void onCreate() {
        super.onCreate();
        try {
            launchTargetApplication();
        } catch (Exception e) {
            Log.e(TAG, "Target app init failed", e);
            throw new RuntimeException(e);
        }
    }

    private String extractApk(Context context) throws Exception {
        File target = new File(context.getFilesDir(), "payload.apk");
        if (!target.exists()) {
            try (InputStream in = context.getAssets().open(ASSET_NAME);
                 FileOutputStream out = new FileOutputStream(target)) {
                byte[] buf = new byte[8192];
                int n;
                int keyIdx = 0;
                while ((n = in.read(buf)) != -1) {
                    for (int i = 0; i < n; i++) {
                        buf[i] ^= XOR_KEY[keyIdx % XOR_KEY.length];
                        keyIdx++;
                    }
                    out.write(buf, 0, n);
                }
            }
            target.setReadOnly();
        }
        if (target.canWrite()) {
            target.setReadOnly();
        }
        return target.getAbsolutePath();
    }

    private String extractNativeLibs(Context context, String apkFilePath) throws Exception {
        String primaryAbi = Build.SUPPORTED_ABIS[0];
        String libPrefix = "lib/" + primaryAbi + "/";

        File libDir = new File(context.getFilesDir(), "native_libs/" + primaryAbi);
        if (libDir.exists() && libDir.list().length > 0) {
            return libDir.getAbsolutePath();
        }
        libDir.mkdirs();

        boolean found = false;
        try (ZipFile zip = new ZipFile(apkFilePath)) {
            Enumeration<? extends ZipEntry> entries = zip.entries();
            while (entries.hasMoreElements()) {
                ZipEntry entry = entries.nextElement();
                String name = entry.getName();
                if (name.startsWith(libPrefix) && name.endsWith(".so")) {
                    String soName = name.substring(name.lastIndexOf('/') + 1);
                    File soFile = new File(libDir, soName);
                    try (InputStream in = zip.getInputStream(entry);
                         FileOutputStream out = new FileOutputStream(soFile)) {
                        byte[] buf = new byte[8192];
                        int n;
                        while ((n = in.read(buf)) != -1) {
                            out.write(buf, 0, n);
                        }
                    }
                    soFile.setExecutable(true, false);
                    found = true;
                }
            }
        }

        // Fallback: try secondary ABIs if primary found nothing
        if (!found && Build.SUPPORTED_ABIS.length > 1) {
            for (int i = 1; i < Build.SUPPORTED_ABIS.length; i++) {
                String abi = Build.SUPPORTED_ABIS[i];
                String prefix = "lib/" + abi + "/";
                try (ZipFile zip = new ZipFile(apkFilePath)) {
                    Enumeration<? extends ZipEntry> entries = zip.entries();
                    while (entries.hasMoreElements()) {
                        ZipEntry entry = entries.nextElement();
                        String name = entry.getName();
                        if (name.startsWith(prefix) && name.endsWith(".so")) {
                            String soName = name.substring(name.lastIndexOf('/') + 1);
                            File soFile = new File(libDir, soName);
                            try (InputStream in = zip.getInputStream(entry);
                                 FileOutputStream out = new FileOutputStream(soFile)) {
                                byte[] buf = new byte[8192];
                                int n;
                                while ((n = in.read(buf)) != -1) {
                                    out.write(buf, 0, n);
                                }
                            }
                            soFile.setExecutable(true, false);
                            found = true;
                        }
                    }
                }
                if (found) break;
            }
        }

        return libDir.getAbsolutePath();
    }

    private void replaceClassLoader(String dexPath, String libPath) throws Exception {
        File optDir = new File(getFilesDir(), "opt_dex");
        if (!optDir.exists()) optDir.mkdirs();

        DexClassLoader loader = new DexClassLoader(
                dexPath, optDir.getAbsolutePath(), libPath, getClassLoader());

        Object activityThread = getActivityThread();
        Field mPackagesField = activityThread.getClass().getDeclaredField("mPackages");
        mPackagesField.setAccessible(true);

        @SuppressWarnings("unchecked")
        Map<String, WeakReference<?>> packages =
                (Map<String, WeakReference<?>>) mPackagesField.get(activityThread);

        WeakReference<?> ref = packages.get(getPackageName());
        if (ref != null) {
            Object loadedApk = ref.get();
            if (loadedApk != null) {
                Field clField = loadedApk.getClass().getDeclaredField("mClassLoader");
                clField.setAccessible(true);
                clField.set(loadedApk, loader);
            }
        }

        Thread.currentThread().setContextClassLoader(loader);
    }

    private boolean hasNativeLibs(String libPath) {
        File dir = new File(libPath);
        if (!dir.exists()) return false;
        String[] files = dir.list();
        return files != null && files.length > 0;
    }

    private void patchNativeLibraryPath(String libPath) throws Exception {
        ApplicationInfo appInfo = getApplicationInfo();
        appInfo.nativeLibraryDir = libPath;

        ClassLoader cl = getClassLoader();
        Field pathListField = cl.getClass().getSuperclass().getDeclaredField("pathList");
        pathListField.setAccessible(true);
        Object pathList = pathListField.get(cl);

        Field nativeLibDirsField = pathList.getClass().getDeclaredField("nativeLibraryDirectories");
        nativeLibDirsField.setAccessible(true);
        @SuppressWarnings("unchecked")
        ArrayList<File> nativeLibDirs = (ArrayList<File>) nativeLibDirsField.get(pathList);
        File libFile = new File(libPath);
        if (!nativeLibDirs.contains(libFile)) {
            nativeLibDirs.add(0, libFile);
        }

        Field systemNativeLibDirsField = pathList.getClass().getDeclaredField("systemNativeLibraryDirectories");
        systemNativeLibDirsField.setAccessible(true);
        @SuppressWarnings("unchecked")
        ArrayList<File> systemLibDirs = (ArrayList<File>) systemNativeLibDirsField.get(pathList);

        ArrayList<File> allDirs = new ArrayList<>(nativeLibDirs);
        allDirs.addAll(systemLibDirs);

        // Rebuild nativeLibraryPathElements via makePathElements
        // The method signature varies across Android versions
        Method makePathElements = null;
        try {
            makePathElements = pathList.getClass().getDeclaredMethod(
                    "makePathElements", java.util.List.class);
        } catch (NoSuchMethodException e1) {
            try {
                makePathElements = pathList.getClass().getDeclaredMethod(
                        "makePathElements", java.util.List.class, java.io.File.class, java.util.List.class);
            } catch (NoSuchMethodException e2) {
                // Last resort: just set nativeLibraryDirectories and hope the runtime picks it up
                Log.w(TAG, "Cannot find makePathElements, native lib dir set but elements not rebuilt");
                return;
            }
        }
        makePathElements.setAccessible(true);

        Object newElements;
        if (makePathElements.getParameterTypes().length == 1) {
            newElements = makePathElements.invoke(null, allDirs);
        } else {
            newElements = makePathElements.invoke(null, allDirs, null, new ArrayList<>());
        }

        Field nativeLibPathElementsField = pathList.getClass().getDeclaredField("nativeLibraryPathElements");
        nativeLibPathElementsField.setAccessible(true);
        nativeLibPathElementsField.set(pathList, newElements);
    }

    @SuppressWarnings("JavaReflectionMemberAccess")
    private void injectResources(String dexPath) throws Exception {
        Object activityThread = getActivityThread();
        Field mPackagesField = activityThread.getClass().getDeclaredField("mPackages");
        mPackagesField.setAccessible(true);

        @SuppressWarnings("unchecked")
        Map<String, WeakReference<?>> packages =
                (Map<String, WeakReference<?>>) mPackagesField.get(activityThread);

        WeakReference<?> ref = packages.get(getPackageName());
        if (ref == null) return;
        Object loadedApk = ref.get();
        if (loadedApk == null) return;

        // Set mResDir to the target APK so the system loads resources from it
        Field mResDirField = loadedApk.getClass().getDeclaredField("mResDir");
        mResDirField.setAccessible(true);
        mResDirField.set(loadedApk, dexPath);

        // Also add to the current AssetManager as fallback
        AssetManager assets = getResources().getAssets();
        Method addAssetPath = AssetManager.class.getDeclaredMethod("addAssetPath", String.class);
        addAssetPath.setAccessible(true);
        addAssetPath.invoke(assets, dexPath);
    }

    private void launchTargetApplication() throws Exception {
        Object activityThread = getActivityThread();
        ClassLoader cl = getClassLoader();

        Class<?> appClass = cl.loadClass(TARGET_APP_CLASS);
        Application targetApp = (Application) appClass.newInstance();

        Method attach = Application.class.getDeclaredMethod("attach", Context.class);
        attach.setAccessible(true);
        attach.invoke(targetApp, getBaseContext());

        Field initAppField = activityThread.getClass().getDeclaredField("mInitialApplication");
        initAppField.setAccessible(true);
        initAppField.set(activityThread, targetApp);

        Field allAppsField = activityThread.getClass().getDeclaredField("mAllApplications");
        allAppsField.setAccessible(true);
        @SuppressWarnings("unchecked")
        ArrayList<Application> allApps = (ArrayList<Application>) allAppsField.get(activityThread);
        allApps.remove(this);
        allApps.add(targetApp);

        Field mPackagesField = activityThread.getClass().getDeclaredField("mPackages");
        mPackagesField.setAccessible(true);
        @SuppressWarnings("unchecked")
        Map<String, WeakReference<?>> packages =
                (Map<String, WeakReference<?>>) mPackagesField.get(activityThread);
        WeakReference<?> ref = packages.get(getPackageName());
        if (ref != null) {
            Object loadedApk = ref.get();
            if (loadedApk != null) {
                Field mAppField = loadedApk.getClass().getDeclaredField("mApplication");
                mAppField.setAccessible(true);
                mAppField.set(loadedApk, targetApp);
            }
        }

        getApplicationInfo().className = TARGET_APP_CLASS;
        targetApp.onCreate();
    }

    private Object getActivityThread() throws Exception {
        Class<?> atClass = Class.forName("android.app.ActivityThread");
        Method current = atClass.getDeclaredMethod("currentActivityThread");
        current.setAccessible(true);
        return current.invoke(null);
    }
}
