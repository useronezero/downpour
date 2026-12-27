# Privacy

Downpour and its browser extension collect nothing. There are no accounts, no statistics and no ads, and nobody but you can see what you download.

**What the extension reads.** To hand a download to the app, the extension looks at requests as your browser makes them, and passes on what the server needs to recognise you: the address, the page it came from, your browser's name, and the cookies for that site. It also notices video on the pages you visit, so that it can offer to save it. All of this goes to the Downpour app on the same Mac, through a private channel that only your user account can open. None of it goes anywhere else.

**What the app keeps.** The list of your downloads, your settings and, for unfinished downloads, the cookies needed to continue them. They are in `~/Library/Application Support/Downpour`, readable only by you. The cookies are removed when a download finishes, unless its queue is set to keep files up to date. Passwords for websites are in your keychain.

**Who the app talks to.**
- The servers you download from.
- GitHub, once a day, to ask for the number of the newest version. Turn it off under **Settings > General**.
- GitHub, to fetch yt-dlp and QuickJS, if you ask for the video helper, and every few days after that to update them.

As with any website, those servers can see your IP address.

**Removing everything.** Delete the app, the extension, and the folder `~/Library/Application Support/Downpour`.
