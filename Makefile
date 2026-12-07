# aikicker (macOS app). Run `make help` for the list.

PROJECT  := Aikicker.xcodeproj
SCHEME   := Aikicker
DERIVED  := build/DerivedData
APP      := $(DERIVED)/Build/Products/Release/aikicker.app
CORE     := Packages/AikickerCore

.DEFAULT_GOAL := help
.PHONY: help project build debug run install test open icon clean

help: ## Show this help
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  make %-8s %s\n", $$1, $$2}'

project: ## Generate the Xcode project (needs XcodeGen: brew install xcodegen)
	@command -v xcodegen >/dev/null || { echo "XcodeGen is required: brew install xcodegen"; exit 1; }
	xcodegen generate --quiet

build: project ## Build the app (Release) into build/
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release -derivedDataPath $(DERIVED) build -quiet
	@echo "built: $(APP)"

debug: project ## Build the app (Debug)
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Debug -derivedDataPath $(DERIVED) build -quiet

run: build ## Build and launch the app
	open "$(APP)"

install: build ## Build and copy the app to /Applications
	@pkill -x aikicker 2>/dev/null; sleep 1; true
	rm -rf /Applications/aikicker.app
	cp -R "$(APP)" /Applications/
	@echo "installed: /Applications/aikicker.app"

test: ## Run the engine tests
	cd $(CORE) && swift test

open: project ## Open the project in Xcode
	open $(PROJECT)

icon: ## Regenerate the app icon images
	swift Scripts/make-icon.swift App/Assets.xcassets/AppIcon.appiconset

clean: ## Remove build output
	rm -rf build $(PROJECT) $(CORE)/.build
