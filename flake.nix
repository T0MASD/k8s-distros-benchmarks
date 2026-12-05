{
  description = "Immutable Linux VM lab + Kubernetes distro footprint benchmark";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        # Everything bench/check-deps.sh looks for. bench/resolve-versions.sh
        # pins what the *VMs* install; this pins what the *host* runs.
        hostPackages = with pkgs; [
          qemu
          curl
          jq
          yq
          python3
          git
          which
          gh
          genisoimage
          butane
          kubectl
          helm
          talosctl
        ];
      in {
        devShells.default = pkgs.mkShell {
          packages = hostPackages;

          shellHook = ''
            echo "immutable-linux lab — versions come from versions.conf"
            echo "  make deps              check host tools"
            echo "  make versions-refresh  resolve everything"
            echo "  make bench-suite       run the comparison"
          '';
        };

        # make -C . check  (also usable as: nix flake check)
        apps.check = {
          type = "app";
          program = "${pkgs.writeShellScript "bench-check" ''
            set -e
            cd ${self.outPath}
            bash -n bench/*.sh bench/provision/*.sh
            python3 -m py_compile bench/report.py
            echo "syntax ok"
          ''}";
        };
      });
}
