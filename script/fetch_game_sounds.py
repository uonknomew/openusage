#!/usr/bin/env python3
"""Fill OpenUsage's sound folders from games already installed on this Mac
(Cruelty Squad, Minecraft, Geometry Dash).

No game audio ships with this repo: it is read from your own copies. Needs ffmpeg. Existing files are kept.

    python3 script/fetch_game_sounds.py [--out DIR] [--pck FILE]
"""
import argparse, glob, io, json, os, re, struct, subprocess, sys, tempfile, wave

HOME = os.path.expanduser("~")
DONE = "Jumpboost pickup_health targetacquired orbwalk wood01 QuakeJump fishcatch Elevator_Bell".split()
EGGS = "IED_laugh runpig screamsplosion UI_grunt civilian_pain_1 heartbeat Seeyou mutant_pain_2 helpme kickgrunt".split()
GHAST = ["ghast/" + n for n in "moan1 moan2 moan3 moan4 moan5 moan6 moan7 charge affectionate_scream scream1 scream3 death".split()]
GHAST += ["ghastling/ghastling%d" % n for n in (1, 2, 4)]
GD_DONE = "achievement_01 highscoreGet02 reward01 secretKey goldKey gold02 chestOpen01 crystal01 buyItem01 playSound_01".split()
GD_EGGS = "explode_11 quitSound_01 grunt01 grunt03 magicExplosion door001".split()
PCK_PLACES = [
    HOME + "/Library/Application Support/Steam/steamapps/common/Cruelty Squad/crueltysquad.pck",
    HOME + "/Library/Application Support/*/prefix/drive_c/Program Files*/Steam/steamapps/common/Cruelty Squad/crueltysquad.pck",
    HOME + "/Library/Application Support/CrossOver/Bottles/*/drive_c/Program Files*/Steam/steamapps/common/Cruelty Squad/crueltysquad.pck",
]


def pck_index(f):
    if f.read(4) != b"GDPC":
        raise SystemExit("not a Godot .pck file")
    f.read(16 + 64)
    entries = {}
    for _ in range(struct.unpack("<I", f.read(4))[0]):
        path = f.read(struct.unpack("<I", f.read(4))[0]).rstrip(b"\0").decode()
        entries[path] = struct.unpack("<QQ", f.read(16))
        f.read(16)
    return entries


def sample_to_wav(blob):
    """Godot 3 binary AudioStreamSample resource -> (wav bytes)."""
    r = io.BytesIO(blob)
    u32 = lambda: struct.unpack("<I", r.read(4))[0]
    text = lambda: r.read(u32()).rstrip(b"\0").decode()
    if r.read(4) != b"RSRC":
        raise ValueError("unsupported resource")
    r.read(5 * 4); text(); r.read(8 + 14 * 4)
    names = [text() for _ in range(u32())]
    for _ in range(u32()):
        text(); text()
    offsets = []
    for _ in range(u32()):
        text(); offsets.append(struct.unpack("<Q", r.read(8))[0])
    r.seek(offsets[-1]); text()
    props = {}
    for _ in range(u32()):
        name, kind = names[u32()], u32()
        if kind in (2, 3):
            props[name] = u32()
        elif kind == 4:
            r.read(4)
        elif kind == 5:
            text()
        elif kind == 31:
            n = u32(); props[name] = r.read(n); r.read((4 - n % 4) % 4)
        elif kind != 1:
            break
    fmt, data = props.get("format", 0), props["data"]
    if fmt not in (0, 1):
        raise ValueError("compressed sample (format %d)" % fmt)
    if fmt == 0:  # signed 8-bit in Godot, unsigned in WAV
        data = bytes((b + 128) & 255 for b in data)
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(2 if props.get("stereo") else 1)
        w.setsampwidth(fmt + 1)
        w.setframerate(props.get("mix_rate", 44100))
        w.writeframes(data)
    return out.getvalue()


def convert(src, dst, length, fade_start):
    """Trim, fade, mono 48 kHz, peak-normalise to -14 dBFS."""
    with tempfile.TemporaryDirectory() as tmp:
        cut = os.path.join(tmp, "c.wav")
        fade = "afade=t=out:st=%s:d=%s" % (fade_start, round(length - fade_start, 2))
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", src, "-t", str(length), "-ac", "1",
                        "-ar", "48000", "-af", fade, "-c:a", "pcm_f32le", cut], check=True)
        log = subprocess.run(["ffmpeg", "-hide_banner", "-i", cut, "-af", "volumedetect", "-f", "null", "-"],
                             capture_output=True, text=True).stderr
        gain = -14 - float(re.search(r"max_volume: ([-0-9.]+)", log).group(1))
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", cut, "-af", "volume=%.2fdB" % gain,
                        "-c:a", "pcm_s16le", dst], check=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", default=HOME + "/Library/Sounds")
    ap.add_argument("--pck", help="path to crueltysquad.pck")
    ap.add_argument("--minecraft", default=HOME + "/Library/Application Support/minecraft/assets")
    args = ap.parse_args()
    pool, eggs = args.out + "/OpenUsage Done Pool", args.out + "/OpenUsage Eggs"
    os.makedirs(pool, exist_ok=True); os.makedirs(eggs, exist_ok=True)
    added, missing = 0, []

    def add(src, dst, length, fade_start):
        nonlocal added
        if not os.path.exists(dst):
            convert(src, dst, length, fade_start); added += 1

    pck = args.pck or next((p for pat in PCK_PLACES for p in glob.glob(pat)), None)
    if pck:
        with open(pck, "rb") as f, tempfile.TemporaryDirectory() as tmp:
            index = pck_index(f)
            wanted = [(n, pool + "/cs-%s.wav" % n, 1.8, 1.4) for n in DONE]
            wanted += [(n, eggs + "/%s.wav" % n, 2.2, 1.8) for n in EGGS]
            for name, dst, length, fade_start in wanted:
                key = next((k for k in index if re.search(r"/%s\.wav-\w+\.sample$" % re.escape(name), k)), None)
                if not key:
                    missing.append(name); continue
                f.seek(index[key][0])
                try:
                    src = os.path.join(tmp, "s.wav")
                    with open(src, "wb") as s:
                        s.write(sample_to_wav(f.read(index[key][1])))
                    add(src, dst, length, fade_start)
                except (ValueError, KeyError) as e:
                    missing.append("%s (%s)" % (name, e))
    else:
        print("Cruelty Squad not found, skipped (use --pck)")

    indexes = glob.glob(args.minecraft + "/indexes/*.json")
    if indexes:
        objects = {}
        for path in sorted(indexes, key=os.path.getmtime):  # newest wins
            with open(path) as f:
                objects.update(json.load(f)["objects"])
        for name in GHAST:
            entry = objects.get("minecraft/sounds/mob/%s.ogg" % name)
            src = entry and "%s/objects/%s/%s" % (args.minecraft, entry["hash"][:2], entry["hash"])
            if src and os.path.exists(src):
                add(src, pool + "/ghast-%s.wav" % name.split("/")[1], 2.5, 2.0)
            else:
                missing.append(name)
    else:
        print("Minecraft not found, skipped (use --minecraft)")

    gd = HOME + "/Library/Application Support/Steam/steamapps/common/Geometry Dash/Geometry Dash.app/Contents/Resources"
    if os.path.isdir(gd):
        for names, folder, length, fade_start in ((GD_DONE, pool, 2.5, 2.0), (GD_EGGS, eggs, 2.2, 1.8)):
            for name in names:
                src = "%s/%s.ogg" % (gd, name)
                if os.path.exists(src):
                    add(src, folder + "/gd-%s.wav" % name, length, fade_start)
                else:
                    missing.append(name)
    else:
        print("Geometry Dash not found, skipped")

    print("added %d sounds to %s" % (added, args.out))
    if missing:
        print("not found:", ", ".join(missing))


if __name__ == "__main__":
    main()
