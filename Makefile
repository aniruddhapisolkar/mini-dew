.PHONY: all app deps gen build clean dmg
CONFIG ?= Release
ifneq ($(filter command line,$(origin ARCH)),)
ifneq ($(ARCH),arm64)
$(error Only Apple silicon (arm64) is supported)
endif
endif
DERIVED := build/DerivedData
XCODEBUILD_FLAGS ?=
APP := $(DERIVED)/Build/Products/$(CONFIG)/Dew.app

# Clean checkout → runnable app: `make` (installs missing xcodegen via Homebrew, builds).
all: app

app: deps build

deps:
	@command -v xcodegen >/dev/null || brew install xcodegen

gen: deps
	xcodegen generate --quiet

# Dew's UI is AppKit only: after the build, scripts/check-no-swiftui.sh fails it when any Mach-O in the app links or
# imports SwiftUI, SwiftUICore or AttributeGraph.
build: gen
	xcodebuild -project Dew.xcodeproj -scheme Dew -configuration $(CONFIG) -derivedDataPath $(DERIVED) -quiet ARCHS=arm64 $(XCODEBUILD_FLAGS) build
	scripts/check-no-swiftui.sh "$(APP)"

clean:
	rm -rf build Dew.xcodeproj

dmg: build
	scripts/make-dmg.sh "$(APP)"
