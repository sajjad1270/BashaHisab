# BashaHisab Android package (TWA)

This folder prepares a **Trusted Web Activity (TWA)** wrapper for the existing PWA at:

- App: https://sajjad1270.github.io/BashaHisab/
- Web manifest: https://sajjad1270.github.io/BashaHisab/manifest.webmanifest
- Android package ID: `com.sajjad1270.bashahisab`

The Android app will use the existing hosted app and Supabase project; it does not copy the ledger database into a second backend.

## Important: package ID and signing key

The package ID is intended to remain `com.sajjad1270.bashahisab`. **Choose/confirm it before publishing**; changing it after a Play Store release creates a different Android app.

Create a signing key once, keep it private, and back it up somewhere safe. Never commit `android.keystore`, its passwords, or any private key to GitHub. Losing the key can prevent you from updating a directly distributed APK.

Open PowerShell or Command Prompt in this folder and run:

```powershell
keytool -genkeypair -v -keystore android.keystore -alias bashahisab -keyalg RSA -keysize 2048 -validity 10000
```

Use a strong password and store it securely. The command prompts for the password and certificate details.

## Build a signed APK on Windows

Requirements:
- Node.js 18 or later
- JDK 17
- Android command-line tools / SDK (Bubblewrap can guide you through its first-time setup)

Install the pinned Bubblewrap CLI version:

```powershell
npm install --global @bubblewrap/cli@1.28.1
```

Then, from this `android` folder:

```powershell
bubblewrap doctor
bubblewrap update
bubblewrap build
```

On first use, Bubblewrap may ask to install/configure the JDK and Android SDK tools. Follow its prompts and accept the Android SDK licences. The build asks for the keystore password.

Expected outputs in this folder:
- `app-release-signed.apk` — install this on an Android phone for direct testing.
- `app-release-bundle.aab` — Android App Bundle for a future Play Console release.

The `build-android.bat` helper runs the update and build commands after checking the required tools and keystore.

## Critical: verify the website with Digital Asset Links

A TWA only opens fully in-app when Android verifies that the website and Android package belong together. The verification file must be served from the **origin root**:

`https://sajjad1270.github.io/.well-known/assetlinks.json`

It must **not** be placed at `/BashaHisab/.well-known/assetlinks.json`; Chrome looks at the origin-root path.

After creating the keystore, obtain its SHA-256 certificate fingerprint:

```powershell
keytool -list -v -keystore android.keystore -alias bashahisab
```

Use the SHA-256 fingerprint in this JSON (replace the example fingerprint):

```json
[
  {
    "relation": ["delegate_permission/common.handle_all_urls"],
    "target": {
      "namespace": "android_app",
      "package_name": "com.sajjad1270.bashahisab",
      "sha256_cert_fingerprints": [
        "REPLACE_WITH_THE_REAL_SHA256_FINGERPRINT"
      ]
    }
  }
]
```

The connected GitHub workspace currently exposes the `BashaHisab` project repository, but no root Pages repository named `sajjad1270.github.io`. To serve the file at the required URL, create/enable the user-site repository `sajjad1270.github.io` (or use another hosting setup for the same origin) and publish it at `/.well-known/assetlinks.json`.

Until this verification file is live and contains the **matching signing certificate**, Android may fall back to a Custom Tab that shows browser UI instead of a fully verified TWA.

If the app is later signed by Google Play App Signing, also add the Play **app-signing certificate** fingerprint to `assetlinks.json`; it can differ from the local upload key fingerprint.

## Safety notes

- No Supabase schema, auth, data, or existing IndexedDB files are changed by this Android wrapper setup.
- The APK is a shell around the current hosted PWA. Website updates continue to come from GitHub Pages.
- Test sign-in, expense save, offline queue, and reconnect sync in the APK before sharing it.
