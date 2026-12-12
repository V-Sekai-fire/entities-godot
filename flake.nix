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
      # The modules every template has, and no others: godot-sandbox; glslang, which the RenderingDevice
      # renderers (WebGPU, Vulkan) reuse to compile shaders at run time; and what the cube sandbox client
      # needs: GDScript, and WebTransportPeer from modules/http3 (on the web the browser's WebTransport,
      # natively picoquic over the in-tree mbedtls). No FoundationDB: dev/sqlite is not assembled.
      # The Windows editor keeps the default modules, a superset, so it can export to every template.
      clientModules = [
        "modules_enabled_by_default=no"
        "module_sandbox_enabled=yes"
        "module_glslang_enabled=yes"
        "module_gdscript_enabled=yes"
        "module_http3_enabled=yes"
        "module_mbedtls_enabled=yes"
        # Text: without a text server the engine falls back to the dummy one and draws no glyph at all
        # (the cube sandbox's interface was blank on the web). The full (advanced) server, as the default
        # engine has it: HarfBuzz shaping, ICU, BiDi and complex scripts, fonts through FreeType, and
        # MSDF fonts.
        "module_text_server_adv_enabled=yes"
        "module_freetype_enabled=yes"
        "module_msdfgen_enabled=yes"
      ];

      version = "0.0.0-${self.shortRev or "dirty"}";
      sconsTools = [
        pkgs.scons
        pkgs.python3
        # SConstruct asks pkg-config about every platform while it reads the build files.
        pkgs.pkg-config
      ];
      # Store sources are dated 1970, and a template zip cannot hold files before 1980.
      touchSources = "find . -type f -exec touch -d @${toString (self.lastModified or 315532800)} {} +";
      buildInfo = flags: ''
        echo "assembled tree: ${self.rev or "dirty"}"
        echo "scons flags: ${lib.concatStringsSep " " flags}"
        echo "nixpkgs: ${nixpkgs.rev or "unknown"}"
      '';

      # Native builds: the assembled tree with SCons, the toolchain from nixpkgs. SCons gives the compiler a
      # clean environment, and the Nix compiler wrapper reads NIX_*.
      mkNative =
        {
          pname,
          flags,
          installPhase,
          stdenv ? pkgs.stdenv,
          nativeBuildInputs ? [ ],
          ...
        }@args:
        stdenv.mkDerivation (
          removeAttrs args [
            "flags"
            "stdenv"
          ]
          // {
            inherit pname version installPhase;
            src = self;
            nativeBuildInputs = sconsTools ++ nativeBuildInputs;
            enableParallelBuilding = true;
            dontStrip = true;
            configurePhase = touchSources;
            buildPhase = ''
              runHook preBuild
              $CC --version | head -n 1 | tee "$TMPDIR/cc-version"
              scons -j"$NIX_BUILD_CORES" ${lib.escapeShellArgs flags} \
                import_env_vars="$(env | grep -o '^NIX_[A-Za-z0-9_]*' | paste -sd, -)"
              runHook postBuild
            '';
          }
        );

      # Windows uses the MinGW-w64 GCC cross compiler, which libriscv (godot-sandbox) needs on Windows. It
      # links the UCRT, since picoquic calls _dupenv_s, which msvcrt.dll does not export.
      mingw = pkgs.pkgsCross.ucrt64;
      windowsFlags = [
        "platform=windows"
        "arch=x86_64"
        "use_mingw=yes"
        "precision=double"
        "production=yes"
        # LTO of the whole engine with GCC needs more memory than a CI runner has.
        "lto=none"
        # D3D12 needs the Agility SDK and Mesa NIR, which are not in nixpkgs; Vulkan stays.
        "d3d12=no"
      ];
      mkWindows =
        {
          pname,
          target,
          extraFlags,
        }:
        let
          flags = windowsFlags ++ [ "target=${target}" ] ++ extraFlags;
        in
        mkNative {
          inherit pname flags;
          stdenv = mingw.stdenv;
          depsBuildBuild = [ pkgs.stdenv.cc ];
          buildInputs = [ mingw.windows.pthreads ];
          installPhase = ''
            runHook preInstall
            mkdir -p "$out"
            for exe in bin/godot.windows.${target}.*.exe; do
              case "$exe" in
                *.console.exe) install -Dm755 "$exe" "$out/${pname}.console.exe" ;;
                *) install -Dm755 "$exe" "$out/${pname}.exe" ;;
              esac
            done
            { ${buildInfo flags} echo "compiler: $(cat "$TMPDIR/cc-version")"; } > "$out/build-info.txt"
            runHook postInstall
          '';
        };
      windowsTemplateBuild = mkWindows {
        pname = "godot.windows.template_release.double.x86_64";
        target = "template_release";
        extraFlags = clientModules;
      };
      windowsEditor = mkWindows {
        pname = "godot.windows.editor.double.x86_64";
        target = "editor";
        extraFlags = [ ];
      };

      # GE-Proton from nixpkgs, patched to run inside a build: its prebuilt binaries expect a normal Linux
      # filesystem layout, so autoPatchelf points the 64-bit side at nixpkgs libraries, and the 32-bit side
      # (Proton still starts 32-bit helpers) gets 32-bit glibc by hand. The Windows builds run under it.
      protonLibraries32 = with pkgs.pkgsi686Linux; [
        glibc
        stdenv.cc.cc.lib
        freetype
        fontconfig
        gnutls
        zlib
        xorg.libX11
        xorg.libXext
        libGL
        vulkan-loader
      ];
      proton = pkgs.stdenv.mkDerivation {
        pname = "proton-patched";
        version = pkgs.proton-ge-bin.version;
        src = pkgs.proton-ge-bin.steamcompattool;
        nativeBuildInputs = [
          pkgs.autoPatchelfHook
          pkgs.file
          pkgs.patchelf
        ];
        buildInputs =
          (with pkgs; [
            stdenv.cc.cc.lib
            freetype
            fontconfig
            libGL
            vulkan-loader
            xorg.libX11
            xorg.libXext
            xorg.libXcursor
            xorg.libXi
            xorg.libXrandr
            xorg.libXrender
            xorg.libXfixes
            xorg.libXcomposite
            gnutls
            libunwind
            sdl2-compat
            zlib
            libpulseaudio
            alsa-lib
            dbus
            udev
            wayland
            libxkbcommon
          ])
          ++ protonLibraries32;
        # Codec, network and GPU vendor libraries Proton carries for games; a headless run needs none.
        autoPatchelfIgnoreMissingDeps = true;
        dontConfigure = true;
        dontBuild = true;
        installPhase = "cp -rL files $out";
        postFixup = ''
          for f in $(find $out/lib/wine/i386-unix -type f); do
            if file -b "$f" | grep -q 'ELF 32-bit'; then
              if patchelf --print-interpreter "$f" > /dev/null 2>&1; then
                patchelf --set-interpreter ${pkgs.pkgsi686Linux.glibc}/lib/ld-linux.so.2 "$f"
              fi
              patchelf --set-rpath "$out/lib/wine/i386-unix:$out/lib/i386-linux-gnu:${lib.makeLibraryPath protonLibraries32}" "$f" 2> /dev/null || true
            fi
          done
        '';
      };
      # The environment a Windows program needs under Proton in a build: a prefix, a runtime directory,
      # and the fonts and libraries Wine opens by name.
      protonEnvironment = ''
        export HOME="$TMPDIR/home" WINEPREFIX="$TMPDIR/wine" WINEDEBUG=-all XDG_RUNTIME_DIR="$TMPDIR/xdg"
        mkdir -p "$HOME" "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"
        export FONTCONFIG_FILE=${pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; }}
        export LD_LIBRARY_PATH=${
          lib.makeLibraryPath [
            pkgs.freetype
            pkgs.pkgsi686Linux.freetype
            pkgs.fontconfig.lib
            pkgs.pkgsi686Linux.fontconfig.lib
            pkgs.gnutls
            pkgs.pkgsi686Linux.gnutls
          ]
        }
        ${proton}/bin/wine wineboot --init > /dev/null 2>&1 || true
      '';

      # A project that writes the engine's features and the classes the client needs, then quits.
      featureProject = pkgs.runCommand "feature-project" { } ''
        mkdir -p "$out"
        cat > "$out/project.godot" <<'PROJECT'
        config_version=5

        [application]

        run/main_scene="res://features.tscn"
        PROJECT
        cat > "$out/features.tscn" <<'SCENE'
        [gd_scene load_steps=2 format=3]

        [ext_resource type="Script" path="res://features.gd" id="1"]

        [node name="Features" type="Node"]
        script = ExtResource("1")
        SCENE
        cat > "$out/features.gd" <<'SCRIPT'
        extends Node

        func _ready():
        	var path := OS.get_executable_path().get_base_dir().path_join("features.txt")
        	var file := FileAccess.open(path, FileAccess.WRITE)
        	file.store_line("double=%s ELFScript=%s WebTransportPeer=%s" % [OS.has_feature("double"), ClassDB.class_exists("ELFScript"), ClassDB.class_exists("WebTransportPeer")])
        	file.close()
        	get_tree().quit()
        SCRIPT
      '';
      expectedFeatures = "double=true ELFScript=true WebTransportPeer=true";

      # The Windows template must be a 64-bit Windows program, double precision, with godot-sandbox and
      # WebTransportPeer: it runs under Proton, next to the feature project, and reports them.
      windowsTemplate =
        pkgs.runCommand "godot-windows-template-checked"
          {
            nativeBuildInputs = [ pkgs.file ];
          }
          ''
            exe=${windowsTemplateBuild}/godot.windows.template_release.double.x86_64.exe
            if ! file -b "$exe" | grep -q '^PE32+ executable.*x86-64'; then
              echo "error: $exe is not a PE32+ x86-64 executable" >&2
              exit 1
            fi
            ${protonEnvironment}
            mkdir -p project
            cp ${featureProject}/* project/
            cp ${windowsTemplateBuild}/*.exe project/
            # An error dialog would wait for a click that never comes, so the run has a time limit.
            (cd project && timeout 180 ${proton}/bin/wine godot.windows.template_release.double.x86_64.console.exe --headless) > "$TMPDIR/wine.log" 2>&1 || true
            if ! grep -qx '${expectedFeatures}' project/features.txt 2> /dev/null; then
              cat "$TMPDIR/wine.log" project/features.txt >&2 || true
              echo "error: the Windows template does not report ${expectedFeatures}" >&2
              exit 1
            fi
            cp -r ${windowsTemplateBuild} "$out"
          '';

      sconsFlags = [
        "platform=web"
        "target=template_release"
        "threads=yes"
        "precision=double"
        "production=yes"
        "webgpu=yes"
      ]
      ++ clientModules;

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
      # The WebGL 2 web template: the cube sandbox's web client runs the Compatibility renderer, so it
      # needs no WebGPU, no JSPI and no threads (a static page host serves it without COOP/COEP), and no
      # shader baking. Same client modules and precision as every template.
      webglTemplateMarkers = pkgs.writeShellScript "webgl-template-markers" ''
        set -eu
        js=$(mktemp)
        ${pkgs.unzip}/bin/unzip -p "$1" godot.js > "$js"
        missing=""
        ${pkgs.gnugrep}/bin/grep -q "webgl2" "$js" || missing="$missing webgl2"
        wasm=$(mktemp)
        ${pkgs.unzip}/bin/unzip -p "$1" godot.wasm > "$wasm"
        for class in ELFScript WebTransportPeer GDScript HTTP3Client TextServerAdvanced; do
          ${pkgs.gnugrep}/bin/grep -aq "$class" "$wasm" || missing="$missing class($class)"
        done
        if [ -n "$missing" ]; then
          echo "error: $1 lacks:$missing" >&2
          exit 1
        fi
      '';
      webglSconsFlags =
        threads:
        [
          "platform=web"
          "target=template_release"
          "threads=${if threads then "yes" else "no"}"
          "precision=double"
          "production=yes"
          "webgpu=no"
        ]
        ++ clientModules;
      # Threaded: its host must send COOP/COEP (SharedArrayBuffer).
      webglTemplateFor =
        threads:
        let
          zip = "godot.web.template_release.double.wasm32${if threads then "" else ".nothreads"}.zip";
          installedName = if threads then "web_release.zip" else "web_nothreads_release.zip";
        in
        pkgs.stdenv.mkDerivation {
          pname = "godot-web-template-${if threads then "threads" else "nothreads"}-double-webgl";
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

          # The store cache is read only, and emcc writes the libraries it builds on demand.
          configurePhase = ''
            runHook preConfigure
            # Store sources are dated 1970, and a template zip cannot hold files before 1980.
            find . -type f -exec touch -d @${toString (self.lastModified or 315532800)} {} +
            cp -r --no-preserve=mode ${pkgs.emscripten}/share/emscripten/cache "$TMPDIR/emscripten-cache"
            export EM_CACHE="$TMPDIR/emscripten-cache"
            runHook postConfigure
          '';

          buildPhase = ''
            runHook preBuild
            emcc --version | head -n 1 | tee "$TMPDIR/emcc-version"
            scons -j"$NIX_BUILD_CORES" ${lib.escapeShellArgs (webglSconsFlags threads)}
            runHook postBuild
          '';

          doCheck = true;
          checkPhase = ''
            runHook preCheck
            ${webglTemplateMarkers} bin/${zip}
            runHook postCheck
          '';

          # The name the editor looks for in its export templates folder.
          installPhase = ''
            runHook preInstall
            install -Dm644 bin/${zip} "$out/${installedName}"
            {
              echo "assembled tree: ${self.rev or "dirty"}"
              echo "emscripten: $(cat "$TMPDIR/emcc-version")"
              echo "scons flags: ${lib.concatStringsSep " " (webglSconsFlags threads)}"
              echo "renderer: WebGL 2 (Compatibility); threads: ${if threads then "yes" else "no"}"
              echo "nixpkgs: ${nixpkgs.rev or "unknown"}"
            } > "$out/build-info.txt"
            runHook postInstall
          '';
        };
      webglThreadsTemplate = webglTemplateFor true;
      # A shell for native Linux builds of any entities-godot branch (the assembled tree or a single dev/*
      # branch checked out elsewhere): `nix develop <this flake> -c godot-scons target=editor`. godot-scons is
      # scons with the Nix compiler wrapper's NIX_* variables passed through (SCons gives the compiler a clean
      # environment) and a shared object cache, so a rebuild of any branch reuses what an earlier one compiled.
      # The cache defaults to ~/.cache/entities-godot/scons; set GODOT_SCONS_CACHE to move it, or pass
      # cache_path= yourself.
      godotScons = pkgs.writeShellScriptBin "godot-scons" ''
        cache="''${GODOT_SCONS_CACHE:-''${XDG_CACHE_HOME:-$HOME/.cache}/entities-godot/scons}"
        mkdir -p "$cache"
        exec scons platform=linuxbsd cache_path="$cache" \
          import_env_vars="$(env | grep -o '^NIX_[A-Za-z0-9_]*' | paste -sd, -)" "$@"
      '';
      # godot-host runs a devshell-built Godot with a window: the binary uses nixpkgs' glibc, so it cannot find the
      # host's GPU driver, Wayland or X11 libraries by itself. It links every host library except glibc's own into
      # ~/.cache/entities-godot/host-libs (made once) and puts that folder on LD_LIBRARY_PATH. The host libraries
      # need an older or equal glibc, which nixpkgs' newer one provides.
      godotHost = pkgs.writeShellScriptBin "godot-host" ''
        libs="''${XDG_CACHE_HOME:-$HOME/.cache}/entities-godot/host-libs"
        if [ ! -d "$libs" ]; then
          mkdir -p "$libs.tmp"
          for f in /usr/lib64/lib*.so* /usr/lib/x86_64-linux-gnu/lib*.so*; do
            [ -e "$f" ] || continue
            case "''${f##*/}" in
              libc.so*|libm.so*|libpthread.so*|libdl.so*|librt.so*|libresolv.so*|libutil.so*|libnss_*|libanl.so*|libmvec.so*) continue ;;
              libBrokenLocale.so*|libc_malloc_debug.so*|libthread_db.so*|libnsl.so*|libcrypt.so*|libgcc_s.so*|libstdc++.so*) continue ;;
            esac
            ln -sf "$f" "$libs.tmp/"
          done
          mv "$libs.tmp" "$libs"
        fi
        LD_LIBRARY_PATH="$libs''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" exec "$@"
      '';
      linuxShell = pkgs.mkShell {
        packages = sconsTools ++ [
          godotScons
          godotHost
          # Wayland's protocol headers are generated at build time; without the scanner the build drops Wayland.
          pkgs.wayland-scanner
        ];
      };
    in
    {
      packages.${system} = {
        web-template-threads-double-webgl = webglThreadsTemplate;
        web-template-threads-double-webgpu = webTemplate;
        windows-template-double = windowsTemplate;
        windows-editor-double = windowsEditor;
        inherit proton;
        default = webTemplate;
      };

      devShells.${system}.default = linuxShell;

      checks.${system} = {
        # A thread_local read across two ThinLTO objects in a threaded build. nixpkgs' emscripten (LLVM 22)
        # does not hand the thread features to the ThinLTO backend, so platform/web/detect.py passes them;
        # with that flag the link must work and read the value back, and (planted) without it, it must fail.
        thinlto-threads =
          pkgs.runCommand "thinlto-threads"
            {
              nativeBuildInputs = [
                pkgs.emscripten
                pkgs.nodejs
              ];
            }
            ''
              cp -r --no-preserve=mode ${pkgs.emscripten}/share/emscripten/cache "$TMPDIR/emscripten-cache"
              export EM_CACHE="$TMPDIR/emscripten-cache" HOME="$TMPDIR"
              printf '%s\n' 'struct D { static thread_local int lang; static int get(); };' \
                'thread_local int D::lang = 0;' 'int D::get() { return lang; }' > a.cpp
              printf '%s\n' '#include <cstdio>' 'struct D { static thread_local int lang; static int get(); };' \
                'int main() { D::lang = 3; std::printf("%d\n", D::get()); }' > b.cpp
              for f in a b; do em++ -O2 -pthread -flto=thin -c $f.cpp -o $f.o; done
              if em++ -O2 -pthread -flto=thin a.o b.o -o planted.js > planted.log 2>&1; then
                echo "error: the ThinLTO threads link passed without the detect.py flag; drop the workaround" >&2
                exit 1
              fi
              grep -q 'cannot be used against non-TLS symbol' planted.log
              mattr=$(grep -o -- '-mattr=+atomics[^"]*' ${./platform/web/detect.py})
              em++ -O2 -pthread -flto=thin a.o b.o -o fixed.js -Xlinker -mllvm -Xlinker "$mattr"
              [ "$(node fixed.js)" = 3 ]
              touch "$out"
            '';

        # Planted: a WebGPU-only template, one without HTTP3Client or one without a text server must be refused
        # as the WebGL template;
        # one with every marker must pass.
        webgl-template-markers =
          pkgs.runCommand "webgl-template-markers" { nativeBuildInputs = [ pkgs.zip ]; }
            ''
              echo 'navigator.gpu.requestAdapter()' > godot.js
              echo 'ELFScript WebTransportPeer GDScript HTTP3Client' > godot.wasm
              zip -q webgpu.zip godot.js godot.wasm
              if ${webglTemplateMarkers} webgpu.zip; then
                echo "error: a WebGPU-only template passed the WebGL 2 check" >&2
                exit 1
              fi
              echo 'canvas.getContext("webgl2")' > godot.js
              echo 'ELFScript WebTransportPeer GDScript TextServerAdvanced' > godot.wasm
              zip -q nohttp3.zip godot.js godot.wasm
              if ${webglTemplateMarkers} nohttp3.zip; then
                echo "error: a template without HTTP3Client passed" >&2
                exit 1
              fi
              echo 'ELFScript WebTransportPeer GDScript HTTP3Client' > godot.wasm
              zip -q notext.zip godot.js godot.wasm
              if ${webglTemplateMarkers} notext.zip; then
                echo "error: a template without a text server passed (it would draw no text)" >&2
                exit 1
              fi
              echo 'ELFScript WebTransportPeer GDScript HTTP3Client TextServerAdvanced' > godot.wasm
              zip -q good.zip godot.js godot.wasm
              ${webglTemplateMarkers} good.zip
              touch "$out"
            '';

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
