package org.localcast.localst;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpRetryException;
import java.net.InetAddress;
import java.net.Socket;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.security.ProviderException;
import java.security.cert.CertificateException;
import java.security.cert.X509Certificate;
import java.security.spec.InvalidKeySpecException;
import java.security.spec.X509EncodedKeySpec;
import java.security.KeyFactory;
import java.security.PublicKey;
import java.util.Arrays;
import java.util.Base64;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.function.IntConsumer;
import java.util.function.Function;
import javax.crypto.Cipher;
import javax.crypto.IllegalBlockSizeException;
import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLHandshakeException;
import javax.net.ssl.SSLPeerUnverifiedException;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.SSLSocketFactory;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509TrustManager;

/** One explicitly selected device, one route and one certificate per session.
 * Called serially on a worker thread. No process-wide TLS changes. */
final class CastSession {
    interface Route {
        HttpsURLConnection open(URL url) throws IOException;
    }
    static final class Failure extends IOException {
        final String code;
        final int status;
        Failure(String code, String message) { this(code, message, 0); }
        Failure(String code, String message, int status) {
            super(message);
            this.code = code;
            this.status = status;
        }
    }

    private final String host;
    private final Route route;
    private final FirstContact trust = new FirstContact();
    private final SSLSocketFactory sockets;

    static boolean localAddress(String ip) {
        if (ip == null || !ip.matches("(0|[1-9][0-9]{0,2})(\\.(0|[1-9][0-9]{0,2})){3}")) return false;
        String[] parts = ip.split("\\.");
        for (String part : parts) if (Integer.parseInt(part) > 255) return false;
        int a = Integer.parseInt(parts[0]), b = Integer.parseInt(parts[1]);
        return a == 10 || (a == 172 && b >= 16 && b <= 31)
                || (a == 192 && b == 168) || (a == 169 && b == 254);
    }

    CastSession(String ip, Route route) throws GeneralSecurityException {
        if (!localAddress(ip)) throw new IllegalArgumentException("Invalid local IPv4 address");
        this.host = ip;
        this.route = route;
        SSLContext context = SSLContext.getInstance("TLS");
        context.init(null, new TrustManager[]{trust}, null);
        sockets = new Tls12(context.getSocketFactory());
    }

    String fingerprint() { return trust.fingerprint(); }

    String request(String operation, String body) throws IOException {
        final String path;
        boolean post = body != null;
        switch (operation) {
            case "supported_locales": case "supported_timezones":
                if (post) throw new IllegalArgumentException();
                // Optional settings lists. Keep their timeouts local to these two reads.
                return exchange(operation, false, null, 1500, 2500);
            case "eureka_info": case "scan_results": case "configured_networks":
            case "eureka_info?options=detail&params=device_info":
                if (post) throw new IllegalArgumentException();
                path = operation;
                break;
            case "scan_wifi":
                if (post) throw new IllegalArgumentException();
                post = true;
                path = operation;
                break;
            case "reboot":
                // Ordinary reboot must never accept a reset payload.
                if (!"{\"params\":\"now\"}".equals(body)) throw new IllegalArgumentException();
                return exchange("reboot", true, body);
            case "set_eureka_info": case "assistant/set_night_mode_params":
            case "forget_wifi":
                if (!post) throw new IllegalArgumentException();
                path = operation;
                break;
            default: throw new IllegalArgumentException("Unknown setup operation");
        }
        return exchange(path, post, body);
    }

    void factoryReset(String expectedHost, String expectedPin) throws IOException {
        if (!host.equals(expectedHost) || !fingerprint().equals(expectedPin)) {
            throw new Failure("identity", "The selected device changed. Check its address again.");
        }
        try {
            // A reset may drop the connection. Never resend this command.
            exchange("reboot", true, "{\"params\":\"fdr\"}");
        } catch (Failure e) {
            if (e.status == 0) throw e;
            String hint = e.status == 401 || e.status == 403
                    ? " This firmware may require authorization or a physical reset." : "";
            throw new Failure("http", "Factory reset returned HTTP " + e.status + "." + hint, e.status);
        }
    }

    private static final String STATUS = "bluetooth/status";
    private static final String DISCOVERY = "bluetooth/discovery";
    private static final String PAIRED = "bluetooth/get_bonded";
    private static final String BOND = "bluetooth/bond";

    String bluetoothStatus(String expectedPin, String token) throws IOException {
        return bluetooth(expectedPin, STATUS, null, token);
    }

    void bluetoothDiscovery(String expectedPin, boolean enabled, String token) throws IOException {
        bluetooth(expectedPin, DISCOVERY, "{\"enable_discovery\":" + enabled + "}", token);
    }

    String bluetoothPaired(String expectedPin, String token) throws IOException {
        return bluetooth(expectedPin, PAIRED, null, token);
    }

    void bluetoothForget(String expectedPin, String macAddress, String token) throws IOException {
        if (macAddress == null || !macAddress.matches("(?i)[0-9a-f]{2}(:[0-9a-f]{2}){5}")) {
            throw new Failure("invalid", "Invalid Bluetooth address. Refresh the list.");
        }
        bluetooth(expectedPin, BOND, "{\"mac_address\":\"" + macAddress + "\",\"bond\":false}", token);
    }

    // Bluetooth commands are separate from request() and join(). The channel
    // supplies neither an arbitrary URL nor a raw Bluetooth command body.
    private String bluetooth(String expectedPin, String path, String body, String token)
            throws IOException {
        if (!fingerprint().equals(expectedPin)) throw certificateError();
        if (token != null && !token.matches("[!-~]{1,8192}")) {
            throw new Failure("bluetooth_auth", "Enter a single local authorization token.");
        }
        try {
            return exchange(path, body != null, body, 8000, 12000, token);
        } catch (Failure e) {
            if (e.status != 401 && e.status != 403) throw e;
            throw new Failure("bluetooth_auth", "The speaker denied Bluetooth access (HTTP "
                    + e.status + "). It may require a valid local authorization token.", e.status);
        }
    }

    enum Presence { ABSENT, PRESENT, UNKNOWN }
    interface Pause { void waitFor(long millis) throws InterruptedException; }
    private static final long[] RETRY_DELAYS = {1000, 2000, 4000};
    private static final String SAVE_BODY = "{\"keep_hotspot_until_connected\":true}";

    // Capture the baseline before connect. Never put a read or a delay between
    // connect and the first save, even on a setup hotspot that might go away.
    Map<String, Object> join(String encryptedJson, Function<String, Presence> lookup,
            IntConsumer retry, Pause pause) throws IOException {
        Presence before = inspectSaved(lookup);
        try {
            exchange("connect_wifi", true, encryptedJson);
        } catch (Failure e) {
            throw e;
        } catch (IOException e) {
            if (trust.changed) throw certificateError();
            throw new Failure("connect_unknown",
                "No reply to connect. Save was not sent. Check the device on both networks before retrying.");
        }

        for (int attempt = 1; ; attempt++) {
            try {
                exchange("save_wifi", true, SAVE_BODY, 3000, 6000);
                return savedResult(attempt, false);
            } catch (IOException e) {
                checkIdentity(e);
                if (e instanceof Failure) {
                    int status = ((Failure)e).status;
                    if (status != 408 && status != 500 && status != 502
                            && status != 503 && status != 504) {
                        throw new Failure("save_rejected", "Save attempt " + attempt
                            + " was rejected. " + e.getMessage() + " No more requests will be sent.");
                    }
                }
            }

            // Give the device time to finish writing, then verify before any
            // repeat. A pre-existing SSID cannot prove a password update.
            boolean last = attempt > RETRY_DELAYS.length;
            retry.accept(attempt);
            try {
                pause.waitFor(last ? 500 : RETRY_DELAYS[attempt - 1]);
            } catch (InterruptedException stopped) {
                Thread.currentThread().interrupt();
                throw new Failure("save_unknown", "Saving was interrupted. Check Saved networks.");
            }
            Presence after = inspectSaved(lookup);
            if (before == Presence.ABSENT && after == Presence.PRESENT) {
                return savedResult(attempt, true);
            }
            if (last || Thread.currentThread().isInterrupted()) {
                String detail;
                if (after == Presence.PRESENT) {
                    detail = "The network is listed, but the password update could not be verified.";
                } else if (after == Presence.ABSENT) {
                    detail = "The selected network was missing from the last saved list.";
                } else {
                    detail = "The saved list could not confirm the selected network.";
                }
                throw new Failure("save_unknown", "Save unconfirmed after " + attempt
                    + " attempts. " + detail);
            }
        }
    }

    private Presence inspectSaved(Function<String, Presence> lookup) throws Failure {
        try {
            return lookup.apply(exchange("configured_networks", false, null, 2000, 2500));
        } catch (IOException e) {
            checkIdentity(e);
            // Some firmware does not expose this optional endpoint.
            return Presence.UNKNOWN;
        }
    }

    private void checkIdentity(IOException e) throws Failure {
        if (trust.changed) throw certificateError();
        if (e instanceof Failure && "identity".equals(((Failure)e).code)) throw (Failure)e;
        if (e instanceof SSLHandshakeException || e instanceof SSLPeerUnverifiedException) {
            throw new Failure("tls", "TLS verification failed. Check the device before continuing.");
        }
    }

    private static Map<String, Object> savedResult(int attempts, boolean newlyListed) {
        Map<String, Object> result = new HashMap<>();
        result.put("attempts", attempts);
        result.put("newlyListed", newlyListed);
        return result;
    }

    private Failure certificateError() {
        return new Failure("identity", "The device certificate changed. Stop and verify the device and network.");
    }

    private String exchange(String path, boolean post, String body) throws IOException {
        return exchange(path, post, body, 8000, 12000);
    }

    private String exchange(String path, boolean post, String body,
            int connectTimeout, int readTimeout) throws IOException {
        return exchange(path, post, body, connectTimeout, readTimeout, null);
    }

    private String exchange(String path, boolean post, String body,
            int connectTimeout, int readTimeout, String bluetoothToken) throws IOException {
        if (trust.changed) throw certificateError();
        HttpsURLConnection c = route.open(new URL("https://" + host + ":8443/setup/" + path));
        try {
            c.setSSLSocketFactory(sockets);
            // The local certificate typically does not name this IP. The
            // session trust manager enforces continuity before any HTTP data.
            c.setHostnameVerifier((name, session) -> host.equals(name));
            c.setInstanceFollowRedirects(false);
            c.setUseCaches(false);
            c.setConnectTimeout(connectTimeout);
            c.setReadTimeout(readTimeout);
            c.setRequestMethod(post ? "POST" : "GET");
            c.setRequestProperty("Connection", "close");
            c.setRequestProperty("Accept-Encoding", "identity");
            if (bluetoothToken != null && (post ? DISCOVERY.equals(path) || BOND.equals(path)
                    : PAIRED.equals(path) || STATUS.equals(path))) {
                c.setRequestProperty("cast-local-authorization-token", bluetoothToken);
            }
            if (post) {
                byte[] bytes = body == null ? new byte[0] : body.getBytes(StandardCharsets.UTF_8);
                if (body != null) c.setRequestProperty("Content-Type", "application/json");
                c.setDoOutput(true);
                c.setFixedLengthStreamingMode(bytes.length);
                try (OutputStream out = c.getOutputStream()) { out.write(bytes); }
            }
            int status;
            try {
                status = c.getResponseCode();
            } catch (HttpRetryException e) {
                // A fixed-length POST may report auth or redirects via an
                // exception. Preserve the HTTP status so it cannot be retried.
                status = e.responseCode();
            }
            if (status < 0) throw new IOException("Missing response");
            if (status < 200 || status >= 300) {
                String hint = status == 401 || status == 403
                    ? " This firmware may require authorization or setup mode." : "";
                throw new Failure("http", path + " returned HTTP " + status + "." + hint, status);
            }
            // Avoid waiting for a body when the hotspot may disappear.
            if (post) return "";
            try (InputStream in = c.getInputStream()) {
                ByteArrayOutputStream buffer = new ByteArrayOutputStream();
                byte[] chunk = new byte[8192];
                int n;
                while ((n = in.read(chunk)) != -1) {
                    if (buffer.size() + n > 1024 * 1024)
                        throw new Failure("data", "Device response exceeds 1 MiB.");
                    buffer.write(chunk, 0, n);
                }
                return new String(buffer.toByteArray(), StandardCharsets.UTF_8);
            }
        } catch (IOException e) {
            if (trust.changed) throw certificateError();
            throw e;
        } finally {
            c.disconnect();
        }
    }

    // Only the device-provided public key is used. JCA handles RSA and padding.
    static String encrypt(String publicKey, String password) throws Failure {
        if (password == null || password.isEmpty())
            throw new Failure("password", "Enter a Wi-Fi password.");
        if (publicKey == null || publicKey.isEmpty() || publicKey.length() > 16384)
            throw new Failure("key_size", "[KEY_SIZE] Missing or oversized device key.");
        String key = publicKey.replaceAll("-----(BEGIN|END) (RSA )?PUBLIC KEY-----|\\s", "");
        byte[] der;
        try { der = Base64.getDecoder().decode(key); }
        catch (IllegalArgumentException ex) {
            throw new Failure("key_base64", "[KEY_BASE64] Cannot decode the device public key.");
        }
        String stage = "KEY_IMPORT";
        try {
            PublicKey rsa = importPublicKey(der);
            stage = "CIPHER_LOOKUP";
            Cipher cipher = Cipher.getInstance("RSA/ECB/PKCS1Padding");
            stage = "CIPHER_INIT";
            cipher.init(Cipher.ENCRYPT_MODE, rsa);
            stage = "ENCRYPT";
            byte[] bytes = password.getBytes(StandardCharsets.UTF_8);
            try { return Base64.getEncoder().encodeToString(cipher.doFinal(bytes)); }
            finally { Arrays.fill(bytes, (byte)0); }
        } catch (IllegalBlockSizeException ex) {
            throw new Failure("input_size", "[INPUT_SIZE] RSA rejected the input size. No Wi-Fi request was sent.");
        } catch (GeneralSecurityException | ProviderException ex) {
            // Return the stage and class only. Provider messages may contain key material.
            throw new Failure(stage.toLowerCase(Locale.ROOT), "[" + stage + "] "
                + ex.getClass().getSimpleName() + ". Local encryption failed. No Wi-Fi request was sent.");
        }
    }

    private static PublicKey importPublicKey(byte[] der) throws GeneralSecurityException {
        try {
            return importSpki(der);
        } catch (InvalidKeySpecException ex) {
            // The script's RSA PUBLIC KEY is PKCS#1. Enclose it in the
            // SubjectPublicKeyInfo structure required by X509EncodedKeySpec.
            byte[] identifier = {0x30, 13, 6, 9, 0x2a, (byte)0x86, 0x48, (byte)0x86,
                (byte)0xf7, 0x0d, 1, 1, 1, 5, 0};
            byte[] bits = field(3, new byte[]{0}, der);
            return importSpki(field(0x30, identifier, bits));
        }
    }

    private static PublicKey importSpki(byte[] encoded) throws GeneralSecurityException {
        // A failed generatePublic can leave a KeyFactory on a keystore-only
        // provider. Start provider selection afresh for each encoding attempt.
        return KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(encoded));
    }

    private static byte[] field(int tag, byte[] prefix, byte[] payload) {
        int n = prefix.length + payload.length;
        ByteArrayOutputStream out = new ByteArrayOutputStream(n + 4);
        out.write(tag);
        if (n < 128) out.write(n);
        else if (n < 256) { out.write(0x81); out.write(n); }
        else { out.write(0x82); out.write(n >> 8); out.write(n); }
        out.write(prefix, 0, prefix.length);
        out.write(payload, 0, payload.length);
        return out.toByteArray();
    }

    private static final class FirstContact implements X509TrustManager {
        private byte[] pin;
        volatile boolean changed;
        public X509Certificate[] getAcceptedIssuers() { return new X509Certificate[0]; }
        public void checkClientTrusted(X509Certificate[] chain, String auth) throws CertificateException {
            throw new CertificateException();
        }
        public synchronized void checkServerTrusted(X509Certificate[] chain, String auth)
                throws CertificateException {
            if (chain == null || chain.length == 0) throw new CertificateException();
            byte[] digest;
            try { digest = MessageDigest.getInstance("SHA-256").digest(chain[0].getEncoded()); }
            catch (GeneralSecurityException ex) { throw new CertificateException(ex); }
            if (pin == null) pin = digest;
            if (changed || !MessageDigest.isEqual(pin, digest)) {
                changed = true;
                throw new CertificateException("Certificate changed");
            }
        }
        synchronized String fingerprint() {
            if (pin == null) throw new IllegalStateException();
            StringBuilder result = new StringBuilder();
            for (byte b : pin) result.append(String.format(Locale.ROOT, "%02X", b & 255));
            return result.toString();
        }
    }

    private static final class Tls12 extends SSLSocketFactory {
        private final SSLSocketFactory base;
        Tls12(SSLSocketFactory base) { this.base = base; }
        private Socket restrict(Socket socket) {
            ((SSLSocket)socket).setEnabledProtocols(new String[]{"TLSv1.2"});
            return socket;
        }
        public String[] getDefaultCipherSuites() { return base.getDefaultCipherSuites(); }
        public String[] getSupportedCipherSuites() { return base.getSupportedCipherSuites(); }
        public Socket createSocket() throws IOException { return restrict(base.createSocket()); }
        public Socket createSocket(Socket s, String h, int p, boolean close) throws IOException {
            return restrict(base.createSocket(s, h, p, close));
        }
        public Socket createSocket(String h, int p) throws IOException {
            return restrict(base.createSocket(h, p));
        }
        public Socket createSocket(InetAddress h, int p) throws IOException {
            return restrict(base.createSocket(h, p));
        }
        public Socket createSocket(String h, int p, InetAddress a, int b) throws IOException {
            return restrict(base.createSocket(h, p, a, b));
        }
        public Socket createSocket(InetAddress h, int p, InetAddress a, int b) throws IOException {
            return restrict(base.createSocket(h, p, a, b));
        }
    }
}
