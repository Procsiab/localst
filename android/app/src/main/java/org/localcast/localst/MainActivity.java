package org.localcast.localst;

import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.RouteInfo;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.WindowManager;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.io.IOException;
import java.net.InetAddress;
import java.net.Proxy;
import java.security.GeneralSecurityException;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLException;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

public final class MainActivity extends FlutterActivity {
    private static final String LAN = "android.permission.ACCESS_LOCAL_NETWORK";
    private static final int REQUEST_LAN = 310;
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private MethodChannel channel;
    private MethodChannel appearance;
    private Runnable pending;
    private CastSession device;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
    }

    @Override public void configureFlutterEngine(FlutterEngine engine) {
        super.configureFlutterEngine(engine);
        appearance = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), "org.localcast/appearance");
        appearance.setMethodCallHandler((call, result) -> {
            if (!"palette".equals(call.method)) {
                result.notImplemented();
                return;
            }
            try {
                result.success(systemPalette());
            } catch (android.content.res.Resources.NotFoundException e) {
                // Allow Flutter to use its default if a vendor lacks these resources.
                result.success(null);
            }
        });
        channel = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), "org.localcast/setup");
        channel.setMethodCallHandler((call, result) -> {
            if ("wifiSettings".equals(call.method)) {
                try {
                    startActivity(new Intent(Settings.ACTION_WIFI_SETTINGS));
                    result.success(null);
                } catch (RuntimeException e) {
                    result.error("settings", "Open Wi-Fi settings manually.", null);
                }
                return;
            }
            if ("open".equals(call.method) && Build.VERSION.SDK_INT >= 37
                    && getApplicationInfo().targetSdkVersion >= 37
                    && checkSelfPermission(LAN) != PackageManager.PERMISSION_GRANTED) {
                if (pending != null) {
                    result.error("busy", "Permission request already active.", null);
                    return;
                }
                pending = () -> {
                    if (checkSelfPermission(LAN) == PackageManager.PERMISSION_GRANTED) submit(call, result);
                    else result.error("permission", "Allow local network access in app settings.", null);
                };
                requestPermissions(new String[]{LAN}, REQUEST_LAN);
                return;
            }
            submit(call, result);
        });
    }

    // Read the system's chosen colors. No wallpaper access or storage is needed.
    private Map<String, Integer> systemPalette() {
        Map<String, Integer> palette = new HashMap<>();
        if (Build.VERSION.SDK_INT >= 34) {
            palette.put("lightPrimary", getColor(android.R.color.system_primary_light));
            palette.put("lightOnPrimary", getColor(android.R.color.system_on_primary_light));
            palette.put("lightContainer", getColor(android.R.color.system_primary_container_light));
            palette.put("lightOnContainer", getColor(android.R.color.system_on_primary_container_light));
            palette.put("darkPrimary", getColor(android.R.color.system_primary_dark));
            palette.put("darkOnPrimary", getColor(android.R.color.system_on_primary_dark));
            palette.put("darkContainer", getColor(android.R.color.system_primary_container_dark));
            palette.put("darkOnContainer", getColor(android.R.color.system_on_primary_container_dark));
        } else if (Build.VERSION.SDK_INT >= 31) {
            // Android 12 and 13 expose the tonal scales before named roles.
            palette.put("lightPrimary", getColor(android.R.color.system_accent1_600));
            palette.put("lightOnPrimary", getColor(android.R.color.system_accent1_0));
            palette.put("lightContainer", getColor(android.R.color.system_accent1_100));
            palette.put("lightOnContainer", getColor(android.R.color.system_accent1_900));
            palette.put("darkPrimary", getColor(android.R.color.system_accent1_200));
            palette.put("darkOnPrimary", getColor(android.R.color.system_accent1_800));
            palette.put("darkContainer", getColor(android.R.color.system_accent1_700));
            palette.put("darkOnContainer", getColor(android.R.color.system_accent1_100));
        } else {
            TypedValue accent = new TypedValue();
            if (getTheme().resolveAttribute(android.R.attr.colorAccent, accent, true)) {
                if (accent.resourceId != 0) {
                    palette.put("seed", getColor(accent.resourceId));
                } else if (accent.type >= TypedValue.TYPE_FIRST_COLOR_INT
                        && accent.type <= TypedValue.TYPE_LAST_COLOR_INT) {
                    palette.put("seed", accent.data);
                }
            }
        }
        return palette;
    }

    @Override public void onRequestPermissionsResult(int code, String[] names, int[] grants) {
        super.onRequestPermissionsResult(code, names, grants);
        if (code == REQUEST_LAN && pending != null) {
            Runnable action = pending;
            pending = null;
            action.run();
        }
    }

    private void submit(MethodCall call, MethodChannel.Result result) {
        worker.execute(() -> {
            try {
                Object value = execute(call);
                runOnUiThread(() -> { if (!isDestroyed()) result.success(value); });
            } catch (CastSession.Failure e) {
                fail(result, e.code, e.getMessage());
            } catch (SSLException e) {
                fail(result, "tls", "TLS 1.2 failed. Check this device and its setup mode.");
            } catch (IOException e) {
                fail(result, "network", "No reply. Check the IP, stay on the local Wi-Fi and try again.");
            } catch (GeneralSecurityException e) {
                fail(result, "tls", "[TLS_INIT] Could not initialize the local TLS session.");
            } catch (SecurityException e) {
                fail(result, "permission", "Check local network permissions for Localst.");
            } catch (RuntimeException e) {
                fail(result, "invalid", "Cannot process this request. Reconnect to the device.");
            }
        });
    }

    private void fail(MethodChannel.Result result, String code, String text) {
        runOnUiThread(() -> { if (!isDestroyed()) result.error(code, text, null); });
    }

    private Object execute(MethodCall call) throws IOException, GeneralSecurityException {
        if ("close".equals(call.method)) {
            device = null;
            return null;
        }
        if ("open".equals(call.method)) {
            device = null;
            String ip = call.argument("ip");
            if (!CastSession.localAddress(ip)) throw new IllegalArgumentException();
            Network route = chooseNetwork(InetAddress.getByName(ip));
            CastSession next = new CastSession(ip,
                url -> (HttpsURLConnection)route.openConnection(url, Proxy.NO_PROXY));
            Map<String, String> response = new HashMap<>();
            response.put("info", next.request("eureka_info", null));
            response.put("fingerprint", next.fingerprint());
            device = next;
            return response;
        }
        if (device == null) throw new CastSession.Failure("closed", "Check the device IP first.");
        switch (call.method) {
            case "regionLabels": return regionLabels(call.argument("tags"));
            case "request": return device.request(call.argument("operation"), call.argument("body"));
            case "factoryReset":
                device.factoryReset(call.argument("ip"), call.argument("fingerprint"));
                return null;
            case "bluetoothStatus":
                return device.bluetoothStatus(call.argument("fingerprint"), call.argument("token"));
            case "bluetoothDiscovery":
                device.bluetoothDiscovery(call.argument("fingerprint"), call.argument("enabled"),
                        call.argument("token"));
                return null;
            case "bluetoothPaired":
                return device.bluetoothPaired(call.argument("fingerprint"), call.argument("token"));
            case "bluetoothForget":
                device.bluetoothForget(call.argument("fingerprint"), call.argument("macAddress"),
                        call.argument("token"));
                return null;
            case "encrypt": return CastSession.encrypt(call.argument("key"), call.argument("password"));
            case "join":
                String body = call.argument("body");
                try {
                    JSONObject target = new JSONObject(body);
                    String ssid = target.getString("ssid");
                    int auth = target.getInt("wpa_auth");
                    int cipher = target.getInt("wpa_cipher");
                    return device.join(body, raw -> containsNetwork(raw, ssid, auth, cipher),
                        this::saveProgress, Thread::sleep);
                } catch (JSONException badCommand) {
                    throw new CastSession.Failure("invalid", "The selected Wi-Fi network is incomplete.");
                }
            default: throw new IllegalArgumentException();
        }
    }

    // Offline names for just the locale tags advertised by this device.
    static Map<String, String> regionLabels(List<String> tags) {
        Map<String, String> names = new HashMap<>();
        for (String tag : tags) {
            Locale locale = Locale.forLanguageTag(tag);
            names.put(tag, locale.getDisplayName());
            if (!locale.getCountry().isEmpty()) {
                names.put("country:" + locale.getCountry(), locale.getDisplayCountry());
            }
        }
        return names;
    }

    private void saveProgress(int attempt) {
        runOnUiThread(() -> {
            if (channel != null && !isDestroyed()) channel.invokeMethod("saveProgress", attempt);
        });
    }

    static CastSession.Presence containsNetwork(String raw, String ssid, int auth, int cipher) {
        CastSession.Presence verdict = CastSession.Presence.ABSENT;
        try {
            JSONArray entries = new JSONArray(raw);
            for (int i = 0; i < entries.length(); i++) {
                JSONObject entry = entries.optJSONObject(i);
                if (entry == null || !(entry.opt("ssid") instanceof String)) {
                    verdict = CastSession.Presence.UNKNOWN;
                    continue;
                }
                if (!ssid.equals(entry.opt("ssid"))) continue;
                // Firmware can omit the security fields. Never count an
                // explicitly different profile as evidence for this save.
                if ((!entry.has("wpa_auth") || Integer.toString(auth).equals(entry.optString("wpa_auth")))
                        && (!entry.has("wpa_cipher") || Integer.toString(cipher).equals(entry.optString("wpa_cipher")))) {
                    return CastSession.Presence.PRESENT;
                }
                verdict = CastSession.Presence.UNKNOWN;
            }
            return verdict;
        } catch (JSONException malformed) {
            return CastSession.Presence.UNKNOWN;
        }
    }

    // One foreground snapshot per user-initiated session. A setup AP can lack
    // internet access even when cellular data is the Android default.
    @SuppressWarnings("deprecation")
    private Network chooseNetwork(InetAddress ip) throws IOException {
        ConnectivityManager manager = (ConnectivityManager)getSystemService(Context.CONNECTIVITY_SERVICE);
        Network best = null;
        int score = -1;
        for (Network network : manager.getAllNetworks()) {
            NetworkCapabilities caps = manager.getNetworkCapabilities(network);
            if (caps == null || caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                    || (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                    && !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))) continue;
            LinkProperties props = manager.getLinkProperties(network);
            if (props == null) continue;
            for (RouteInfo route : props.getRoutes()) {
                if (!route.matches(ip)) continue;
                int weight = 2 * route.getDestination().getPrefixLength()
                        + (network.equals(manager.getActiveNetwork()) ? 1 : 0);
                if (weight > score) { best = network; score = weight; }
            }
        }
        if (best == null) throw new CastSession.Failure("route",
            "Join the device hotspot or connect to its LAN, then check the IP again.");
        return best;
    }

    @Override protected void onDestroy() {
        if (appearance != null) appearance.setMethodCallHandler(null);
        if (channel != null) channel.setMethodCallHandler(null);
        pending = null;
        worker.shutdownNow();
        super.onDestroy();
    }
}
