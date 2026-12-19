from pathlib import Path
import subprocess

app = Path(defines["app"])
format = "UDZO"
filesystem = "HFS+"
files = [str(app)]
symlinks = {"Applications": "/Applications"}
background = defines["background"]

window_rect = ((180, 140), (610, 320))
default_view = "icon-view"
icon_locations = {app.name: (155, 169), "Applications": (455, 169)}
icon_size = 80
text_size = 13


def create_hook(mount_point, _options):
    bundle = Path(mount_point) / app.name
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(bundle)], check=True)
