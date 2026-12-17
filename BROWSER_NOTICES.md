# Texo for Mac third-party notices

## Texo for Mac (v0.1.0) browser runtime · Magnetite CEF 156.0.31-25

Texo for Mac (v0.1.0) uses Magnetite CEF 156.0.31-25 on both Apple silicon (arm64) and Intel (x86_64). This document identifies the browser runtime components and release archives used across both Mac architectures. Other components retain their own notices, including the Phosphor and network licence resources.

Read the [application notice](app/Resources/Magnetite-NOTICES.txt) with the matching distribution's `LICENSE.txt` and `CREDITS.html`. The [upstream release](https://github.com/magnetite-browser/magnetite-cef/releases/tag/156.0.31-25) identifies the macOS build arguments and the [build run](https://github.com/magnetite-browser/magnetite-cef/actions/runs/48782644757). Both use `proprietary_codecs=true` and `ffmpeg_branding="Chrome"`.

### Distribution identity

The runtime version is `156.0.31+ge603d97+chromium-156.0.8078.152`. The archive names use `cef_binary_<version>_<platform>_minimal.tar.bz2`. The values below identify the final release archives. The matching `cef-runtime.txt` contains `codecs-` followed by the corresponding lowercase SHA-256.

| Mac target | Platform | Archive SHA-256 |
| --- | --- | --- |
| Apple silicon (arm64) | macosarm64 | `1dc9507ee9e242738a335ba0fa9316f71b574048b2c309cd3178c76e49c3cc6a` |
| Intel (x86_64) | macosx64 | `926f391c088415c7803a4545e13d4d6b7b8c9994bfc731e3e948b766660709e3` |

### Source and attribution

* The [CEF base](https://github.com/chromiumembedded/cef/tree/e603d97dd5cb8b0e37d8f1daa2bc5c7eab1aa7a5) retains the [BSD notice](https://github.com/magnetite-browser/magnetite-cef/blob/7573bf5ad7cd09609bd697feaf143482486f8deb/LICENSE.txt) of Marshall A. Greenblatt and Google Inc. The archive version preserves the CEF base identifier even with Magnetite's changes.
* **Magnetite CEF**. The [release source on magnetite/8078](https://github.com/magnetite-browser/magnetite-cef/tree/7573bf5ad7cd09609bd697feaf143482486f8deb) includes direct changes to CEF and additional [Chromium patches](https://github.com/magnetite-browser/magnetite-cef/tree/7573bf5ad7cd09609bd697feaf143482486f8deb/patch/patches). The [publisher's licence statement](https://github.com/magnetite-browser/magnetite-cef/blob/7573bf5ad7cd09609bd697feaf143482486f8deb/.github/README.md#licences) covers its changes and build materials under [EUPL-1.2](app/Resources/Magnetite-NOTICES.txt) ([upstream text](https://github.com/magnetite-browser/magnetite-cef/blob/7573bf5ad7cd09609bd697feaf143482486f8deb/magnetite/LICENSE)). The [patch descriptions](https://github.com/magnetite-browser/magnetite-cef/tree/7573bf5ad7cd09609bd697feaf143482486f8deb/magnetite/patches) and the archive's `Release/magnetite-patches.txt` describe capabilities across platforms. The release commit records the full set of changes.
* **OpenArch**. Magnetite's build script is based on OpenArch's build script. Preserve [Dominik Pfaffenbauer's MIT notice](app/Resources/Magnetite-NOTICES.txt) ([upstream text](https://github.com/magnetite-browser/magnetite-cef/blob/7573bf5ad7cd09609bd697feaf143482486f8deb/magnetite/LICENSES/OpenArch-MIT.txt)). This attribution concerns build tooling.
* **Chromium**. The Chromium Authors' [BSD licence](https://chromium.googlesource.com/chromium/src/+/refs/tags/156.0.8078.152/LICENSE) and the component-specific notices appear in the per-architecture credits. Use the [Chromium version actually built](https://chromium.googlesource.com/chromium/src/+/refs/tags/156.0.8078.152/) for source references.
* **FFmpeg**. The publisher identifies LGPL 2.1 or later. Chromium's [FFmpeg dependency](https://chromium.googlesource.com/chromium/src/+/refs/tags/156.0.8078.152/third_party/ffmpeg) resolves to [9db86ce5b5b454dfc96c435f9f0723012980c37f](https://chromium.googlesource.com/chromium/third_party/ffmpeg/+/9db86ce5b5b454dfc96c435f9f0723012980c37f/). Retain the [LGPL text](app/Resources/Magnetite-NOTICES.txt) ([upstream copy](https://chromium.googlesource.com/chromium/third_party/ffmpeg/+/9db86ce5b5b454dfc96c435f9f0723012980c37f/COPYING.LGPLv2.1)) and the [full component notices](https://chromium.googlesource.com/chromium/third_party/ffmpeg/+/9db86ce5b5b454dfc96c435f9f0723012980c37f/CREDITS.chromium), including the BSD, ISC and MIT entries.
* **Codecs**. The [build documentation](https://github.com/magnetite-browser/magnetite-cef/blob/7573bf5ad7cd09609bd697feaf143482486f8deb/.github/README.md#build-settings) describes H.264/AVC, AAC and H.265/HEVC decoding and OpenH264 encoding for WebRTC. The OpenH264 entry carries Cisco Systems' BSD notice. Codec support alone gives no assurance of separate patent coverage.

### Materials included in the macOS app bundle

Copy the single UTF-8 notice below unchanged. It includes the full texts of the Magnetite EUPL, FFmpeg LGPL and OpenArch MIT licences. Retain the two complete notices from the corresponding architecture's verified archive alongside it. Keep the existing version and runtime markers.

| Source | File in Contents/Resources |
| --- | --- |
| `app/Resources/Magnetite-NOTICES.txt` | `Magnetite-NOTICES.txt` |
| Archive `LICENSE.txt` | `CEF-LICENSE.txt` |
| Archive `CREDITS.html` | `CEF-CREDITS.html` |
