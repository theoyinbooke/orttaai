# Coach voices

Scene partners and coach feedback notes can speak in natural on-device voices.
They are synthesized on Apple Silicon's Neural Engine by **Gradium Phonon 13.3M**
(`gradium/phonon-13.3m-en`, CC BY-NC 4.0 weights, non-commercial use) with
Apache-2.0 voice embeddings (`gradium/phonon-voices`), driven by Gradium's
`xn-ptts` 0.9.0 Core ML runtime (MIT / Apache-2.0).

The single verified Core ML bundle (`33.7 MB`, SHA-256 checked against
`theoyinbooke/phonon-coreml` release `v0.9.0-13.3m`) downloads once into
`<Model Folder>/Coach voices/phonon-13.3m-69ad221909af` from **Cast › Models**
or Coach setup. During install, Core ML packages compile for this Mac, raw
`.mlpackage` directories are removed to save space, and any legacy Pocket TTS /
Phonon 31M voice folders (~700 MB) are reclaimed automatically once Phonon 13.3M
loads cleanly on the Neural Engine.

Until the voice bundle is installed, or whenever it can't speak, Coach falls
back to the Mac's built-in voice.

## Speaker mapping

Each speaker uses an ANE-calibrated loudness gain matching 0.11 RMS with a soft
knee limiter (0.85 → 0.98) and an 8 ms fade-in:

| Speaker | Role | Phonon 13.3M voice | Gain |
|---|---|---|---:|
| Atlas | AI coding agent | Preston | 0.74 |
| Ola | Client in Lagos | Micah | 0.91 |
| Dami | Teammate | Easton | 0.87 |
| Priya | Manager | Imogen | 0.66 |
| Sam | Newcomer | Juniper | 0.95 |
| Jordan / Coach notes | Custom scenes & read-aloud | Harper | 0.76 |
