# Publishing

## A new version

1. Run `scripts/get-engine.sh --newest`. The video engine inside the app has to be recent, because sites like YouTube change often. The app renews it by itself later on.
2. Write what changed in `docs/releases/v1.2.0.md`. The app shows this text to people who update.
3. Run `scripts/set-version.sh 1.2.0`. It changes the app and both extensions.
4. Commit and push: `git push origin main`
5. Then push a tag: `git tag v1.2.0 && git push origin v1.2.0`

Wait until the [tests](../.github/workflows/test.yml) for `main` are green before you push the tag. GitHub then tests the app once more (without the browsers), builds it from that tag and publishes it ([release.yml](../.github/workflows/release.yml)). Everyone who has Downpour is offered it within a day. `SOURCES=yes scripts/release.sh` makes the same files on your own Mac.

A release also contains the source of yt-dlp and of mutagen, a part of it (`yt-dlp-source.tar.gz` and `mutagen-source.tar.gz`). Their license, the GPL, asks for that: whoever gets the app must be able to get the source of these from the same place. So keep them there for as long as the app is there, and if you hand the app to people in another way, add them.

Anyone can check that a file really was built from this source: `gh attestation verify Downpour.dmg -R useronezero/downpour`

## Opening without a warning

macOS only opens a downloaded app without questions if Apple has checked it. That takes a membership in the [Apple Developer Program](https://developer.apple.com/programs/). With one:

1. Create a "Developer ID Application" certificate in Xcode.
2. Store a login for Apple's checks: `xcrun notarytool store-credentials downpour`
3. Build with both: `SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=downpour scripts/release.sh`

This also signs the programs inside the video engine ([sign-engine.sh](../scripts/sign-engine.sh)), because Apple looks into archives as well. It has only been tried without a real certificate so far.

The app updates itself to a version signed this way like to any other. After that, it only accepts versions signed by the same developer.

## Chrome Web Store

Listed there, the extension could be added with one click instead of through Developer mode.

1. Register as a developer (there is a one-time fee) at the [developer dashboard](https://chrome.google.com/webstore/devconsole).
2. Run `scripts/make-extension.sh store dist/store.zip` and upload the result. A copy from the store leaves YouTube alone, because the store doesn't allow anything else.
3. The store gives the extension a new ID. Add it to `extensionIDs` in `Sources/Downpour/BrowserLink.swift`, and publish a new version of the app. Until then, the app doesn't answer that extension.

The form asks for these:

- **Single purpose:** Hands downloads and videos from the browser to the Downpour app on the same Mac.
- **Privacy policy:** the address of [PRIVACY.md](../PRIVACY.md)
- **Data use:** none is collected, sold, or used for anything else

| Permission | Why |
| --- | --- |
| `downloads` | To notice a download, and to cancel the browser's copy once the app has taken it over |
| `nativeMessaging` | To reach the app |
| `webRequest`, access to all websites | A file has to be requested the way the browser did it, and downloads can start on any site. Also to find the video on a page |
| `cookies` | Files behind a login need the cookies of the site they are on |
| `scripting` | To list the links on a page, or everything on it that can be downloaded, when the user asks for that |
| `contextMenus` | "Download with Downpour" |
| `storage` | To remember the settings, and which sites give a file only to whoever asks first |

## Firefox

Regular Firefox only installs extensions that Mozilla has signed. That is free, and for an extension that isn't listed in their store it takes a few minutes.

Mozilla's [rules](https://extensionworkshop.com/documentation/publish/add-on-policies/) also count what an extension hands to a program on the same Mac. So the manifest says which data that is (`data_collection_permissions`), and Firefox shows it to people who add the extension. The rules don't allow data from private windows to be stored either. Downpour keeps such downloads in its list like all others (see [PRIVACY.md](../PRIVACY.md)), so that has to change before Mozilla gets to see it.

1. Create an account and API keys at [addons.mozilla.org](https://addons.mozilla.org/developers/addon/api/key/).
2. Unpack `Downpour-extension-Firefox.xpi` from a release into a folder, and in it run: `npx web-ext sign --channel=unlisted --api-key=… --api-secret=…`
3. Save the result as `Extension-Firefox/signed/downpour.xpi`, and publish a new version. The app then offers it to every Firefox.
