# ADR-0012: No voice processing

**Status:** accepted

## Context

[ADR-0011](ADR-0011-macs-microphone-and-no-voice-processing-with-bluetooth-audio.md) kept the **Reduce Background Noise** option of [ADR-0006](ADR-0006-voice-processing-as-an-option.md) on non-Bluetooth audio, with its voice processing engine prepared between dictations. On a MacBook Pro's own microphone and speakers, people in calls heard the user badly while the option was on, and fine with it off.

Measured with a second process recording the default microphone without voice processing, as Zoom or a browser call does:

- with no voice processing engine anywhere, it reads about -51 dBFS of room noise;
- as soon as another process creates one, even never started, it gets a configuration change and reads -70 to -84 dBFS, until that engine is released.

So a prepared engine cuts every call. Without one, turning voice processing on takes about 1.1 s on the built-in microphone: in the app the first audio came 0.9-1 s after the key press, against 0.1-0.3 s without it, and the words spoken before the start chime were lost. That is the delay ADR-0011 already removed for Bluetooth headphones.

## Decision

Dictation never uses voice processing, and the option is removed: other microphones now record plain, as with Bluetooth headphones since ADR-0011.

The rest of ADR-0011 is unchanged: with Bluetooth audio, dictation records from the Mac's microphone, opened directly.

Rejected:

- **An engine built at each dictation**: about a second before the first audio, with the first words lost, as with Bluetooth in ADR-0010.
- **The prepared engine, dropped while another app records**: calls still get the cut and a reconfiguration when they start, and every short use of the microphone by another app rebuilds a one-second engine.
- **Recording without voice processing until its engine is ready**: building the engine cut the recording for up to 1 s (ADR-0011).

**Confidence level:** upper-middle

## Consequences

- **[PROS]** On the built-in microphone dictation starts in 0.1-0.3 s, and Vociare never changes how other apps hear the microphone.
- **[CONS]** No noise reduction or echo cancellation in noisy rooms; its effect on dictation quality was never measured.
- **[TRADE-OFFS]** Only the MacBook Pro's microphone was measured; the decision covers every microphone.
