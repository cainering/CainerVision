"""Writes the compositor's Metal source to a .metal file so CI can compile it with the real toolchain."""
import re, sys
text = open("CainerVision/AR/OcclusionCompositor.swift").read()
match = re.search(r'static let shaderSource = """\n(.*?)\n    """', text, re.S)
if not match:
    sys.exit("shaderSource not found")
lines = [line[4:] if line.startswith("    ") else line for line in match.group(1).split("\n")]
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
print("wrote", sys.argv[1], len(lines), "lines")
