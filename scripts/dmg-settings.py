# Layout of the Diptychon disk image, read by dmgbuild (scripts/release.sh).
# dmgbuild writes the Finder window layout into the image itself; it never drives
# Finder, so a release raises no automation prompt.
#
# The app on the left, Applications on the right: the eye reads left to right, so
# the drag goes from the thing you have to where it belongs.

app = defines["app"]

format = "ULMO"
files = [app]
symlinks = {"Applications": "/Applications"}

window_rect = ((200, 120), (540, 300))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False

icon_size = 112
text_size = 13
arrange_by = None
icon_locations = {
    "Diptychon.app": (140, 130),
    "Applications": (400, 130),
}
