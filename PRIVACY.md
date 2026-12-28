# Privacy

Downpour and its browser extension collect nothing. There are no accounts, no statistics and no ads, and nobody but you can see what you download.

**What the extension reads.** To hand a download to the app, the extension looks at the links you click and at requests as your browser makes them, and passes on what the server needs to recognise you: the address, the page it came from, your browser's name, the cookies for that site, and any login token the page itself uses. It also notes the video and sound that the pages you have open load, so that it can offer to save them, and forgets them when you leave the page. That happens even when the button on videos is off, because the extension's own menu lists them too. When you ask it to find downloadable content, it reads the page you are on for addresses, and passes those on as well. All of this goes to the Downpour app on the same Mac, through a private channel that only your user account can open. None of it goes anywhere else.

**What the app keeps.** The list of your downloads, your settings and, for unfinished downloads, the cookies and login tokens needed to continue them. They are in `~/Library/Application Support/Downpour`, readable only by you. Cookies and tokens are removed when a download finishes, unless its queue is set to keep files up to date. While the video engine (yt-dlp) looks at a page for you, it gets the cookies for that page in a file that only you can read, which is deleted as soon as it is done. It runs in a sandbox that keeps it away from your files. Passwords you enter are in your keychain, if you want them remembered at all.

**What servers get to know.** A login, a token or a cookie only ever goes to the server it is for, also after a redirect. Other servers learn the name of the site you came from, as they do from a browser, but not which page. Two exceptions, both for videos that yt-dlp has to fetch itself because Downpour can't: it tells a site's video server which page the video is on, and it sends a site's cookies to that site's subdomains as well.

**Your YouTube account.** Downpour looks at YouTube as a stranger. Only when YouTube says that a video needs a login does it use the one from your browser.

**Who the app talks to.**
- The servers you download from.
- GitHub, once a day, to ask for the number of the newest version. Turn it off under **Settings > General**.
- GitHub, every few days and when a page can't be read (at most once an hour), to keep the video engine, [yt-dlp](https://github.com/yt-dlp/yt-dlp), up to date. Turn it off under **Settings > Browser**.
- For videos and for “Find downloadable content”: the website you are on, and the servers it names for its videos, files and embedded players. Only the website itself gets your cookies for it.

As with any website, those servers can see your IP address.

**Removing everything.** Delete the app, the extension in your browser, and the folder `~/Library/Application Support/Downpour`. What is left then is small: passwords you had remembered (in Keychain Access, search for "Downpour site login"), window positions (`~/Library/Preferences/io.github.useronezero.downpour.plist`), and a note for each browser saying where the app was (`io.github.useronezero.downpour.json`, in its `NativeMessagingHosts` folder).
