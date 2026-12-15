"""Finder layout for dmgbuild. Coordinates are in points from the top left."""

format = "UDZO"
files = [defines["app"]]
symlinks = {"Applications": "/Applications"}
background = defines["background"]
window_rect = ((180, 160), (560, 300))
icon_size = 104
text_size = 14
icon_locations = {"MFlow.app": (135, 158), "Applications": (425, 158)}
