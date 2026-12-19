.PHONY: build dev dmg

build:
	./build.sh

dev:
	./build.sh --preview
	/usr/bin/open -n "Build/应用清理台预览.app"

dmg: build
