<p align="center"><img src="docs/icon.png" width="112" alt=""></p>
<h1 align="center">Downpour</h1>
<p align="center">A fast download manager for the Mac, in the spirit of Internet Download Manager.<br>It fetches each file over up to 32 connections, takes over downloads from your browser, and catches the videos on web pages, from YouTube in 4K to a player hidden in a corner. Free and open source.</p>
<p align="center"><a href="https://github.com/useronezero/downpour/releases/latest/download/Downpour.dmg"><img src="docs/download.svg" width="264" height="56" alt="Download for Mac"></a></p>
<p align="center">macOS 14 or newer, on Apple silicon or Intel</p>

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/main-dark.png"><img src="docs/main-light.png" alt="Downpour's main window: total speed at the top, a download that needs a new link, and two more with a column for every connection"></picture>

## Install

1. [Download Downpour](https://github.com/useronezero/downpour/releases/latest/download/Downpour.dmg), open the file, and drag Downpour onto Applications.
2. Open Downpour. The first time, macOS says that it can't check the app. Click **Done**, go to **System Settings > Privacy & Security**, scroll down, and click **Open Anyway**.
3. Downpour shows you how to [connect your browser](#connect-your-browser).

Step 2 is needed because Apple only vouches for apps from developers who pay for that. If you'd rather not take our word for it, all of the source is here, and every release is [built from it in public](.github/workflows/release.yml). Only yt-dlp, the part that understands sites like YouTube, comes ready-made from [its own project](https://github.com/yt-dlp/yt-dlp).

If you use Terminal, this does steps 1 and 2 for you:

```bash
curl -fsSL https://raw.githubusercontent.com/useronezero/downpour/main/scripts/get.sh | bash
```

After that, Downpour tells you when there is a new version, and installs it when you say so.

## Connect your browser

<img src="docs/connect.png" width="380" align="right" alt="Downpour's window for connecting a browser: open the extensions page, turn on Developer mode, drag the folder onto the page">

Downpour shows you this window when you open it for the first time. Later it is under **Downpour > Connect a browser**.

**Chrome, Edge, Brave, Arc, Vivaldi, Opera and others built on Chrome**
1. Open the page for extensions: `chrome://extensions`, `edge://extensions` or `brave://extensions`.
2. Turn on **Developer mode**. The switch is at the top right, in Edge on the left. Leave it on, because without it the browser turns the extension off again.
3. Drag the folder **Downpour extension** from Downpour's window onto that page. You can also click **Load unpacked** there and drag it into the window that opens.
4. Downpour says that it is connected. Do the same in every browser you use.

**Firefox Developer Edition and Nightly**
1. Open `about:config`, search for `xpinstall.signatures.required`, and set it to `false`.
2. Drag **Downpour for Firefox** from Downpour's window onto a Firefox window, and click **Add**.

**Firefox:** not yet. It only accepts extensions that Mozilla has signed.

**Safari** gives extensions no access to downloads. Drag links onto the Downpour window or its drop target (**Window > Drop target**), paste them with **+**, or have Downpour offer to download links you copy (**Settings > General**).

If another download manager's extension is on, turn it off. Otherwise both grab the same downloads.

## Try it

- Click on any file on a website. Downpour's window opens instead of the browser's download.
- Play a video. A **Download** button appears on it, with every quality there is.
- Click the Downpour icon in the browser's toolbar, then **Find downloadable content**, to see everything a page has.
- Want the browser to do it for once? Hold Option while you click.

## What it does

<img src="docs/card.png" width="420" align="right" alt="One download. Every column is a connection, filling its part of the file">

**Speed**
- Splits each file over up to 32 connections. When one is done, it takes over part of what the slowest one still has to do.
- Adapts to servers that allow fewer.
- Limits speed or data when you want it to, for everything or for one download.

**Never starting over**
- Continues after a lost connection, a restart, or a crash, if the server allows it.
- When a link has expired, **Update link** carries on with a new one and keeps everything you have.
- Neighbouring parts overlap and have to match. What arrives damaged is fetched again.

**Your browser**
- Click on any file, on any site, and it goes straight to Downpour, before the browser has asked for it. That works for links, buttons, countdown pages and pop-ups, and even for links that only work once.
- What doesn't look like a file beforehand is taken over the moment the browser is about to save it. If Downpour can't get something, the browser simply carries on.
- Hold Option while clicking to use the browser instead.

**Videos and music**
- A **Download** button appears on every video by itself. Click it and pick a quality, up to 8K, or only the sound.
- YouTube and more than 1,000 other sites are understood directly. The engine for that, [yt-dlp](https://github.com/yt-dlp/yt-dlp), is built in and keeps itself up to date (you can turn that off), so there is nothing else to install.
- Elsewhere, whatever a player fetches is caught as it plays.
- **Find downloadable content** goes through a whole page, with its players, scripts, data and embedded pages, and lists every video, song, picture, document and archive it can find.
- No extension? Paste the address of a page into Downpour.

<p align="center"><img src="docs/videos.png" width="49%" alt="The button on a video, opened: qualities with running times and sizes, songs from the same page, and “Find downloadable content” at the bottom"> <img src="docs/finder.png" width="49%" alt="Everything found on a page: videos with a choice of quality, music, pictures, documents and more"></p>

**Many files at once**
- Choose from all the links on a page, or search a whole website for pictures, music or documents.
- Save a website to read offline.
- Queues with their own schedule. They can try again after errors, keep files up to date, and put the Mac to sleep or shut it down when they are done.
- Numbered series: `https://example.com/photo[01-20].jpg`
- Look inside a ZIP before downloading it, and take only the files you need.

<p align="center"><img src="docs/zip.png" width="49%" alt="A ZIP opened up before downloading, with three of its eleven files chosen"> <img src="docs/grab.png" width="49%" alt="Files found on a website, with their sizes and the pages they are on"></p>

## Coming from Internet Download Manager

| In IDM | Here |
| --- | --- |
| Refresh download address | **Update link** |
| Site grabber | **File > Grab a website** |
| Scheduler, queues, synchronization queue | **Settings > Queues** |
| Download limits | **Settings > Speed** |
| Connection exceptions for a server | **Settings > Speed** |
| Categories | **Settings > Folders** |
| Site logins, proxy | **Settings > Network** |
| Add batch download | **File > Add links**, with a range such as `[01-20]` |
| Import and export, `.ef2` files | **File > Import a list**, **File > Export links** |
| Virus checking | macOS checks downloaded apps itself. For another scanner: **Settings > General > Hand it to a program** |

What IDM has and Downpour doesn't: about 30 languages (Downpour is in English), MMS, and dial-up.

## Good to know

- Many connections help most when a server limits the speed of each one. They can't make your internet connection faster than it is.
- Videos protected by DRM (Netflix, Disney+ and similar, and some on other sites) and live streams can't be downloaded.
- 4K from YouTube needs a player such as [IINA](https://iina.io) or VLC on many Macs, because Apple's own can't show it. 1080p and below play everywhere.
- A file that a page puts together itself, or sends as the answer to a form, stays with the browser, because nobody can ask for it a second time.
- Please only download what you have the right to.
- Scripts can add downloads too: `open "downpour://add?url=https://example.com/file.zip"`. Downpour asks first, and fetches nothing before you say yes.

## Privacy

Downpour has no accounts and collects nothing. It talks to the servers you download from, and to GitHub to look for new versions of itself and of its video engine. You can turn both off. [The details](PRIVACY.md).

## Build it yourself

You need Xcode 27 or its command line tools. To build Downpour (which fetches 56 MB for the video engine) and put it in your Applications folder:

```bash
scripts/install.sh
```

| Folder | Contents |
| --- | --- |
| `Sources/DownpourCore` | Engine, video, websites, queues. No user interface |
| `Sources/Downpour` | The app |
| `Sources/DownpourHost` | The helper that browsers start to reach the app |
| `Extension`, `Extension-Firefox` | The browser extension |
| `Vendor/quickjs` | A small JavaScript engine that the video engine needs for YouTube |
| `Tests` | Unit tests, badly behaved servers, and tests that click links in a real browser |

`scripts/test.sh` runs every test. It needs Node and ffmpeg. [Publishing a new version](docs/publishing.md) is described separately.

## License

Downpour's own code is under the [MIT license](LICENSE), and so is [QuickJS-ng](https://github.com/quickjs-ng/quickjs), whose source is in `Vendor`. The app also contains [yt-dlp](https://github.com/yt-dlp/yt-dlp), a separate program whose Mac version is under the GNU General Public License, version 3 or later, as a whole. Its source is next to the app on the [release page](https://github.com/useronezero/downpour/releases). All licenses are in the [Acknowledgements](Assets/Engine/Acknowledgements.txt).

Downpour has nothing to do with Tonec, the makers of Internet Download Manager.
