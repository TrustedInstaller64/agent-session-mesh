.PHONY: build test install doctor clean

build:
	swift build -c release
	mkdir -p bin
	cp .build/release/agy-session-mesh bin/agy-session-mesh
	chmod 755 bin/agy-session-mesh

test:
	swift test

install: build
	./bin/agy-session-mesh install --scope user

doctor:
	./bin/agy-session-mesh doctor

clean:
	swift package clean
