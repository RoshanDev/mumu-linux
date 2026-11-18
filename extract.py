"""从已验证的 MuMu 15.8.15.6064 安装包提取原厂 VDI。"""
import hashlib
import lzma
import os
from pathlib import Path
from tempfile import NamedTemporaryFile

ROOT = Path(__file__).resolve().parent
WORK = ROOT / "work"
EXPECTED = "569e82397ef6ac447c606e400e608be91c5e0815f8fd4124e71019bb48ebe702"


def extract(installer, offset, target):
    installer.seek(offset)
    size = int.from_bytes(installer.read(8), "little")
    if not size >> 63:
        raise ValueError("Unexpected uncompressed block")
    remaining = (size & ((1 << 63) - 1)) - 1
    prop = installer.read(1)[0]
    dictionary = (2 | (prop & 1)) << (prop // 2 + 11)
    decoder = lzma.LZMADecompressor(format=lzma.FORMAT_RAW, filters=[
        {"id": lzma.FILTER_LZMA2, "dict_size": dictionary},
    ])
    with NamedTemporaryFile(dir=WORK, delete=False) as output:
        try:
            while remaining:
                chunk = installer.read(min(65536, remaining))
                if not chunk:
                    raise EOFError("Truncated installer")
                output.write(decoder.decompress(chunk))
                remaining -= len(chunk)
            if not decoder.eof or decoder.unused_data:
                raise ValueError("Incomplete LZMA2 block")
            output.flush()
            os.replace(output.name, target)
        finally:
            Path(output.name).unlink(missing_ok=True)


if __name__ == "__main__":
    with (WORK / "mumu15.exe").open("rb") as installer:
        if hashlib.file_digest(installer, "sha256").hexdigest() != EXPECTED:
            raise SystemExit("版本或 SHA-256 不匹配")
        extract(installer, 236274322, WORK / "disk2.vdi")
        extract(installer, 236304734, WORK / "disk3.vdi")
        extract(installer, 236306451, WORK / "system.vdi")
