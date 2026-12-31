# Freefall startup on macOS

[Watch the whole test desktop](./freefall-3613.mp4) · [Observed CLI messages and browser results](./startup.json) · [Offline reproducer](./startup_mac.py)

A free TCP port can look busy when the local control socket path exceeds the system limit. On this Mac the same command started at 103 bytes and failed at 104. The count includes the full encoded path and socket filename. Other platforms can have different limits. The branch changes the error message. To demonstrate recovery I supplied a shorter temporary home in both builds.

## Look for these results

| Time | What happens |
| --- | --- |
| 00:03 | Main reports a port conflict even with the port free. |
| 00:09 | With a real listener holding the port, the same port diagnostic is correct. |
| 00:13–00:27 | The listener has been released. The server starts, the Linux client opens the Python pathlib bookmark, and Chromium displays the requested page. |
| 00:35 | The branch identifies the long socket path. The diagnostic includes neither a traceback nor the test home. |
| 00:39 | A real conflict still reports the busy port. |
| 00:43–00:58 | With the port free again the same task succeeds. The terminal shows both outcomes. |

This is one continuous 1440 × 900 recording of an isolated Linux X11 desktop. The terminal on the right launches the tests through a bridge and displays the diagnostic or listening line returned by each native macOS process. It also shows the failure exit codes and the Linux client's result. The browser on the left is Chromium. The test harness checks the address bar and page title after each task and resets the browser to the same index between runs.

The main revision is `fa158a33c32015ba89e0bc81e23e38678ca09824`. The branch revision is `ffb730298bcdd7557da02351b67362e06834ee94`. Only the server checkout changes. Both runs use the same Linux client from main, the same local model and the same port. The recording's SHA-256 is `248de6637df84d96ffe3198c33dcfdf0b311508e33a212498f90fc0bb5d889eb`.

## Reproduce the error without a model

Use a checkout of each revision on macOS. Save `startup_mac.py` outside the checkout and set `REPRO` to its absolute path. Run the following from each repository root.

```sh
make venv
.venv/bin/python -B "$REPRO"
```

The script starts `python -Bu -m freefall serve --host 127.0.0.1 --port "$PORT" --stt off --provider fake:demo` with a private temporary home. It checks the three cases against one ephemeral port per run. The held case binds a real listener. After the successful start the script stops the server and checks the port can be bound again. This offline check is independent of the recorded browser run. Its output appears under `separateOfflineStartupCheck` in `startup.json`.

## Test environment for the recording

The server ran on macOS 26.7.3, Apple M5, CPython 3.12.15. The client ran in a Linux guest with a loopback bridge to the server. The browser used a clean profile with three bookmarks for the Python 3.13.18 [shutil](https://docs.python.org/3.13/library/shutil.html), [pathlib](https://docs.python.org/3.13/library/pathlib.html) and [tempfile](https://docs.python.org/3.13/library/tempfile.html) pages. Each bookmark title starts with `Python ` followed by the module name. The guest served a local copy of those public docs on port 8443. The initial page was `/library/filesys.html`. The bridge carries the client connection to the Mac. The recording captures only the Linux desktop.

Two local llama.cpp instances used the [same Qwen3-VL-2B-Instruct weights and projector](https://huggingface.co/Qwen/Qwen3-VL-2B-Instruct-GGUF/tree/52d6c8ffea26cc873ac5ad116f8631268d7eb503). The planner on port 46371 used [the command grammar](./named.gbnf). The verifier on port 46374 used [the answer schema](./decision.json). They specify output formats. The model picks the command, target and score. Both instances used the Q4_K_M weights, Q8_0 projector, one slot, a 15360-token context, seed 3217 and temperature 0. Supply local endpoint credentials only in the isolated test environment.

Point `CONFIG` at a temporary file with the following content.

```toml
max_tokens = 120
log_sessions = true
app_notes = false
pointer = ""
[base_urls]
openai = "http://127.0.0.1:46374/v1"
openai-compatible = "http://127.0.0.1:46371/v1"
```

Use a clean private test home per launch. The test sets `HOME` and `CFFIXED_USER_HOME` to that directory and varies its name so the byte length of the full `.freefall/control-46372.sock` path is 104, 103 and 103 in order. First ensure a test listener can bind port 46372 and release it. Hold the port open for the second launch. Release it for the third. Run the following command each time.

```sh
python -B -u -m freefall serve --host 127.0.0.1 --port 46372 --config "$CONFIG" \
  --provider openai-compatible:Qwen3-VL-2B-Instruct \
  --decider 'split:structured:openai:Qwen3-VL-2B-Instruct|local' --stt off --only-named-hosted
```

After the successful launch run this command only against the isolated test browser, with `BROWSER_PID` set to its process ID.

```sh
TASK='Open the "Python pathlib" bookmark and leave that document displayed.'
freefall-linux --brain ws://127.0.0.1:46372/v1/session --mode background \
  --private "pid:$BROWSER_PID" --max-width 640 --yes --seconds 95 --text "$TASK"
```

Check the client exit, title and address against the observations in `startup.json`. The two recorded launches each dispatched a single `press "Python pathlib"`. Both reached `/library/pathlib.html` and returned `done`.
