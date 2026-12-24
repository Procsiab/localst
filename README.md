# Localst - local de-googled Cast device provisioning

This app allows to set up a Cast device on a password-protected Wi-Fi, by building a steamy pile of slopware (AI-assisted coded app) on top of the handy hack implemented inside the Castanet script (the following is a fork, linked to the original: https://gist.github.com/DavidePrincipi/e2007b998bb66ea69a1ff7832af6c417); the API it is documented on this other project: https://github.com/rithvikvibhu/GHLocalApi

Tested on:
- the first generation Google Home Mini
- the 2019 Google Chromecast.

Like the script, the app contacts the IP you enter directly. You do not need Google Home, an account, a cloud service (nor Internet access) or a shell on the phone.

I tried to convince the LLM to produce code that follows Material design light and dark theming and uses the system accent colour, while providing fallback options for older Android versions down to 8.0

## Build

Use Flutter 3.41.0 as the reference SDK, JDK 17, Android SDK Platform 36 and Android platform tools. Run `flutter doctor -v` and resolve any Android toolchain errors. The phone needs Android 8.0 (API 26) or newer. This project targets API 36. First build requires internet access for build tools and packages.

From the extracted `localst` directory on Linux or macOS, with a USB debugging device connected and authorized, run

```bash
bash tool/build.sh
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

The build script writes a new localst-build-*.log file in the project directory each time. It checks all Dart files under lib and test and stops on analyzer errors, warnings or failed tests.

### Actually, how do I build this?

I will provide the same commands I ran inside a Fedora 45 "toolbox" container, from within the root directory of this project; an Android SDK install is assumed to be present at `~/.android/sdk` (change the path to match yours):

```bash
sudo dnf install -y git curl unzip zip tar xz mesa-libGLU android-tools python3 openssl which
sudo rpm --import https://yum.corretto.aws/corretto.key
sudo curl -fL https://yum.corretto.aws/corretto.repo -o /etc/yum.repos.d/corretto.repo
sudo dnf install -y java-21-amazon-corretto-devel

export JAVA_HOME="$(rpm -ql java-21-amazon-corretto-devel | sed -n 's|/bin/javac$||p' | head -1)"
export PATH="$JAVA_HOME/bin:$PATH"

mkdir dev
git clone --depth 1 --branch 3.41.0 https://github.com/flutter/flutter.git "./dev/flutter"
export PATH="$PWD/dev/flutter/bin:$PATH"
flutter --version
flutter config --jdk-dir="$JAVA_HOME"
flutter precache --android

export ANDROID_HOME="$HOME/.android/sdk"
export PATH="$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH"
sdkmanager --install "platform-tools" "platforms;android-36" "build-tools;35.0.0" "build-tools;36.0.0"
sdkmanager --licenses
flutter config --android-sdk "$ANDROID_HOME"
flutter doctor -v

python3 tool/check_native.py
bash tool/build.sh
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

## Security and protocol details

The first TLS certificate is accepted without independent authentication, much like the script's initial `curl --insecure`. A device impersonator on that first connection could supply its own RSA key and recover the password. Use only a trusted setup path. The app pins the leaf certificate SHA-256 fingerprint in memory for that session, disables redirects, and opens connections through the selected Android Wi-Fi or Ethernet network. It never sets a process-wide TLS exception.

The password goes to the local Java encryption routine through a Flutter method channel. The app clears the password field on submission, does not write credentials to storage or logs, and requests Android screenshot protection. Managed strings and keyboard software may retain temporary copies. The provisioned device itself stores the credentials when setup succeeds. The full device information view may contain private identifiers.

| Google Home local API request | Behavior |
| --- | --- |
| GET `eureka_info` | Read `public_key`. Accept base64 or PEM RSA PKCS#1 and SubjectPublicKeyInfo encodings. |
| POST `scan_wifi`, GET `scan_results` | Send an empty POST, wait 20 seconds, then obtain the SSID, `wpa_auth` and `wpa_cipher`. |
| POST `connect_wifi` | Use UTF-8 bytes without a newline, RSA PKCS#1 v1.5 encryption and single-line base64 for `enc_passwd`. Serialize with Dart JSON encoding. |
| POST `save_wifi` | Immediately after a 2xx connect response, send `{"keep_hotspot_until_connected":true}` on the same worker. |
| Optional operations | POST `set_eureka_info`, POST `assistant/set_night_mode_params`, GET `configured_networks`, POST `forget_wifi`, POST `reboot`. |

The Java worker checks HTTP status. It does not interpret any vendor-specific error inside a successful POST response. The app does not perform Google account linking, Assistant enrollment or service activation.

## Tests

Run `python3 tool/check_native.py` with Python 3, OpenSSL 3 and a full JDK 17 or 21. It generates short-lived test keys in a temporary directory, compiles the production CastSession class and checks 14 HTTPS requests on loopback. It verifies TLS 1.2, certificate change rejection, request ordering, a denied connection, a dropped reply, save failure, both public key formats and byte-for-byte UTF-8 interoperability. It does not contact a Cast device.
