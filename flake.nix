{
  description = "Sif, a terminal text editor";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      # Curated grammars, at the revisions Helix pins so that its queries
      # match them. Each becomes runtime/grammars/<language>.so, named for
      # the grammar's tree_sitter_<language> symbol.
      grammarNames = [
        "zig" "rust" "c" "cpp" "nix" "bash" "python" "json" "toml" "yaml"
        "markdown" "markdown-inline" "lua" "go" "javascript" "typescript"
        "html" "css" "sql" "kdl" "ini" "ghostty"
      ];
      grammars = pkgs.runCommandCC "sif-grammars" { } (pkgs.lib.concatMapStringsSep "\n" (n:
        let g = pkgs.helix.tree-sitter-grammars."tree-sitter-${n}";
        in "install -D ${g}/parser $out/${g.language}.so") grammarNames + ''

        # SCX's grammar is ours, in grammars/scx, with its generated parser.
        src=${./grammars/scx/src}
        $CC -shared -fPIC -O2 -I$src -o $out/scx.so $src/parser.c $src/scanner.c
      '');
    in {
      packages.${system}.default = pkgs.stdenv.mkDerivation {
        pname = "sif";
        version = builtins.head
          (builtins.match ''.*\.version = "([^"]+)".*'' (builtins.readFile ./build.zig.zon));
        src = self;
        nativeBuildInputs = [ pkgs.zig_0_17.hook pkgs.pkg-config ];
        buildInputs = [ pkgs.tree-sitter ];
        # The zig hook passes -j$NIX_BUILD_CORES first; the last -j wins.
        zigBuildFlags = [ "-j4" ];
        # zig build installs runtime/, grammars included, next to bin/sf.
        preBuild = ''
          ln -s ${grammars} runtime/grammars
        '';
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          pkgs.zig_0_17
          pkgs.zls_0_17
          pkgs.pkg-config
          pkgs.tree-sitter
          pkgs.hyperfine
          pkgs.rust-analyzer
        ];
        UCD = "${pkgs.unicode-character-database}/share/unicode";
        shellHook = ''
          ln -sfn ${grammars} runtime/grammars
        '';
      };
    };
}
