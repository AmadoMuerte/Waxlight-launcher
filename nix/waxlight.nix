{
  lib,
  pkgs,
  go,
  bun,
  pkg-config,
  gtk3,
  webkitgtk_4_1,
  glib-networking,
  gsettings-desktop-schemas,
  shared-mime-info,
  wrapGAppsHook3,
}:
let
  # The launcher version is read from the same wails.json that is embedded
  # into the binary, so a Nix build reports the version of the source tree.
  version = (builtins.fromJSON (builtins.readFile ../wails.json)).info.productVersion;

  # The derivation builds a production GUI binary. Local build artifacts are
  # excluded so the store source is reproducible and does not carry leftovers.
  src =
    let
      root = toString ../.;
      denied = [
        ".git/"
        "frontend/node_modules/"
        "frontend/dist/"
        "docs/generated/"
        "docs/site/node_modules/"
        "release/"
        "build/bin/"
        "result"
        "result-"
      ];
      filter = path: type:
        let
          relative = lib.removePrefix (root + "/") (toString path);
        in
        !(lib.any (prefix: lib.hasPrefix prefix relative) denied);
    in
    lib.cleanSourceWith {
      src = ../.;
      inherit filter;
    };

  # Frontend sources; only local install/build leftovers are filtered out, so
  # bun.lock and bunfig.toml stay in the derivation input. The check:i18n step
  # and the production bundle run against the repository layout inside the same
  # build.
  frontendSrc = lib.cleanSourceWith {
    src = ../frontend;
    filter = path: type:
      let
        base = baseNameOf (toString path);
      in
      !(lib.elem base [ "node_modules" "dist" ".vite" ]);
  };

  # Bun dependencies are vendored into an offline, store-based cache by a
  # fixed-output derivation. This nixpkgs revision has no `bunDeps` helper, so
  # it follows the same pattern nixpkgs uses for bun.lock projects: `bun
  # install` runs with network access against the frozen lockfile, and the
  # populated BUN_INSTALL_CACHE_DIR is exported. The app build then installs
  # from that cache with --offline, so no network is touched in the sandbox.
  # All dependencies are pinned by bun.lock, and `dontFixup` keeps store paths
  # out of the output so its hash stays stable.
  bunDeps = pkgs.stdenvNoCC.mkDerivation {
    pname = "waxlight-frontend-bun-deps";
    inherit version;

    src = frontendSrc;

    nativeBuildInputs = [
      bun
      pkgs.writableTmpDirAsHomeHook
    ];

    # Fetching the locked packages is the only networked step; allow the usual
    # proxy environment through the fixed-output build.
    impureEnvVars = lib.fetchers.proxyImpureEnvVars;

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      export BUN_INSTALL_CACHE_DIR=$TMPDIR/bun-cache
      bun install --frozen-lockfile --ignore-scripts --no-progress

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall

      mkdir -p $out
      cp -a "$BUN_INSTALL_CACHE_DIR"/. $out/

      runHook postInstall
    '';

    dontFixup = true;
    outputHash = "sha256-5B12Cj1XybjhwqjwQDK9DFjYI/dIM2GEErSwczyadDY=";
    outputHashAlgo = "sha256";
    outputHashMode = "recursive";
  };

  # Vintage Story on Linux is a .NET application. The launcher detects a
  # compatible runtime and injects DOTNET_ROOT/PATH into the game process, so
  # the package ships the required runtime instead of relying on the system.
  dotnetRoot = "${pkgs.dotnetCorePackages.dotnet_10.runtime.unwrapped}/share/dotnet";

  # The game is a third-party binary (not built with Nix) and needs the system
  # C++ runtime, the bundled glfw's X11/OpenGL stack, and the native libraries
  # it P/Invokes at startup (Cairo and friends), so the launcher's wrapper
  # exposes them through LD_LIBRARY_PATH. Its bundled OpenAL Soft also dlopens
  # an audio backend at runtime (PipeWire, PulseAudio, or ALSA), so those
  # libraries must be on the same path or the game starts without sound.
  gameLibs = with pkgs; [
    gcc.cc.lib
    libGL
    libGLU
    libX11
    libXcursor
    libXi
    libXrandr
    libXxf86vm
    libxkbcommon
    libxrender
    libxext
    libxau
    libxdmcp
    libxcb
    fontconfig
    cairo
    freetype
    pixman
    libpng
    expat
    brotli
    bzip2
    zlib
    pipewire
    libpulseaudio
    alsa-lib
  ];

  # The NixOS stub loader at /lib64/ld-linux-x86-64.so.2 refuses to run generic
  # dynamic executables, so the launcher is pointed at the packaged glibc
  # loader and rewrites the game's ELF interpreter to it (with patchelf).
  elfInterpreter = "${pkgs.glibc.out}/lib/ld-linux-x86-64.so.2";
in
# buildGoModule provides the Go module cache through vendorHash (a fixed-output
# derivation), so the build is fully reproducible inside the Nix sandbox. The
# build and install phases are replaced with Waxlight's own production build.
# `override { inherit go; }` is required: buildGoModule pins its own Go (the
# nixpkgs default, older than the go.mod directive) internally, so passing `go`
# as a build argument would be ignored and the sandboxed module fetch would try
# to download the newer toolchain without network access.
(pkgs.buildGoModule.override { inherit go; }) {
  pname = "waxlight";
  inherit version src;

  nativeBuildInputs = [
    wrapGAppsHook3
    pkg-config
    go
    bun
  ];

  buildInputs = [
    gtk3
    webkitgtk_4_1
    glib-networking
    gsettings-desktop-schemas
    shared-mime-info
  ];

  # Go modules are fetched and vendored from the prefetched store directory.
  vendorHash = "sha256-QeDuzMWM1AI51X14fs1hwZiJLL9s3YeYsUacQ1H8A5A=";

  buildPhase = ''
    runHook preBuild
    cp -a ${frontendSrc}/. frontend/
    # copy merges into the existing read-only store layout; keep it writable
    # so the frontend build can emit dist/ and default tooling caches.
    chmod -R u+w frontend
    # Install from the vendored cache with no network, then run the production
    # frontend build (check:i18n, lint, format:check, tsc, vite build).
    # Bun stages installations through a .tmp directory created inside
    # BUN_INSTALL_CACHE_DIR and aborts when that directory is read-only, so the
    # vendored store cache is staged into a writable directory first. The
    # --no-preserve modes keep the copied tree writable.
    export HOME=$TMPDIR
    export BUN_INSTALL_CACHE_DIR=$TMPDIR/bun-cache
    mkdir -p "$BUN_INSTALL_CACHE_DIR"
    cp -r --no-preserve=mode,ownership ${bunDeps}/. "$BUN_INSTALL_CACHE_DIR"/
    (cd frontend && bun install --offline --frozen-lockfile --ignore-scripts --no-progress)
    # --ignore-scripts also skips the postinstall steps that mark native
    # binaries executable (e.g. TypeScript 7's @typescript/typescript-linux-x64
    # tsc), so restore exec bits before the tools run.
    chmod -R u+x frontend/node_modules
    # The installed .bin shims still carry the upstream `#!/usr/bin/env node`
    # shebang, but the sandbox has no /usr/bin/env (and no separate nodejs).
    # Bun is the Node.js-compatible runtime here, so rewrite those shebangs to
    # the sandboxed bun binary (oxfmt, tsc and vite are all node-shebang bins).
    # --follow-symlinks edits the real target so relative imports still resolve.
    for bin in frontend/node_modules/.bin/*; do
      [ -f "$bin" ] || continue
      if [ "$(head -n1 "$bin")" = "#!/usr/bin/env node" ]; then
        sed -i --follow-symlinks "1c #!${bun}/bin/bun" "$bin"
      fi
    done
    (cd frontend && bun run build)
    go build \
      -buildvcs=false \
      -tags "desktop,production,webkit2_41" \
      -ldflags "-s -w -X github.com/AmadoMuerte/Waxlight-launcher/internal/version.buildVersion=${version} -X github.com/AmadoMuerte/Waxlight-launcher/internal/updates.externallyManaged=1" \
      -o waxlight \
      ./cmd/waxlight
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 waxlight $out/bin/waxlight
    install -Dm644 packaging/linux/com.waxlight.launcher.desktop $out/share/applications/com.waxlight.launcher.desktop
    install -Dm644 packaging/linux/com.waxlight.launcher.svg $out/share/icons/hicolor/scalable/apps/com.waxlight.launcher.svg
    install -Dm644 LICENSE $out/share/licenses/waxlight/LICENSE
    install -Dm644 NOTICE $out/share/doc/waxlight/NOTICE
    install -Dm644 README.md $out/share/doc/waxlight/README.md
    runHook postInstall
  '';

  # Expose the bundled .NET runtime through DOTNET_ROOT and PATH so the
  # launcher finds it and passes it to the game process, expose the third-party
  # game's native library dependencies through LD_LIBRARY_PATH, and point the
  # launcher at the packaged ELF loader plus patchelf for the game binary.
  preFixup = let
    libraryPath = lib.makeLibraryPath gameLibs;
  in ''
    gappsWrapperArgs+=(
      --set DOTNET_ROOT ${dotnetRoot}
      --set WAXLIGHT_ELF_INTERPRETER ${elfInterpreter}
      --prefix PATH : ${pkgs.patchelf}/bin
      --prefix PATH : ${dotnetRoot}
      --prefix LD_LIBRARY_PATH : ${libraryPath}
    )
  '';

  meta = {
    description = "A modern, lightweight launcher for Vintage Story";
    homepage = "https://github.com/AmadoMuerte/Waxlight-launcher";
    license = lib.licenses.gpl3Only;
    platforms = [ "x86_64-linux" ];
    mainProgram = "waxlight";
  };
}
