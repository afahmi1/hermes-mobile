"""Synthetic paged chat history for simulator checks."""
import json


def pages(directory, total):
    rows = []
    for number in range(1, total + 1):
        text = f"Row {number:03} scroll reference"
        if number % 13 == 0:
            lines = [f"let value{i} = {i}" for i in range(18)]
            text += "\n\n```swift\n" + "\n".join(lines) + "\n```"
        if number % 17 == 0:
            lines = [f"| {i} | result |" for i in range(12)]
            text += "\n\n| Key | Value |\n|---|---|\n" + "\n".join(lines)
        rows.append({"id": number, "role": "user" if number % 2 else "assistant",
                     "content": text, "timestamp": 1700000000 + number})

    for offset in range(0, total, 100):
        end = total - offset
        suffix = f"@{offset}" if offset else ""
        page = {"data": rows[max(0, end - 100):end], "has_more": end > 100,
                "next_offset": offset + 100}
        (directory / f"demo-thermocline{suffix}.json").write_text(json.dumps(page))
