#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
DEST="Miroc/Miroc/Resources/Codecs.bundle"
mkdir -p "$DEST/Licenses"
PREFIX="${CODEC_PREFIX:-/opt/homebrew}"
chmod -R u+w "$DEST"
rm -f "$DEST/"*.dylib
cp -L "$PREFIX/lib/libmp3lame.0.dylib" "$PREFIX/lib/libmpg123.0.dylib" "$PREFIX/lib/libwebp.7.dylib" "$PREFIX/lib/libsharpyuv.0.dylib" "$PREFIX/lib/libopus.0.dylib" "$PREFIX/lib/libSvtAv1Enc.4.dylib" "$PREFIX/lib/libFLAC.14.dylib" "$PREFIX/lib/libogg.0.dylib" "$DEST/"
chmod u+w "$DEST/"*.dylib
clang -dynamiclib -O2 -I "$PREFIX/include" Scripts/Codecs/MirocCodecs.c -L "$PREFIX/lib" -lmp3lame -lwebp -lopus -lSvtAv1Enc -lFLAC -o "$DEST/libMirocCodecs.dylib"
python3 - "$DEST" <<'PY'
import pathlib,subprocess,sys
root=pathlib.Path(sys.argv[1])
for lib in root.glob('*.dylib'):
    subprocess.run(['install_name_tool','-id','@rpath/'+lib.name,str(lib)],check=True)
    output=subprocess.check_output(['otool','-L',str(lib)],text=True)
    for line in output.splitlines()[2:]:
        dep=line.strip().split(' (')[0]
        if (root/pathlib.Path(dep).name).exists():
            subprocess.run(['install_name_tool','-change',dep,'@loader_path/'+pathlib.Path(dep).name,str(lib)],check=True)
    subprocess.run(['codesign','--force','--sign','-',str(lib)],check=True)
PY
for pair in 'lame COPYING' 'webp COPYING' 'opus COPYING' 'mpg123 COPYING' 'svt-av1 LICENSE.md' 'svt-av1 LICENSE-BSD2.md' 'libsharpyuv COPYING' 'flac COPYING.Xiph' 'libogg COPYING'; do
  read -r package license <<< "$pair"
  if [ -f "$PREFIX/opt/$package/$license" ]; then cp "$PREFIX/opt/$package/$license" "$DEST/Licenses/$package-$license"; fi
done

shasum -a 256 "$DEST/"*.dylib > Scripts/Codecs/provenance/SHA256SUMS
