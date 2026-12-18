# Pre-render books (KOReader plugin)

Opening a huge EPUB in KOReader for the first time is slow, because crengine has to parse and lay out the whole book. Later opens are near-instant, because the result is saved in KOReader's cache. Web-novel EPUBs with thousands of chapters are the worst case.

This plugin builds that cache ahead of time. Copy a batch of new books to the device, start a run, and leave the device alone. It opens and closes each book in turn, so every one of them opens instantly later.

## How it works
- Each book is opened with KOReader's own reader, so the cache matches your real font, size, margin and screen settings.
- Books that already have a cache are skipped (you can turn this off to force a rebuild).
- The screensaver and sleep are held off during a run (the same way as KOReader's Keep alive plugin), and the run pauses if the battery drops below 15% while not charging. If the device ever stays awake afterwards (e.g. after a crash), use **Restore sleep settings**; it is also done automatically when KOReader starts.
- A line under the loading bar shows the book being processed, e.g. `Pre-rendering 3/10: Title (42%)`. A short notice in the top third of the screen confirms each finished book.
- At the end you get a scrollable summary with each book's time and cache size (problems listed first).
- Opening a book changes its History entry and its "last read" date. After the run, both are put back: new books are removed from History, books already in it get their old position back, and sorting by last read date is unchanged. Books opened for the first time are left marked as unopened. Both are optional, so your library and home screen (e.g. Simple UI) stay as they were.
- If KOReader crashes or restarts mid-run, you are asked whether to resume.

## Install
Copy this folder to `koreader/plugins/prerender.koplugin/` and restart KOReader. You can also install it from the App Store plugin.

## Use
**Menu → Tools → Pre-render books**
- **Pre-render books in current folder** or **Choose folder to pre-render…**
- **Stop pre-rendering**
- **Restore sleep settings**: re-enables sleep and the screensaver if they were left disabled.
- Toggles: include subfolders, skip books that already have a cache, keep books marked as unopened, remove books from History.
- **Cache size limit**: KOReader's default limit is 64 MB, and older caches are deleted above it. Big books need far more than that. When you start a run with a limit under 1 GB, the plugin offers to raise it to 2048 MB and restart.

The commands **Pre-render books in current folder** and **Stop pre-rendering** can also be bound to gestures (and any launcher that runs KOReader actions).

## Notes
- Run it in the orientation and with the default style settings you read with. If you change the font or size for a book later, that book is laid out again.
- After a KOReader update, caches may need to be rebuilt. Run the plugin again.
- Only formats opened by crengine (EPUB, FB2, TXT, HTML, …) are processed. PDF and DjVu don't need this.

## License
MIT
