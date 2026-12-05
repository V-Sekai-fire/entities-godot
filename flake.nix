{
  description = "Godot web export template (no threads, double precision) and a web build shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
      lib = pkgs.lib;

      # .github/workflows/web_builds.yml pins emsdk 6.0.12; this is nixpkgs' 6.0.9 on LLVM 22. 6.0.12's
      # libc calls __builtin_wasm_memory_copy, which LLVM 22 lacks, and emsdk ships an LLVM 24
      # snapshot nixpkgs does not package. detect.py asks for 6.0.12 only for dlink with threads.
      emscripten = pkgs.emscripten;

      sconsFlags = [
        "platform=web"
        "target=template_release"
        "threads=no"
        "precision=double"
        "production=yes"
        # The assembled tree's WebGPU driver links with JSPI, which not every browser has, and
        # fetches its emscripten port from the network, which the sandbox has not. This template
        # renders with WebGL 2.
        "webgpu=no"
        # It decodes with the operating system's media frameworks, which a browser does not have.
        "module_native_media_enabled=no"
      ];

      webTemplate = pkgs.stdenv.mkDerivation {
        pname = "godot-web-template-nothreads-double";
        # A Go pseudo-version, as the releases are tagged: commit time in UTC, then 12 hex digits.
        version = "0.0.0-${self.lastModifiedDate}-${builtins.substring 0 12 (self.rev or self.dirtyRev or "000000000000")}";
        src = lib.cleanSource ./.;

        nativeBuildInputs = [
          emscripten
          pkgs.scons
          pkgs.python3
          # SConstruct asks pkg-config about every platform while it reads the build files.
          pkgs.pkg-config
        ];

        enableParallelBuilding = true;

        # The store cache is read only, and emscripten writes the libraries it builds on demand.
        configurePhase = ''
          runHook preConfigure
          # Store sources are dated 1970, and the template zip cannot hold files before 1980.
          find . -type f -exec touch -d @${toString self.lastModified} {} +
          cp -r --no-preserve=mode ${emscripten}/share/emscripten/cache "$TMPDIR/emscripten-cache"
          export EM_CACHE="$TMPDIR/emscripten-cache"
          runHook postConfigure
        '';

        buildPhase = ''
          runHook preBuild
          emcc --version | head -n 1 | tee "$TMPDIR/emcc-version"
          scons -j"$NIX_BUILD_CORES" ${lib.escapeShellArgs sconsFlags}
          runHook postBuild
        '';

        # The name the editor looks for in its export templates folder.
        installPhase = ''
          runHook preInstall
          install -Dm644 bin/godot.web.template_release.double.wasm32.nothreads.zip \
            "$out/web_nothreads_release.zip"
          {
            echo "version: v$version"
            echo "emscripten: $(cat "$TMPDIR/emcc-version")"
            echo "scons flags: ${lib.concatStringsSep " " sconsFlags}"
            echo "nixpkgs: ${nixpkgs.rev or "unknown"}"
          } > "$out/build-info.txt"
          runHook postInstall
        '';
      };
    in
    {
      packages.${system} = {
        web-template-nothreads-double = webTemplate;
        inherit emscripten;
        default = webTemplate;
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          emscripten
          pkgs.scons
          pkgs.python3
          pkgs.pkg-config
          pkgs.nodejs
        ];
        # Outside the tree, so the cache never shows up as an untracked file.
        shellHook = ''
          if [ ! -d "''${EM_CACHE:=''${XDG_CACHE_HOME:-$HOME/.cache}/emscripten-${emscripten.version}}" ]; then
            mkdir -p "$(dirname "$EM_CACHE")"
            cp -r --no-preserve=mode ${emscripten}/share/emscripten/cache "$EM_CACHE"
          fi
          export EM_CACHE
        '';
      };
    };
}
