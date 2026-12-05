{
  description = "Godot web export templates (WebGPU and JSPI, double precision) and a web build shell";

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

      # The WebGPU driver compiles with emscripten's emdawnwebgpu port, which emcc would download
      # during the build. The URL and hash are those in emscripten's tools/ports/emdawnwebgpu.py.
      emdawnwebgpuVersion = "v20260423.175430";
      emdawnwebgpuUrl = "https://github.com/google/dawn/releases/download/${emdawnwebgpuVersion}/emdawnwebgpu_pkg-${emdawnwebgpuVersion}.zip";
      emdawnwebgpu = pkgs.fetchurl {
        url = emdawnwebgpuUrl;
        sha512 = "42784f70b67197c614322f9fabb0f1dc64228a0de10e88f99941fa9d29bee9ad6683f4651d4eefd5a7a9fbd1f976eb522b190b683219ed1793e9b531c602ffa6";
      };

      # A Go pseudo-version, as the releases are tagged: commit time in UTC, then 12 hex digits.
      version = "0.0.0-${self.lastModifiedDate}-${builtins.substring 0 12 (self.rev or self.dirtyRev or "000000000000")}";

      mkWebTemplate =
        {
          threads,
          sconsZip,
          editorZip,
        }:
        let
          sconsFlags = [
            "platform=web"
            "target=template_release"
            "threads=${if threads then "yes" else "no"}"
            "precision=double"
            "production=yes"
            "webgpu=no"
          ];
        in
        pkgs.stdenv.mkDerivation {
          pname = "godot-web-template-${if threads then "threads" else "nothreads"}-double";
          inherit version;
          src = lib.cleanSource ./.;

          nativeBuildInputs = [
            emscripten
            pkgs.scons
            pkgs.python3
            # SConstruct asks pkg-config about every platform while it reads the build files.
            pkgs.pkg-config
            pkgs.unzip
          ];

          enableParallelBuilding = true;

          # The store cache is read only, and emscripten writes the libraries it builds on demand.
          configurePhase = ''
            runHook preConfigure
            # Store sources are dated 1970, and the template zip cannot hold files before 1980.
            find . -type f -exec touch -d @${toString self.lastModified} {} +
            cp -r --no-preserve=mode ${emscripten}/share/emscripten/cache "$TMPDIR/emscripten-cache"
            export EM_CACHE="$TMPDIR/emscripten-cache"
            # Unpacked, with the marker emcc writes, so emcc takes the port as already fetched.
            mkdir -p "$EM_CACHE/ports/emdawnwebgpu"
            unzip -q ${emdawnwebgpu} -d "$EM_CACHE/ports/emdawnwebgpu"
            echo "${emdawnwebgpuUrl}" > "$EM_CACHE/ports/emdawnwebgpu/.emscripten_url"
            runHook postConfigure
          '';

          buildPhase = ''
            runHook preBuild
            emcc --version | head -n 1 | tee "$TMPDIR/emcc-version"
            scons -j"$NIX_BUILD_CORES" ${lib.escapeShellArgs sconsFlags}
            runHook postBuild
          '';

          # A template without the WebGPU driver or without JSPI must not pass as one; scons only
          # warns about an unknown option, and the web platform falls back to WebGL 2 by itself.
          doCheck = true;
          checkPhase = ''
            runHook preCheck
            unzip -p bin/${sconsZip} godot.js > "$TMPDIR/godot.js"
            missing=""
            grep -q 'WebAssembly.Suspending' "$TMPDIR/godot.js" || missing="$missing JSPI(WebAssembly.Suspending)"
            grep -q 'WebAssembly.promising' "$TMPDIR/godot.js" || missing="$missing JSPI(WebAssembly.promising)"
            grep -q 'requestAdapter' "$TMPDIR/godot.js" || missing="$missing WebGPU(requestAdapter)"
            grep -q 'emwgpu' "$TMPDIR/godot.js" || missing="$missing WebGPU(emdawnwebgpu)"
            if [ -n "$missing" ]; then
              echo "error: bin/${sconsZip} lacks:$missing" >&2
              exit 1
            fi
            runHook postCheck
          '';

          # The name the editor looks for in its export templates folder.
          installPhase = ''
            runHook preInstall
            install -Dm644 bin/${sconsZip} "$out/${editorZip}"
            {
              echo "version: v$version"
              echo "emscripten: $(cat "$TMPDIR/emcc-version")"
              echo "scons flags: ${lib.concatStringsSep " " sconsFlags}"
              echo "renderer: WebGPU (emdawnwebgpu ${emdawnwebgpuVersion}); JSPI: yes"
              echo "nixpkgs: ${nixpkgs.rev or "unknown"}"
            } > "$out/build-info.txt"
            runHook postInstall
          '';
        };

      webTemplateNoThreads = mkWebTemplate {
        threads = false;
        sconsZip = "godot.web.template_release.double.wasm32.nothreads.zip";
        editorZip = "web_nothreads_release.zip";
      };
      webTemplateThreads = mkWebTemplate {
        threads = true;
        sconsZip = "godot.web.template_release.double.wasm32.zip";
        editorZip = "web_release.zip";
      };
    in
    {
      packages.${system} = {
        web-template-nothreads-double = webTemplateNoThreads;
        web-template-threads-double = webTemplateThreads;
        inherit emscripten;
        default = webTemplateNoThreads;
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
