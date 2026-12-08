{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    colmena.url = "github:zhaofengli/colmena";
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    nixpkgs,
    colmena,
    sops-nix,
    git-hooks,
    ...
  }: let
    system = "x86_64-linux";

    # Bump tailscale to 1.104.7 ahead of nixpkgs unstable (tops out at 1.104.6;
    # upstream bump NixOS/nixpkgs#587771 is merged to staging). tailscale 1.104.7
    # requires go >= 1.27.4, but unstable only ships go 1.27.3, so pin the
    # toolchain for just this package (per the manual's versioned-builders
    # section), not globally. Remove this overlay once unstable has
    # go >= 1.27.4 and tailscale >= 1.104.7.
    tailscaleOverlay = final: prev: let
      go_1_27_4 = prev.go_1_27.overrideAttrs (old: {
        version = "1.27.4";
        src = prev.fetchurl {
          url = "https://go.dev/dl/go1.27.4.src.tar.gz";
          hash = "sha256-c8+4VxrsDAEXdofbhxY9Rqog6XeWcncokaoXZU2aYJk=";
        };
      });
    in {
      tailscale =
        (prev.tailscale.override {
          buildGo127Module = prev.buildGoModule.override {go = go_1_27_4;};
        }).overrideAttrs (old: {
          version = "1.104.7";
          src = final.fetchFromGitHub {
            owner = "tailscale";
            repo = "tailscale";
            tag = "v1.104.7";
            hash = "sha256-6bCZpWZY4IYF5Vz/a65naqAa83IIPvmk2yuqet317n8=";
          };
        });
    };

    pkgs = import nixpkgs {
      inherit system;
      config.allowUnfree = true; # for terraform
      overlays = [tailscaleOverlay];
    };

    # Pre-commit hooks, declared here instead of a hand-written
    # .pre-commit-config.yaml. Provides both the git hook installer (devShell)
    # and `nix flake check` coverage.
    preCommit = git-hooks.lib.${system}.run {
      src = ./.;
      hooks = {
        alejandra.enable = true;
        statix = {
          enable = true;
          settings.config = ".statix.toml";
        };
        gitleaks = {
          enable = true;
          name = "gitleaks";
          entry = "${pkgs.writeShellScript "gitleaks-pre-commit" ''
            export PATH=${pkgs.git}/bin:$PATH
            exec ${pkgs.gitleaks}/bin/gitleaks git --pre-commit --redact --staged --verbose
          ''}";
          pass_filenames = false;
        };
      };
    };
  in {
    # Development shell output
    checks.${system}.pre-commit = preCommit;

    devShells.${system}.default = pkgs.mkShell {
      packages =
        preCommit.enabledPackages
        ++ [
          colmena.packages.${system}.colmena
          pkgs.sops
          pkgs.age
          pkgs.ssh-to-age

          # pkgs.terraform
          pkgs.opentofu
          pkgs.tofu-ls

          # k8s
          pkgs.kubectl
          pkgs.fluxcd
          pkgs.kubernetes-helm
          pkgs.k9s

          # formating/linting
          pkgs.pre-commit

          # misc
          pkgs.openssl # key/token generation
          pkgs.tailscale
        ];

      shellHook = ''
        ${preCommit.shellHook}
        export KUBECONFIG=kubeconfig.yaml
        echo "K3s cluster development environment loaded!"
      '';
    };

    # Colmena configuration output
    colmenaHive = colmena.lib.makeHive {
      meta = {
        nixpkgs = import nixpkgs {
          system = "x86_64-linux";
          overlays = [tailscaleOverlay];
        };

        specialArgs = {
          inherit sops-nix; # make sops-nix available to all nodes
          # secretsPath = "./nodes/secrets/k3s-token.yaml";
        };
      };

      defaults = {...}: {
        imports = [
          ./nix/configuration.nix
          sops-nix.nixosModules.sops # give all attributes sops access
        ];

        # define sops config and k3s-token secret
        sops = {
          age.sshKeyPaths = ["/etc/ssh/ssh_host_ed25519_key"];
          secrets.k3s-token = {
            sopsFile = ./secrets/k3s-token.yaml;
          };
          secrets.tailscale-auth = {
            sopsFile = ./secrets/tailscale-auth.yaml;
          };
        };
      };

      alpha = import ./nix/alpha.nix;
      bravo = import ./nix/bravo.nix;
      charlie = import ./nix/charlie.nix;
    };
  };
}
