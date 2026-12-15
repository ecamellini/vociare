# ADR-0011: The Mac's microphone and no voice processing with Bluetooth audio

**Status:** superseded by [ADR-0012](ADR-0012-no-voice-processing-engine-outside-a-dictation-or-during-calls.md)

## Context

[ADR-0010](ADR-0010-no-idle-voice-engine-with-bluetooth-audio.md) kept voice processing on Bluetooth audio but built its engine at each dictation, since an idle one drops Bluetooth headphones to 16 kHz mono. On Pixel Buds Pro 2 that start is too slow to use:

- without voice processing, the first audio arrives after 0.4-0.6 s, the time the earbuds take to open their microphone;
- with voice processing, after 1.8-2.5 s, and the first words are often lost.

Recording without voice processing while its engine was built, then switching to it, didn't help: building the engine interrupted the other recording for up to 1 s, and words were lost mid-dictation.

## Decision

While the default input is a Bluetooth device, dictation records from the Mac's built-in microphone, if it has one and the lid is open: the dictation key is on the Mac, so the user is within reach of it. Other microphones the user picks are kept.

It's opened directly through a HAL unit, not AVAudioEngine: AVAudioEngine always opens the default input first, even when told to use another device, so the Buds still delayed the first audio to 0.7-2.1 s. Opened directly, the built-in microphone delivers it in 0.1-0.15 s and the earbuds stay in stereo mode during the dictation too.

Without the Mac's microphone (none, or the lid closed), the earbuds' is opened the same way: after their switch to headset mode AVAudioEngine got no audio at all, 3 times out of 3 with the lid closed, while opened directly it delivers audio once the switch is done, about 0.75 s, then 0.1 s while they stay in headset mode.

While the default input or output is a Bluetooth device, dictation records without voice processing, even with **Reduce Background Noise** on. On other devices the option works as in [ADR-0006](ADR-0006-voice-processing-as-an-option.md), with its engine prepared in the background.

The start chime now always waits for the first captured audio, not only with voice processing: with the earbuds' microphone, still used when the Mac's isn't available, it would otherwise play half a second before the microphone records.

Rejected:

- **An engine built at each dictation** (ADR-0010): ~2 s before the first audio.
- **Recording without voice processing until its engine is ready**: building the engine cut the recording for up to 1 s.
- **AVAudioEngine pointed at the built-in microphone**: it opens the earbuds first, 0.7-2.1 s.
- **The earbuds' microphone**: half a second to open, and 16 kHz audio in headset mode.

**Confidence level:** upper-middle

## Consequences

- **[PROS]** With Bluetooth headphones on, dictation starts in about 0.1 s, and music stays stereo during dictations too.
- **[CONS]** No noise reduction while Bluetooth headphones play, and the earbuds' microphone isn't used even when it would hear the voice better.
- **[TRADE-OFFS]** Only Pixel Buds Pro 2 were measured; the rule covers all Bluetooth devices, and aggregate and virtual devices, which can hide them.
