"""Publishes a text report as check annotations, which can be read without a login or an artifact."""
import sys

SIZE, COUNT = 3800, 10      # what one annotation and one step may hold

title, path = sys.argv[1:3]
with open(path, encoding="utf-8", errors="replace") as report:
    text = report.read()
chunks = [text[i:i + SIZE] for i in range(0, len(text), SIZE)]
if len(chunks) > COUNT:
    chunks[COUNT - 1:] = ["... report cut short"]
for i, chunk in enumerate(chunks, 1):
    message = chunk.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    print(f"::notice title={title} {i} of {len(chunks)}::{message}")
