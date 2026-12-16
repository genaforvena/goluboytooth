# Design

## Goals

1. Nobody has to care what is connected to what.
2. Crash-only: no behaviour relies on a particular connection staying alive. Every failure ends in
   the same recovery path, with no human.

## Model

- **One owner per radio link.** A hub box pairs with each peripheral once and keeps the bond.
  Computers never pair; they use the device over the network. Moving a device between computers is a
  routing change, not a reconnect.
- **Only two things are durable:** bonding keys, and the desired state ("this speaker is available
  to the house"). Everything else is rebuilt from observation.
- **Reconcile, do not sequence.** A loop compares desired with observed and fixes the difference. It
  holds no memory it cannot rebuild, so killing it is a normal event. There is no shutdown path.
- **Every failure is evidence.** Link traffic is recorded; each disconnect has a reason code; each
  distinct failure becomes a test that runs without hardware.
- **Peripherals see an ordinary host.** Compatibility is at the protocol level.

## Order of work

1. Measure: record the speaker on stock Linux (BlueZ), and report every drop with its reason.
   Do not reconnect by hand or by code during the first 24 hours, so the baseline is honest.
2. Reconcile over BlueZ: speaker reachable means speaker connected.
3. Break it on purpose: kill, reset, restart, silence. Fix what does not come back.
4. Network audio into the hub, buffered across link gaps.
5. Only where recorded failures show BlueZ is the cause: our own host stack on a dedicated dongle,
   starting from Google's Bumble. Not before.
6. Keyboard. Needs an answer for typing before an operating system is up.

## Limits

- A speaker that has switched itself off cannot be woken over Bluetooth, as far as we know. Whether
  a silent audio stream keeps it on is an open experiment.
- The radio chip's firmware stays closed.
- One hub is a single point of failure.
- Keystrokes on a network must be encrypted and authenticated.
