# dmgbuild settings for the LegacyScribe disk image: the app beside an Applications link on
# background.tiff (600×380 pt; its arrow sits between the two icons). Used by make-dmg.sh.
import os

app = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
files = [app]
symlinks = {"Applications": "/Applications"}
format = "ULMO"  # LZMA, macOS 10.15+
background = defines["background"]  # noqa: F821

default_view = "icon-view"
show_status_bar = show_tab_view = show_toolbar = show_pathbar = show_sidebar = False
# Finder counts the title bar in the window height; 28 pt keeps the content area at 380.
window_rect = ((200, 160), (600, 408))
hide_extensions = [os.path.basename(app)]
icon_size = 112
text_size = 13
icon_locations = {os.path.basename(app): (160, 180), "Applications": (440, 180)}
