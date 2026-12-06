{
  description = "entities-godot engine, assembled from assembly.txt: the web export template with WebGPU";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
      lib = pkgs.lib;

      # The WebGPU driver compiles with emscripten's emdawnwebgpu port, which emcc would download during
      # the build. The version and hash are those that nixpkgs' emscripten pins in
      # tools/ports/emdawnwebgpu.py.
      emdawnwebgpuVersion = "v20260423.175430";
      emdawnwebgpuUrl = "https://github.com/google/dawn/releases/download/${emdawnwebgpuVersion}/emdawnwebgpu_pkg-${emdawnwebgpuVersion}.zip";
      emdawnwebgpu = pkgs.fetchurl {
        url = emdawnwebgpuUrl;
        sha512 = "42784f70b67197c614322f9fabb0f1dc64228a0de10e88f99941fa9d29bee9ad6683f4651d4eefd5a7a9fbd1f976eb522b190b683219ed1793e9b531c602ffa6";
      };

      # The web template must hold the WebGPU driver, JSPI (which that driver needs), godot-sandbox, and
      # what the cube sandbox client needs: WebTransportPeer (modules/http3) and GDScript.
      # scons only warns about an option it does not know, and the web platform falls back to WebGL 2 by
      # itself, so the linked godot.js is the evidence, and godot.wasm holds the class names.
      webTemplateMarkers = pkgs.writeShellScript "web-template-markers" ''
        set -eu
        js=$(mktemp)
        ${pkgs.unzip}/bin/unzip -p "$1" godot.js > "$js"
        missing=""
        for marker in WebAssembly.Suspending WebAssembly.promising requestAdapter emwgpu; do
          ${pkgs.gnugrep}/bin/grep -q "$marker" "$js" || missing="$missing $marker"
        done
        wasm=$(mktemp)
        ${pkgs.unzip}/bin/unzip -p "$1" godot.wasm > "$wasm"
        for class in ELFScript WebTransportPeer GDScript; do
          ${pkgs.gnugrep}/bin/grep -aq "$class" "$wasm" || missing="$missing class($class)"
        done
        if [ -n "$missing" ]; then
          echo "error: $1 lacks:$missing" >&2
          exit 1
        fi
      '';
      # The fewest components to start with: the WebGPU renderer and godot-sandbox; glslang because the
      # WebGPU renderer reuses it to compile shaders at run time (GLSL to SPIR-V, then tint to WGSL).
      # Threads on, so the page host must send COOP/COEP (itch.io: SharedArrayBuffer support).
      sconsFlags = [
        "platform=web"
        "target=template_release"
        "threads=yes"
        "precision=double"
        "production=yes"
        "webgpu=yes"
        "modules_enabled_by_default=no"
        "module_sandbox_enabled=yes"
        "module_glslang_enabled=yes"
        # The cube sandbox client: GDScript, and WebTransportPeer from modules/http3, which on the web
        # uses the browser's WebTransport.
        "module_gdscript_enabled=yes"
        "module_http3_enabled=yes"
      ];

      webTemplate = pkgs.stdenv.mkDerivation {
        pname = "godot-web-template-threads-double-webgpu";
        version = "0.0.0-${self.shortRev or "dirty"}";
        src = self;

        nativeBuildInputs = [
          pkgs.emscripten
          pkgs.scons
          pkgs.python3
          # SConstruct asks pkg-config about every platform while it reads the build files.
          pkgs.pkg-config
          pkgs.unzip
        ];
        enableParallelBuilding = true;

        # The store cache is read only, and emcc writes the libraries it builds on demand. The port is
        # unpacked with the marker emcc writes, so emcc takes it as already fetched.
        configurePhase = ''
          runHook preConfigure
          # Store sources are dated 1970, and a template zip cannot hold files before 1980.
          find . -type f -exec touch -d @${toString (self.lastModified or 315532800)} {} +
          cp -r --no-preserve=mode ${pkgs.emscripten}/share/emscripten/cache "$TMPDIR/emscripten-cache"
          export EM_CACHE="$TMPDIR/emscripten-cache"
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

        doCheck = true;
        checkPhase = ''
          runHook preCheck
          ${webTemplateMarkers} bin/godot.web.template_release.double.wasm32.zip
          runHook postCheck
        '';

        # The name the editor looks for in its export templates folder.
        installPhase = ''
          runHook preInstall
          install -Dm644 bin/godot.web.template_release.double.wasm32.zip "$out/web_release.zip"
          {
            echo "assembled tree: ${self.rev or "dirty"}"
            echo "emscripten: $(cat "$TMPDIR/emcc-version")"
            echo "scons flags: ${lib.concatStringsSep " " sconsFlags}"
            echo "renderer: WebGPU (emdawnwebgpu ${emdawnwebgpuVersion}); JSPI: yes; threads: yes"
            echo "nixpkgs: ${nixpkgs.rev or "unknown"}"
          } > "$out/build-info.txt"
          runHook postInstall
        '';
      };
    in
    {
      packages.${system} = {
        web-template-threads-double-webgpu = webTemplate;
        default = webTemplate;
      };

      checks.${system} = {
        # Planted: a template with only WebGL 2, or without godot-sandbox, must be refused; one with every
        # marker must pass.
        web-template-markers =
          pkgs.runCommand "web-template-markers" { nativeBuildInputs = [ pkgs.zip ]; }
            ''
              echo 'canvas.getContext("webgl2")' > godot.js
              echo 'ELFScript WebTransportPeer GDScript' > godot.wasm
              zip -q webgl.zip godot.js godot.wasm
              if ${webTemplateMarkers} webgl.zip; then
                echo "error: a WebGL 2 template passed the WebGPU check" >&2
                exit 1
              fi
              echo 'WebAssembly.Suspending WebAssembly.promising requestAdapter emwgpu' > godot.js
              echo 'WebTransportPeer GDScript' > godot.wasm
              zip -q nosandbox.zip godot.js godot.wasm
              if ${webTemplateMarkers} nosandbox.zip; then
                echo "error: a template without godot-sandbox passed the check" >&2
                exit 1
              fi
              echo 'ELFScript WebTransportPeer GDScript' > godot.wasm
              zip -q webgpu.zip godot.js godot.wasm
              ${webTemplateMarkers} webgpu.zip
              echo 'ELFScript GDScript' > godot.wasm
              zip -q nowebtransport.zip godot.js godot.wasm
              if ${webTemplateMarkers} nowebtransport.zip; then
                echo "error: a template without WebTransportPeer passed the check" >&2
                exit 1
              fi
              touch "$out"
            '';
      };

      formatter.${system} = pkgs.nixfmt;
    };
}
