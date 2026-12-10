MACOSX_DEPLOYMENT_TARGET := 13.0
export MACOSX_DEPLOYMENT_TARGET
BUILD := .build
FIRMWARE_ZIP ?= $(BUILD)/RHID-XIAO-ESP32S3.zip
ESPTOOL_CACHE ?= .build/esptool-4.9.0
SPARKLE := .build/sparkle-2.10.1
SPARKLE_FLAGS := -F $(SPARKLE) -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks
PIO ?= pio
APP := $(BUILD)/RHID.app
SWIFTC := xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) -module-cache-path $(BUILD)/swift-cache
CORE := $(wildcard shared/*.swift)
SOURCES := $(CORE) $(wildcard mac/*.swift)

.PHONY: app run test test-core
app: $(APP)/Contents/_CodeSignature/CodeResources

$(SPARKLE)/.ready: tools/release/fetch-sparkle.sh
	bash $< $(SPARKLE)

$(BUILD)/rhid-mac: $(SOURCES) Makefile $(SPARKLE)/.ready
	@mkdir -p $(BUILD)
	$(SWIFTC) -O $(SPARKLE_FLAGS) -Xlinker -rpath -Xlinker @executable_path/RHID.app/Contents/Frameworks $(SOURCES) -o $@

$(BUILD)/AppIcon.icns: mac/AppMark.swift tools/icon/main.swift
	@mkdir -p $(BUILD)
	$(SWIFTC) $^ -o $(BUILD)/render-icon
	$(BUILD)/render-icon $(BUILD)/AppIcon.iconset
	iconutil -c icns $(BUILD)/AppIcon.iconset -o $@

$(BUILD)/RHID-XIAO-ESP32S3.zip: firmware/main.cpp firmware/version.h platformio.ini tools/release/firmware.py
	$(PIO) run -e xiao
	python3 tools/release/firmware.py $@

$(APP)/Contents/_CodeSignature/CodeResources: $(BUILD)/rhid-mac $(BUILD)/AppIcon.icns mac/Info.plist $(FIRMWARE_ZIP) tools/release/embed-flasher.sh
	@mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(BUILD)/rhid-mac $(APP)/Contents/MacOS/RHID
	cp $(BUILD)/AppIcon.icns $(APP)/Contents/Resources/
	cp mac/Info.plist $(APP)/Contents/Info.plist
	ditto $(SPARKLE)/Sparkle.framework $(APP)/Contents/Frameworks/Sparkle.framework
	cp $(SPARKLE)/LICENSE $(APP)/Contents/Resources/Sparkle-LICENSE.txt
	bash tools/release/embed-flasher.sh $(APP) $(FIRMWARE_ZIP) $(ESPTOOL_CACHE)
	codesign --force --sign - $(APP)

run: app
	open $(APP)

test: test-core
	@mkdir -p $(BUILD)
	$(SWIFTC) $(CORE) mac/Accessibility.swift mac/MacSerialTransport.swift mac/MacInputCapture.swift mac/Shortcut.swift tests/main.swift -o $(BUILD)/rhid-tests
	$(BUILD)/rhid-tests
	$(SWIFTC) $(CORE) mac/USBPorts.swift mac/FirmwareInstaller.swift tests/firmware/main.swift -o $(BUILD)/rhid-flash-tests
	$(BUILD)/rhid-flash-tests

test-core:
	@mkdir -p $(BUILD)
	swiftc -module-cache-path $(BUILD)/swift-cache $(CORE) tests/core/main.swift -o $(BUILD)/rhid-core-tests
	$(BUILD)/rhid-core-tests

.PHONY: preview
preview: $(SPARKLE)/.ready
	@mkdir -p $(BUILD) docs
	$(SWIFTC) $(SPARKLE_FLAGS) -Xlinker -rpath -Xlinker $(abspath $(SPARKLE)) $(filter-out mac/main.swift,$(SOURCES)) tools/preview/main.swift -o $(BUILD)/rhid-preview
	$(BUILD)/rhid-preview docs/devices.png
