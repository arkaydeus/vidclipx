.PHONY: bootstrap project build test test-app test-network run clean release publish bump icon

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

# Developer ID signed, notarized and stapled dmg + Sparkle update zip + signed appcast in
# build/release/. Needs the Developer ID certificate and the orkestrator-notary profile.
release:
	scripts/release.sh

# Uploads build/release/ to a new GitHub release. Run by hand only (docs/RELEASING.md).
publish:
	scripts/publish.sh

# make bump VERSION=x.y.z [BUILD=n]
bump:
	@test -n "$(VERSION)" || { echo "usage: make bump VERSION=x.y.z [BUILD=n]"; exit 64; }
	scripts/bump-version.sh $(VERSION) $(BUILD)

# Regenerates the placeholder app icon asset catalog.
icon:
	scripts/make-icon.sh

clean:
	rm -rf build Packages/VidClipXCore/.build
