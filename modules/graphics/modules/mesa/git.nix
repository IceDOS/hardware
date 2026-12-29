{
  nixpkgs.overlays = [
    (final: super: {
      mesa =
        (super.mesa.override (
          let
            # mesa main raises its dependency floors ahead of nixpkgs: 27.0.0 wants
            # DirectX-Headers >= 1.620.2, nixpkgs ships 1.619.1, and the offline build
            # cannot fall back to the wrap download. Mesa's own subproject wrap pins
            # this release.
            dxheadersVersion = "1.620.2";
          in
          {
            directx-headers =
              if final.lib.versionOlder super.directx-headers.version dxheadersVersion then
                super.directx-headers.overrideAttrs (old: {
                  version = dxheadersVersion;
                  src = final.fetchFromGitHub {
                    owner = "microsoft";
                    repo = "DirectX-Headers";
                    rev = "v${dxheadersVersion}";
                    hash = "sha256-o6FvnPSk+02/Q2Wwhmyc7y97A9OD03VEB+ybMV7jgS4=";
                  };
                })
              else
                throw "mesa-git: nixpkgs directx-headers version is ${super.directx-headers.version}, which is >= ${dxheadersVersion}; delete the directx-headers override from git.nix";

            # rust-bindgen 0.73.2 + clang 23 emit __BindgenOpaqueArray8 for size_t (rust-lang/rust-bindgen#3509).
            rust-bindgen =
              if final.lib.versionOlder super.rust-bindgen-unwrapped.version "0.73.2" then
                super.rust-bindgen
              else if super.rust-bindgen-unwrapped.version == "0.73.2" then
                super.rust-bindgen.override {
                  rust-bindgen-unwrapped = super.rust-bindgen-unwrapped.overrideAttrs (old: {
                    patches = (old.patches or [ ]) ++ [
                      (final.fetchpatch {
                        url = "https://github.com/rust-lang/rust-bindgen/commit/296449e41098847039e091e304404436d9b2144a.patch";
                        hash = "sha256-SM6mAzZtcfyxg7V32CK78nEOWqlY25ueQwLJKLdV2iM=";
                      })
                    ];
                  });
                }
              else
                throw "mesa-git: nixpkgs rust-bindgen is ${super.rust-bindgen-unwrapped.version}; verify PR #3510 landed and delete the override from git.nix";

            # Mesa main dropped gfxstream (bdeb6015), which nixpkgs' mesa still enables.
            vulkanDrivers =
              if builtins.elem "gfxstream" super.mesa.vulkanDrivers then
                final.lib.remove "gfxstream" super.mesa.vulkanDrivers
              else
                throw "mesa-git: nixpkgs' mesa no longer includes gfxstream in vulkanDrivers; delete the workaround from git.nix";
          }
        )).overrideAttrs
          (
            old:
            let
              patchDir = ./patches;
              entries = builtins.readDir patchDir;
              patchFiles = builtins.filter (
                name:
                builtins.stringLength name > 6
                && builtins.substring (builtins.stringLength name - 6) 6 name == ".patch"
              ) (builtins.attrNames entries);
              source = builtins.fromJSON (builtins.readFile ./git.json);
              virtioFlag = "-Damdgpu-virtio=true";
            in
            {
              version = source.version;
              src = final.fetchFromGitLab {
                domain = "gitlab.freedesktop.org";
                owner = "mesa";
                repo = "mesa";
                inherit (source) rev hash;
                # Avoid gitlab.freedesktop.org's unauthenticated API/web 429 throttle.
                forceFetchGit = true;
              };

              patches = map (f: patchDir + "/${f}") patchFiles;

              # Mesa main made amdgpu-virtio a deprecated alias of the amd-options array, which rejects "true".
              mesonFlags =
                if builtins.elem virtioFlag old.mesonFlags then
                  map (f: if f == virtioFlag then "-Damd-options=use-llvm,virtio" else f) old.mesonFlags
                else
                  throw "mesa-git: nixpkgs' mesa no longer passes ${virtioFlag}, update the amd-options workaround in git.nix";

              env = (old.env or { }) // {
                MESON_PACKAGE_CACHE_DIR = import ./package-cache.nix {
                  inherit (final) fetchCrate lib runCommand;
                } source.wraps;
              };

              postPatch = ''
                patchShebangs .
              '';

              NIX_CFLAGS_COMPILE = (old.NIX_CFLAGS_COMPILE or "") + " -Wno-error=format";
            }
          );
    })
  ];
}
