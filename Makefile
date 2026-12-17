.PHONY: all app deps bootstrap gen build clean
CONFIG ?= Release
ARCH := $(if $(filter command line,$(origin ARCH)),$(ARCH),arm64)
ifneq ($(filter-out arm64 x86_64 universal,$(ARCH)),)
$(error ARCH=$(ARCH): arm64 (the default), x86_64 or universal)
endif
ARCH_NON_DEFAULT := $(filter-out arm64,$(ARCH))
CEF_LINK := ThirdParty/cef/current$(if $(ARCH_NON_DEFAULT),-$(ARCH))
DERIVED := build/DerivedData$(if $(ARCH_NON_DEFAULT),-$(ARCH))
ARCH_FLAGS := $(if $(ARCH_NON_DEFAULT),DEW_ARCH=$(ARCH) 'ARCHS=$(if $(filter universal,$(ARCH)),arm64 x86_64,$(ARCH))' ONLY_ACTIVE_ARCH=NO)
XCODEBUILD_FLAGS ?=
APP := $(DERIVED)/Build/Products/$(CONFIG)/Dew.app

# Clean checkout → runnable app: `make` (installs missing xcodegen/cmake/ninja via Homebrew, fetches CEF, builds).
all: app

app: deps bootstrap build

deps:
	@command -v xcodegen >/dev/null || brew install xcodegen

bootstrap:
	scripts/bootstrap-cef.sh --arch $(ARCH)

gen:
	xcodegen generate --quiet

# Dew's UI is AppKit only: after the build, scripts/check-no-swiftui.sh fails it when any Mach-O in the app links or
# imports SwiftUI, SwiftUICore or AttributeGraph.
build: gen
	@test -e "$(CEF_LINK)/include/cef_app.h" || { echo "No engine for ARCH=$(ARCH) at $(CEF_LINK): run make bootstrap$(if $(ARCH_NON_DEFAULT), ARCH=$(ARCH)) first." >&2; exit 2; }
	xcodebuild -project Dew.xcodeproj -scheme Dew -configuration $(CONFIG) -derivedDataPath $(DERIVED) -quiet $(ARCH_FLAGS) $(XCODEBUILD_FLAGS) build
	scripts/check-no-swiftui.sh "$(APP)"

clean:
	rm -rf build Dew.xcodeproj
