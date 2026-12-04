.PHONY: build install test icon clean

build:
	@bash swift/build_gravdex.sh

install:
	@bash swift/build_gravdex.sh --install

test:
	@cd swift && swift test

icon:
	@swift macos/generate_icon.swift macos/assets/AppIcon-1024.png

clean:
	@rm -rf swift/build swift/.build
