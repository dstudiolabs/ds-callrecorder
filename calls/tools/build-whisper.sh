#!/bin/bash
# whisper-cli для «Записи звонков»: whisper.cpp (MIT) из исходников, статически, Metal внутри, arm64 + x86_64.
# Вызывается из bin/build.sh (PREBUILD в app.conf); если готовый файл уже есть — ничего не делает.
# Пользователю ничего ставить не нужно: файл лежит внутри программы (Contents/MacOS/whisper-cli).
# Для сборки нужен только cmake — берётся из pip во временной папке (Homebrew не нужен).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$HERE/vendor/whisper-cli"
VER="1.8.4"
SHA="b26f30e52c095ccb75da40b168437736605eb280de57381887bf9e2b65f31e66"
[ -x "$OUT" ] && [ "$(cat "$HERE/vendor/whisper-cli.version" 2>/dev/null)" = "$VER" ] && exit 0
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
echo "· whisper.cpp $VER: скачиваю исходники"
curl -sfL -o "$W/src.tar.gz" "https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v$VER.tar.gz"
echo "$SHA  $W/src.tar.gz" | shasum -a 256 -c - >/dev/null || { echo "контрольная сумма исходников whisper.cpp не совпала"; exit 1; }
tar xzf "$W/src.tar.gz" -C "$W"
python3 -m venv "$W/venv" && "$W/venv/bin/pip" -q install cmake ninja 2>/dev/null
export PATH="$W/venv/bin:$PATH"
for A in arm64 x86_64; do
  echo "· whisper-cli ($A)"
  cmake -S "$W/whisper.cpp-$VER" -B "$W/b-$A" -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF -DGGML_BLAS=ON \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF -DWHISPER_SDL2=OFF -DWHISPER_CURL=OFF \
    -DCMAKE_OSX_ARCHITECTURES=$A -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 >"$W/cfg-$A.log" 2>&1
  cmake --build "$W/b-$A" --target whisper-cli -j 8 >"$W/build-$A.log" 2>&1 || { tail -30 "$W/build-$A.log"; exit 1; }
done
mkdir -p "$HERE/vendor"
lipo -create "$W/b-arm64/bin/whisper-cli" "$W/b-x86_64/bin/whisper-cli" -output "$OUT"
cp "$W/whisper.cpp-$VER/LICENSE" "$HERE/vendor/whisper.cpp-LICENSE"
echo "$VER" > "$HERE/vendor/whisper-cli.version"
echo "· whisper-cli готов: $(lipo -archs "$OUT"), $(du -h "$OUT" | cut -f1)"
