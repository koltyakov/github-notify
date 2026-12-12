# GitHub Notify for Windows and Linux

This Go app shows unread GitHub notifications in the system tray. For macOS, use the [native Swift app](../README.md).

## Install

Use Go 1.27 and Make. Chrome or Chromium runs the Settings window. Without a browser, the app opens its settings file in a text editor.

On Linux, enable a tray host or AppIndicator extension. On Debian or Ubuntu, install the build dependencies:

```sh
sudo apt-get install gcc libgtk-3-dev libayatana-appindicator3-dev
```

Run `make install` from the repository root or this directory. It installs `github-notify` in `GOBIN`, or `GOPATH/bin` by default. Quit the app before updating.

Start `github-notify`, open **Settings** from the tray, and enter a GitHub token with the `notifications` scope.

## Build from source

Run these commands from `legacy/`:

```sh
make build-win              # bin/windows/github-notify.exe
make build-linux            # bin/linux/github-notify
make arch=arm64 build-linux # Native ARM64 Linux build
make test                   # Check packages on Windows or Linux
```

Both targets default to AMD64. Windows builds can cross-compile without CGO. Linux builds use CGO and need a Linux toolchain. To build Linux binaries with Docker, use `make bundle-linux` for AMD64 or `make arch=arm64 bundle-linux` for ARM64.

After editing the [tray artwork](../assets/tray/), run `make generate` to regenerate the embedded Go icons. This installs `2goarray` if needed.
