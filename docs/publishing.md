# Publishing

## A new version

1. Write what changed in `docs/releases/v1.2.0.md`. The app shows this text to people who update.
2. Run `scripts/set-version.sh 1.2.0`. It changes the app and both extensions.
3. Commit, then push a tag: `git tag v1.2.0 && git push origin main v1.2.0`

GitHub builds the app from that tag and publishes it ([release.yml](../.github/workflows/release.yml)). Everyone who has Downpour is offered it within a day. `scripts/release.sh` makes the same files on your own Mac.

Anyone can check that a file really was built from this source: `gh attestation verify Downpour.dmg -R useronezero/downpour`

## Opening without a warning

macOS only opens a downloaded app without questions if Apple has checked it. That takes a membership in the [Apple Developer Program](https://developer.apple.com/programs/). With one:

1. Create a "Developer ID Application" certificate in Xcode.
2. Store a login for Apple's checks: `xcrun notarytool store-credentials downpour`
3. Build with both: `SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=downpour scripts/release.sh`

The app updates itself to a version signed this way like to any other. After that, it only accepts versions signed by the same developer.

## Chrome Web Store

Listed there, the extension could be added with one click instead of through Developer mode.

1. Register as a developer (there is a one-time fee) at the [developer dashboard](https://chrome.google.com/webstore/devconsole).
2. Upload `Downpour-extension-Chrome.zip` from a release, after removing the `key` line from its `manifest.json`.
3. The store gives the extension a new ID. Add it to `extensionIDs` in `Sources/Downpour/BrowserLink.swift`, and publish a new version of the app. Until then, the app doesn't answer that extension.

The store doesn't allow extensions that download from YouTube, so the button has to be left out there first. `PRIVACY.md` serves as the privacy policy that the store asks for.

## Firefox

Regular Firefox only installs extensions that Mozilla has signed. That is free, and for an extension that isn't listed in their store it takes a few minutes.

1. Create an account and API keys at [addons.mozilla.org](https://addons.mozilla.org/developers/addon/api/key/).
2. Unpack `Downpour-extension-Firefox.xpi` from a release into a folder, and in it run: `npx web-ext sign --channel=unlisted --api-key=… --api-secret=…`
3. Save the result as `Extension-Firefox/signed/downpour.xpi`, and publish a new version. The app then offers it to every Firefox.
