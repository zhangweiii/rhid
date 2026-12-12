CARGO ?= cargo
PYTHON ?= python3
PIO ?= pio
CARGO_TARGET_DIR ?= target
export CARGO_TARGET_DIR

.PHONY: app desktop firmware run test lint test-serial test-wayland test-hyprland test-x11
app: firmware
	RHID_REQUIRE_EMBEDDED_FIRMWARE=1 $(CARGO) build --locked --release -p rhid
	$(PYTHON) tools/release/desktop.py

desktop:
	$(CARGO) build --locked --release -p rhid

firmware:
	$(PIO) run -e xiao
	$(PYTHON) tools/release/firmware.py

run:
	$(CARGO) run --locked -p rhid

test:
	$(CARGO) test --workspace --locked

lint:
	$(CARGO) fmt --all --check
	$(CARGO) clippy --workspace --locked --all-targets -- -D warnings
	for script in ui/*.js; do node --input-type=module --check < "$$script" || exit 1; done

test-serial: desktop
	$(PYTHON) tests/desktop/serial.py "$(CARGO_TARGET_DIR)/release/rhid"

test-wayland: desktop
	bash tests/desktop/wayland.sh "$(CARGO_TARGET_DIR)/release/rhid"

test-hyprland: desktop
	bash tests/desktop/hyprland.sh "$(CARGO_TARGET_DIR)/release/rhid"

test-x11: desktop
	RHID_TEST_X11=1 bash tests/desktop/wayland.sh "$(CARGO_TARGET_DIR)/release/rhid"

.PHONY: test-transport
test-transport:
	mkdir -p .build
	$(CXX) -std=c++11 -Wall -Wextra -Werror tests/firmware/transport.cpp -o .build/test-transport
	.build/test-transport
