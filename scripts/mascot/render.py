# Renders the Live mascot's four moves from its Blender file, one PNG a frame on a clear background.
#   /Applications/Blender.app/Contents/MacOS/Blender -b starling-live.blend --python scripts/mascot/render.py -- OUT
# The file isn't saved: what's set here is for these renders only. Then scripts/mascot/pack.py OUT Resources/Mascot.
import os
import sys

import bpy

out = sys.argv[sys.argv.index("--") + 1] if "--" in sys.argv else os.path.expanduser("~/mascot-frames")
scene = bpy.context.scene
scene.render.film_transparent = True
scene.camera.data.sensor_fit = "HORIZONTAL"  # the same width of view at any height: the extra rows are headroom
scene.render.resolution_x, scene.render.resolution_y = 480, 640
scene.render.resolution_percentage = 100
scene.render.image_settings.file_format = "PNG"
scene.render.image_settings.color_mode = "RGBA"
backdrop = bpy.data.objects.get("Cyclorama")
if backdrop:
    backdrop.hide_render = True
tracks = bpy.data.objects["Starling_Live"].animation_data.nla_tracks
# The loops' last frame is their first again, so it's left out; Done plays once, whole.
for name, last in [("Idle", 120), ("Listening", 60), ("Thinking", 90), ("Done", 54)]:
    for track in tracks:
        track.mute = track.name != name
    scene.frame_start, scene.frame_end = 1, last
    scene.render.filepath = os.path.join(out, name, "")
    bpy.ops.render.render(animation=True)
