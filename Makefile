.PHONY: bootstrap project build test test-app test-network run clean

DERIVED := build/DerivedData
APP := $(DERIVED)/Build/Products/Debug/VidClipX.app

bootstrap:
	mise install

project:
	mise exec -- xcodegen generate

build: project
	xcodebuild -project VidClipX.xcodeproj -scheme VidClipX -configuration Debug \
		-derivedDataPath $(DERIVED) -quiet build

test:
	cd Packages/VidClipXCore && swift test

test-app: project
	xcodebuild -project VidClipX.xcodeproj -scheme VidClipX -configuration Debug \
		-derivedDataPath $(DERIVED) -destination 'platform=macOS' -only-testing:VidClipXTests -quiet test

# Downloads the real pinned tools (~250 MB) into a temp folder and runs them.
test-network:
	cd Packages/VidClipXCore && VIDCLIPX_NETWORK_TESTS=1 swift test --filter PinnedToolsNetworkTests

run: build
	open $(APP)

clean:
	rm -rf build Packages/VidClipXCore/.build
