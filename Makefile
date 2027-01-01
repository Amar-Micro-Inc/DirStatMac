# Copyright © 2026 Amar Micro Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
# A build of your own. The signed app is at https://apps.amar.com/dirstatmac/
.PHONY: help build test app dev clean

help:
	@echo "DirStatMac"
	@echo ""
	@echo "  make dev    Build the app and open it"
	@echo "  make app    Build the app in Development"
	@echo "  make test   Run the tests"
	@echo "  make clean  Remove what was built"

build:
	swift build --disable-sandbox
	cd app && swift build --disable-sandbox --scratch-path .build/interface

test:
	swift test --disable-sandbox
	cd app && swift test --disable-sandbox --scratch-path .build/interface

app:
	./app/bundle.sh

dev: app
	open Development/DirStatMac.app

clean:
	rm -rf .build app/.build/interface Development/DirStatMac.app
