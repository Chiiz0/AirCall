.PHONY: all proto server test-server android test-android magisk ios test-ios keygen test clean

ANDROID_HOME ?= $(HOME)/Library/Android/sdk

all: proto server android magisk ios

proto:
	@echo "==> Generating Go & Android Protobuf bindings from proto/cellbridge/v1/bridge.proto"
	PATH="$(HOME)/go/bin:$$PATH" protoc \
		--proto_path=proto \
		--go_out=server/internal/pb \
		--go_opt=paths=source_relative \
		cellbridge/v1/bridge.proto
	protoc \
		--proto_path=proto \
		--java_out=lite:android/app/src/main/java \
		cellbridge/v1/bridge.proto

server:
	@echo "==> Building static Go relay server"
	cd server && mkdir -p bin && go build -o bin/cellbridge-server ./cmd/cellbridge-server

test-server:
	@echo "==> Running Go server race-enabled unit & e2e test suite"
	cd server && go test -v -race ./...

keygen: server
	./server/bin/cellbridge-server keygen --out ./certs

android:
	@echo "==> Assembling OnePlus 11 (PHB110) gateway APK"
	cd android && ANDROID_HOME="$(ANDROID_HOME)" ./gradlew assembleDebug

test-android:
	@echo "==> Running Android JUnit unit tests"
	cd android && ANDROID_HOME="$(ANDROID_HOME)" ./gradlew testDebugUnitTest

magisk: android
	@echo "==> Packaging Magisk / KernelSU / APatch priv-app module"
	cd android && ANDROID_HOME="$(ANDROID_HOME)" ./magisk-module/build-module.sh

ios:
	@echo "==> Building iOS CellBridgeApp + NotificationServiceExt (Swift 6, iOS 17.4+)"
	xcodebuild \
		-project ios/CellBridge.xcodeproj \
		-scheme CellBridgeApp \
		-destination 'generic/platform=iOS Simulator' \
		-configuration Debug \
		-derivedDataPath ios/build/DerivedData \
		CODE_SIGNING_ALLOWED=NO \
		build

test-ios:
	@echo "==> Running iOS Swift 6 core unit tests"
	cd ios/CoreTests && swift test

test: test-server test-android test-ios

clean:
	rm -rf server/bin android/build android/app/build ios/build
