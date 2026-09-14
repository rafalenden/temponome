APP_NAME := 'Temponome'
BUNDLE_ID := 'com.enden.temponome'

.PHONY: dev clean generate build run test log xcode

dev: clean build run log

clean:
	pkill -f $(APP_NAME) || true
	tccutil reset All $(BUNDLE_ID) || true

generate:
	xcodegen generate

build: generate
	xcodebuild -project $(APP_NAME).xcodeproj -scheme $(APP_NAME) -configuration Debug build

run: build
	open ./DerivedData/Build/Products/Debug/$(APP_NAME).app

test: generate
	xcodebuild -project $(APP_NAME).xcodeproj -scheme $(APP_NAME)Tests -configuration Debug -sdk macosx -destination 'platform=macOS' -enableCodeCoverage YES test

log:
	log stream --predicate 'process == "$(APP_NAME)"' --level debug

xcode:
	open $(APP_NAME).xcodeproj
