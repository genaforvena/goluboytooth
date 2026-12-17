# Acceptance

Status is one of `todo`, `landed` (builder, with a test), `verified` (breaker only), `owner`
(needs a person or hardware a mind does not have).

| ID | Behaviour | Status |
|---|---|---|
| 0.1 | `tools/leakcheck.sh` rejects a device address, a capture file and a link key, and accepts ordinary code; it runs in the pre-commit hook and CI | verified |
| 1.1 | A dependency-free decoder in Zig reads a btsnoop capture and lists every connect and disconnect with its time and reason code; a truncated or unknown file is reported as such, never as "no drops" | verified |
| 0.2 | The leak check of row 0.1 is rewritten in Zig with the same cases; the Python file and its tests are deleted; hook and CI run the Zig one | verified |
| 1.2 | A report from at least 24 hours of the real speaker: each drop, its reason, how long it lasted, with no device address in the public text | verified |
| 2.1 | With the desired state set, a reachable bonded speaker is connected within 30 seconds; the loop is tested against a fake BlueZ | verified |
| 2.2 | `kill -9` of the loop at any moment: the service restarts it and it converges with no saved state | verified |
| 2.3 | Radio powered off and on: connected again within 60 seconds, unaided | verified |
| 2.4 | An unreachable speaker causes bounded, backed-off retries and a visible UNKNOWN, never a tight loop or a false "connected" | verified |
| 2.5 | Connecting the speaker never changes the box's default audio output | verified |
| 2.6 | The speaker switched off and on again: sound is back with nobody touching a computer | owner |
| 2.7 | The hub rebooted: the same | owner |
| 2.8 | Restart of `bluetoothd`: the same | owner |
| 3.1 | Experiment: does a silent stream stop the speaker's idle power-off? Recorded answer with the capture's evidence (2026-12-17 run: capture stopped at 07:16Z, silence stream still running; needs root capture restored; see [baseline-report](baseline-report.md#silent-stream-experiment-row-31)) | owner |
| 4.1 | Another computer plays to the speaker over the network without knowing it is Bluetooth; a link gap shorter than the buffer loses no audio | verified |
| 5.1 | Every distinct failure seen so far replays as a test with no radio | verified |
| 6.1 | Decision, from the recorded failures, on whether to replace BlueZ with our own stack; a raw-radio spike needs a dedicated dongle | owner |
| 7.1 | The keyboard belongs to the house too (needs its model and a plan for pre-boot typing) | owner |
