# Privacy

Downpour and its browser extension collect nothing. There are no accounts, no statistics and no ads, and the people who make Downpour never learn what you download.

**What the extension reads.** To hand a download to the app, the extension looks at the links you click and at requests as your browser makes them, and passes on what the server needs to recognise you: the address, the page it came from, your browser's name, the cookies for that site, and any login token the page itself uses. It also notes the video and sound that the pages you have open load, with their titles and pictures, so that it can offer to save them. That happens even when the button on videos is off, because the list behind the extension's icon shows them too. It is only kept in memory, so that it is still there when you go back to a page, and forgotten when you close the tab. If a site gives a file to your browser, but not to Downpour, the extension remembers the site and what the addresses of its files look like, so that Downpour can be the first to ask the next time. It keeps up to 100 of these, and none from private windows. When you ask it to find downloadable content, it reads the page you are on for addresses, and passes those on as well. All of this goes to the Downpour app on the same Mac, through a private channel that only your user account can open. None of it goes anywhere else. If a site gives a file only to whoever asks first, the extension remembers what the addresses of that site's files look like, without the parts that say which file it was, so that Downpour is first the next time. That stays in your browser, and nothing is remembered in private windows.

**What the app keeps.** The list of your downloads, each with its address and the page it is from, until you remove it from the list. Also your settings and, for unfinished downloads, the cookies, login tokens and file passwords needed to continue them. All of that is in `~/Library/Application Support/Downpour`, readable only by you. Cookies, tokens and file passwords are removed when a download finishes, unless its queue is set to keep files up to date. While the video engine (yt-dlp) looks at a page for you, it gets the cookies for that page in a file that only you can read, which is deleted as soon as it is done. It runs in a sandbox that keeps it away from your files. Passwords for websites are in your keychain, if you want them remembered at all, and so are the keys of your link services.

**What a file says about itself.** As browsers do, Downpour writes into each finished file where it is from: its address, and the page it was on. Finder shows that under **File > Get Info**, and whoever you give the file to may see it as well.

**Private windows.** Your browser keeps the extension out of private windows, unless you allow it there. Then a download from one is like any other: it stays in Downpour's list until you remove it, and the file says where it is from.

**What servers get to know.** A login, a token or a cookie only ever goes to the server it is for, also after a redirect. Other servers learn the name of the site you came from, as they do from a browser, but not which page. Two exceptions, both for videos that yt-dlp has to fetch itself because Downpour can't: it tells a site's video server which page the video is on, and it sends a site's cookies to that site's subdomains as well.

**Copied links.** When you open the window for adding a link, Downpour looks whether there is one on the clipboard, so that you don't have to paste it. It also looks whenever you copy something, to offer what can be downloaded, as long as that is on under **Settings > Links**. For new users it is on from the start. If you had Downpour before, it stays as you have it. Either way it looks for links to files, videos and torrents, shows them to you, and forgets everything else at once. No website hears of a link before you say that you want to download it. What a password manager marks as secret, it doesn't read. And if macOS doesn't allow it to look by itself, it doesn't try, and you paste your links instead.

**Trying out a browser.** When you have connected a browser and click **Try it**, the page that opens comes from Downpour itself, and not from the internet. It has a button and a picture, and nothing about you. Only programs on your Mac can reach it, its address is another one every time, and it is gone a minute after you close the window for connecting browsers, or after half an hour.

**Link services.** If you enter the key of a service such as Real-Debrid, links to the file hosts that it knows go to that service, as well as magnet links and .torrent files. If a file has a password, it gets that too, but nothing else: not the page a link was on, and no cookies. It sees what you download through it, under your account there, and torrents stay in your list there when the download is done. Without a key, none of these services is ever asked anything.

**Your YouTube account.** Downpour looks at YouTube as a stranger. Only when YouTube says that a video needs a login does it use the one from your browser.

**Who the app talks to.**
- The servers you download from.
- GitHub, once a day, to ask for the number of the newest version. Turn it off under **Settings > General**.
- GitHub, every few days and when a page can't be read (at most once an hour), to keep the video engine, [yt-dlp](https://github.com/yt-dlp/yt-dlp), up to date. Turn it off under **Settings > Browser**.
- For videos and for “Find downloadable content”: the website you are on, and the servers it names for its videos, pictures, files and embedded players. Each gets only its own cookies, and only those that your browser would send it from that page.
- Your link services, if you have set any up, and the servers from which they hand out files.
- For the pictures in the list behind the extension's icon: the servers that a page names for its videos. They are asked without your cookies, and in a private window not at all. In the menu of the button on a video, the page itself loads them, as it does its other pictures.

As with any website, those servers can see your IP address.

**Removing everything.** Delete the app, the extension in your browser, and the folder `~/Library/Application Support/Downpour`. What is left then:
- Passwords you had remembered and keys of link services. Remove them in Downpour's settings before you delete it, or search for "Downpour" in Keychain Access.
- Unfinished files in the folders you download to. Their names end in `.downpour`, and on other disks some of them are hidden.
- Window positions, the names of the browsers you have connected, and the like (`~/Library/Preferences/io.github.useronezero.downpour.plist`), and a note for each browser saying where the app was (`io.github.useronezero.downpour.json`, in its `NativeMessagingHosts` folder).
- A list that macOS itself keeps of when files were downloaded, as it does for browsers (`~/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2`).
