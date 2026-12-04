# ADR-0010: No idle voice engine with Bluetooth audio

**Status:** superseded by [ADR-0011](ADR-0011-macs-microphone-and-no-voice-processing-with-bluetooth-audio.md)

## Context

[ADR-0006](ADR-0006-voice-processing-as-an-option.md) keeps a voice processing engine prepared between dictations, assuming an idle one holds neither the microphone nor the output. On Pixel Buds Pro 2 that's false: as long as an engine with voice processing on exists, even never started and even bound to the built-in microphone, the earbuds' output drops from 44.1 kHz stereo to 16 kHz mono, their headset mode. Music between dictations sounds muffled.

## Decision

While the default input or output is a Bluetooth device, no voice engine is kept: each dictation builds one and drops it when it ends. The prepared engine of ADR-0006 stays for every other device.

Rejected:

- **No voice processing on Bluetooth**: earbud microphones are where noise suppression helps most.
- **Keep the engine anyway**: the option would degrade all audio for as long as the app runs.

**Confidence level:** upper-middle

## Consequences

- **[PROS]** With the option on, Bluetooth headphones play in stereo between dictations.
- **[CONS]** With Bluetooth audio and the option on, every dictation waits ~1.5 s for voice processing to start, during which the app doesn't respond; the start chime marks when it's listening.
- **[TRADE-OFFS]** Only Pixel Buds Pro 2 were measured; the rule covers all Bluetooth devices, since headset mode is how Bluetooth carries a microphone.
- **[TRADE-OFFS]** Aggregate and virtual devices can hide Bluetooth headphones, so they're treated as Bluetooth too, and dictating through them also starts ~1.5 s slower.
