package org.localcast.localst;

import java.net.Proxy;
import java.net.URL;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;
import javax.net.ssl.HttpsURLConnection;

public class SessionCheck {
    private static void check(boolean value) {
        if (!value) throw new AssertionError();
    }
    private static void encryptionError(String key, String input, String code) throws Exception {
        try {
            CastSession.encrypt(key, input);
            throw new AssertionError("Unexpected encryption success");
        } catch (CastSession.Failure e) {
            check(code.equals(e.code));
            check(!e.getMessage().contains(key) && !e.getMessage().contains(input));
        }
    }
    // Deterministic fixtures stand in for the Android JSON decoder. The real
    // session performs the TLS calls, retry decisions and status handling.
    private static CastSession.Presence fixture(String raw) {
        if (raw.equals("[]")) return CastSession.Presence.ABSENT;
        if (raw.equals("[{\"ssid\":\"Lab\",\"wpa_id\":0}]")) return CastSession.Presence.PRESENT;
        return CastSession.Presence.UNKNOWN;
    }
    private static void joinCase(CastSession session, String command, String expected,
            int attempts, long... pauses) throws Exception {
        List<Long> elapsed = new ArrayList<>();
        List<Integer> checks = new ArrayList<>();
        try {
            Map<String, Object> report = session.join(command, SessionCheck::fixture,
                    checks::add, elapsed::add);
            check(attempts == (int) report.get("attempts"));
            check(expected.equals((boolean)report.get("newlyListed") ? "listed" : "accepted"));
        } catch (CastSession.Failure e) {
            if (!expected.equals(e.code)) throw e;
        }
        check(elapsed.size() == pauses.length && checks.size() == pauses.length);
        for (int i = 0; i < pauses.length; i++) {
            check(elapsed.get(i) == pauses[i] && checks.get(i) == i + 1);
        }
    }
    private static void pairingChecks(CastSession session) throws Exception {
        String pin = session.fingerprint();
        String details = "eureka_info?options=detail&params=device_info";
        check(session.request(details, null).contains("Google Home Mini"));
        for (String op : List.of("bluetooth/connect", "bluetooth/scan", "bluetooth/bond",
                "bluetooth/status", "bluetooth/get_bonded", "bluetooth/discovery", details)) {
            try {
                session.request(op, "{}");
                throw new AssertionError("Unexpected operation allowed: " + op);
            } catch (IllegalArgumentException expected) { }
        }
        try {
            session.bluetoothDiscovery("stale", true, "local-test");
            throw new AssertionError("Stale device accepted");
        } catch (CastSession.Failure e) {
            check("identity".equals(e.code));
        }
        try {
            session.bluetoothDiscovery(pin, true, "local-test\r\nX-Other: value");
            throw new AssertionError("Multiline token accepted");
        } catch (CastSession.Failure e) {
            check("bluetooth_auth".equals(e.code));
        }
        try {
            session.bluetoothStatus("stale", null);
            throw new AssertionError("Status read on a different speaker allowed");
        } catch (CastSession.Failure e) {
            check("identity".equals(e.code));
        }
        check(session.bluetoothStatus(pin, null).contains("\"discovery_enabled\":false"));
        session.bluetoothDiscovery(pin, true, null);
        check(session.bluetoothStatus(pin, null).contains("\"discovery_enabled\":true"));
        session.bluetoothDiscovery(pin, false, null);
        check(session.bluetoothStatus(pin, null).contains("\"discovery_enabled\":false"));
        try {
            session.bluetoothStatus(pin, null);
            throw new AssertionError("Unauthorized status read accepted");
        } catch (CastSession.Failure e) {
            check(e.status == 403 && "bluetooth_auth".equals(e.code));
        }
        check(session.bluetoothStatus(pin, "local-test").contains("\"discovery_enabled\":true"));
        for (int status : new int[]{401, 403, 404}) {
            try {
                session.bluetoothDiscovery(pin, true, null);
                throw new AssertionError("Denied request accepted");
            } catch (CastSession.Failure e) {
                check(e.status == status);
                check((status == 404 ? "http" : "bluetooth_auth").equals(e.code));
            }
        }
        session.bluetoothDiscovery(pin, true, "local-test");
        session.bluetoothDiscovery(pin, false, "local-test");

        String mac = "02:1a:2B:3C:4D:5E";
        for (String invalid : new String[]{null, "", "02:12", "xx:xx:xx:xx:xx:xx", mac + "\"", mac + "\n"}) {
            try {
                session.bluetoothForget(pin, invalid, null);
                throw new AssertionError("Invalid address accepted");
            } catch (CastSession.Failure e) {
                check("invalid".equals(e.code));
            }
        }
        try {
            session.bluetoothForget("stale", mac, "local-test");
            throw new AssertionError("Removal on a different speaker allowed");
        } catch (CastSession.Failure e) {
            check("identity".equals(e.code));
        }
        check(session.bluetoothPaired(pin, null).contains(mac));
        session.bluetoothForget(pin, mac, null);
        check(session.bluetoothPaired(pin, null).equals("[]"));
        try {
            session.bluetoothPaired(pin, null);
            throw new AssertionError("Unauthorized list accepted");
        } catch (CastSession.Failure e) {
            check(e.status == 401 && "bluetooth_auth".equals(e.code));
        }
        check(session.bluetoothPaired(pin, "local-test").contains(mac));
        try {
            session.bluetoothForget(pin, mac, "expired");
            throw new AssertionError("Denied removal accepted");
        } catch (CastSession.Failure e) {
            check(e.status == 403 && "bluetooth_auth".equals(e.code));
            check(!e.getMessage().contains("expired"));
        }
        session.bluetoothForget(pin, mac, "local-test");
        check(session.bluetoothPaired(pin, "local-test").equals("[]"));
    }

    private static void regionChecks(CastSession session) throws Exception {
        for (String endpoint : List.of("supported_locales", "supported_timezones")) {
            try {
                session.request(endpoint, "{}");
                throw new AssertionError("Unexpected write to a supported list");
            } catch (IllegalArgumentException expected) { }
        }
        check(session.request("supported_locales", null).contains("it-IT"));
        check(session.request("supported_timezones", null).contains("Europe/Rome"));
        try {
            session.request("supported_locales", null);
            throw new AssertionError("Denied list accepted");
        } catch (CastSession.Failure e) {
            check(e.status == 403);
        }
        check(session.request("supported_timezones", null).equals("[]"));
        session.request("set_eureka_info", "{\"settings\":{\"locale\":\"it\",\"country_code\":\"IT\","
                + "\"timezone\":\"Europe/Rome\",\"time_format\":2}}");
    }

    // The test route below maps the session to a loopback-only fake device.
    private static void resetChecks(CastSession session) throws Exception {
        String pin = session.fingerprint();
        try {
            session.request("reboot", "{\"params\":\"fdr\"}");
            throw new AssertionError("Generic reboot accepted a factory reset");
        } catch (IllegalArgumentException expected) { }
        for (String[] target : new String[][]{{"10.0.0.2", pin}, {"10.0.0.1", "stale"}}) {
            try {
                session.factoryReset(target[0], target[1]);
                throw new AssertionError("Wrong reset target accepted");
            } catch (CastSession.Failure e) {
                check(e.code.equals("identity"));
            }
        }
        session.factoryReset("10.0.0.1", pin);
        try {
            session.factoryReset("10.0.0.1", pin);
            throw new AssertionError("Reset denial ignored");
        } catch (CastSession.Failure e) {
            check(e.status == 403 && e.code.equals("http"));
        }
        try {
            session.factoryReset("10.0.0.1", pin);
            throw new AssertionError("Lost reset reply treated as accepted");
        } catch (java.io.IOException expected) {
            check(!(expected instanceof CastSession.Failure));
        }
    }

    public static void main(String[] args) throws Exception {
        check(CastSession.localAddress("192.168.255.249"));
        check(CastSession.localAddress("172.31.0.2"));
        for (String invalid : new String[]{"127.0.0.1", "8.8.8.8", "192.168.0.999", "10.1.1.01",
                "10.1.1.1/user", "172.32.0.2", "localhost"}) check(!CastSession.localAddress(invalid));
        String password = "caffè \"🪴\" \\ ";
        for (String file : new String[]{"pkcs1", "spki"}) {
            String key = Files.readString(Path.of(file + ".pem"));
            String encoded = CastSession.encrypt(key, password);
            check(!encoded.contains("\n"));
            Files.writeString(Path.of(file + ".b64"), encoded);
        }
        encryptionError("invalid!", password, "key_base64");
        encryptionError("AQIDBAUG", password, "key_import");
        encryptionError(Files.readString(Path.of("pkcs1.pem")), "x".repeat(256), "input_size");
        AtomicInteger port = new AtomicInteger(Integer.parseInt(args[0]));
        CastSession session = new CastSession("10.0.0.1", url -> {
            check(url.getHost().equals("10.0.0.1") && url.getPort() == 8443);
            URL local = new URL("https://127.0.0.1:" + port.get() + url.getFile());
            return (HttpsURLConnection)local.openConnection(Proxy.NO_PROXY);
        });
        check(session.request("eureka_info", null).equals("{}"));
        check(session.fingerprint().equals(args[2]));
        session.request("scan_wifi", null);
        check(session.request("scan_results", null).equals("[]"));
        String command = "{\"ssid\":\"Lab\",\"wpa_auth\":7,\"wpa_cipher\":4,\"enc_passwd\":\""
                + Files.readString(Path.of("pkcs1.b64")) + "\"}";
        joinCase(session, command, "accepted", 1);
        joinCase(session, command, "http", 0);
        joinCase(session, command, "connect_unknown", 0);
        joinCase(session, command, "listed", 1, 1000);
        joinCase(session, command, "accepted", 2, 1000);
        joinCase(session, command, "accepted", 4, 1000, 2000, 4000);
        joinCase(session, command, "save_unknown", 4, 1000, 2000, 4000, 500);
        joinCase(session, command, "save_rejected", 1);
        joinCase(session, command, "save_rejected", 1);
        joinCase(session, command, "save_rejected", 1);
        joinCase(session, command, "accepted", 2, 1000);
        joinCase(session, command, "accepted", 2, 1000);
        joinCase(session, command, "listed", 4, 1000, 2000, 4000, 500);
        joinCase(session, command, "accepted", 2, 1000);
        session.request("set_eureka_info", "{\"name\":\"caffè\"}");
        session.request("assistant/set_night_mode_params",
                "{\"enabled\":true,\"do_not_disturb\":true,\"led_brightness\":0,\"volume\":0,"
                + "\"demo_to_user\":false,\"windows\":[{\"length_hours\":8,"
                + "\"days\":[0,1,2,3,4,5,6],\"start_hour\":22}]}");
        session.request("assistant/set_night_mode_params", "{\"enabled\":false}");
        session.request("configured_networks", null);
        session.request("forget_wifi", "{\"wpa_id\":5}");
        session.request("reboot", "{\"params\":\"now\"}");
        resetChecks(session);
        pairingChecks(session);
        regionChecks(session);
        // Change certificates at the verification read. No more saves may follow.
        try {
            session.join(command, SessionCheck::fixture, n -> port.set(Integer.parseInt(args[1])),
                    millis -> {});
            throw new AssertionError("Certificate change accepted");
        } catch (CastSession.Failure e) {
            if (!"identity".equals(e.code)) throw e;
        }
    }
}
