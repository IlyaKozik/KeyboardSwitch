"""Direct Bluetooth HID++ Easy-Switch for Logitech Pebble devices."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import ctypes
from contextlib import ExitStack
from pathlib import Path
import sys
import time

MODELS = {0xB036: "M350s", 0xB377: "K380s", 0xB342: "K380", 0xB362: "K380 for Mac"}


def request(device, index, function, payload=b"", reply=True):
    # HID++ long report, direct Bluetooth address, software ID 0xB.
    command = bytes([index, function << 4 | 0x0B])
    packet = (b"\x11\xff" + command + payload).ljust(20, b"\0")
    if device.write(packet) < len(packet):
        raise OSError("Incomplete HID++ write")
    if not reply:  # Switching away disconnects the device.
        return
    deadline = time.monotonic() + 0.25
    while time.monotonic() < deadline:
        data = bytes(device.read(64, 50))
        if len(data) < 6 or data[0] not in (0x10, 0x11) or data[1] not in (0, 255):
            continue
        if data[2:4] == command:
            return data[4:]
        if data[2] == 255 and data[3:5] == command:
            raise ValueError(f"HID++ error {data[5]:02x}")
    raise OSError("No HID++ response. Wake the device and retry.")


def candidates(rows):
    # A single Mac HID path can be listed once per usage. Two identical
    # mice, on the other hand, have different paths but the same product ID.
    paths = {}
    for row in rows:
        pid = row["product_id"]
        bus = row.get("bus_type") or 0
        if bus not in (0, 2) or (not bus and pid >> 12 != 0xB):
            continue  # HIDAPI Bluetooth or legacy Logitech Bluetooth ID
        if sys.platform != "darwin" and row.get("usage_page") not in (0xFF43, 0xFF00):
            continue
        paths.setdefault(row["path"], row)
    return list(paths.values())


def kind(dev, row):
    pid = row["product_id"]
    if pid in MODELS:
        return "mouse" if pid == 0xB036 else "keyboard"
    name = (row.get("product_string") or "").upper().replace(" ", "").replace("-", "")
    if "K380" in name:
        return "keyboard"
    if "M350S" in name:
        return "mouse"
    # Ask other Logitech devices for their HID++ device type (0x0005).
    index = request(dev, 0, 0, b"\x00\x05")[0]
    if index:
        return {0: "keyboard", 3: "mouse"}.get(request(dev, index, 2)[0])
    return None


def discover(dev, row, stage):
    role = kind(dev, row)
    if not role:
        raise OSError("not identified as a mouse or keyboard")
    if stage and role != stage:
        return role, None
    feature = request(dev, 0, 0, b"\x18\x14")[0]
    if not feature:
        raise OSError("Change Host (0x1814) unavailable")
    return role, feature


def release_keys():
    # Query the combined session and post only key-ups, before losing Bluetooth.
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    ptr = ctypes.c_void_p
    cg.CGEventSourceKeyState.argtypes = [ctypes.c_int32, ctypes.c_uint16]
    cg.CGEventSourceKeyState.restype = ctypes.c_bool
    cg.CGEventCreateKeyboardEvent.argtypes = [ptr, ctypes.c_uint16, ctypes.c_bool]
    cg.CGEventCreateKeyboardEvent.restype = ptr
    cg.CGEventPost.argtypes = [ctypes.c_uint32, ptr]
    cg.CGEventPost.restype = None
    cf.CFRelease.argtypes = [ptr]
    cf.CFRelease.restype = None
    for key in range(128):
        if key in (0x39, 0x4F) or not cg.CGEventSourceKeyState(0, key):  # Caps, F18
            continue
        event = cg.CGEventCreateKeyboardEvent(None, key, False)
        if event:
            cg.CGEventPost(0, event)
            cf.CFRelease(event)


def switch(hid, channel=None):
    if channel is not None and channel not in (1, 2, 3):
        raise ValueError("Choose channel 1, 2 or 3")
    if channel is None:
        if not run_stage(hid, None, None):
            raise OSError("No compatible device responded.")
        return
    if not run_stage(hid, channel, "keyboard"):
        raise OSError("Keyboard switch unconfirmed. Mouse left in place.")
    print("Keyboard stage complete. Switching mice.", flush=True)
    if not run_stage(hid, channel, "mouse"):
        raise OSError("No mouse accepted the switch request.")


def read_channel(dev, feature):
    count, current = request(dev, feature, 0)[:2]
    if not 0 <= current < count <= 3:
        raise ValueError("invalid host information")
    return current + 1


def run_stage(hid, channel, stage):
    start = time.monotonic()
    deadline = start + (2.0 if channel is not None else 4.5)
    errors = (OSError, ValueError, RuntimeError)

    def wait_for_slot(index):
        delay = start + index * 0.5 - time.monotonic()
        if delay > 0:
            time.sleep(delay)
        return time.monotonic() < deadline

    def process(number, row, first_slot):
        pid = row["product_id"]
        model = MODELS.get(pid) or row.get("product_string") or f"Logitech {pid:04X}"
        name = f"#{number} {model}"
        if stage and pid in MODELS and stage != ("mouse" if pid == 0xB036 else "keyboard"):
            return None
        sent = False
        feature = None
        for slot in range(first_slot, 4):
            if not wait_for_slot(slot):
                break
            try:
                with ExitStack() as stack:
                    dev = hid.device()
                    dev.open_path(row["path"])
                    stack.callback(dev.close)
                    if feature is None:
                        role, feature = discover(dev, row, stage)
                        if stage and role != stage:
                            return None
                    if channel is None:
                        print(f"{name} ({role}): channel {read_channel(dev, feature)}", flush=True)
                        return True
                    if time.monotonic() >= deadline:
                        break
                    if role == "keyboard" and not sent and sys.platform == "darwin":
                        release_keys()
                    if time.monotonic() >= deadline:
                        break
                    request(dev, feature, 1, bytes([channel - 1]), reply=False)
                    sent = True
                    print(f"{name}: requested channel {channel} ({slot + 1}/4)", flush=True)
                    if stage == "keyboard":
                        # Only interpret silence after a completed switch write.
                        time.sleep(min(0.1, max(0, deadline - time.monotonic())))
                        try:
                            if time.monotonic() >= deadline:
                                break
                            if read_channel(dev, feature) != channel:
                                continue
                            print(f"{name}: confirmed channel {channel}", flush=True)
                            return True
                        except OSError:
                            print(f"{name}: no reply after write. Assuming keyboard switched.", flush=True)
                            return True
                        finally:
                            if sys.platform == "darwin":
                                release_keys()
            except errors as error:
                print(f"{name}: attempt {slot + 1}/4: {error}", flush=True)
        return sent if stage == "mouse" else False

    # Each worker owns a separate HID path. A sleeping mouse cannot hold up the keyboard.
    jobs = {}
    with ThreadPoolExecutor(max_workers=8) as pool:
        for slot in range(4):
            if not wait_for_slot(slot):
                break
            try:
                rows = candidates(hid.enumerate(0x046D))
            except errors as error:
                print(f"Discovery failed ({error})", flush=True)
                continue
            for row in rows:
                path = row["path"]
                if path not in jobs:
                    jobs[path] = pool.submit(process, len(jobs) + 1, row, slot)
            if channel is None and jobs:
                break
        results = [job.result() for job in jobs.values()]
    if time.monotonic() >= deadline:
        return False
    return any(results) and (stage != "keyboard" or False not in results)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("channel", nargs="?", type=int, choices=(1, 2, 3),
                        help="Omit to check connected devices without switching.")
    args = parser.parse_args()
    if sys.platform == "win32":
        sys.path.insert(0, str(Path(__file__).parent / "Windows" / "_deps"))
    import hid
    if sys.platform == "darwin":
        # Never seize the system keyboard or mouse.
        library = ctypes.CDLL(hid.__file__)
        library.hid_darwin_set_open_exclusive(0)
    switch(hid, args.channel)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ImportError, AttributeError, ValueError) as error:
        sys.exit(f"Bluetooth switch failed: {error}")
