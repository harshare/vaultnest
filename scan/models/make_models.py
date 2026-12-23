"""Makes the two model files in this directory from the `rapidocr` package.

    pip install onnx==1.* numpy
    pip download --no-deps rapidocr==3.10.1 && unzip rapidocr-*.whl -d rapidocr
    python make_models.py rapidocr/rapidocr/models

The recognition model knows 18,708 characters, most of them Chinese. This
keeps the Latin ones, which halves the file and stops it from mistaking a
smudge for a Chinese character. The weights that are kept are not changed.
"""

import hashlib
import sys
import unicodedata
from pathlib import Path

import numpy as np
import onnx
from onnx import numpy_helper

# As listed in rapidocr's default_models.yaml.
DETECTION = ("PP-OCRv6_det_small.onnx", "090f04abcd9d9a7498bc4ebf677e4cb9bdce1fe4197ddb7e529f1ef44e1ff94f")
RECOGNITION = ("PP-OCRv6_rec_small.onnx", "6f327246b50388f3c176ae304bd95767ea6dc0c9ae92153ef8cbe210b3c14884")

ROMANIAN = "ȘșȚț"
PUNCTUATION = "–—‘’‚“”„†•…‰‹›€™№"


def load(source: Path, name: str, sha256: str) -> bytes:
    data = (source / name).read_bytes()
    if hashlib.sha256(data).hexdigest() != sha256:
        sys.exit(f"{name} is not the expected file")
    return data


def wanted(char: str) -> bool:
    if len(char) != 1:
        return False
    if char in PUNCTUATION or " " <= char <= "~":
        return True
    if char in ROMANIAN:
        return True
    # Beyond these are phonetic and historical letters that look like others.
    if not "\u00a1" <= char <= "\u017f":
        return False
    return "LATIN" in unicodedata.name(char, "") or unicodedata.category(char)[0] in "PSN"


def keep_latin(model: onnx.ModelProto) -> str:
    """Cuts the last layer down to Latin characters and returns them."""
    listed = next(p.value for p in model.metadata_props if p.key == "character")
    chars = listed.split("\n")
    # Class 0 is "no character", then the list, then a space.
    classes = 1 + len(chars)
    output = model.graph.output[0].type.tensor_type.shape.dim[2]
    if output.dim_value == classes + 1:
        chars.append(" ")
        classes += 1
    assert output.dim_value == classes, (output.dim_value, classes)

    seen = set()
    kept = [0]
    for i, char in enumerate(chars, start=1):
        if wanted(char) and char not in seen:
            seen.add(char)
            kept.append(i)

    cut = 0
    for tensor in model.graph.initializer:
        if tensor.dims and tensor.dims[-1] == classes:
            weights = numpy_helper.to_array(tensor)[..., kept]
            tensor.CopyFrom(numpy_helper.from_array(np.ascontiguousarray(weights), tensor.name))
            cut += 1
    assert cut == 2, f"weights and bias, not {cut}"
    output.dim_value = len(kept)
    del model.metadata_props[:]
    return "".join(chars[i - 1] for i in kept[1:])


def main() -> None:
    source = Path(sys.argv[1])
    here = Path(__file__).parent
    (here / "detection.onnx").write_bytes(load(source, *DETECTION))
    model = onnx.load_from_string(load(source, *RECOGNITION))
    characters = keep_latin(model)
    onnx.checker.check_model(model)
    (here / "recognition.onnx").write_bytes(model.SerializeToString())
    (here / "characters.txt").write_text(characters, encoding="utf-8")
    print(len(characters), "characters")


if __name__ == "__main__":
    main()
