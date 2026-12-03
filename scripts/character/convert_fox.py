import bpy
bpy.ops.wm.read_factory_settings(use_empty=True)
bpy.ops.import_scene.gltf(filepath="./Fox.glb")
for o in list(bpy.data.objects):
    if o.name.startswith("Icosphere"):
        bpy.data.objects.remove(o, do_unlink=True)
arm = bpy.data.objects["root"]
scene = bpy.context.scene
scene.render.fps = 24
ad = arm.animation_data or arm.animation_data_create()
ad.action = None
for t in list(ad.nla_tracks): ad.nla_tracks.remove(t)
survey = bpy.data.actions["Survey_root"]; walk = bpy.data.actions["Walk_root"]
# Idle (Survey) at 0..82, walk at 100..117 (gap so the clips don't blend)
tr1 = ad.nla_tracks.new(); s1 = tr1.strips.new("Survey", 0, survey)
tr2 = ad.nla_tracks.new(); s2 = tr2.strips.new("Walk", 100, walk)
for s in (s1, s2):
    s.extrapolation = 'NOTHING'; s.blend_type = 'REPLACE'
scene.frame_start = 0; scene.frame_end = 117
# 1 glTF unit -> 0.0025 m: the fox is about 19 cm tall and 35 cm long.
arm.scale = (0.0025, 0.0025, 0.0025)
bpy.context.view_layer.update()
bpy.ops.wm.usd_export(
    filepath="./Fox.usdz",
    selected_objects_only=False, export_animation=True, export_armatures=True, only_deform_bones=False,
    export_materials=True, generate_preview_surface=True, export_textures=True, overwrite_textures=True,
    convert_orientation=True, export_global_forward_selection='NEGATIVE_Z', export_global_up_selection='Y',
    export_shapekeys=False, export_uvmaps=True, export_normals=True,
)
print("EXPORTED")
# Run: blender -b --python scripts/character/convert_fox.py  (with Fox.glb from the Khronos glTF Sample Assets
# in the working directory). Output: Fox.usdz. See CREDITS.md for the licenses.
