{
  description = "lian-li-linux — open-source Linux replacement for L-Connect 3 (fan control, RGB, LCD streaming for Lian Li devices)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    crane.url = "github:ipetkov/crane";

    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Vendored C++ submodules (compiled by crates/lianli-devices/build.rs).
    # Pinned to the exact revisions recorded by `git submodule status` so the
    # flake builds reproducibly even without `?submodules=1`.
    tinyuz = {
      url = "github:sisong/tinyuz/d66d58edd2d67c23c899ff3017466472dcd50c3b";
      flake = false;
    };
    hdiffpatch = {
      url = "github:sisong/HDiffPatch/e8095214e3e20cb1562e88e4627da3ecb75710bd";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, flake-utils, crane, fenix, tinyuz, hdiffpatch }:
    let
      # Upstream Arch PKGBUILD declares arch=('x86_64'); evdi is also x86_64-only.
      systems = [ "x86_64-linux" ];
    in
    flake-utils.lib.eachSystem systems (system:
      let
        pkgs = import nixpkgs { inherit system; };
        inherit (pkgs) lib;

        # Honor rust-toolchain.toml (channel = "1.94") exactly.
        # The first build will print the expected sha256 — paste it here.
        rustToolchain = fenix.packages.${system}.fromToolchainFile {
          file = ./rust-toolchain.toml;
          sha256 = "sha256-zC8E38iDVJ1oPIzCqTk/Ujo9+9kx9dXq7wAwPMpkpg0=";
        };

        craneLib = (crane.mkLib pkgs).overrideToolchain rustToolchain;

        # Include Rust sources plus the non-Rust assets the build needs:
        # slint UI files, vendored C++ wrapper, icons, packaging artifacts.
        src = lib.cleanSourceWith {
          src = ./.;
          filter = path: type:
            (craneLib.filterCargoSources path type)
            || (lib.hasSuffix ".slint" path)
            || (lib.hasInfix "/vendor/" path)
            || (lib.hasInfix "/assets/" path)
            || (lib.hasInfix "/packaging/" path)
            || (lib.hasSuffix "/ui/main.slint" path);
        };

        nativeBuildInputs = with pkgs; [
          pkg-config
          cmake
          nasm
          clang
          rustPlatform.bindgenHook # sets LIBCLANG_PATH + clang args for ffmpeg-next / hidapi
          makeWrapper
        ];

        buildInputs = with pkgs; [
          libusb1
          ffmpeg # ffmpeg-next links via pkg-config
          fontconfig
          freetype
          libjpeg_turbo # turbojpeg (see TURBOJPEG_SOURCE below)
          libxkbcommon
          libinput
          libdrm
          udev # libudev for hidapi linux-static-hidraw + evdi
          # Userspace libevdi.so (lianli-evdi/build.rs links -levdi). In nixpkgs
          # evdi lives only as a kernel-package; the .so it ships is kernel-
          # agnostic, so any kernel's build works for linking. The matching .ko
          # is loaded separately by the NixOS module against the running kernel.
          linuxPackages.evdi
          # GL / windowing stack for the Slint femtovg+winit GUI renderer
          libGL
          wayland
          xorg.libX11
          xorg.libXcursor
          xorg.libXrandr
          xorg.libXi
          xorg.libxcb
        ];

        # Libraries the binaries need at runtime: libstdc++ for the vendored C++
        # (tinyuz), libevdi for the daemon, and the GL/windowing stack the Slint
        # femtovg renderer dlopen()s.
        runtimeLibs = with pkgs; [
          stdenv.cc.cc.lib # libstdc++.so.6 for the vendored tinyuz C++
          linuxPackages.evdi # libevdi.so for the daemon at runtime
          libGL
          wayland
          libxkbcommon
          fontconfig
          freetype
          xorg.libX11
          xorg.libXcursor
          xorg.libXrandr
          xorg.libXi
          xorg.libxcb
        ];

        commonArgs = {
          inherit src buildInputs nativeBuildInputs;
          # Root Cargo.toml is a virtual workspace (no [package]), so name it here.
          pname = "lianli-linux";
          version = "0.6.1";
          strictDeps = true;

          # Build-time environment mirrored from packaging/archlinux/PKGBUILD.
          SLINT_NO_QT = "1";
          # Use the system libjpeg-turbo instead of building it from source.
          TURBOJPEG_SOURCE = "pkgconfig";

          # Populate vendor/ with the pinned submodule sources before the C++
          # build script (crates/lianli-devices/build.rs) runs. Uses preConfigure
          # (cwd = unpacked source root) with relative paths + mkdir -p so it
          # works for every crane derivation, including the deps-only dummy src
          # which carries no vendor/ dir of its own.
          preConfigure = ''
            mkdir -p vendor/tinyuz vendor/HDiffPatch
            cp -r --no-preserve=mode,ownership ${tinyuz}/. vendor/tinyuz/
            cp -r --no-preserve=mode,ownership ${hdiffpatch}/. vendor/HDiffPatch/
          '';
        };

        cargoArtifacts = craneLib.buildDepsOnly commonArgs;

        lianli-linux = craneLib.buildPackage (commonArgs // {
          inherit cargoArtifacts;
          pname = "lianli-linux";

          # The test harness needs connected Lian Li hardware and links the
          # vendored C++ (libstdc++ not on the test binary's rpath in-sandbox);
          # we only want the binaries for packaging, so skip tests.
          doCheck = false;

          # Install binaries + packaging artifacts, mirroring PKGBUILD package().
          postInstall = ''
            # crane installs every workspace binary; upstream ships only these
            # two. Drop the auxiliary/diagnostic bins to match the Arch package.
            find "$out/bin" -maxdepth 1 -type f \
              ! -name lianli-daemon ! -name lianli-gui -delete

            # udev rules (consumed by the NixOS module via services.udev.packages)
            install -Dm644 packaging/udev/99-lianli.rules \
              "$out/lib/udev/rules.d/99-lianli.rules"

            # systemd user service + modules-load (also referenced by the module)
            install -Dm644 packaging/systemd/lianli-daemon.service \
              "$out/lib/systemd/user/lianli-daemon.service"
            install -Dm644 packaging/modules-load.d/lianli-evdi.conf \
              "$out/lib/modules-load.d/lianli-evdi.conf"

            # Desktop entry + icons
            install -Dm644 packaging/desktop/com.sgtaziz.lianlilinux.desktop \
              "$out/share/applications/com.sgtaziz.lianlilinux.desktop"
            install -Dm644 assets/icons/32x32.png \
              "$out/share/icons/hicolor/32x32/apps/com.sgtaziz.lianlilinux.png"
            install -Dm644 assets/icons/128x128.png \
              "$out/share/icons/hicolor/128x128/apps/com.sgtaziz.lianlilinux.png"
            install -Dm644 assets/icons/128x128@2x.png \
              "$out/share/icons/hicolor/256x256/apps/com.sgtaziz.lianlilinux.png"
            install -Dm644 assets/icons/icon.svg \
              "$out/share/icons/hicolor/scalable/apps/com.sgtaziz.lianlilinux.svg"
          '';

          # The femtovg renderer dlopen()s GL/Wayland libs at runtime; wrap both
          # binaries so they're found without a global driver path.
          postFixup = ''
            for bin in lianli-daemon lianli-gui; do
              if [ -e "$out/bin/$bin" ]; then
                wrapProgram "$out/bin/$bin" \
                  --prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath runtimeLibs}"
              fi
            done
          '';

          meta = with lib; {
            description = "Open-source Linux replacement for L-Connect 3 for Lian Li devices";
            homepage = "https://github.com/sgtaziz/lian-li-linux";
            license = licenses.mit;
            platforms = [ "x86_64-linux" ];
            mainProgram = "lianli-gui";
          };
        });
      in
      {
        packages = {
          default = lianli-linux;
          lianli-linux = lianli-linux;
        };

        apps = {
          gui = flake-utils.lib.mkApp { drv = lianli-linux; name = "lianli-gui"; };
          daemon = flake-utils.lib.mkApp { drv = lianli-linux; name = "lianli-daemon"; };
          default = self.apps.${system}.gui;
        };

        devShells.default = craneLib.devShell {
          inherit buildInputs nativeBuildInputs;
          SLINT_NO_QT = "1";
          TURBOJPEG_SOURCE = "pkgconfig";
          LD_LIBRARY_PATH = lib.makeLibraryPath runtimeLibs;
        };
      })
    // {
      # System-independent NixOS module: wires up evdi, udev, and the daemon.
      nixosModules.default = import ./nix/nixos-module.nix self;
      nixosModules.lianli-linux = self.nixosModules.default;
    };
}
