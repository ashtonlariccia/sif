# dev-template: zig
{
  description = "Zig dev shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
    in {
      devShells.${system}.default = pkgs.mkShell {
        # zig + zls come from the same nixpkgs rev, so their versions match.
        # For zig master instead: add github:mitchellh/zig-overlay and use
        # zigpkgs.master — but zls must then track master too (github:zigtools/zls).
        packages = [ pkgs.zig pkgs.zls ];
      };
    };
}
