{
  description = "sodola-switch-monitor - management client and supervisor for Sodola SL-SWTGW218AS managed switches";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
      pkgsFor = system: nixpkgs.legacyPackages.${system};
    in
    {
      packages = forAllSystems (system:
        let
          pkgs = pkgsFor system;
          sodola-switch-monitor = pkgs.rustPlatform.buildRustPackage {
            pname = "sodola-switch-monitor";
            version = "0.1.0";
            src = ./.;
            cargoLock.lockFile = ./Cargo.lock;
            meta = {
              description = "Management client and supervisor for Sodola SL-SWTGW218AS managed switch";
              license = pkgs.lib.licenses.mit;
              mainProgram = "sodola-switch-monitor";
            };
          };
        in
        {
          inherit sodola-switch-monitor;
          default = sodola-switch-monitor;
        }
      );

      devShells = forAllSystems (system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.mkShell {
            buildInputs = with pkgs; [
              cargo
              rustc
              rust-analyzer
              clippy
              rustfmt
            ];
          };
        }
      );
    };
}
