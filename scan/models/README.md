# Text recognition models

| File | What it does | SHA-256 |
|---|---|---|
| `detection.onnx` | Marks where text is | `090f04abcd9d9a7498bc4ebf677e4cb9bdce1fe4197ddb7e529f1ef44e1ff94f` |
| `recognition.onnx` | Reads one line | `265eb653292134193907060cee87e75d6d99f65d49f2efa10d6dc52e15171190` |
| `characters.txt` | The characters it knows, in the order of its output | |

They are PaddleOCR's PP-OCRv6 "small" models, made by Baidu and licensed under Apache-2.0 (`LICENSE`). They come from the `rapidocr` 3.10.1 package on PyPI, which publishes them in ONNX format with their checksums.

`make_models.py` makes these files from that package and checks the checksums. **One change was made:** the recognition model knows 18,708 characters, most of them Chinese. The script keeps the 329 Latin letters, digits and signs. That halves the file, and the model can't mistake a smudge for a Chinese character. The remaining weights are as published.

To support another script, change `wanted` in `make_models.py` and run it again.

The models are data, not code. They are compiled into the app and never downloaded.
