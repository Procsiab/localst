package org.localcast.localst;

import java.nio.file.Files;
import java.nio.file.Path;
import java.security.InvalidKeyException;
import java.security.Key;
import java.security.KeyFactorySpi;
import java.security.PrivateKey;
import java.security.Provider;
import java.security.PublicKey;
import java.security.Security;
import java.security.spec.InvalidKeySpecException;
import java.security.spec.KeySpec;

/** JVM-only regression test for provider fallback. This file is outside the app. */
public final class ProviderCheck {
    // Model a last provider that handles keystore keys but cannot import public
    // specs. The system RSA provider is still first. No Android libraries needed.
    public static final class StoreOnly extends KeyFactorySpi {
        @Override protected PublicKey engineGeneratePublic(KeySpec spec)
                throws InvalidKeySpecException {
            throw new InvalidKeySpecException("Store-only test provider cannot import this key");
        }
        @Override protected PrivateKey engineGeneratePrivate(KeySpec spec)
                throws InvalidKeySpecException { throw new InvalidKeySpecException(); }
        @Override protected <T extends KeySpec> T engineGetKeySpec(Key key, Class<T> spec)
                throws InvalidKeySpecException { throw new InvalidKeySpecException(); }
        @Override protected Key engineTranslateKey(Key key)
                throws InvalidKeyException { throw new InvalidKeyException(); }
    }

    public static void main(String[] args) throws Exception {
        String pkcs1 = Files.readString(Path.of("pkcs1.pem"))
                .replace("-----BEGIN RSA PUBLIC KEY-----", "")
                .replace("-----END RSA PUBLIC KEY-----", "").replaceAll("\\s", "");
        String spki = Files.readString(Path.of("spki.pem"));
        final String sample = "Localst import check";
        CastSession.encrypt(pkcs1, sample);
        Provider last = new Provider("LocalstTestStore", "1.0", "Test only") {};
        last.put("KeyFactory.RSA", StoreOnly.class.getName());
        if (Security.addProvider(last) < 0) throw new AssertionError("Test provider unavailable");
        try {
            CastSession.encrypt(spki, sample);
            Files.writeString(Path.of("provider.b64"), CastSession.encrypt(pkcs1, sample));
        } finally {
            Security.removeProvider(last.getName());
        }
    }
}
