.PHONY: all proto server test-server android release-android test-android provision-android magisk ios test-ios keygen token enroll devices test clean

ANDROID_HOME ?= $(HOME)/Library/Android/sdk
HOSTS ?= localhost,127.0.0.1
PUBLIC_HOST ?= 127.0.0.1
DATA_DIR ?= ./data
ENROLL_TTL_MIN ?= 30
IOS_DEVICE_ID ?= iphone-primary
IOS_TOKEN_DAYS ?= 365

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
	@echo "==> Building static Go relay & push-relay binary"
	cd server && mkdir -p bin && go build -o bin/cellbridge-server ./cmd/cellbridge-server

test-server:
	@echo "==> Running Go server race-enabled unit & e2e test suite"
	cd server && go test -v -race ./...

keygen: server
	./server/bin/cellbridge-server keygen --out ./certs --hosts "$(HOSTS)"

enroll: server
	./server/bin/cellbridge-server enroll --data-dir "$(DATA_DIR)" --host "$(PUBLIC_HOST)" --ttl-min "$(ENROLL_TTL_MIN)"

devices: server
	./server/bin/cellbridge-server devices list --data-dir "$(DATA_DIR)"

token: server
	./server/bin/cellbridge-server token --key ./certs/ios-ed25519.key --device "$(IOS_DEVICE_ID)" --days "$(IOS_TOKEN_DAYS)"

android:
	@echo "==> Assembling Universal Android 13+ gateway Debug APK"
	cd android && ANDROID_HOME="$(ANDROID_HOME)" ./gradlew assembleDebug

release-android:
	@echo "==> Assembling Signed Release APK & Universal Magisk/KernelSU/APatch Module"
	cd android && ANDROID_HOME="$(ANDROID_HOME)" ./gradlew assembleRelease
	cd android && ANDROID_HOME="$(ANDROID_HOME)" ./magisk-module/build-module.sh

test-android:
	@echo "==> Running Android JUnit unit tests"
	cd android && ANDROID_HOME="$(ANDROID_HOME)" ./gradlew testDebugUnitTest

magisk: android
	@echo "==> Packaging Universal Android 13+ Magisk / KernelSU / APatch priv-app module"
	cd android && ANDROID_HOME="$(ANDROID_HOME)" ./magisk-module/build-module.sh

provision-android:
	@echo "==> Pushing certs/android-provision.json to Android gateway and applying mTLS config"
	adb push ./certs/android-provision.json /data/local/tmp/android-provision.json
	adb shell 'su -c "cp /data/local/tmp/android-provision.json /data/user_de/0/com.cellbridge.agent/cache/android-provision.json && chmod 0644 /data/user_de/0/com.cellbridge.agent/cache/android-provision.json" 2>/dev/null || true'
	adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_PROVISION \
		--es file /data/user_de/0/com.cellbridge.agent/cache/android-provision.json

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
