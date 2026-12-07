#!/bin/sh
# Builds bin/singing_tool and bin/voicedemo.   ./build.sh test   runs the tests instead.
set -e
cd "$(dirname "$0")"
mkdir -p build bin
LINK="-L$PWD/build -lpthread -lm -ldl"
build_miniaudio() { # it ships with Odin as source only
	[ -f build/libminiaudio.a ] && return
	cc -O2 -c "$(odin root)/vendor/miniaudio/src/miniaudio.c" -o build/miniaudio.o
	ar rcs build/libminiaudio.a build/miniaudio.o
}
if [ "$1" = test ]; then
	build_miniaudio
	for p in dsp measure song audio voice; do odin test src/$p -out:build/${p}_test -o:speed -vet -extra-linker-flags:"$LINK"; done
	exit
fi
build_miniaudio
odin build src/app -out:bin/singing_tool -o:speed -debug -vet -extra-linker-flags:"$LINK"
odin build src/voicedemo -out:bin/voicedemo -o:speed -vet
