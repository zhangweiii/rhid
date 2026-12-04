MACOSX_DEPLOYMENT_TARGET := 13.0
export MACOSX_DEPLOYMENT_TARGET
BUILD := .build
APP := $(BUILD)/RHID.app
SWIFTC := xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) -module-cache-path $(BUILD)/swift-cache
CORE := $(wildcard shared/*.swift)
SOURCES := $(CORE) $(wildcard mac/*.swift)

.PHONY: app run test test-core
app: $(APP)/Contents/_CodeSignature/CodeResources

$(BUILD)/rhid-mac: $(SOURCES) Makefile
	@mkdir -p $(BUILD)
	$(SWIFTC) -O $(SOURCES) -o $@

$(BUILD)/AppIcon.icns: mac/AppMark.swift tools/icon/main.swift
	@mkdir -p $(BUILD)
	$(SWIFTC) $^ -o $(BUILD)/render-icon
	$(BUILD)/render-icon $(BUILD)/AppIcon.iconset
	iconutil -c icns $(BUILD)/AppIcon.iconset -o $@

$(APP)/Contents/_CodeSignature/CodeResources: $(BUILD)/rhid-mac $(BUILD)/AppIcon.icns mac/Info.plist
	@mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(BUILD)/rhid-mac $(APP)/Contents/MacOS/RHID
	cp $(BUILD)/AppIcon.icns $(APP)/Contents/Resources/
	cp mac/Info.plist $(APP)/Contents/Info.plist
	codesign --force --sign - $(APP)

run: app
	open $(APP)

test: test-core
	@mkdir -p $(BUILD)
	$(SWIFTC) $(CORE) mac/MacSerialTransport.swift mac/MacInputCapture.swift mac/Shortcut.swift tests/main.swift -o $(BUILD)/rhid-tests
	$(BUILD)/rhid-tests

test-core:
	@mkdir -p $(BUILD)
	swiftc -module-cache-path $(BUILD)/swift-cache $(CORE) tests/core/main.swift -o $(BUILD)/rhid-core-tests
	$(BUILD)/rhid-core-tests

.PHONY: preview
preview:
	@mkdir -p $(BUILD) docs
	$(SWIFTC) $(filter-out mac/main.swift,$(SOURCES)) tools/preview/main.swift -o $(BUILD)/rhid-preview
	$(BUILD)/rhid-preview docs/devices.png
