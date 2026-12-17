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
  Enter the new term and choose **Whole word only** and **Match case** (both on by default).
  Tap **Preview** to see how many matches there are, then **Replace**. The book reloads at
  the same place.
- **Glossary:** every replacement is saved for that book. Open it from
  **Typeset (document) menu → Term replace → Glossary**. Tap an entry to **Undo in book**,
  **Re-apply** it, **Edit** it or **Forget** it.
- **Re-apply whole glossary:** useful after you replace the book with an updated download.
- **Keep backup of original (.orig):** off by default. When it is on, the first edit of a book
  copies it to `<book>.epub.orig`, and **Restore original** puts it back.

## How it works

KOReader can't swap text while it displays a book, so the plugin edits the EPUB file:
it unpacks the book in memory, replaces text only between tags (never in tags, attributes,
comments, scripts or styles), writes the new EPUB to a temporary file, checks it, and then
renames it over the original. A failed write leaves the book untouched.

## Limitations

- EPUB only. DRM-protected books can't be edited.
- A term split across markup (for example `Li<i>n</i>`) or written with numeric
  entities (`&#8217;`) won't match.
- Highlights and bookmarks inside paragraphs that changed can move by a few characters.
- Without a backup, the only way to undo is **Undo in book**, which replaces the new term
  back. If the new term already appeared in the book before, those places change too. The
  preview warns you when this is the case.
- Progress sync (kosync) using the *binary* document matching sees an edited book as a new
  document.
- Rewriting a large novel takes a few seconds on e-ink devices.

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
```

To release, bump `version` in `termreplace.koplugin/_meta.lua`, then tag and push
(`git tag v0.2.0 && git push --tags`). The release workflow tests the plugin, zips it and
attaches `termreplace.koplugin.zip` to a GitHub release, where Storefront finds it.

## License

MIT
