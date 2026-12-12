import android.os.IBinder;
import android.system.Os;
import android.view.SurfaceControl;

import java.lang.reflect.Method;

// Run with app_process as the adb shell user, never as part of the model process.
public final class PanelPower {
    private static Class<?> displayApi() throws Exception {
        try {
            SurfaceControl.class.getMethod("getPhysicalDisplayIds");
            return SurfaceControl.class;
        } catch (NoSuchMethodException movedToSystemServer) {
            Class<?> factory = Class.forName("com.android.internal.os.ClassLoaderFactory");
            Method create = factory.getMethod("createClassLoader", String.class, String.class,
                    String.class, ClassLoader.class, int.class, boolean.class, String.class);
            ClassLoader server = (ClassLoader) create.invoke(null, System.getenv("SYSTEMSERVERCLASSPATH"),
                    null, null, ClassLoader.getSystemClassLoader(), 0, true, null);
            Class<?> api = server.loadClass("com.android.server.display.DisplayControl");
            Method load = Runtime.class.getDeclaredMethod("loadLibrary0", Class.class, String.class);
            load.setAccessible(true);
            load.invoke(Runtime.getRuntime(), api, "android_servers");
            return api;
        }
    }

    public static void main(String[] args) throws Exception {
        String result = "false";
        try {
            apply(args);
            result = "true";
        } catch (Exception | LinkageError failure) {
            failure.printStackTrace();
        }
        // Avoid running the system-server library's shutdown destructors in app_process.
        Os.execv("/system/bin/" + result, new String[] {result});
    }

    private static void apply(String[] args) throws Exception {
        if (args.length != 1 || !(args[0].equals("off") || args[0].equals("on") || args[0].equals("check"))) {
            throw new IllegalArgumentException("expected check, off or on");
        }
        Class<?> api = displayApi();
        long[] ids = (long[]) api.getMethod("getPhysicalDisplayIds").invoke(null);
        if (ids == null || ids.length != 1) {
            throw new IllegalStateException("expected a single physical display");
        }
        IBinder token = (IBinder) api.getMethod("getPhysicalDisplayToken", long.class).invoke(null, ids[0]);
        if (token == null) {
            throw new IllegalStateException("display unavailable");
        }
        Method set = SurfaceControl.class.getMethod("setDisplayPowerMode", IBinder.class, int.class);
        if (!args[0].equals("check")) {
            // SurfaceControl.POWER_MODE_OFF = 0, POWER_MODE_NORMAL = 2.
            set.invoke(null, token, args[0].equals("off") ? 0 : 2);
        }
    }
}
