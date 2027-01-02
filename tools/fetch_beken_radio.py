"""Fetch the SDK files that the BK7231N and BK7238 radios need into .beken-sdk/radio, where the build looks for them."""

from hashlib import sha256
from pathlib import Path
import tarfile
from tempfile import TemporaryDirectory
from urllib.request import urlopen


WIFI = "Sparkleiot/matter_bk7238_lighting_sdk"
WIFI_REF = "9716c8b5f18c2cc9f3730bf34eaf5fdc864d0d97"
BLE = "2019LuckyLiu/bk7238_quectel_sdk"
BLE_REF = "d266bb9ab06b5d5f9160d84bb6059dc20e465a65"
SOURCE_HASH = "4d11d55d77dfa6b6704f30603acef8ca2545157d7ef74c9e500712a87ba523e8"
SUFFIXES = (".c", ".h", ".inc", ".def")
ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".beken-sdk/radio"
MANIFESTS = ROOT / "platforms/bk7231"
LIBRARIES = f"https://media.githubusercontent.com/media/{WIFI}/{WIFI_REF}/beken378/lib"
CONTROLLER = f"https://raw.githubusercontent.com/{BLE}/{BLE_REF}/ql_kernel/prebuilds"


def sources(directory):
    url = f"https://codeload.github.com/{WIFI}/tar.gz/{WIFI_REF}"
    with urlopen(url, timeout=90) as response, tarfile.open(fileobj=response, mode="r|gz") as archive:
        for item in archive:
            name = item.name.partition("/")[2]
            if not name.startswith("beken378/") or not name.endswith(SUFFIXES) or not item.isfile():
                continue
            target = directory / name
            if not target.resolve().is_relative_to(directory.resolve() / "beken378") or item.size > 4_000_000:
                raise ValueError(name)
            target.parent.mkdir(parents=True, exist_ok=True)
            with target.open("xb") as output:
                output.write(archive.extractfile(item).read())


def archives():
    for manifest in ("bk7231n-wifi", "bk7231n-ble", "bk7238-wifi", "bk7238-ble"):
        for line in (MANIFESTS / f"{manifest}.sha256").read_text().splitlines():
            digest, name = line.split()
            yield name, digest, CONTROLLER if manifest == "bk7238-ble" else LIBRARIES


def verify_sources(root):
    # Include paths so a renamed or additional header also invalidates the cache.
    digest = sha256()
    libraries = {"lib/" + name for name, _, _ in archives()}
    for name in sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file()):
        if name in libraries:
            continue
        digest.update(name.encode() + b"\0" + sha256((root / name).read_bytes()).digest())
    if digest.hexdigest() != SOURCE_HASH:
        raise ValueError(f"Beken source checksum mismatch in {root}")


def main():
    CACHE.mkdir(parents=True, exist_ok=True)
    destination = CACHE / WIFI_REF
    with TemporaryDirectory(dir=CACHE) as tmp:
        hit = destination.exists()
        directory = destination if hit else Path(tmp) / WIFI_REF
        libs = directory / "beken378/lib"
        if not hit:
            libs.mkdir(parents=True)
            sources(directory)
        verify_sources(directory / "beken378")
        for name, expected, url in archives():
            target = libs / name
            # A cache from before this archive was needed lacks it.
            if target.exists() and sha256(target.read_bytes()).hexdigest() == expected:
                continue
            with urlopen(f"{url}/{name}", timeout=60) as response:
                data = response.read()
            if sha256(data).hexdigest() != expected:
                raise ValueError(f"Beken archive checksum mismatch for {name}")
            target.write_bytes(data)
        if not hit:
            directory.rename(destination)


if __name__ == "__main__":
    main()
