local _ = require("gettext")
return {
    name = "prerender",
    fullname = _("Pre-render books"),
    version = "0.2",
    description = _([[Opens every book in a folder once, unattended, so crengine builds its layout cache. Later opens are then near-instant.]]),
}
