# Third-party software notices

This inventory covers the dependencies resolved by the locked Cargo manifests in this repository (`Cargo.lock` for Rust Core and `texo-agent/Cargo.lock` for the built-in agent), including optional, development, and platform-specific packages. Each package record below comes from the `Cargo.toml` in the registry archive whose SHA-256 matches the lockfile. The project licenses in the repository root (`GPL-3.0-only`), `crates/texo-crypto` (`Apache-2.0`), `network/LICENSE-PATCH` (`Apache-2.0`), and `crates/texo-agent-protocol` (`MIT`) grant rights to first-party material.

## Native components

| Component | Pinned input and applicable terms |
|---|---|
| Ghostty / libghostty | Native macOS SwiftPM wrapper `Lakr233/libghostty-spm` (`2.2.2026120701`, MIT) and `Lakr233/DisplayLink` (`3.0.1`, MIT); native VT sources pinned by `libghostty-vt-sys`, MIT. `libghostty-vt` and `libghostty-vt-sys` declare `MIT OR Apache-2.0`. The native build graph includes Highway, uucode, libxev, vaxis, zigimg, zf, zig-objc, and z2d (`MPL-2.0`). See [Zig and native notices](licenses/ghostty-build-notices.txt) and [Native notice](licenses/ghostty-LICENSE). |
| Tailscale engine | Upstream Tailscale engine (`BSD-3-Clause`) pinned in `network/engine.json`. Original added lines in `network/operator.patch` are `Apache-2.0`. See [Engine notice](network/LICENSE.engine) and [Patch license](network/LICENSE-PATCH). |
| Zstandard | `zstd`, `zstd-safe`, and `zstd-sys` (`MIT OR Apache-2.0`); bundled C library uses `BSD-3-Clause`. See [Binding and upstream notices](network/compression-LICENSES.txt). |
| CEF / Chromium | Texo for Mac (v0.1.0) uses Magnetite CEF 156.0.31-25 on both Apple silicon and Intel. The [CEF base](licenses/cef-LICENSE.txt) uses BSD-3-Clause. The publisher identifies Magnetite's changes and build materials as EUPL-1.2. See [sources, archive digests and component credits](BROWSER_NOTICES.md) and the [Magnetite, FFmpeg and OpenArch notices](app/Resources/Magnetite-NOTICES.txt). Preserve the unmodified `Magnetite-NOTICES.txt` and the matching archive's `LICENSE.txt` and `CREDITS.html` (renamed `CEF-LICENSE.txt` and `CEF-CREDITS.html`) in `Contents/Resources/`. Chromium, codecs and other components retain their own terms. |
| Argon2id & Crypto | RustCrypto `argon2`, `aes-gcm`, `hkdf`, `hmac`, `sha2`, `blake2`, and `zeroize` (`MIT OR Apache-2.0`). |
| SQLite | `libsqlite3-sys` includes the SQLite amalgamation (public-domain dedication); Rust bindings retain their licenses below. |
| TLS & root data | `rustls`, `ring` (`Apache-2.0 AND ISC`), and `webpki-roots` (`CDLA-Permissive-2.0`). |
| Phosphor Icons | Bundled `browser` duotone icon (`app/Resources/PhosphorBrowser.svg`, `MIT`, Copyright (c) 2023 Phosphor Icons). Preserve `Phosphor-LICENSE.txt` in `Contents/Resources/`. See [Phosphor Icons license](app/Resources/Phosphor-LICENSE.txt). |

The [registry notice collection](licenses/rust-notices.txt) indexes license, notice, and copyright files provided by locked crate archives.

## Cargo registry inventory

| Package and source | Version | Upstream license expression | Used by |
|---|---|---|---|
| [adler2](https://docs.rs/crate/adler2/2.0.1/source/) | 2.0.1 | 0BSD OR MIT OR Apache-2.0 | texo-core |
| [aead](https://docs.rs/crate/aead/0.5.2/source/) | 0.5.2 | MIT OR Apache-2.0 | texo-core |
| [aes](https://docs.rs/crate/aes/0.8.4/source/) | 0.8.4 | MIT OR Apache-2.0 | texo-core |
| [aes-gcm](https://docs.rs/crate/aes-gcm/0.10.3/source/) | 0.10.3 | Apache-2.0 OR MIT | texo-core |
| [ahash](https://docs.rs/crate/ahash/0.8.12/source/) | 0.8.12 | MIT OR Apache-2.0 | texo-core |
| [aho-corasick](https://docs.rs/crate/aho-corasick/1.1.5/source/) | 1.1.5 | Unlicense OR MIT | texo-core, texo-agent |
| [anstream](https://docs.rs/crate/anstream/1.0.0/source/) | 1.0.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [anstyle](https://docs.rs/crate/anstyle/1.0.14/source/) | 1.0.14 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [anstyle-parse](https://docs.rs/crate/anstyle-parse/1.0.0/source/) | 1.0.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [anstyle-query](https://docs.rs/crate/anstyle-query/1.1.5/source/) | 1.1.5 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [anstyle-wincon](https://docs.rs/crate/anstyle-wincon/3.0.11/source/) | 3.0.11 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [anyhow](https://docs.rs/crate/anyhow/1.0.104/source/) | 1.0.104 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [arbitrary](https://docs.rs/crate/arbitrary/1.5.0/source/) | 1.5.0 | MIT OR Apache-2.0 | texo-core |
| [argon2](https://docs.rs/crate/argon2/0.5.3/source/) | 0.5.3 | MIT OR Apache-2.0 | texo-core |
| [asn1-rs](https://docs.rs/crate/asn1-rs/0.6.2/source/) | 0.6.2 | MIT OR Apache-2.0 | texo-core |
| [asn1-rs](https://docs.rs/crate/asn1-rs/0.7.2/source/) | 0.7.2 | MIT OR Apache-2.0 | texo-core |
| [asn1-rs-derive](https://docs.rs/crate/asn1-rs-derive/0.5.1/source/) | 0.5.1 | MIT OR Apache-2.0 | texo-core |
| [asn1-rs-derive](https://docs.rs/crate/asn1-rs-derive/0.6.0/source/) | 0.6.0 | MIT OR Apache-2.0 | texo-core |
| [asn1-rs-impl](https://docs.rs/crate/asn1-rs-impl/0.2.0/source/) | 0.2.0 | MIT/Apache-2.0 | texo-core |
| [async-broadcast](https://docs.rs/crate/async-broadcast/0.7.2/source/) | 0.7.2 | MIT OR Apache-2.0 | texo-core |
| [async-channel](https://docs.rs/crate/async-channel/2.5.0/source/) | 2.5.0 | Apache-2.0 OR MIT | texo-core |
| [async-trait](https://docs.rs/crate/async-trait/0.1.92/source/) | 0.1.92 | MIT OR Apache-2.0 | texo-core |
| [atomic-waker](https://docs.rs/crate/atomic-waker/1.1.2/source/) | 1.1.2 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [autocfg](https://docs.rs/crate/autocfg/1.5.1/source/) | 1.5.1 | Apache-2.0 OR MIT | texo-core |
| [base64](https://docs.rs/crate/base64/0.22.1/source/) | 0.22.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [base64](https://docs.rs/crate/base64/0.23.1/source/) | 0.23.1 | MIT OR Apache-2.0 | texo-core |
| [base64ct](https://docs.rs/crate/base64ct/1.8.3/source/) | 1.8.3 | Apache-2.0 OR MIT | texo-core |
| [bit-vec](https://docs.rs/crate/bit-vec/0.9.1/source/) | 0.9.1 | Apache-2.0 OR MIT | texo-core |
| [bitflags](https://docs.rs/crate/bitflags/1.3.2/source/) | 1.3.2 | MIT/Apache-2.0 | texo-core |
| [bitflags](https://docs.rs/crate/bitflags/2.13.1/source/) | 2.13.1 | MIT OR Apache-2.0 | texo-core |
| [bitflags](https://docs.rs/crate/bitflags/2.13.2/source/) | 2.13.2 | MIT OR Apache-2.0 | texo-agent |
| [blake2](https://docs.rs/crate/blake2/0.10.6/source/) | 0.10.6 | MIT OR Apache-2.0 | texo-core |
| [block-buffer](https://docs.rs/crate/block-buffer/0.10.4/source/) | 0.10.4 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [bstr](https://docs.rs/crate/bstr/1.13.1/source/) | 1.13.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [bumpalo](https://docs.rs/crate/bumpalo/3.20.3/source/) | 3.20.3 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [bytecheck](https://docs.rs/crate/bytecheck/0.8.3/source/) | 0.8.3 | MIT | texo-core |
| [bytecheck_derive](https://docs.rs/crate/bytecheck_derive/0.8.3/source/) | 0.8.3 | MIT | texo-core |
| [byteorder](https://docs.rs/crate/byteorder/1.5.0/source/) | 1.5.0 | Unlicense OR MIT | texo-core |
| [bytes](https://docs.rs/crate/bytes/1.12.1/source/) | 1.12.1 | MIT | texo-core, texo-agent |
| [cc](https://docs.rs/crate/cc/1.4.3/source/) | 1.4.3 | MIT OR Apache-2.0 | texo-core |
| [cc](https://docs.rs/crate/cc/1.4.7/source/) | 1.4.7 | MIT OR Apache-2.0 | texo-agent |
| [ccm](https://docs.rs/crate/ccm/0.5.0/source/) | 0.5.0 | Apache-2.0 OR MIT | texo-core |
| [cfg-if](https://docs.rs/crate/cfg-if/1.0.4/source/) | 1.0.4 | MIT OR Apache-2.0 | texo-core |
| [cfg-if](https://docs.rs/crate/cfg-if/1.0.5/source/) | 1.0.5 | MIT OR Apache-2.0 | texo-agent |
| [cfg_aliases](https://docs.rs/crate/cfg_aliases/0.1.1/source/) | 0.1.1 | MIT | texo-core |
| [cfg_aliases](https://docs.rs/crate/cfg_aliases/0.2.2/source/) | 0.2.2 | MIT | texo-core, texo-agent |
| [chacha20](https://docs.rs/crate/chacha20/0.10.1/source/) | 0.10.1 | MIT OR Apache-2.0 | texo-core |
| [chacha20](https://docs.rs/crate/chacha20/0.10.2/source/) | 0.10.2 | MIT OR Apache-2.0 | texo-agent |
| [cipher](https://docs.rs/crate/cipher/0.4.4/source/) | 0.4.4 | MIT OR Apache-2.0 | texo-core |
| [clap](https://docs.rs/crate/clap/4.6.5/source/) | 4.6.5 | MIT OR Apache-2.0 | texo-core |
| [clap](https://docs.rs/crate/clap/4.6.7/source/) | 4.6.7 | MIT OR Apache-2.0 | texo-agent |
| [clap_builder](https://docs.rs/crate/clap_builder/4.6.5/source/) | 4.6.5 | MIT OR Apache-2.0 | texo-core |
| [clap_builder](https://docs.rs/crate/clap_builder/4.6.7/source/) | 4.6.7 | MIT OR Apache-2.0 | texo-agent |
| [clap_derive](https://docs.rs/crate/clap_derive/4.6.4/source/) | 4.6.4 | MIT OR Apache-2.0 | texo-core |
| [clap_derive](https://docs.rs/crate/clap_derive/4.6.7/source/) | 4.6.7 | MIT OR Apache-2.0 | texo-agent |
| [clap_lex](https://docs.rs/crate/clap_lex/1.1.0/source/) | 1.1.0 | MIT OR Apache-2.0 | texo-core |
| [clap_lex](https://docs.rs/crate/clap_lex/1.1.1/source/) | 1.1.1 | MIT OR Apache-2.0 | texo-agent |
| [colorchoice](https://docs.rs/crate/colorchoice/1.0.5/source/) | 1.0.5 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [concurrent-queue](https://docs.rs/crate/concurrent-queue/2.5.0/source/) | 2.5.0 | Apache-2.0 OR MIT | texo-core |
| [core-foundation](https://docs.rs/crate/core-foundation/0.10.1/source/) | 0.10.1 | MIT OR Apache-2.0 | texo-core |
| [core-foundation-sys](https://docs.rs/crate/core-foundation-sys/0.8.7/source/) | 0.8.7 | MIT OR Apache-2.0 | texo-core |
| [cpufeatures](https://docs.rs/crate/cpufeatures/0.2.17/source/) | 0.2.17 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [cpufeatures](https://docs.rs/crate/cpufeatures/0.3.0/source/) | 0.3.0 | MIT OR Apache-2.0 | texo-core |
| [cpufeatures](https://docs.rs/crate/cpufeatures/0.3.1/source/) | 0.3.1 | MIT OR Apache-2.0 | texo-agent |
| [crc](https://docs.rs/crate/crc/3.4.0/source/) | 3.4.0 | MIT OR Apache-2.0 | texo-core |
| [crc-catalog](https://docs.rs/crate/crc-catalog/2.5.0/source/) | 2.5.0 | MIT OR Apache-2.0 | texo-core |
| [crc32c](https://docs.rs/crate/crc32c/0.6.8/source/) | 0.6.8 | Apache-2.0/MIT | texo-core |
| [crc32fast](https://docs.rs/crate/crc32fast/1.5.2/source/) | 1.5.2 | MIT OR Apache-2.0 | texo-core |
| [crossbeam-deque](https://docs.rs/crate/crossbeam-deque/0.8.8/source/) | 0.8.8 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [crossbeam-epoch](https://docs.rs/crate/crossbeam-epoch/0.9.21/source/) | 0.9.21 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [crossbeam-utils](https://docs.rs/crate/crossbeam-utils/0.8.23/source/) | 0.8.23 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [crypto-common](https://docs.rs/crate/crypto-common/0.1.7/source/) | 0.1.7 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [ctr](https://docs.rs/crate/ctr/0.9.2/source/) | 0.9.2 | MIT OR Apache-2.0 | texo-core |
| [data-encoding](https://docs.rs/crate/data-encoding/2.11.1/source/) | 2.11.1 | MIT | texo-core |
| [der-parser](https://docs.rs/crate/der-parser/10.0.0/source/) | 10.0.0 | MIT OR Apache-2.0 | texo-core |
| [der-parser](https://docs.rs/crate/der-parser/9.0.0/source/) | 9.0.0 | MIT/Apache-2.0 | texo-core |
| [deranged](https://docs.rs/crate/deranged/0.5.8/source/) | 0.5.8 | MIT OR Apache-2.0 | texo-core |
| [derive_arbitrary](https://docs.rs/crate/derive_arbitrary/1.5.0/source/) | 1.5.0 | MIT OR Apache-2.0 | texo-core |
| [digest](https://docs.rs/crate/digest/0.10.7/source/) | 0.10.7 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [displaydoc](https://docs.rs/crate/displaydoc/0.2.7/source/) | 0.2.7 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [downcast-rs](https://docs.rs/crate/downcast-rs/1.2.1/source/) | 1.2.1 | MIT/Apache-2.0 | texo-core |
| [equivalent](https://docs.rs/crate/equivalent/1.0.2/source/) | 1.0.2 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [errno](https://docs.rs/crate/errno/0.3.14/source/) | 0.3.14 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [event-listener](https://docs.rs/crate/event-listener/5.4.2/source/) | 5.4.2 | Apache-2.0 OR MIT | texo-core |
| [event-listener-strategy](https://docs.rs/crate/event-listener-strategy/0.5.4/source/) | 0.5.4 | Apache-2.0 OR MIT | texo-core |
| [fallible-iterator](https://docs.rs/crate/fallible-iterator/0.3.0/source/) | 0.3.0 | MIT/Apache-2.0 | texo-core |
| [fallible-streaming-iterator](https://docs.rs/crate/fallible-streaming-iterator/0.1.9/source/) | 0.1.9 | MIT/Apache-2.0 | texo-core |
| [fastrand](https://docs.rs/crate/fastrand/2.5.0/source/) | 2.5.0 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [filedescriptor](https://docs.rs/crate/filedescriptor/0.8.3/source/) | 0.8.3 | MIT | texo-core |
| [filetime](https://docs.rs/crate/filetime/0.2.29/source/) | 0.2.29 | MIT/Apache-2.0 | texo-core |
| [find-msvc-tools](https://docs.rs/crate/find-msvc-tools/0.1.11/source/) | 0.1.11 | MIT OR Apache-2.0 | texo-core |
| [find-msvc-tools](https://docs.rs/crate/find-msvc-tools/0.1.13/source/) | 0.1.13 | MIT OR Apache-2.0 | texo-agent |
| [flate2](https://docs.rs/crate/flate2/1.1.10/source/) | 1.1.10 | MIT OR Apache-2.0 | texo-core |
| [form_urlencoded](https://docs.rs/crate/form_urlencoded/1.2.2/source/) | 1.2.2 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [fsevent-sys](https://docs.rs/crate/fsevent-sys/4.1.0/source/) | 4.1.0 | MIT | texo-core |
| [futures](https://docs.rs/crate/futures/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core |
| [futures-channel](https://docs.rs/crate/futures-channel/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [futures-core](https://docs.rs/crate/futures-core/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [futures-executor](https://docs.rs/crate/futures-executor/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core |
| [futures-io](https://docs.rs/crate/futures-io/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core |
| [futures-macro](https://docs.rs/crate/futures-macro/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core |
| [futures-sink](https://docs.rs/crate/futures-sink/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core |
| [futures-task](https://docs.rs/crate/futures-task/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [futures-util](https://docs.rs/crate/futures-util/0.3.34/source/) | 0.3.34 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [generic-array](https://docs.rs/crate/generic-array/0.14.7/source/) | 0.14.7 | MIT | texo-core, texo-agent |
| [getrandom](https://docs.rs/crate/getrandom/0.2.17/source/) | 0.2.17 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [getrandom](https://docs.rs/crate/getrandom/0.3.4/source/) | 0.3.4 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [getrandom](https://docs.rs/crate/getrandom/0.4.3/source/) | 0.4.3 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [ghash](https://docs.rs/crate/ghash/0.5.1/source/) | 0.5.1 | Apache-2.0 OR MIT | texo-core |
| [globset](https://docs.rs/crate/globset/0.4.20/source/) | 0.4.20 | Unlicense OR MIT | texo-core, texo-agent |
| [hashbrown](https://docs.rs/crate/hashbrown/0.14.5/source/) | 0.14.5 | MIT OR Apache-2.0 | texo-core |
| [hashbrown](https://docs.rs/crate/hashbrown/0.17.1/source/) | 0.17.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [hashlink](https://docs.rs/crate/hashlink/0.9.1/source/) | 0.9.1 | MIT OR Apache-2.0 | texo-core |
| [heck](https://docs.rs/crate/heck/0.5.0/source/) | 0.5.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [hex](https://docs.rs/crate/hex/0.4.3/source/) | 0.4.3 | MIT OR Apache-2.0 | texo-core |
| [hkdf](https://docs.rs/crate/hkdf/0.12.4/source/) | 0.12.4 | MIT OR Apache-2.0 | texo-core |
| [hmac](https://docs.rs/crate/hmac/0.12.1/source/) | 0.12.1 | MIT OR Apache-2.0 | texo-core |
| [html2text](https://docs.rs/crate/html2text/0.17.1/source/) | 0.17.1 | MIT | texo-agent |
| [html5ever](https://docs.rs/crate/html5ever/0.39.0/source/) | 0.39.0 | MIT OR Apache-2.0 | texo-agent |
| [http](https://docs.rs/crate/http/1.5.0/source/) | 1.5.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [http-body](https://docs.rs/crate/http-body/1.1.0/source/) | 1.1.0 | MIT | texo-core, texo-agent |
| [http-body-util](https://docs.rs/crate/http-body-util/0.1.5/source/) | 0.1.5 | MIT | texo-core, texo-agent |
| [httparse](https://docs.rs/crate/httparse/1.10.1/source/) | 1.10.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [hyper](https://docs.rs/crate/hyper/1.11.0/source/) | 1.11.0 | MIT | texo-core |
| [hyper](https://docs.rs/crate/hyper/1.11.1/source/) | 1.11.1 | MIT | texo-agent |
| [hyper-rustls](https://docs.rs/crate/hyper-rustls/0.27.10/source/) | 0.27.10 | Apache-2.0 OR ISC OR MIT | texo-agent |
| [hyper-rustls](https://docs.rs/crate/hyper-rustls/0.27.9/source/) | 0.27.9 | Apache-2.0 OR ISC OR MIT | texo-core |
| [hyper-util](https://docs.rs/crate/hyper-util/0.1.20/source/) | 0.1.20 | MIT | texo-core, texo-agent |
| [icu_collections](https://docs.rs/crate/icu_collections/2.3.0/source/) | 2.3.0 | Unicode-3.0 | texo-core, texo-agent |
| [icu_locale_core](https://docs.rs/crate/icu_locale_core/2.3.0/source/) | 2.3.0 | Unicode-3.0 | texo-core, texo-agent |
| [icu_normalizer](https://docs.rs/crate/icu_normalizer/2.3.0/source/) | 2.3.0 | Unicode-3.0 | texo-core, texo-agent |
| [icu_normalizer_data](https://docs.rs/crate/icu_normalizer_data/2.3.0/source/) | 2.3.0 | Unicode-3.0 | texo-core, texo-agent |
| [icu_properties](https://docs.rs/crate/icu_properties/2.3.0/source/) | 2.3.0 | Unicode-3.0 | texo-core, texo-agent |
| [icu_properties_data](https://docs.rs/crate/icu_properties_data/2.3.0/source/) | 2.3.0 | Unicode-3.0 | texo-core, texo-agent |
| [icu_provider](https://docs.rs/crate/icu_provider/2.3.0/source/) | 2.3.0 | Unicode-3.0 | texo-core |
| [icu_provider](https://docs.rs/crate/icu_provider/2.3.1/source/) | 2.3.1 | Unicode-3.0 | texo-agent |
| [idna](https://docs.rs/crate/idna/1.1.0/source/) | 1.1.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [idna_adapter](https://docs.rs/crate/idna_adapter/1.2.2/source/) | 1.2.2 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [ignore](https://docs.rs/crate/ignore/0.4.33/source/) | 0.4.33 | Unlicense OR MIT | texo-core, texo-agent |
| [indexmap](https://docs.rs/crate/indexmap/2.14.0/source/) | 2.14.0 | Apache-2.0 OR MIT | texo-core |
| [indexmap](https://docs.rs/crate/indexmap/2.14.2/source/) | 2.14.2 | Apache-2.0 OR MIT | texo-agent |
| [inotify](https://docs.rs/crate/inotify/0.11.5/source/) | 0.11.5 | ISC | texo-core |
| [inotify-sys](https://docs.rs/crate/inotify-sys/0.1.8/source/) | 0.1.8 | ISC | texo-core |
| [inout](https://docs.rs/crate/inout/0.1.4/source/) | 0.1.4 | MIT OR Apache-2.0 | texo-core |
| [int-enum](https://docs.rs/crate/int-enum/1.2.0/source/) | 1.2.0 | MIT OR Apache-2.0 | texo-core |
| [ipnet](https://docs.rs/crate/ipnet/2.12.1/source/) | 2.12.1 | MIT OR Apache-2.0 | texo-core |
| [ipnet](https://docs.rs/crate/ipnet/2.12.2/source/) | 2.12.2 | MIT OR Apache-2.0 | texo-agent |
| [is_terminal_polyfill](https://docs.rs/crate/is_terminal_polyfill/1.70.2/source/) | 1.70.2 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [itoa](https://docs.rs/crate/itoa/1.0.18/source/) | 1.0.18 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [jobserver](https://docs.rs/crate/jobserver/0.1.34/source/) | 0.1.34 | MIT OR Apache-2.0 | texo-core |
| [js-sys](https://docs.rs/crate/js-sys/0.3.104/source/) | 0.3.104 | MIT OR Apache-2.0 | texo-core |
| [js-sys](https://docs.rs/crate/js-sys/0.3.105/source/) | 0.3.105 | MIT OR Apache-2.0 | texo-agent |
| [kqueue](https://docs.rs/crate/kqueue/1.2.1/source/) | 1.2.1 | MIT | texo-core |
| [kqueue-sys](https://docs.rs/crate/kqueue-sys/1.1.2/source/) | 1.1.2 | MIT | texo-core |
| [lazy_static](https://docs.rs/crate/lazy_static/1.5.0/source/) | 1.5.0 | MIT OR Apache-2.0 | texo-core |
| [libc](https://docs.rs/crate/libc/0.2.189/source/) | 0.2.189 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [libghostty-vt](https://docs.rs/crate/libghostty-vt/0.2.1/source/) | 0.2.1 | MIT OR Apache-2.0 | texo-core |
| [libghostty-vt-sys](https://docs.rs/crate/libghostty-vt-sys/0.2.1/source/) | 0.2.1 | MIT OR Apache-2.0 | texo-core |
| [libsqlite3-sys](https://docs.rs/crate/libsqlite3-sys/0.30.1/source/) | 0.30.1 | MIT | texo-core |
| [linux-raw-sys](https://docs.rs/crate/linux-raw-sys/0.12.1/source/) | 0.12.1 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | texo-core, texo-agent |
| [litemap](https://docs.rs/crate/litemap/0.8.3/source/) | 0.8.3 | Unicode-3.0 | texo-core, texo-agent |
| [lock_api](https://docs.rs/crate/lock_api/0.4.14/source/) | 0.4.14 | MIT OR Apache-2.0 | texo-agent |
| [log](https://docs.rs/crate/log/0.4.33/source/) | 0.4.33 | MIT OR Apache-2.0 | texo-core |
| [log](https://docs.rs/crate/log/0.4.34/source/) | 0.4.34 | MIT OR Apache-2.0 | texo-agent |
| [lru-slab](https://docs.rs/crate/lru-slab/0.1.2/source/) | 0.1.2 | MIT OR Apache-2.0 OR Zlib | texo-core |
| [lru-slab](https://docs.rs/crate/lru-slab/0.1.3/source/) | 0.1.3 | MIT OR Apache-2.0 OR Zlib | texo-agent |
| [markup5ever](https://docs.rs/crate/markup5ever/0.39.0/source/) | 0.39.0 | MIT OR Apache-2.0 | texo-agent |
| [matchers](https://docs.rs/crate/matchers/0.2.0/source/) | 0.2.0 | MIT | texo-core |
| [md-5](https://docs.rs/crate/md-5/0.10.6/source/) | 0.10.6 | MIT OR Apache-2.0 | texo-core |
| [memchr](https://docs.rs/crate/memchr/2.8.3/source/) | 2.8.3 | Unlicense OR MIT | texo-core, texo-agent |
| [memoffset](https://docs.rs/crate/memoffset/0.9.1/source/) | 0.9.1 | MIT | texo-core |
| [minimal-lexical](https://docs.rs/crate/minimal-lexical/0.2.1/source/) | 0.2.1 | MIT/Apache-2.0 | texo-core |
| [miniz_oxide](https://docs.rs/crate/miniz_oxide/0.9.1/source/) | 0.9.1 | MIT OR Zlib OR Apache-2.0 | texo-core |
| [mio](https://docs.rs/crate/mio/1.2.2/source/) | 1.2.2 | MIT | texo-core |
| [mio](https://docs.rs/crate/mio/1.2.3/source/) | 1.2.3 | MIT | texo-agent |
| [munge](https://docs.rs/crate/munge/0.4.7/source/) | 0.4.7 | MIT | texo-core |
| [munge_macro](https://docs.rs/crate/munge_macro/0.4.7/source/) | 0.4.7 | MIT | texo-core |
| [new_debug_unreachable](https://docs.rs/crate/new_debug_unreachable/1.0.6/source/) | 1.0.6 | MIT | texo-agent |
| [nix](https://docs.rs/crate/nix/0.28.0/source/) | 0.28.0 | MIT | texo-core |
| [nix](https://docs.rs/crate/nix/0.31.3/source/) | 0.31.3 | MIT | texo-core |
| [nom](https://docs.rs/crate/nom/7.1.3/source/) | 7.1.3 | MIT | texo-core |
| [notify](https://docs.rs/crate/notify/8.2.0/source/) | 8.2.0 | CC0-1.0 | texo-core |
| [notify-types](https://docs.rs/crate/notify-types/2.1.0/source/) | 2.1.0 | MIT OR Apache-2.0 | texo-core |
| [nu-ansi-term](https://docs.rs/crate/nu-ansi-term/0.50.3/source/) | 0.50.3 | MIT | texo-core |
| [num-bigint](https://docs.rs/crate/num-bigint/0.4.8/source/) | 0.4.8 | MIT OR Apache-2.0 | texo-core |
| [num-conv](https://docs.rs/crate/num-conv/0.2.2/source/) | 0.2.2 | MIT OR Apache-2.0 | texo-core |
| [num-integer](https://docs.rs/crate/num-integer/0.1.47/source/) | 0.1.47 | MIT OR Apache-2.0 | texo-core |
| [num-traits](https://docs.rs/crate/num-traits/0.2.19/source/) | 0.2.19 | MIT OR Apache-2.0 | texo-core |
| [oid-registry](https://docs.rs/crate/oid-registry/0.7.1/source/) | 0.7.1 | MIT OR Apache-2.0 | texo-core |
| [oid-registry](https://docs.rs/crate/oid-registry/0.8.1/source/) | 0.8.1 | MIT OR Apache-2.0 | texo-core |
| [once_cell](https://docs.rs/crate/once_cell/1.21.4/source/) | 1.21.4 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [once_cell_polyfill](https://docs.rs/crate/once_cell_polyfill/1.70.2/source/) | 1.70.2 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [opaque-debug](https://docs.rs/crate/opaque-debug/0.3.1/source/) | 0.3.1 | MIT OR Apache-2.0 | texo-core |
| [openssl-probe](https://docs.rs/crate/openssl-probe/0.2.1/source/) | 0.2.1 | MIT OR Apache-2.0 | texo-core |
| [parking](https://docs.rs/crate/parking/2.2.1/source/) | 2.2.1 | Apache-2.0 OR MIT | texo-core |
| [parking_lot](https://docs.rs/crate/parking_lot/0.12.5/source/) | 0.12.5 | MIT OR Apache-2.0 | texo-agent |
| [parking_lot_core](https://docs.rs/crate/parking_lot_core/0.9.12/source/) | 0.9.12 | MIT OR Apache-2.0 | texo-agent |
| [password-hash](https://docs.rs/crate/password-hash/0.5.0/source/) | 0.5.0 | MIT OR Apache-2.0 | texo-core |
| [pem](https://docs.rs/crate/pem/3.0.6/source/) | 3.0.6 | MIT | texo-core |
| [pem](https://docs.rs/crate/pem/4.0.0/source/) | 4.0.0 | MIT | texo-core |
| [percent-encoding](https://docs.rs/crate/percent-encoding/2.3.2/source/) | 2.3.2 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [phf](https://docs.rs/crate/phf/0.13.1/source/) | 0.13.1 | MIT | texo-agent |
| [phf_codegen](https://docs.rs/crate/phf_codegen/0.13.1/source/) | 0.13.1 | MIT | texo-agent |
| [phf_generator](https://docs.rs/crate/phf_generator/0.13.1/source/) | 0.13.1 | MIT | texo-agent |
| [phf_shared](https://docs.rs/crate/phf_shared/0.13.1/source/) | 0.13.1 | MIT | texo-agent |
| [pin-project-lite](https://docs.rs/crate/pin-project-lite/0.2.17/source/) | 0.2.17 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [pkg-config](https://docs.rs/crate/pkg-config/0.3.33/source/) | 0.3.33 | MIT OR Apache-2.0 | texo-core |
| [polyval](https://docs.rs/crate/polyval/0.6.2/source/) | 0.6.2 | Apache-2.0 OR MIT | texo-core |
| [portable-pty](https://docs.rs/crate/portable-pty/0.9.0/source/) | 0.9.0 | MIT | texo-core |
| [potential_utf](https://docs.rs/crate/potential_utf/0.1.6/source/) | 0.1.6 | Unicode-3.0 | texo-core, texo-agent |
| [powerfmt](https://docs.rs/crate/powerfmt/0.2.1/source/) | 0.2.1 | MIT OR Apache-2.0 | texo-core |
| [ppv-lite86](https://docs.rs/crate/ppv-lite86/0.2.21/source/) | 0.2.21 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [precomputed-hash](https://docs.rs/crate/precomputed-hash/0.1.1/source/) | 0.1.1 | MIT | texo-agent |
| [proc-macro2](https://docs.rs/crate/proc-macro2/1.0.107/source/) | 1.0.107 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [proc-macro2-diagnostics](https://docs.rs/crate/proc-macro2-diagnostics/0.10.1/source/) | 0.10.1 | MIT/Apache-2.0 | texo-core |
| [ptr_meta](https://docs.rs/crate/ptr_meta/0.3.2/source/) | 0.3.2 | MIT | texo-core |
| [ptr_meta_derive](https://docs.rs/crate/ptr_meta_derive/0.3.2/source/) | 0.3.2 | MIT | texo-core |
| [quinn](https://docs.rs/crate/quinn/0.11.11/source/) | 0.11.11 | MIT OR Apache-2.0 | texo-core |
| [quinn](https://docs.rs/crate/quinn/0.11.12/source/) | 0.11.12 | MIT OR Apache-2.0 | texo-agent |
| [quinn-proto](https://docs.rs/crate/quinn-proto/0.11.16/source/) | 0.11.16 | MIT OR Apache-2.0 | texo-core |
| [quinn-proto](https://docs.rs/crate/quinn-proto/0.11.18/source/) | 0.11.18 | MIT OR Apache-2.0 | texo-agent |
| [quinn-udp](https://docs.rs/crate/quinn-udp/0.5.15/source/) | 0.5.15 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [quinn-udp](https://docs.rs/crate/quinn-udp/0.6.3/source/) | 0.6.3 | MIT OR Apache-2.0 | texo-core |
| [quote](https://docs.rs/crate/quote/1.0.47/source/) | 1.0.47 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [r-efi](https://docs.rs/crate/r-efi/5.3.0/source/) | 5.3.0 | MIT OR Apache-2.0 OR LGPL-2.1-or-later | texo-core, texo-agent |
| [r-efi](https://docs.rs/crate/r-efi/6.0.0/source/) | 6.0.0 | MIT OR Apache-2.0 OR LGPL-2.1-or-later | texo-core, texo-agent |
| [rancor](https://docs.rs/crate/rancor/0.1.3/source/) | 0.1.3 | MIT | texo-core |
| [rand](https://docs.rs/crate/rand/0.10.2/source/) | 0.10.2 | MIT OR Apache-2.0 | texo-core |
| [rand](https://docs.rs/crate/rand/0.10.3/source/) | 0.10.3 | MIT OR Apache-2.0 | texo-agent |
| [rand](https://docs.rs/crate/rand/0.8.8/source/) | 0.8.8 | MIT OR Apache-2.0 | texo-core |
| [rand](https://docs.rs/crate/rand/0.9.5/source/) | 0.9.5 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [rand_chacha](https://docs.rs/crate/rand_chacha/0.3.1/source/) | 0.3.1 | MIT OR Apache-2.0 | texo-core |
| [rand_chacha](https://docs.rs/crate/rand_chacha/0.9.0/source/) | 0.9.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [rand_core](https://docs.rs/crate/rand_core/0.10.1/source/) | 0.10.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [rand_core](https://docs.rs/crate/rand_core/0.6.4/source/) | 0.6.4 | MIT OR Apache-2.0 | texo-core |
| [rand_core](https://docs.rs/crate/rand_core/0.9.5/source/) | 0.9.5 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [rand_pcg](https://docs.rs/crate/rand_pcg/0.10.2/source/) | 0.10.2 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [rcgen](https://docs.rs/crate/rcgen/0.14.10/source/) | 0.14.10 | MIT OR Apache-2.0 | texo-core |
| [redox_syscall](https://docs.rs/crate/redox_syscall/0.5.18/source/) | 0.5.18 | MIT | texo-agent |
| [regex](https://docs.rs/crate/regex/1.13.1/source/) | 1.13.1 | MIT OR Apache-2.0 | texo-agent |
| [regex-automata](https://docs.rs/crate/regex-automata/0.4.18/source/) | 0.4.18 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [regex-syntax](https://docs.rs/crate/regex-syntax/0.8.11/source/) | 0.8.11 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [rend](https://docs.rs/crate/rend/0.5.4/source/) | 0.5.4 | MIT | texo-core |
| [reqwest](https://docs.rs/crate/reqwest/0.12.28/source/) | 0.12.28 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [ring](https://docs.rs/crate/ring/0.17.14/source/) | 0.17.14 | Apache-2.0 AND ISC | texo-core, texo-agent |
| [rkyv](https://docs.rs/crate/rkyv/0.8.18/source/) | 0.8.18 | MIT | texo-core |
| [rkyv_derive](https://docs.rs/crate/rkyv_derive/0.8.18/source/) | 0.8.18 | MIT | texo-core |
| [rtc](https://docs.rs/crate/rtc/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-crypto](https://docs.rs/crate/rtc-crypto/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-datachannel](https://docs.rs/crate/rtc-datachannel/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-dtls](https://docs.rs/crate/rtc-dtls/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-ice](https://docs.rs/crate/rtc-ice/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-interceptor](https://docs.rs/crate/rtc-interceptor/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-mdns](https://docs.rs/crate/rtc-mdns/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-media](https://docs.rs/crate/rtc-media/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-rtcp](https://docs.rs/crate/rtc-rtcp/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-rtp](https://docs.rs/crate/rtc-rtp/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-sctp](https://docs.rs/crate/rtc-sctp/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-sdp](https://docs.rs/crate/rtc-sdp/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-shared](https://docs.rs/crate/rtc-shared/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-srtp](https://docs.rs/crate/rtc-srtp/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-stun](https://docs.rs/crate/rtc-stun/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rtc-turn](https://docs.rs/crate/rtc-turn/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [rusqlite](https://docs.rs/crate/rusqlite/0.32.1/source/) | 0.32.1 | MIT | texo-core |
| [rustc-hash](https://docs.rs/crate/rustc-hash/2.1.3/source/) | 2.1.3 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [rustc_version](https://docs.rs/crate/rustc_version/0.4.1/source/) | 0.4.1 | MIT OR Apache-2.0 | texo-core |
| [rusticata-macros](https://docs.rs/crate/rusticata-macros/4.1.0/source/) | 4.1.0 | MIT/Apache-2.0 | texo-core |
| [rustix](https://docs.rs/crate/rustix/1.1.4/source/) | 1.1.4 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | texo-core |
| [rustix](https://docs.rs/crate/rustix/1.1.5/source/) | 1.1.5 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | texo-agent |
| [rustls](https://docs.rs/crate/rustls/0.23.43/source/) | 0.23.43 | Apache-2.0 OR ISC OR MIT | texo-core |
| [rustls](https://docs.rs/crate/rustls/0.23.45/source/) | 0.23.45 | Apache-2.0 OR ISC OR MIT | texo-agent |
| [rustls-native-certs](https://docs.rs/crate/rustls-native-certs/0.8.4/source/) | 0.8.4 | Apache-2.0 OR ISC OR MIT | texo-core |
| [rustls-pki-types](https://docs.rs/crate/rustls-pki-types/1.15.1/source/) | 1.15.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [rustls-webpki](https://docs.rs/crate/rustls-webpki/0.103.14/source/) | 0.103.14 | ISC | texo-core |
| [rustls-webpki](https://docs.rs/crate/rustls-webpki/0.103.15/source/) | 0.103.15 | ISC | texo-agent |
| [rustversion](https://docs.rs/crate/rustversion/1.0.23/source/) | 1.0.23 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [ryu](https://docs.rs/crate/ryu/1.0.23/source/) | 1.0.23 | Apache-2.0 OR BSL-1.0 | texo-core, texo-agent |
| [same-file](https://docs.rs/crate/same-file/1.0.6/source/) | 1.0.6 | Unlicense/MIT | texo-core, texo-agent |
| [sansio](https://docs.rs/crate/sansio/1.0.1/source/) | 1.0.1 | MIT/Apache-2.0 | texo-core |
| [schannel](https://docs.rs/crate/schannel/0.1.29/source/) | 0.1.29 | MIT | texo-core |
| [scopeguard](https://docs.rs/crate/scopeguard/1.2.0/source/) | 1.2.0 | MIT OR Apache-2.0 | texo-agent |
| [security-framework](https://docs.rs/crate/security-framework/3.7.0/source/) | 3.7.0 | MIT OR Apache-2.0 | texo-core |
| [security-framework-sys](https://docs.rs/crate/security-framework-sys/2.17.0/source/) | 2.17.0 | MIT OR Apache-2.0 | texo-core |
| [semver](https://docs.rs/crate/semver/1.0.28/source/) | 1.0.28 | MIT OR Apache-2.0 | texo-core |
| [serde](https://docs.rs/crate/serde/1.0.229/source/) | 1.0.229 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [serde_core](https://docs.rs/crate/serde_core/1.0.229/source/) | 1.0.229 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [serde_derive](https://docs.rs/crate/serde_derive/1.0.229/source/) | 1.0.229 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [serde_json](https://docs.rs/crate/serde_json/1.0.151/source/) | 1.0.151 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [serde_urlencoded](https://docs.rs/crate/serde_urlencoded/0.7.1/source/) | 0.7.1 | MIT/Apache-2.0 | texo-core, texo-agent |
| [serde_yaml](https://docs.rs/crate/serde_yaml/0.9.34+deprecated/source/) | 0.9.34+deprecated | MIT OR Apache-2.0 | texo-core, texo-agent |
| [serial2](https://docs.rs/crate/serial2/0.2.38/source/) | 0.2.38 | BSD-2-Clause OR Apache-2.0 | texo-core |
| [sha1](https://docs.rs/crate/sha1/0.10.7/source/) | 0.10.7 | MIT OR Apache-2.0 | texo-core |
| [sha2](https://docs.rs/crate/sha2/0.10.9/source/) | 0.10.9 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [sharded-slab](https://docs.rs/crate/sharded-slab/0.1.7/source/) | 0.1.7 | MIT | texo-core |
| [shared_library](https://docs.rs/crate/shared_library/0.1.9/source/) | 0.1.9 | Apache-2.0/MIT | texo-core |
| [shell-words](https://docs.rs/crate/shell-words/1.1.1/source/) | 1.1.1 | MIT/Apache-2.0 | texo-core |
| [shlex](https://docs.rs/crate/shlex/2.0.1/source/) | 2.0.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [signal-hook-registry](https://docs.rs/crate/signal-hook-registry/1.4.8/source/) | 1.4.8 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [simd-adler32](https://docs.rs/crate/simd-adler32/0.3.10/source/) | 0.3.10 | MIT | texo-core |
| [simdutf8](https://docs.rs/crate/simdutf8/0.1.5/source/) | 0.1.5 | MIT OR Apache-2.0 | texo-core |
| [siphasher](https://docs.rs/crate/siphasher/1.0.4/source/) | 1.0.4 | MIT OR Apache-2.0 | texo-agent |
| [slab](https://docs.rs/crate/slab/0.4.12/source/) | 0.4.12 | MIT | texo-core, texo-agent |
| [smallvec](https://docs.rs/crate/smallvec/1.15.2/source/) | 1.15.2 | MIT OR Apache-2.0 | texo-core |
| [smallvec](https://docs.rs/crate/smallvec/1.16.1/source/) | 1.16.1 | MIT OR Apache-2.0 | texo-agent |
| [socket2](https://docs.rs/crate/socket2/0.6.5/source/) | 0.6.5 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [stable_deref_trait](https://docs.rs/crate/stable_deref_trait/1.2.1/source/) | 1.2.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [string_cache](https://docs.rs/crate/string_cache/0.9.0/source/) | 0.9.0 | MIT OR Apache-2.0 | texo-agent |
| [string_cache_codegen](https://docs.rs/crate/string_cache_codegen/0.6.1/source/) | 0.6.1 | MIT OR Apache-2.0 | texo-agent |
| [strsim](https://docs.rs/crate/strsim/0.11.1/source/) | 0.11.1 | MIT | texo-core, texo-agent |
| [substring](https://docs.rs/crate/substring/1.4.5/source/) | 1.4.5 | MIT OR Apache-2.0 | texo-core |
| [subtle](https://docs.rs/crate/subtle/2.6.1/source/) | 2.6.1 | BSD-3-Clause | texo-core, texo-agent |
| [syn](https://docs.rs/crate/syn/2.0.119/source/) | 2.0.119 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [syn](https://docs.rs/crate/syn/3.0.3/source/) | 3.0.3 | MIT OR Apache-2.0 | texo-core |
| [syn](https://docs.rs/crate/syn/3.0.6/source/) | 3.0.6 | MIT OR Apache-2.0 | texo-agent |
| [sync_wrapper](https://docs.rs/crate/sync_wrapper/1.0.2/source/) | 1.0.2 | Apache-2.0 | texo-core, texo-agent |
| [synstructure](https://docs.rs/crate/synstructure/0.13.2/source/) | 0.13.2 | MIT | texo-core |
| [synstructure](https://docs.rs/crate/synstructure/0.14.0/source/) | 0.14.0 | MIT | texo-agent |
| [tar](https://docs.rs/crate/tar/0.4.46/source/) | 0.4.46 | MIT OR Apache-2.0 | texo-core |
| [tempfile](https://docs.rs/crate/tempfile/3.27.0/source/) | 3.27.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [tendril](https://docs.rs/crate/tendril/0.5.1/source/) | 0.5.1 | MIT OR Apache-2.0 | texo-agent |
| [thiserror](https://docs.rs/crate/thiserror/1.0.69/source/) | 1.0.69 | MIT OR Apache-2.0 | texo-core |
| [thiserror](https://docs.rs/crate/thiserror/2.0.19/source/) | 2.0.19 | MIT OR Apache-2.0 | texo-core |
| [thiserror](https://docs.rs/crate/thiserror/2.0.20/source/) | 2.0.20 | MIT OR Apache-2.0 | texo-agent |
| [thiserror-impl](https://docs.rs/crate/thiserror-impl/1.0.69/source/) | 1.0.69 | MIT OR Apache-2.0 | texo-core |
| [thiserror-impl](https://docs.rs/crate/thiserror-impl/2.0.19/source/) | 2.0.19 | MIT OR Apache-2.0 | texo-core |
| [thiserror-impl](https://docs.rs/crate/thiserror-impl/2.0.20/source/) | 2.0.20 | MIT OR Apache-2.0 | texo-agent |
| [thread_local](https://docs.rs/crate/thread_local/1.1.10/source/) | 1.1.10 | MIT OR Apache-2.0 | texo-core |
| [time](https://docs.rs/crate/time/0.3.55/source/) | 0.3.55 | MIT OR Apache-2.0 | texo-core |
| [time-core](https://docs.rs/crate/time-core/0.1.9/source/) | 0.1.9 | MIT OR Apache-2.0 | texo-core |
| [time-macros](https://docs.rs/crate/time-macros/0.2.32/source/) | 0.2.32 | MIT OR Apache-2.0 | texo-core |
| [tinystr](https://docs.rs/crate/tinystr/0.8.4/source/) | 0.8.4 | Unicode-3.0 | texo-core, texo-agent |
| [tinyvec](https://docs.rs/crate/tinyvec/1.12.0/source/) | 1.12.0 | Zlib OR Apache-2.0 OR MIT | texo-core |
| [tinyvec](https://docs.rs/crate/tinyvec/1.13.3/source/) | 1.13.3 | Zlib OR Apache-2.0 OR MIT | texo-agent |
| [tinyvec_macros](https://docs.rs/crate/tinyvec_macros/0.1.1/source/) | 0.1.1 | MIT OR Apache-2.0 OR Zlib | texo-core |
| [tokio](https://docs.rs/crate/tokio/1.53.1/source/) | 1.53.1 | MIT | texo-core, texo-agent |
| [tokio-macros](https://docs.rs/crate/tokio-macros/2.7.2/source/) | 2.7.2 | MIT | texo-core, texo-agent |
| [tokio-rustls](https://docs.rs/crate/tokio-rustls/0.26.4/source/) | 0.26.4 | MIT OR Apache-2.0 | texo-core |
| [tokio-rustls](https://docs.rs/crate/tokio-rustls/0.26.5/source/) | 0.26.5 | MIT OR Apache-2.0 | texo-agent |
| [tokio-tungstenite](https://docs.rs/crate/tokio-tungstenite/0.24.0/source/) | 0.24.0 | MIT | texo-core |
| [tower](https://docs.rs/crate/tower/0.5.3/source/) | 0.5.3 | MIT | texo-core, texo-agent |
| [tower-http](https://docs.rs/crate/tower-http/0.6.11/source/) | 0.6.11 | MIT | texo-core, texo-agent |
| [tower-layer](https://docs.rs/crate/tower-layer/0.3.3/source/) | 0.3.3 | MIT | texo-core, texo-agent |
| [tower-service](https://docs.rs/crate/tower-service/0.3.3/source/) | 0.3.3 | MIT | texo-core, texo-agent |
| [tracing](https://docs.rs/crate/tracing/0.1.44/source/) | 0.1.44 | MIT | texo-core, texo-agent |
| [tracing-attributes](https://docs.rs/crate/tracing-attributes/0.1.31/source/) | 0.1.31 | MIT | texo-core |
| [tracing-core](https://docs.rs/crate/tracing-core/0.1.36/source/) | 0.1.36 | MIT | texo-core, texo-agent |
| [tracing-log](https://docs.rs/crate/tracing-log/0.2.0/source/) | 0.2.0 | MIT | texo-core |
| [tracing-subscriber](https://docs.rs/crate/tracing-subscriber/0.3.23/source/) | 0.3.23 | MIT | texo-core |
| [try-lock](https://docs.rs/crate/try-lock/0.2.5/source/) | 0.2.5 | MIT | texo-core, texo-agent |
| [tungstenite](https://docs.rs/crate/tungstenite/0.24.0/source/) | 0.24.0 | MIT OR Apache-2.0 | texo-core |
| [typenum](https://docs.rs/crate/typenum/1.20.1/source/) | 1.20.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [unicase](https://docs.rs/crate/unicase/2.10.0/source/) | 2.10.0 | MIT OR Apache-2.0 | texo-core |
| [unicode-ident](https://docs.rs/crate/unicode-ident/1.0.24/source/) | 1.0.24 | (MIT OR Apache-2.0) AND Unicode-3.0 | texo-core |
| [unicode-ident](https://docs.rs/crate/unicode-ident/1.0.26/source/) | 1.0.26 | (MIT OR Apache-2.0) AND Unicode-3.0 | texo-agent |
| [unicode-width](https://docs.rs/crate/unicode-width/0.2.2/source/) | 0.2.2 | MIT OR Apache-2.0 | texo-agent |
| [universal-hash](https://docs.rs/crate/universal-hash/0.5.1/source/) | 0.5.1 | MIT OR Apache-2.0 | texo-core |
| [unsafe-libyaml](https://docs.rs/crate/unsafe-libyaml/0.2.11/source/) | 0.2.11 | MIT | texo-core, texo-agent |
| [untrusted](https://docs.rs/crate/untrusted/0.9.0/source/) | 0.9.0 | ISC | texo-core, texo-agent |
| [url](https://docs.rs/crate/url/2.5.8/source/) | 2.5.8 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [utf-8](https://docs.rs/crate/utf-8/0.7.6/source/) | 0.7.6 | MIT OR Apache-2.0 | texo-core |
| [utf8_iter](https://docs.rs/crate/utf8_iter/1.0.4/source/) | 1.0.4 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [utf8parse](https://docs.rs/crate/utf8parse/0.2.2/source/) | 0.2.2 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [uuid](https://docs.rs/crate/uuid/1.28.0/source/) | 1.28.0 | Apache-2.0 OR MIT | texo-core |
| [valuable](https://docs.rs/crate/valuable/0.1.1/source/) | 0.1.1 | MIT | texo-core |
| [vcpkg](https://docs.rs/crate/vcpkg/0.2.15/source/) | 0.2.15 | MIT/Apache-2.0 | texo-core |
| [version_check](https://docs.rs/crate/version_check/0.9.5/source/) | 0.9.5 | MIT/Apache-2.0 | texo-core, texo-agent |
| [walkdir](https://docs.rs/crate/walkdir/2.5.0/source/) | 2.5.0 | Unlicense/MIT | texo-core, texo-agent |
| [want](https://docs.rs/crate/want/0.3.1/source/) | 0.3.1 | MIT | texo-core, texo-agent |
| [wasi](https://docs.rs/crate/wasi/0.11.1+wasi-snapshot-preview1/source/) | 0.11.1+wasi-snapshot-preview1 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | texo-core, texo-agent |
| [wasip2](https://docs.rs/crate/wasip2/1.0.4+wasi-0.2.12/source/) | 1.0.4+wasi-0.2.12 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | texo-core, texo-agent |
| [wasm-bindgen](https://docs.rs/crate/wasm-bindgen/0.2.127/source/) | 0.2.127 | MIT OR Apache-2.0 | texo-core |
| [wasm-bindgen](https://docs.rs/crate/wasm-bindgen/0.2.128/source/) | 0.2.128 | MIT OR Apache-2.0 | texo-agent |
| [wasm-bindgen-futures](https://docs.rs/crate/wasm-bindgen-futures/0.4.77/source/) | 0.4.77 | MIT OR Apache-2.0 | texo-core |
| [wasm-bindgen-futures](https://docs.rs/crate/wasm-bindgen-futures/0.4.78/source/) | 0.4.78 | MIT OR Apache-2.0 | texo-agent |
| [wasm-bindgen-macro](https://docs.rs/crate/wasm-bindgen-macro/0.2.127/source/) | 0.2.127 | MIT OR Apache-2.0 | texo-core |
| [wasm-bindgen-macro](https://docs.rs/crate/wasm-bindgen-macro/0.2.128/source/) | 0.2.128 | MIT OR Apache-2.0 | texo-agent |
| [wasm-bindgen-macro-support](https://docs.rs/crate/wasm-bindgen-macro-support/0.2.127/source/) | 0.2.127 | MIT OR Apache-2.0 | texo-core |
| [wasm-bindgen-macro-support](https://docs.rs/crate/wasm-bindgen-macro-support/0.2.128/source/) | 0.2.128 | MIT OR Apache-2.0 | texo-agent |
| [wasm-bindgen-shared](https://docs.rs/crate/wasm-bindgen-shared/0.2.127/source/) | 0.2.127 | MIT OR Apache-2.0 | texo-core |
| [wasm-bindgen-shared](https://docs.rs/crate/wasm-bindgen-shared/0.2.128/source/) | 0.2.128 | MIT OR Apache-2.0 | texo-agent |
| [web-sys](https://docs.rs/crate/web-sys/0.3.104/source/) | 0.3.104 | MIT OR Apache-2.0 | texo-core |
| [web-sys](https://docs.rs/crate/web-sys/0.3.105/source/) | 0.3.105 | MIT OR Apache-2.0 | texo-agent |
| [web-time](https://docs.rs/crate/web-time/1.1.0/source/) | 1.1.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [web_atoms](https://docs.rs/crate/web_atoms/0.2.6/source/) | 0.2.6 | MIT OR Apache-2.0 | texo-agent |
| [webpki-roots](https://docs.rs/crate/webpki-roots/1.0.9/source/) | 1.0.9 | CDLA-Permissive-2.0 | texo-core, texo-agent |
| [webrtc](https://docs.rs/crate/webrtc/0.21.1/source/) | 0.21.1 | MIT/Apache-2.0 | texo-core |
| [winapi](https://docs.rs/crate/winapi/0.3.9/source/) | 0.3.9 | MIT/Apache-2.0 | texo-core |
| [winapi-i686-pc-windows-gnu](https://docs.rs/crate/winapi-i686-pc-windows-gnu/0.4.0/source/) | 0.4.0 | MIT/Apache-2.0 | texo-core |
| [winapi-util](https://docs.rs/crate/winapi-util/0.1.11/source/) | 0.1.11 | Unlicense OR MIT | texo-core, texo-agent |
| [winapi-x86_64-pc-windows-gnu](https://docs.rs/crate/winapi-x86_64-pc-windows-gnu/0.4.0/source/) | 0.4.0 | MIT/Apache-2.0 | texo-core |
| [windows-link](https://docs.rs/crate/windows-link/0.2.1/source/) | 0.2.1 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows-sys](https://docs.rs/crate/windows-sys/0.52.0/source/) | 0.52.0 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows-sys](https://docs.rs/crate/windows-sys/0.60.2/source/) | 0.60.2 | MIT OR Apache-2.0 | texo-core |
| [windows-sys](https://docs.rs/crate/windows-sys/0.61.2/source/) | 0.61.2 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows-targets](https://docs.rs/crate/windows-targets/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows-targets](https://docs.rs/crate/windows-targets/0.53.5/source/) | 0.53.5 | MIT OR Apache-2.0 | texo-core |
| [windows_aarch64_gnullvm](https://docs.rs/crate/windows_aarch64_gnullvm/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows_aarch64_gnullvm](https://docs.rs/crate/windows_aarch64_gnullvm/0.53.1/source/) | 0.53.1 | MIT OR Apache-2.0 | texo-core |
| [windows_aarch64_msvc](https://docs.rs/crate/windows_aarch64_msvc/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows_aarch64_msvc](https://docs.rs/crate/windows_aarch64_msvc/0.53.1/source/) | 0.53.1 | MIT OR Apache-2.0 | texo-core |
| [windows_i686_gnu](https://docs.rs/crate/windows_i686_gnu/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows_i686_gnu](https://docs.rs/crate/windows_i686_gnu/0.53.1/source/) | 0.53.1 | MIT OR Apache-2.0 | texo-core |
| [windows_i686_gnullvm](https://docs.rs/crate/windows_i686_gnullvm/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows_i686_gnullvm](https://docs.rs/crate/windows_i686_gnullvm/0.53.1/source/) | 0.53.1 | MIT OR Apache-2.0 | texo-core |
| [windows_i686_msvc](https://docs.rs/crate/windows_i686_msvc/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows_i686_msvc](https://docs.rs/crate/windows_i686_msvc/0.53.1/source/) | 0.53.1 | MIT OR Apache-2.0 | texo-core |
| [windows_x86_64_gnu](https://docs.rs/crate/windows_x86_64_gnu/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows_x86_64_gnu](https://docs.rs/crate/windows_x86_64_gnu/0.53.1/source/) | 0.53.1 | MIT OR Apache-2.0 | texo-core |
| [windows_x86_64_gnullvm](https://docs.rs/crate/windows_x86_64_gnullvm/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows_x86_64_gnullvm](https://docs.rs/crate/windows_x86_64_gnullvm/0.53.1/source/) | 0.53.1 | MIT OR Apache-2.0 | texo-core |
| [windows_x86_64_msvc](https://docs.rs/crate/windows_x86_64_msvc/0.52.6/source/) | 0.52.6 | MIT OR Apache-2.0 | texo-core, texo-agent |
| [windows_x86_64_msvc](https://docs.rs/crate/windows_x86_64_msvc/0.53.1/source/) | 0.53.1 | MIT OR Apache-2.0 | texo-core |
| [winreg](https://docs.rs/crate/winreg/0.10.1/source/) | 0.10.1 | MIT | texo-core |
| [wit-bindgen](https://docs.rs/crate/wit-bindgen/0.57.1/source/) | 0.57.1 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | texo-core, texo-agent |
| [writeable](https://docs.rs/crate/writeable/0.6.4/source/) | 0.6.4 | Unicode-3.0 | texo-core, texo-agent |
| [x509-parser](https://docs.rs/crate/x509-parser/0.16.0/source/) | 0.16.0 | MIT OR Apache-2.0 | texo-core |
| [x509-parser](https://docs.rs/crate/x509-parser/0.18.1/source/) | 0.18.1 | MIT OR Apache-2.0 | texo-core |
| [xattr](https://docs.rs/crate/xattr/1.6.1/source/) | 1.6.1 | MIT OR Apache-2.0 | texo-core |
| [yasna](https://docs.rs/crate/yasna/0.6.0/source/) | 0.6.0 | MIT OR Apache-2.0 | texo-core |
| [yoke](https://docs.rs/crate/yoke/0.8.3/source/) | 0.8.3 | Unicode-3.0 | texo-core, texo-agent |
| [yoke-derive](https://docs.rs/crate/yoke-derive/0.8.2/source/) | 0.8.2 | Unicode-3.0 | texo-core |
| [yoke-derive](https://docs.rs/crate/yoke-derive/0.8.3/source/) | 0.8.3 | Unicode-3.0 | texo-agent |
| [zerocopy](https://docs.rs/crate/zerocopy/0.8.55/source/) | 0.8.55 | BSD-2-Clause OR Apache-2.0 OR MIT | texo-core |
| [zerocopy](https://docs.rs/crate/zerocopy/0.8.57/source/) | 0.8.57 | BSD-2-Clause OR Apache-2.0 OR MIT | texo-agent |
| [zerocopy-derive](https://docs.rs/crate/zerocopy-derive/0.8.55/source/) | 0.8.55 | BSD-2-Clause OR Apache-2.0 OR MIT | texo-core |
| [zerocopy-derive](https://docs.rs/crate/zerocopy-derive/0.8.57/source/) | 0.8.57 | BSD-2-Clause OR Apache-2.0 OR MIT | texo-agent |
| [zerofrom](https://docs.rs/crate/zerofrom/0.1.8/source/) | 0.1.8 | Unicode-3.0 | texo-core, texo-agent |
| [zerofrom-derive](https://docs.rs/crate/zerofrom-derive/0.1.7/source/) | 0.1.7 | Unicode-3.0 | texo-core |
| [zerofrom-derive](https://docs.rs/crate/zerofrom-derive/0.1.8/source/) | 0.1.8 | Unicode-3.0 | texo-agent |
| [zeroize](https://docs.rs/crate/zeroize/1.9.0/source/) | 1.9.0 | Apache-2.0 OR MIT | texo-core, texo-agent |
| [zerotrie](https://docs.rs/crate/zerotrie/0.2.5/source/) | 0.2.5 | Unicode-3.0 | texo-core, texo-agent |
| [zerovec](https://docs.rs/crate/zerovec/0.11.7/source/) | 0.11.7 | Unicode-3.0 | texo-core |
| [zerovec](https://docs.rs/crate/zerovec/0.11.8/source/) | 0.11.8 | Unicode-3.0 | texo-agent |
| [zerovec-derive](https://docs.rs/crate/zerovec-derive/0.11.4/source/) | 0.11.4 | Unicode-3.0 | texo-core |
| [zerovec-derive](https://docs.rs/crate/zerovec-derive/0.11.6/source/) | 0.11.6 | Unicode-3.0 | texo-agent |
| [zip](https://docs.rs/crate/zip/4.6.1/source/) | 4.6.1 | MIT | texo-core |
| [zlib-rs](https://docs.rs/crate/zlib-rs/0.6.8/source/) | 0.6.8 | Zlib | texo-core |
| [zmij](https://docs.rs/crate/zmij/1.0.23/source/) | 1.0.23 | MIT | texo-core, texo-agent |
| [zopfli](https://docs.rs/crate/zopfli/0.8.3/source/) | 0.8.3 | Apache-2.0 | texo-core |
| [zstd](https://docs.rs/crate/zstd/0.13.3/source/) | 0.13.3 | MIT | texo-core |
| [zstd-safe](https://docs.rs/crate/zstd-safe/7.2.4/source/) | 7.2.4 | MIT OR Apache-2.0 | texo-core |
| [zstd-sys](https://docs.rs/crate/zstd-sys/2.0.16+zstd.1.5.7/source/) | 2.0.16+zstd.1.5.7 | MIT/Apache-2.0 | texo-core |
