# KeyboardSwitch

Switch compatible Logitech Bluetooth keyboards and mice to the same Easy-Switch channel. Pair each device with the same computer on each channel.

On Windows, run [Caps Shortcuts.bat](Windows/Caps%20Shortcuts.bat). On macOS, run `bash Mac/caps-shortcuts.sh` from this folder. Keep `switch_host.py` beside the shell script.

Hold **Caps Lock**, press **1**, **2**, or **3**, then release both keys. A new shortcut cancels pending retries. Press **Ctrl+C** to stop listening.

## How it works

1. **Keyboard first.** The script sends the selected channel even if it's already active. It sends key-up events for held keys before and after switching to help prevent stuck keys.
2. **Check the result.** After a successful write, the script waits about 100 ms and asks the keyboard for its channel. If the keyboard reports the requested channel or stops responding, the mouse can follow. If it reports another channel, the script retries. If the keyboard stage fails, the mouse stays put.
3. **Mouse second.** Each compatible mouse gets its own switch commands for the same channel, without waiting for confirmation.

Each stage allows up to four attempts at 0, 500, 1,000, and 1,500 ms within a two-second window. The full sequence takes up to about four seconds.

**Why silence counts as success**  
Switching away can disconnect Bluetooth before the keyboard replies. An unrelated timeout after a successful write can look the same, so the mouse may occasionally move while the keyboard stays behind.
