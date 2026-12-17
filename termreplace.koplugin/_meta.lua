local _ = require("gettext")
return {
    fullname = _("Term replace"),
    description = _([[Replace a term (name, place, technique…) throughout the current EPUB, straight from the long-press menu. Keeps a per-book glossary so replacements can be undone or re-applied.]]),
    version = "0.3.0",
}
