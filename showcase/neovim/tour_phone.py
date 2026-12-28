"""Pretend capture service for the phone setup pictures. The QR code only opens louiselm.com."""
import json
from pathlib import Path
import runpy
import sys

here = Path(__file__).resolve().parent
if sys.argv[3] == "pair":
    print((here / "qr.txt").read_text(), end="")
elif sys.argv[3] == "status":
    print(json.dumps({
        "devices": [{"device_id": "11111111-2222-4333-8444-555555555555", "device_name": "My phone",
                     "paired_at_ms": 1798448400000, "last_delivery_at_ms": None}],
        "paired_device_count": 1,
        "network": {"receiver_url": "https://laptop.example:7391", "phone_reachable": True},
    }))
else:
    runpy.run_path(str(here.parents[1] / "tests/fixtures/setup_phone.py"), run_name="__main__")
