# Term replace for KOReader

Fix a name, place or technique throughout a translated novel without leaving the book.
Long-press the term, tap **Replace term…**, type the new term, and the plugin rewrites it
in every chapter and in the table of contents.

## Install

**With Storefront (recommended):** open Storefront, search for `termreplace` and install it.
Updates then appear in Storefront's update list.

**Manually:** download `termreplace.koplugin.zip` from the latest release, unzip it, and copy the
`termreplace.koplugin` folder into `koreader/plugins/` on the device. On a Kindle this is
`/mnt/us/koreader/plugins/`. Restart KOReader.

To get updates through Storefront after a manual install, open Storefront's **Installed** tab,
tap Term replace, choose **Match with URL**, and enter owner `xros96905` and repository
`termreplace.koplugin`.

## Use

- **Replace a term:** in an EPUB, long-press (or select) the term and tap **Replace term…**.
  Type the new term and tap **Preview**. It tells you how many places in this book will
  change, and nothing is written until you tap **Replace**. The book then reloads at the
  same page. The dialog has these options:
  - **Whole word only** and **Match case**: both on by default.
  - **Use \* for any text**: lets one search match many spellings (see *Removing website lines*).
  - **Choose places to change**: shows every place where the term appears, with its sentence
    and its position in the book, so you can pick which ones to change (see below).
  - **Keep a backup of the original book**: applies to this change only. Its default comes
    from the menu setting.
- **Removing text:** leave **Replace with** empty.
- **Choosing places:** tap a place to tick or untick it. Tap one place, then long-press another
  to give everything in between the same state. The ☰ button at the top left has
  **Select all**, **Select none**, **Invert selection**, **Select range…** and the button that
  applies your choice. The list holds up to 3,000 places.
- **Progress:** reading and rewriting a book shows a progress bar. Tap it to stop. If you stop,
  the book stays exactly as it was.
- **Glossary:** every replacement is saved for that book. Open it from
  **Typeset (document) menu → Term replace → Glossary** and tap an entry:
  - **Change back**: undoes only the places this replacement changed. Places where the new
    term was already in the book stay as they were. If the text around some places has
    changed since then, you're told how many couldn't be found, and you can pick them from
    the list.
    Removed text can be put back the same way.
  - **Re-apply**: replaces the term again, for example after you download an updated copy of
    the book. For entries that changed only some places, it opens the list instead.
  - **Use another term…**: changes the places this replacement made to a different term.
  - **Forget**: removes the entry. The book isn't changed.
- **Re-apply whole glossary:** applies every entry at once. Entries that changed only some
  places, and entries with a \*, are skipped because you need to choose what they change.
- **Keep a backup of the original book** (menu setting, off by default): when it's on, the
  first change to a book copies it to `<book>.epub.orig`, and **Restore original** puts it back,
  together with the glossary as it was at that time.

### Removing website lines

Lines such as "visit some-site.com for the latest chapter" often spell the site differently in
each chapter (`freew(e)bnovel.(c)om`, `novel·fire·net`). Put a `*` where the text varies, tick
**Use \* for any text**, and leave **Replace with** empty:

    visit * for the latest chapter
    This chapter is updated by *

- A `*` between words matches up to 60 characters. At the start or end it matches one run of
  text without spaces.
- You always get a list of the different texts that were found, with how often each appears.
  Untick anything that belongs to the story before you remove the rest.
- If a chapter has no space after the site name, the match can include the start of the next
  sentence. Check the list for this.

## How it works

KOReader can't swap text while it displays a book, so the plugin edits the EPUB file:
it reads the book one chapter at a time, replaces text only between tags (never in tags,
attributes, comments, scripts or styles), writes the new EPUB to a temporary file, checks it,
and then renames it over the original. A failed or stopped write leaves the book untouched.

To make **Change back** precise without adding any markup to the book, the plugin remembers
each changed place by the text around it. This is stored in `termreplace_history.lua` in the
book's metadata folder (`.sdr`).

## Limitations

- EPUB only. DRM-protected books can't be edited.
- A term split across markup (for example `Li<i>n</i>`) won't match. Neither will a \* across a link or
  other formatting, or a character the book writes as a numeric code (such as `&#8217;`).
- Highlights and bookmarks inside paragraphs that changed can move by a few characters.
- **Change back** can't find a place again when both the text around it and the number of times
  the term appears in that chapter have changed. You're told when this happens and can pick
  those places from the list.
- If you move or rename a book, KOReader doesn't move the remembered places with it. **Change
  back** then asks you to pick them from the list; removed text can't be put back.
- Entries made with version 0.1.0 didn't record their places. **Change back** asks you to pick
  their places from the list.
- Progress sync (kosync) using the *binary* document matching sees an edited book as a new
  document.

## Compatibility

- Works alongside SimpleUI: the plugin reloads the book with KOReader's own
  `reloadDocument`, which SimpleUI hooks so that a reload doesn't show its "Closing book"
  notice or the Home Screen.
- Supports every **Book metadata location** setting. With **hash**, the plugin copies the
  book's metadata to the new hash location, because the file's hash changes when it is
  rewritten.

## Development

```sh
luajit tests/test_epubedit.lua
luajit tests/test_flow.lua
```

To release, bump `version` in `termreplace.koplugin/_meta.lua`, then tag and push
(`git tag v0.2.0 && git push --tags`). The release workflow tests the plugin, zips it and
attaches `termreplace.koplugin.zip` to a GitHub release, where Storefront finds it.

## License

MIT
