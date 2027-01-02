.PHONY: dev check test build macos windows android ios

dev:
	go tool nsgo dev

check:
	go mod verify
	go mod tidy -diff
	go tool nsgo check -target macos_arm64,macos_x64,windows_x64,windows_arm64,android_arm64,ios -jobs 2

test:
	go test . ./internal/...

build:
	go tool nsgo build

macos:
	go tool nsgo build -target macos_universal -sign -

windows:
	go tool nsgo build -target windows

android:
	go tool nsgo build -target android_arm64

ios:
	go tool nsgo build -target ios
