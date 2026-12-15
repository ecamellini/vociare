# ADR-0012: No voice processing engine outside a dictation, or during calls

**Status:** accepted

## Context

[ADR-0011](ADR-0011-macs-microphone-and-no-voice-processing-with-bluetooth-audio.md) kept the engine of [ADR-0006](ADR-0006-voice-processing-as-an-option.md) prepared between dictations on non-Bluetooth audio, assuming an idle one affects no other app. It does: on a MacBook Pro's own microphone and speakers, people in calls heard the user badly while **Reduce Background Noise** was on, and fine with it off.

Measured with a second process recording the default microphone without voice processing, as Zoom or a browser call does:

- with no voice processing engine anywhere, it reads about -51 dBFS of room noise;
- as soon as another process creates one, even never started, it gets a configuration change and reads -70 to -84 dBFS, until that engine is released;
- a recorder that itself uses voice processing isn't cut the same way.

Turning voice processing on takes about 1.1 s on the built-in microphone, and the first audio arrives about 1.25 s after the engine is created; a prepared engine gave it in 0.13-0.19 s.

## Decision

A voice processing engine exists only while a dictation records: each dictation with the option on builds one and releases it when it ends.

A dictation records without voice processing while another app records from the default microphone, so dictating during a call doesn't cut the call. Apps are checked one by one: system listeners such as Siri's show as recording without using a device, and don't count. A call started during a dictation is cut until the dictation ends.

With Bluetooth audio nothing changes from ADR-0011: dictation records from the Mac's microphone, opened directly, without voice processing.

Rejected:

- **Keep the prepared engine and drop it when another app starts the microphone**: the call app still gets the cut and two reconfigurations at the start of every call, and every short use of the microphone by another app rebuilds a one-second engine.
- **The microphone device's own "in use" state**: playback alone sets it on a headset that is one device for both directions, so music would turn the option off.
- **Remove the option**: outside calls it no longer affects other apps, and in noisy rooms it's the user's choice.
- **Switch to voice processing mid-dictation when the microphone frees up, or away from it when a call starts**: building an engine during a recording cut it for up to 1 s (ADR-0011).

**Confidence level:** upper-middle

## Consequences

- **[PROS]** With the option on, calls and other recording apps hear the microphone as without Vociare, except during a dictation that started before them.
- **[CONS]** Every dictation with voice processing waits about 1.2 s for the first audio, during which the app doesn't respond; the start chime marks when it's listening.
- **[CONS]** No noise reduction for dictations during a call or while another app records.
- **[TRADE-OFFS]** Only the MacBook Pro's microphone was measured; the rule covers every non-Bluetooth microphone.
- **[TRADE-OFFS]** An app recording through an aggregate device of its own isn't seen as using the microphone, so a dictation during its call still cuts it.
