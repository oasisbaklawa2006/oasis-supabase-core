"""Generate only synthetic parser fixture candidates; no network/API credentials."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import wave

from PIL import Image, ImageDraw, ImageFont
from reportlab.pdfgen import canvas
from reportlab.lib.pagesizes import A4

ROOT = Path(__file__).resolve().parents[2]
XLSX = "xlsxwriter_formulas.xlsx"
XLSX_GIT_BLOB = "dd8315ed44c420371df69b11142293ab72aec38a"
TEXT = "Synthetic Genie Cashew 9 kg"
MAX_BYTES = 1048576


def canonical_workbook():
    path = ROOT / "supabase/functions/_shared/fixtures/genie-xlsx" / XLSX
    data = path.read_bytes()
    blob = hashlib.sha1(b"blob " + str(len(data)).encode("ascii") + b"\0" + data).hexdigest()
    if len(data) != 5415 or blob != XLSX_GIT_BLOB:
        raise ValueError("CANONICAL_WORKBOOK_DRIFT")
    return data


def generate(output):
    output.mkdir(parents=True, exist_ok=False)
    image = Image.new("RGB", (1200, 600), "white")
    draw = ImageDraw.Draw(image)
    font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 48)
    draw.text((80, 245), TEXT, font=font, fill="black")
    image.save(output / "order.png")
    pdf = canvas.Canvas(str(output / "order.pdf"), pagesize=A4, invariant=1)
    pdf.setFont("Helvetica", 22)
    pdf.drawString(45, 740, TEXT)
    pdf.showPage()
    pdf.save()
    subprocess.run(
        ["espeak", "-v", "en-in", "-s", "135", "-w", str(output / "order.wav"),
         "Synthetic Genie Cashew nine kilograms"],
        check=True,
    )
    with Image.open(output / "order.png") as png:
        if png.format != "PNG" or png.size != (1200, 600):
            raise ValueError("PNG_CONTRACT")
        png.verify()
    with wave.open(str(output / "order.wav")) as audio:
        if audio.getnchannels() != 1 or audio.getnframes() <= 0:
            raise ValueError("WAV_CONTRACT")
    if not (output / "order.pdf").read_bytes().startswith(b"%PDF-"):
        raise ValueError("PDF_CONTRACT")


def main():
    if len(sys.argv) != 2:
        raise ValueError("OUTPUT_DIRECTORY_REQUIRED")
    workbook = canonical_workbook()
    output = Path(sys.argv[1]).resolve()
    generate(output)
    data = {name: (output / name).read_bytes() for name in ("order.png", "order.pdf", "order.wav")}
    data[XLSX] = workbook
    if any(not 0 < len(value) <= MAX_BYTES for value in data.values()):
        raise ValueError("FIXTURE_SIZE_CONTRACT")
    manifest = {name: hashlib.sha256(value).hexdigest() for name, value in data.items()}
    manifest_bytes = (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode()
    (output / "manifest.json").write_bytes(manifest_bytes)
    print("CANDIDATE_ONLY; independent review required before smoke approval")
    print("manifest_sha256=" + hashlib.sha256(manifest_bytes).hexdigest())
    print("canonical_workbook_git_blob=" + XLSX_GIT_BLOB)


if __name__ == "__main__":
    main()
