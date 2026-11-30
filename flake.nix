{
  description = "Sif, a terminal text editor";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
    in {
      packages.${system}.default = pkgs.stdenv.mkDerivation {
        pname = "sif";
        version = builtins.head
          (builtins.match ''.*\.version = "([^"]+)".*'' (builtins.readFile ./build.zig.zon));
        src = self;
        nativeBuildInputs = [ pkgs.zig_0_17.hook pkgs.pkg-config ];
        buildInputs = [ pkgs.tree-sitter ];
        postInstall = ''
          mkdir -p $out/share/sif
          cp -r runtime $out/share/sif/runtime
        '';
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          pkgs.zig_0_17
          pkgs.zls_0_17
          pkgs.pkg-config
          pkgs.tree-sitter
          pkgs.hyperfine
        ];
        UCD = "${pkgs.unicode-character-database}/share/unicode";
      };
    };
}
