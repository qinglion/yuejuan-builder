"""Validate and stage reviewed plug-in ZIPs. Never run or source their contents."""
import hashlib
import pathlib
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import zipfile


def require(ok, message):
    if not ok:
        raise ValueError(message)


def tool(*command):
    return subprocess.check_output(command, text=True).strip()


def stage(profile, version, archive, dest):
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), "invalid version")
    # Keep the executable, icon, identity and architecture tied to the selected product.
    name, exe, icon, identifier, archs = {
        "clawpal": ("ClawPal", "ClawPal", "ClawPal.icns", "com.qinglion.xiaoshimei", {"arm64", "x86_64"}),
        "sengdesk": ("SengDesk", "panel-core", "Luoluo.icns", "com.sengclaw.sengdesk.control", {"arm64"}),
    }[profile]
    app = name + ".app"
    base = app + "/Contents/"
    binary = base + "MacOS/" + exe
    artwork = base + "Resources/" + icon
    files = {base + "Info.plist", binary, artwork}
    executables = {binary}
    if profile == "sengdesk":
        files.update({base + "_CodeSignature/CodeResources", "permission-guide"})
        executables.add("permission-guide")

    # Extract only known regular files. Reject links and duplicate members before writing.
    with zipfile.ZipFile(archive) as z:
        members = z.infolist()
        require(len(members) == len(set(z.namelist())), "duplicate paths")
        require(sum(m.file_size for m in members) < 512 * 1024**2, "oversized archive")
        require({m.filename for m in members if not m.is_dir()} == files, "unexpected file list")
        for m in members:
            mode = m.external_attr >> 16
            if m.is_dir():
                require(stat.S_ISDIR(mode) and any(f.startswith(m.filename) for f in files), "unexpected folder")
            else:
                require(stat.S_ISREG(mode) and m.file_size > 0, "expected regular file")
                require(bool(mode & 0o111) == (m.filename in executables), "incorrect executable mode")
        dest.mkdir(mode=0o700)
        for key in sorted(files):
            out = dest / key
            out.parent.mkdir(parents=True, exist_ok=True)
            with z.open(key) as src, out.open("xb") as dst:
                shutil.copyfileobj(src, dst)
            out.chmod(0o755 if key in executables else 0o644)

    info = plistlib.loads((dest / (base + "Info.plist")).read_bytes())
    expected = dict(CFBundleName=name, CFBundleDisplayName=name, CFBundleExecutable=exe,
                    CFBundleIdentifier=identifier, CFBundlePackageType="APPL", CFBundleIconFile=icon,
                    CFBundleVersion=version, CFBundleShortVersionString=version, LSUIElement=True)
    if profile == "sengdesk" and tuple(map(int, version.split("."))) >= (0, 6, 2):
        # The localized macOS helper used build 1, ahead of the old 0.x releases.
        major, minor, patch = version.split(".")
        expected["CFBundleVersion"] = f"{int(major) + 1}.{minor}.{patch}"
    if profile == "clawpal":
        expected.update(CFBundleInfoDictionaryVersion="6.0", LSMinimumSystemVersion="13.0",
                        NSHighResolutionCapable=True, ClawPalIconSHA256=hashlib.sha256((dest / artwork).read_bytes()).hexdigest())
        require(re.fullmatch("[a-f0-9]{64}", info.get("ClawPalSourceSHA256", "")), "missing source digest")
        require(info.get("NSScreenCaptureUsageDescription"), "missing screen capture purpose")
        require(set(info) == set(expected) | {"ClawPalSourceSHA256", "NSScreenCaptureUsageDescription"},
                "unexpected ClawPal metadata")
    for key, value in expected.items():
        require(info.get(key) == value, "wrong " + key)
    for path in executables:
        require(set(tool("/usr/bin/lipo", "-archs", dest / path).split()) == archs, "wrong architecture")
    if profile == "sengdesk":
        for path, bundle in [(app, identifier), ("permission-guide", "com.sengclaw.sengdesk.permission-guide")]:
            tool("/usr/bin/codesign", "--verify", "--strict", f'-R=identifier "{bundle}"', dest / path)
    else:
        require("LC_CODE_SIGNATURE" not in tool("/usr/bin/otool", "-arch", "all", "-l", dest / binary),
                "ClawPal must be unsigned")


if __name__ == "__main__":
    stage(sys.argv[1], sys.argv[2], sys.argv[3], pathlib.Path(sys.argv[4]))
