{
  description = "Yusuke's dotfiles";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    # Separate input so Node.js security updates (`nix flake update nixpkgs-nodejs`)
    # do not move the entire closure or hit unrelated nixos-unstable build regressions.
    nixpkgs-nodejs.url = "github:nixos/nixpkgs/nixos-unstable";
    # Linux clickhouse only; see overlays/clickhouse.nix.
    nixpkgs-clickhouse.url = "github:nixos/nixpkgs/e158d9ed9b51c98974c5e66e1ba1c9e0255fecaa";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    determinate.url = "https://flakehub.com/f/DeterminateSystems/determinate/3";
    xremap = {
      url = "github:xremap/nix-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    claude-code-overlay = {
      url = "github:ryoppippi/claude-code-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    codex-cli-nix = {
      url = "github:sadjow/codex-cli-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    deno-overlay = {
      url = "github:haruki7049/deno-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # nixpkgs' rustc lags behind upstream stable; rust-overlay exposes every
    # official release as `pkgs.rust-bin.stable.<version>`.
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    # omp (oh-my-pi) coding agent. No `follows`: it pins its own bun/Rust
    # toolchain and is built from source either way.
    oh-my-pi.url = "github:can1357/oh-my-pi";
    # Agent skills deployed by home.nix; source only, not a flake.
    explainer = {
      url = "github:mizchi/explainer";
      flake = false;
    };
};

  outputs = { nixpkgs, nixpkgs-nodejs, nixpkgs-clickhouse, home-manager, nix-darwin, determinate, xremap, plasma-manager, claude-code-overlay, codex-cli-nix, deno-overlay, rust-overlay, explainer, oh-my-pi, ... }:
    let
      # nixpkgs' deno lags behind upstream; deno-overlay exposes every release
      # so we can track latest. We auto-select the newest version available in
      # the (locked) overlay, so `nix flake update` transparently upgrades deno.
      denoVersionsOverlay = final: prev:
        let
          # deno-overlay exposes every version under `pkgs.deno.<version>`.
          denoVersions = (deno-overlay.overlays.deno-overlay final prev).deno;
          # compareVersions is semver-aware (2.9.2 > 2.1.10), unlike a string sort.
          latest = final.lib.last (final.lib.sort
            (a: b: builtins.compareVersions a b < 0)
            (builtins.attrNames denoVersions));
        in
        {
          denoVersions = denoVersions;
          deno = denoVersions.${latest};
        };
      mkPkgs = system: import nixpkgs {
        inherit system;
        config.allowUnfree = true;
        overlays =
          [
            claude-code-overlay.overlays.default
            rust-overlay.overlays.default
            (import ./overlays/clawpatrol.nix)
            (import ./overlays/clickhouse.nix { inherit nixpkgs-clickhouse; })
            (import ./overlays/herdr.nix)
            (import ./overlays/mr-boxington.nix)
            (import ./overlays/terraform.nix)
            denoVersionsOverlay
            (final: _: {
              inherit (nixpkgs-nodejs.legacyPackages.${final.stdenv.hostPlatform.system})
                nodejs_26
                corepack
                ;
            })
          ];
      };
    in
    {
      # NixOS system configurations
      nixosConfigurations = {
        nixos-mini = nixpkgs.lib.nixosSystem {
          modules = [
            { nixpkgs.hostPlatform = "x86_64-linux"; }
            ./nixos/hosts/nixos-mini
          ];
        };
      };

      # Standalone home-manager configurations (separate from NixOS)
      homeConfigurations = {
        "yusuke@wsl" = home-manager.lib.homeManagerConfiguration {
          pkgs = mkPkgs "x86_64-linux";
          extraSpecialArgs = {
            username = "yusuke";
            homeDirectory = "/home/yusuke";
            codexPkg = codex-cli-nix.packages.x86_64-linux.default;
            ompPkg = oh-my-pi.packages.x86_64-linux.omp;
            explainerSrc = explainer;
            enableGui = true;
          };
          modules = [ ./home.nix ];
        };

        # Headless Fedora Server desktop (benchmark, dev, and agent offload host).
        "yt@beast" = home-manager.lib.homeManagerConfiguration {
          pkgs = mkPkgs "x86_64-linux";
          extraSpecialArgs = {
            username = "yt";
            homeDirectory = "/home/yt";
            codexPkg = codex-cli-nix.packages.x86_64-linux.default;
            ompPkg = oh-my-pi.packages.x86_64-linux.omp;
            explainerSrc = explainer;
            enableGui = false;
          };
          modules = [
            ./home.nix
            {
              targets.genericLinux.enable = true;
              # home.nix sets `no_global_rcs` in zsh, which skips /etc/profile.d/debuginfod.sh.
              home.sessionVariables.DEBUGINFOD_URLS = "https://debuginfod.fedoraproject.org/";
            }
          ];
        };

        "yusuke@nixos-mini" = home-manager.lib.homeManagerConfiguration {
          pkgs = mkPkgs "x86_64-linux";
          extraSpecialArgs = {
            username = "yusuke";
            homeDirectory = "/home/yusuke";
            codexPkg = codex-cli-nix.packages.x86_64-linux.default;
            ompPkg = oh-my-pi.packages.x86_64-linux.omp;
            explainerSrc = explainer;
            enableGui = true;
          };
          modules = [
            ./home.nix
            ./linux.nix
            ./kde.nix
            xremap.homeManagerModules.default
            plasma-manager.homeModules.plasma-manager
          ];
        };

        "yusuke@macbook" = home-manager.lib.homeManagerConfiguration {
          pkgs = mkPkgs "aarch64-darwin";
          extraSpecialArgs = {
            username = "yusuke";
            homeDirectory = "/Users/yusuke";
            codexPkg = codex-cli-nix.packages.aarch64-darwin.default;
            ompPkg = oh-my-pi.packages.aarch64-darwin.omp;
            explainerSrc = explainer;
            enableGui = true;
          };
          modules = [ ./home.nix ];
        };

        # Employer-managed work laptop. Machine-local, untracked files hold the
        # employer-specific bits: ~/.ssh/config.local, ~/.zshenv.local,
        # ~/.secrets.zsh, ~/.ssh/allowed_signers. Clawpatrol's /Applications
        # install is skipped (no system extensions on a managed machine).
        "yt@macbook" = home-manager.lib.homeManagerConfiguration {
          pkgs = mkPkgs "aarch64-darwin";
          extraSpecialArgs = {
            username = "yt";
            homeDirectory = "/Users/yt";
            codexPkg = codex-cli-nix.packages.aarch64-darwin.default;
            ompPkg = oh-my-pi.packages.aarch64-darwin.omp;
            explainerSrc = explainer;
            enableGui = true;
          };
          modules = [
            ./home.nix
            ({ lib, ... }: {
              home.backupFileExtension = "pre-nix";
              programs.ssh.includes = [ "~/.ssh/config.local" ];
              # Untracked; maps the work email to its SSH signing key.
              programs.git.settings.gpg.ssh.allowedSignersFile = "~/.ssh/allowed_signers";
              home.activation.clawpatrolApp = lib.mkForce (lib.hm.dag.entryAnywhere "");
              # Skip skills that write to personal GitHub repos, so that work
              # content does not leak into them. The paths must match the
              # `skillFiles` keys in home.nix.
              home.file = lib.genAttrs
                (lib.concatMap
                  (target: [
                    "${target}/standup"
                    "${target}/publish-research-artifact"
                    "${target}/output-learn/SKILL.md"
                  ])
                  [ ".claude/skills" ".agents/skills" ])
                (_: { enable = false; });
              # No Karabiner here; bind the ctrl+. toggle in Ghostty itself
              # (global keybinds need Accessibility permission).
              programs.ghostty.settings.keybind = [ "global:ctrl+.=toggle_visibility" ];
            })
          ];
        };
      };

      # macOS system (nix-darwin) — manages system settings + Homebrew only.
      # The user environment is managed separately by the standalone
      # homeConfigurations."yusuke@macbook" above, exactly like nixos-mini.
      #   System changes:  sudo darwin-rebuild switch --flake .#macbook
      #   Home changes:    home-manager switch --flake .#yusuke@macbook   (no sudo)
      darwinConfigurations."macbook" = nix-darwin.lib.darwinSystem {
        modules = [
          {
            nixpkgs.hostPlatform = "aarch64-darwin";
            nixpkgs.config.allowUnfree = true;
          }
          determinate.darwinModules.default
          ./darwin.nix
        ];
      };
    };
}
