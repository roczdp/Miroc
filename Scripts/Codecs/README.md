# Supplementary macOS codecs

The app uses AVFoundation, VideoToolbox, Core Audio, Core Image and Image I/O first.
The small C ABI in `MirocCodecs.c` adds MP3 (LAME), AV1 (SVT-AV1), WebP (libwebp),
Opus (libopus), and selectable FLAC compression effort (libFLAC). Audio decode,
resampling, loudness analysis and playback remain native. Ogg Opus and WebP
metadata framing are implemented in Swift. The app does not launch FFmpeg.

`Miroc/Miroc/Resources/Codecs.bundle` contains relocatable arm64 libraries, their
licenses and a notice. Runtime loading uses only this bundled location; tests
can supply `MIROC_TEST_CODEC_BUNDLE`. The current binaries target Apple Silicon;
an Intel release needs x86_64/universal builds of this bundle. Native formats
remain usable if supplementary libraries cannot load.

Rebuild on Apple Silicon with Xcode command-line tools, Python 3 and Homebrew:

```sh
brew install lame webp opus svt-av1 flac libogg
Scripts/Codecs/build.sh
```

The build script copies the libraries, builds the ABI shim, rewrites all bundled
dependencies to `@loader_path`, and applies ad-hoc signatures. It does not change
system/Homebrew files. The library builds were obtained from Homebrew:

| Library | Version | Upstream source |
| --- | --- | --- |
| LAME | 4.0 | https://lame.sourceforge.io/ |
| mpg123 (LAME dependency) | 1.33.7 | https://www.mpg123.de/download.shtml |
| libwebp / libsharpyuv | 1.6.0 | https://chromium.googlesource.com/webm/libwebp/ |
| Opus | 1.6.1 | https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz |
| SVT-AV1 | 4.2.0 | https://gitlab.com/AOMediaCodec/SVT-AV1/-/archive/v4.2.0/SVT-AV1-v4.2.0.tar.bz2 |
| FLAC | 1.5.0 | https://downloads.xiph.org/releases/flac/flac-1.5.0.tar.xz |
| libogg | 1.3.6 | https://downloads.xiph.org/releases/ogg/libogg-1.3.6.tar.xz |

Homebrew build receipts, formulae, hashes and source URLs are recorded in
`provenance/`. The upstream source/library code is unchanged. Install names and
signatures differ solely to make the files portable. LAME and mpg123 are linked
dynamically; their license text is in the bundle. Keep the notices and matching
source availability when distributing the app.

Before Developer ID signing/notarization, sign every codec with the same
identity as the outer application, then sign the app normally:

```sh
Scripts/Codecs/sign-bundle.sh /path/to/Miroc.app 'Developer ID Application: …'
```

The repository's ordinary unsigned Debug build works with the included ad-hoc
libraries. No changes to the sandbox entitlements are required.
