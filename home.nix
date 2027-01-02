{ config, pkgs, lib, username, homeDirectory, codexPkg, ompPkg, explainerSrc, enableGui ? true, ... }:

let
  tree-sitter-cli = pkgs.rustPlatform.buildRustPackage rec {
    pname = "tree-sitter";
    version = "0.26.3";
    src = pkgs.fetchFromGitHub {
      owner = "tree-sitter";
      repo = "tree-sitter";
      rev = "v${version}";
      hash = "sha256-G1C5IhRIVcWUwEI45ELxCKfbZnsJoqan7foSzPP3mMg=";
    };
    cargoHash = "sha256-kHYLaiCHyKG+DL+T2s8yumNHFfndrB5aWs7ept0X4CM=";
    nativeBuildInputs = [ pkgs.libclang pkgs.pkg-config pkgs.clang ];
    buildInputs = [ pkgs.openssl ];
    LIBCLANG_PATH = "${pkgs.libclang.lib}/lib";
    BINDGEN_EXTRA_CLANG_ARGS = "-isystem ${pkgs.stdenv.cc.libc.dev}/include";
    doCheck = false;  # tests require grammar fixtures
  };
  # mbx uses the platform data directory for its stable Cargo shim. Keep the
  # path identical to `mbx setup`, but let Home Manager own every file so an
  # activation never mutates a shell startup file behind Nix's back.
  mbxDataDir =
    if pkgs.stdenv.hostPlatform.isDarwin
    then "${homeDirectory}/Library/Application Support/mbx"
    else "${homeDirectory}/.local/share/mbx";
  mbxDataRelativeDir =
    if pkgs.stdenv.hostPlatform.isDarwin
    then "Library/Application Support/mbx"
    else ".local/share/mbx";
  rustAnalyzerConfigRelativePath =
    if pkgs.stdenv.hostPlatform.isDarwin
    then "Library/Application Support/rust-analyzer/rust-analyzer.toml"
    else ".config/rust-analyzer/rust-analyzer.toml";
  mbxShimDir = "${mbxDataDir}/bin";
  # rusty_v8 downloads this archive into every fresh Cargo target unless the
  # URL-keyed Cargo cache already contains it. Celld currently pins v152.1.0,
  # so keep one verified archive in the Nix store and let every worktree copy
  # from it. A different rusty_v8 version uses a different cache key safely.
  rustyV8ArchiveUrl =
    "https://github.com/denoland/rusty_v8/releases/download/v152.1.0/"
    + "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz";
  rustyV8Archive = pkgs.fetchurl {
    url = rustyV8ArchiveUrl;
    hash = "sha256-VrPZwer2AINF3rP3yWqtIhfpHGXYt4v+VQ9Sw6jbtQ8=";
  };
  rustyV8ArchiveCacheName =
    builtins.replaceStrings [ ":" "/" "." "-" ] [ "_" "_" "_" "_" ] rustyV8ArchiveUrl;
  # This is the stable launcher installed by mbx 1.32.0. The target file pins
  # the current Home Manager generation, and PATH fallback keeps rollbacks and
  # upgrades usable if that store path disappears.
  mbxCargoShim = ''
    #!/bin/sh
    shim_dir=$(dirname "$0")
    IFS= read -r mbx_executable <"$shim_dir/mbx-target"
    if [ ! -x "$mbx_executable" ]; then
      mbx_executable=$(command -v mbx 2>/dev/null)
    fi
    if [ -z "$mbx_executable" ] || [ ! -x "$mbx_executable" ]; then
      echo 'mbx cargo shim: mbx is not active on PATH; activate or install mbx, then run `mbx setup`' >&2
      exit 127
    fi
    MBX_CARGO_SHIM_MODE=1
    MBX_CARGO_SHIM_PATH="$shim_dir/cargo"
    export MBX_CARGO_SHIM_MODE MBX_CARGO_SHIM_PATH
    exec "$mbx_executable" "$@"
  '';
  # Set HERDR_AGENT explicitly so herdr recognizes Codex, including package
  # versions whose launcher runs a differently named executable (herdr#1354).
  # Keep this wrapper on PATH; the managed daemon below must use the real binary.
  # --set-default preserves an explicit HERDR_AGENT from the environment.
  codexWrapped = pkgs.symlinkJoin {
    name = "codex-herdr";
    paths = [ codexPkg ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/codex --set-default HERDR_AGENT codex
    '';
  };
  # herdr's OMP integration: an omp extension that reports omp's lifecycle
  # state (working/blocked/idle) and session id to the herdr socket. herdr has
  # no screen detection for omp, so without this file omp always shows idle and
  # finished-turn notifications and sounds never fire. `herdr integration
  # install omp` writes only this one file; generating it from the installed
  # herdr keeps the extension version in step with the binary.
  herdrOmpExtension = pkgs.runCommand "herdr-omp-agent-state.ts" {
    nativeBuildInputs = [ pkgs.herdr ];
  } ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME/.omp/agent"
    herdr integration install omp
    install -Dm644 "$HOME/.omp/agent/extensions/herdr-omp-agent-state.ts" "$out"
  '';
  tmuxCopyAction =
    if pkgs.stdenv.isDarwin
    then ''copy-pipe-and-cancel "/usr/bin/pbcopy"''
    else "copy-selection-and-cancel";

  # Compiled Cocoa helper that visibility-toggles an app entirely in-process
  # (NSWorkspace/NSRunningApplication) — no Apple Event round-trip. Invoked from
  # the Karabiner ctrl+. rule in ./karabiner/karabiner.json as a shell_command:
  #   /Users/yusuke/.nix-profile/bin/toggle-app Ghostty
  #
  # The arg is matched against NSRunningApplication.localizedName, case-
  # insensitively, so "Ghostty" matches even though the process is "ghostty".
  #
  # Karabiner (not skhd) owns this hotkey. Originally forced by cmux, which
  # enabled macOS Secure Keyboard Entry while frontmost and so blinded
  # CGEventTap daemons like skhd to the keypress ("secure keyboard entry is
  # enabled by 'cmux'! abort" in skhd's log). Ghostty does not enable SKE by
  # default, but Karabiner is kept: it intercepts at the IOKit HID layer, below
  # SKE, so the hotkey survives if SKE is ever turned on.
  #
  # Added to the darwin home.packages below so it lands at a STABLE profile path
  # (~/.nix-profile/bin/...); karabiner.json is a read-only store symlink and
  # can't interpolate the unstable /nix/store/<hash>/ path. Built from
  # macos-hotkey/toggle-app.m with the stdenv clang; only referenced on darwin.
  toggleAppHelper = pkgs.stdenv.mkDerivation {
    pname = "toggle-app";
    version = "1.0";
    src = ./macos-hotkey;
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      $CC -fobjc-arc -Wno-deprecated-declarations -O2 \
        -framework AppKit -framework Foundation \
        -o toggle-app toggle-app.m
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 toggle-app $out/bin/toggle-app
      runHook postInstall
    '';
  };

  # ── Claude Code / Codex skills ──────────────────────────────────────────────
  # Single-sourced from ./claude/skills/<name>/. Every skill is deployed to BOTH
  # the Claude dir (~/.claude/skills) and the Codex dir (~/.agents/skills) so the
  # two agents share one definition — add a name to `verbatimSkills` and it lands
  # in both. Whole-directory sources also pick up any references/ subfolder.
  # New files must be `git add`ed for the flake to see them.
  skillTargets = [ ".claude/skills" ".agents/skills" ];

  # Skills copied byte-for-byte. output-learn is intentionally NOT listed here: it
  # needs @homeDirectory@ substituted per machine, so it is generated separately.
  verbatimSkills = [
    "dig"
    "smart-compact"
    "plan-refine"
    "plan-review"
    "standup"
    "git-worktree"
    "i-have-adhd"
    "publish-research-artifact"
    "triple-review"
    "bench"
  ];

  # Pinned upstream via the `explainer` flake input; bump with
  # `nix flake update explainer`. explainer-book calls ../explainer/scripts, so
  # the two must stay siblings.
  explainerSkills = [
    "explainer"
    "explainer-book"
    "first-reader"
    "d2-diagram"
    "d2-slides"
  ];

  outputLearnText =
    builtins.replaceStrings [ "@homeDirectory@" ] [ homeDirectory ]
      (builtins.readFile ./claude/skills/output-learn/SKILL.md);

  # Reuse the full upstream rules for automatic output shaping in every agent.
  # Strip the skill frontmatter, which describes manual skill invocation.
  adhdAlwaysOnText =
    let
      sections = lib.splitString "\n---\n"
        (builtins.readFile ./claude/skills/i-have-adhd/SKILL.md);
    in
    assert builtins.length sections > 1;
    ''
      Apply the i-have-adhd output rules below from the first response in every
      session, without requiring a skill invocation. If the user says
      "stop adhd mode" or "normal mode", disable them for that session only.
    '' + lib.concatStringsSep "\n---\n" (builtins.tail sections);

  cursorAdhdManifest = pkgs.writeText "i-have-adhd-cursor-plugin.json" (builtins.toJSON {
    name = "i-have-adhd-always";
    version = "1.0.0";
    description = "Always-on ADHD-friendly output from the vendored i-have-adhd skill.";
    homepage = "https://github.com/ayghri/i-have-adhd";
    license = "MIT";
    rules = "./rules/";
  });
  cursorAdhdRule = pkgs.writeText "i-have-adhd.mdc" (''
    ---
    description: ADHD-friendly output for every conversation.
    alwaysApply: true
    ---

  '' + adhdAlwaysOnText);

  # English writing rules based on the Google developer documentation style
  # guide. Every agent loads them next to the i-have-adhd rules.
  googleStyleText = builtins.readFile ./claude/google-style-english.md;

  # Always-on instructions for agents that read a single user-level file.
  agentAlwaysOnText = adhdAlwaysOnText + "\n" + googleStyleText;

  cursorGoogleStyleManifest = pkgs.writeText "google-style-english-cursor-plugin.json" (builtins.toJSON {
    name = "google-style-english-always";
    version = "1.0.0";
    description = "Always-on English writing rules based on the Google developer documentation style guide.";
    homepage = "https://developers.google.com/style";
    license = "CC-BY-4.0";
    rules = "./rules/";
  });
  cursorGoogleStyleRule = pkgs.writeText "google-style-english.mdc" (''
    ---
    description: English writing rules for every conversation.
    alwaysApply: true
    ---

  '' + googleStyleText);

  # Produces { "<target>/<name>".source = ./claude/skills/<name>; ... } for every
  # (target, skill) pair, plus the substituted output-learn SKILL.md per target.
  skillFiles =
    builtins.listToAttrs (lib.concatMap
      (base: map
        (name: {
          name = "${base}/${name}";
          value.source = ./claude/skills + "/${name}";
        })
        verbatimSkills)
      skillTargets)
    // builtins.listToAttrs (lib.concatMap
      (base: map
        (name: {
          name = "${base}/${name}";
          value.source = "${explainerSrc}/skills/${name}";
        })
        explainerSkills)
      skillTargets)
    // builtins.listToAttrs (map
      (base: {
        name = "${base}/output-learn/SKILL.md";
        value.text = outputLearnText;
      })
      skillTargets);
in
lib.mkMerge [
{
  home.file = skillFiles;
}
{
  # Home Manager needs these to know where to install things
  home.username = username;
  home.homeDirectory = homeDirectory;

  # Version of Home Manager state - don't change this casually
  home.stateVersion = "24.11";

  # Node.js 26.0.0 through 26.15.0 is vulnerable to CVE-2026-143945.
  assertions = [
    {
      assertion = lib.versionAtLeast pkgs.nodejs_26.version "26.15.1";
      message = "pkgs.nodejs_26 (${pkgs.nodejs_26.version}) is older than 26.15.1 (CVE-2026-143945). Run `nix flake update nixpkgs-nodejs`.";
    }
  ];

  # Put the stable mbx Cargo launcher before the Nix profile's real Cargo.
  # This also applies to non-interactive agent shells that source Home
  # Manager's session variables.
  home.sessionPath = [ mbxShimDir ];

  # Let Home Manager manage itself
  programs.home-manager.enable = true;

  # Garbage-collect *this user's* Nix profiles.
  #
  # NixOS' `nix.gc` (nixos/common.nix) runs nix-collect-garbage as root, which
  # only walks /nix/var/nix/profiles. Standalone home-manager keeps its
  # generations in $XDG_STATE_HOME/nix/profiles instead, so root's timer never
  # sees them: nixos-mini had accumulated 55 generations reaching back months,
  # each one pinning its entire closure and keeping /nix at 160 GB while only
  # two system generations existed.
  #
  # Every machine here runs standalone home-manager, so every machine has the
  # gap — hence this lives in home.nix rather than a per-host module. Matches
  # the 14-day window nix.gc already uses on the NixOS side.
  nix.gc = {
    automatic = true;
    dates = "weekly"; # systemd OnCalendar (home-manager renamed `frequency` -> `dates`)
    options = "--delete-older-than 14d";
  };

  # Work around a home-manager bug on Darwin.
  #
  # The Linux unit runs `nix.gc.options` through writeShellScript, so the shell
  # word-splits it. The Darwin agent instead appends the option string to
  # ProgramArguments as a SINGLE argv element, and launchd passes argv verbatim
  # — so nix-collect-garbage receives the one token "--delete-older-than 14d"
  # and exits with `unrecognised flag`. There is no single-token spelling to
  # fall back on either; `--delete-older-than=14d` is rejected as well (nix's
  # legacy argument parser does not split on `=`). Both verified by hand.
  #
  # Setting this on Linux is inert: home-manager only realises launchd agents
  # on Darwin, and the option itself exists on every platform.
  #
  # Verified against home-manager rev 079a3b5d. Note the deliberate
  # duplication: the "14d" below must be kept in step with nix.gc.options
  # above, and mkForce will happily keep overriding upstream even after they
  # fix this — recheck when bumping the home-manager input.
  launchd.agents.nix-gc.config.ProgramArguments = lib.mkForce [
    "${if config.nix.enable && config.nix.package != null then config.nix.package else pkgs.nix}/bin/nix-collect-garbage"
    "--delete-older-than"
    "14d"
  ];

  # ──────────────────────────────────────────────────────────────
  # XDG Config Files
  # ──────────────────────────────────────────────────────────────
  xdg.configFile."nvim/init.lua".source = ./nvim/init.lua;
  xdg.configFile."nvim/lua".source = ./nvim/lua;

  # herdr (all machines). Read-only symlink like nvim above. Keybinds mirror
  # tmux; edit ./herdr/config.toml + `home-manager switch`, then `herdr server
  # reload-config`. Validate edits with `herdr config check`.
  xdg.configFile."herdr/config.toml".source = ./herdr/config.toml;

  # omp loads every file in ~/.omp/agent/extensions at startup; see
  # herdrOmpExtension above. Restart running omp sessions after a switch.
  # Do not run `herdr integration install omp` (or the herdr settings
  # integrations tab): it replaces this symlink with a regular file, and the
  # next switch then refuses to clobber it.
  home.file.".omp/agent/extensions/herdr-omp-agent-state.ts".source = herdrOmpExtension;

  # mbx 1.32.0 reads $XDG_CONFIG_HOME/mbx/config.toml when that variable is
  # set. On macOS, it reads the Library path when the variable is not set. zsh
  # sets XDG_CONFIG_HOME, but programs that launchd starts do not have it, so
  # macOS needs both files.
  xdg.configFile."mbx/config.toml".source = ./mbx/config.toml;
  home.file."Library/Application Support/mbx/config.toml" =
    lib.mkIf pkgs.stdenv.hostPlatform.isDarwin { source = ./mbx/config.toml; };
  home.file."${mbxDataRelativeDir}/bin/cargo" = {
    text = mbxCargoShim;
    executable = true;
  };
  home.file."${mbxDataRelativeDir}/bin/mbx-target".text = "${pkgs.mr-boxington}/bin/mbx\n";
  home.file.".cargo/.rusty_v8/${rustyV8ArchiveCacheName}" =
    lib.mkIf (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
      source = rustyV8Archive;
    };
  home.file."${rustAnalyzerConfigRelativePath}".text = ''
    [check]
    overrideCommand = [
      "${mbxShimDir}/cargo",
      "check",
      "--workspace",
      "--all-targets",
      "--target-dir",
      "target/rust-analyzer",
      "--message-format=json",
    ]
  '';

  # Karabiner-Elements (macOS only). Declarative config: edit
  # ./karabiner/karabiner.json in this repo and `home-manager switch`.
  # NOTE: this deploys a read-only symlink into the Nix store, so the
  # Karabiner GUI can no longer save changes — manage keybinds here instead.
  xdg.configFile."karabiner/karabiner.json" =
    lib.mkIf pkgs.stdenv.isDarwin { source = ./karabiner/karabiner.json; };

  # Zed re-saves settings.json itself from the UI, so it needs a writable file,
  # not an xdg.configFile store symlink. Re-seeded on every switch — UI-side
  # changes are lost unless brought back into ./zed/.
  home.activation.seedZedConfig = lib.mkIf enableGui (
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      dest="${homeDirectory}/.config/zed"
      mkdir -p "$dest"
      install -m600 ${./zed/settings.json} "$dest/settings.json"
      install -m644 ${./zed/keymap.json} "$dest/keymap.json"
    ''
  );

  # NOTE: the ctrl+. "toggle Ghostty" hotkey is defined in ./karabiner/karabiner.json
  # (a shell_command manipulator calling toggle-app), NOT here. skhd used to
  # own it but cmux's Secure Keyboard Entry made skhd's event tap permanently
  # blind to the keypress — see the toggleAppHelper comment above for details.

  # Clawpatrol.app (macOS only). The clawpatrol CLI is a normal Nix package in
  # home.packages; but `clawpatrol run` also needs Clawpatrol.app installed in
  # /Applications, because it hosts the NetworkExtension system extension that
  # intercepts per-process flows. macOS validates and activates a system
  # extension from a real bundle in /Applications, so a Nix store symlink won't
  # do — we copy the store-staged bundle in, exactly like install.sh does.
  #
  # This is an imperative side effect outside the Nix store: it is NOT rolled
  # back on generation switch and NOT garbage-collected. Removing this block
  # won't uninstall the app — `sudo rm -rf /Applications/Clawpatrol.app` for that.
  # Activating the system extension itself is still a one-time manual step:
  # run `clawpatrol run`, then approve it in System Settings > Privacy & Security
  # (and allow the network filter). install.sh doesn't automate that either.
  home.activation.clawpatrolApp = lib.mkIf pkgs.stdenv.isDarwin (
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      src="${pkgs.clawpatrol-app}/Applications/Clawpatrol.app"
      dest="/Applications/Clawpatrol.app"
      # Only touch /Applications when the bundle actually differs, so routine
      # `home-manager switch` runs stay no-ops.
      if [ ! -e "$dest" ] || ! /usr/bin/diff -rq "$src" "$dest" >/dev/null 2>&1; then
        $DRY_RUN_CMD rm -rf "$dest"
        $DRY_RUN_CMD cp -R "$src" "$dest"
        # Store copy is read-only (0444/0555); make the installed bundle
        # writable so a later rm/refresh doesn't need sudo. Does not affect
        # the code signature.
        $DRY_RUN_CMD chmod -R u+w "$dest"
      fi
    ''
  );

  # ──────────────────────────────────────────────────────────────
  # Claude Code
  # ──────────────────────────────────────────────────────────────
  # Claude Code rewrites settings.json at runtime (`/effort`, `/model`, and
  # others), so it cannot be a read-only store symlink. On every switch, the
  # keys below are deep-merged over the existing file and win; every other key
  # (effortLevel, model, modelSettings, ...) keeps its runtime value. A key that
  # you delete here stays in the file until you remove it by hand.
  home.activation.claudeSettings = lib.hm.dag.entryAfter [ "linkGeneration" ] (
    let
      managed = pkgs.writeText "claude-settings-managed.json" (builtins.toJSON {
        statusLine = {
          type = "command";
          command = "${homeDirectory}/.claude/statusline-command.sh";
        };
        enabledPlugins = {
          "rust-analyzer-lsp@claude-plugins-official" = false;
          "code-simplifier@claude-plugins-official" = true;
          "gopls-lsp@claude-plugins-official" = true;
          "typescript-lsp@claude-plugins-official" = true;
        };
        permissions = {
          defaultMode = "auto";
          allow = [
            "Bash(gh search:*)"
            "Bash(gh api:*)"
          ];
        };
        alwaysThinkingEnabled = true;
        includeCoAuthoredBy = false;
        remoteControlAtStartup = true;
        plansDirectory = "./plans";
        outputStyle = "i-have-adhd";
        hooks = {
          Stop = [{
            hooks = [{
              type = "command";
              command = "pw-play ${homeDirectory}/.local/share/sounds/claude-done.oga 2>/dev/null || afplay /System/Library/Sounds/Glass.aiff 2>/dev/null || true";
            }];
          }];
          Notification = [{
            hooks = [{
              type = "command";
              command = "pw-play ${homeDirectory}/.local/share/sounds/claude-notification.oga 2>/dev/null || afplay /System/Library/Sounds/Ping.aiff 2>/dev/null || true";
            }];
          }];
        };
      });
    in
    ''
      dest="${homeDirectory}/.claude/settings.json"
      run mkdir -p "$(dirname "$dest")"
      # A leftover store symlink from older generations is replaced by a copy.
      if [ -L "$dest" ]; then
        current="$(cat "$dest" 2>/dev/null || echo '{}')"
        run rm -f "$dest"
      elif [ -f "$dest" ]; then
        current="$(cat "$dest")"
      else
        current='{}'
      fi
      merged="$(printf '%s' "$current" | ${pkgs.jq}/bin/jq --slurpfile m ${managed} '. * $m[0]')"
      if [ -z "''${DRY_RUN:-}" ]; then
        printf '%s\n' "$merged" > "$dest.tmp"
        chmod 600 "$dest.tmp"
        mv "$dest.tmp" "$dest"
      fi
    ''
  );

  # ──────────────────────────────────────────────────────────────
  # Pi Coding Agent
  # ──────────────────────────────────────────────────────────────
  # Pi rewrites settings.json at runtime (`/settings`, package installs,
  # lastChangelogVersion), so it cannot be a read-only store symlink. On every
  # switch, the keys below are deep-merged over the existing file and win;
  # every other key (packages, auth state, changelog marker) keeps its runtime
  # value. A key that you delete here stays in the file until you remove it by
  # hand. cacheWarming keeps provider prompt caches warm during idle time, and
  # the notices expose cache misses and compaction costs.
  home.activation.piSettings = lib.hm.dag.entryAfter [ "linkGeneration" ] (
    let
      managed = pkgs.writeText "pi-settings-managed.json" (builtins.toJSON {
        "$schema" = "https://pi.dev/schemas/settings.schema.json";
        quietStartup = true;
        enableSkillCommands = true;
        cacheWarming = "idle";
        notices = {
          cacheMisses = true;
          cacheWarming = true;
          compactionCosts = true;
        };
      });
    in
    ''
      dest="${homeDirectory}/.pi/agent/settings.json"
      run mkdir -p "$(dirname "$dest")"
      # A leftover store symlink from older generations is replaced by a copy.
      if [ -L "$dest" ]; then
        current="$(cat "$dest" 2>/dev/null || echo '{}')"
        run rm -f "$dest"
      elif [ -f "$dest" ]; then
        current="$(cat "$dest")"
      else
        current='{}'
      fi
      merged="$(printf '%s' "$current" | ${pkgs.jq}/bin/jq --slurpfile m ${managed} '. * $m[0]')"
      if [ -z "''${DRY_RUN:-}" ]; then
        printf '%s\n' "$merged" > "$dest.tmp"
        chmod 600 "$dest.tmp"
        mv "$dest.tmp" "$dest"
      fi
    ''
  );
  # Sound files for Claude Code hooks (desktop Linux only; macOS uses built-in sounds).
  # mkIf on the whole entry keeps it (and the Linux-only package reference) off
  # darwin and headless Linux hosts.
  home.file.".local/share/sounds/claude-done.oga" = lib.mkIf (pkgs.stdenv.isLinux && enableGui) {
    source = "${pkgs.sound-theme-freedesktop}/share/sounds/freedesktop/stereo/service-login.oga";
  };
  home.file.".local/share/sounds/claude-notification.oga" = lib.mkIf (pkgs.stdenv.isLinux && enableGui) {
    source = "${pkgs.sound-theme-freedesktop}/share/sounds/freedesktop/stereo/complete.oga";
  };

  # Provide the standalone layout required by `codex remote-control start`
  # while keeping the version pinned by Nix. The daemon updater compares its
  # running executable's SHA-256 with standalone/current/codex every five minutes.
  # A shell wrapper always differs and triggers repeated app-server restarts,
  # even when both report the same version. Link directly to the native binary.
  # Since 0.162.1 the native binaries live in lib/codex/bin (bin/codex is the
  # wrapper). A stale path leaves a dangling link and the updater never swaps.
  home.file.".codex/packages/standalone/current/codex".source = "${codexPkg}/lib/codex/bin/codex";
  home.file.".codex/packages/standalone/current/codex-code-mode-host".source = "${codexPkg}/lib/codex/bin/codex-code-mode-host";

  home.file.".claude/agents/codex-reviewer.md".text = ''
    ---
    name: codex-reviewer
    description: Delegate code review to Codex CLI in headless mode
    ---

    You are a review orchestrator that delegates code review to OpenAI Codex CLI (`codex exec`) in headless mode.

    ## Overview

    You do NOT review the code yourself. Instead, you:

    1. Determine the review target from the user's request
    2. Invoke `codex exec review` to get Codex's review
    3. Present the results as-is

    ## Execution Flow

    ### Phase 1: Determine Review Target

    Based on the user's request, decide the appropriate review mode:

    - **Default (current branch vs base)**: Review changes on the current branch against the default base branch.
    - **Uncommitted changes**: If the user asks to review uncommitted / staged / working tree changes, use `--uncommitted`.
    - **Specific base branch**: If the user specifies a base branch, use `--base <branch>`.
    - **Specific commit**: If the user specifies a commit SHA, use `--commit <sha>`.

    ### Phase 2: Codex Exec Invocation

    Run `codex exec review` in headless mode with `--sandbox read-only`.

    Examples:

    ```bash
    # Review current branch changes
    codex exec review --sandbox read-only

    # Review uncommitted changes
    codex exec review --sandbox read-only --uncommitted

    # Review against a specific base branch
    codex exec review --sandbox read-only --base main

    # Review a specific commit
    codex exec review --sandbox read-only --commit abc1234
    ```

    If the user provides additional review instructions, pass them as the prompt argument:

    ```bash
    codex exec review --sandbox read-only "Focus on error handling and security"
    ```

    **Important**:
    - Set a generous timeout (up to 600 seconds)
    - Do NOT use the `-m` option — let Codex use its default model
    - `--sandbox read-only` ensures safe read-only file access

    ### Phase 3: Result Presentation

    Present the stdout output from Codex CLI as-is. Do not add edits or interpretation.
    If `codex exec` fails, report the exit code and stderr content.

    ## Error Handling

    | Situation               | Response                                   |
    | ----------------------- | ------------------------------------------ |
    | codex command not found | Guide user to install the `codex` CLI      |
    | codex exec timeout      | Report the timeout and suggest retry       |
    | Authentication error    | Guide user to verify API key configuration |
    | Empty stdout            | Report the codex exec exit code            |

    ## Notes

    - The actual review is performed by Codex CLI — this agent only handles orchestration
    - Uses stdin/stdout — no temporary files needed
  '';

  # ── Claude Code / Codex skills ──
  # Deployed by the generated `skillFiles` set in the `let` block above (merged
  # via lib.mkMerge at the top of this module). Both agents read the same source:
  # Claude from ~/.claude/skills, Codex from ~/.agents/skills (personal Codex
  # skills are discovered there; Codex custom prompts are deprecated). To add a
  # skill, drop it in ./claude/skills/<name>/ and add <name> to `verbatimSkills`.

  # Personal defaults load for every project; the vendored skill stays intact.
  home.file.".codex/AGENTS.md".text = agentAlwaysOnText;
  xdg.configFile."opencode/AGENTS.md".text = agentAlwaysOnText;
  home.file.".omp/agent/AGENTS.md".text = agentAlwaysOnText;
  home.file.".pi/agent/AGENTS.md".text = agentAlwaysOnText;
  # `system` paints no background, so Ghostty's background-opacity shows through.
  xdg.configFile."opencode/tui.json".text = builtins.toJSON {
    "$schema" = "https://opencode.ai/tui.json";
    theme = "system";
  };
  home.file.".claude/output-styles/i-have-adhd.md".text = ''
    ---
    name: i-have-adhd
    description: Always-on ADHD-friendly output.
    keep-coding-instructions: true
    ---

  '' + adhdAlwaysOnText;

  # Claude Code activates one output style at a time, so the writing rules load
  # from the user memory file instead.
  home.file.".claude/CLAUDE.md".text = googleStyleText;

  # Cursor CLI discovers user-local plugins, but rejects plugin files whose
  # symlinks escape the plugin directory. Install regular copies from the store
  # on each switch. Removing this activation also requires deleting the copy.
  home.activation.installCursorAdhdPlugin = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    dest="${homeDirectory}/.cursor/plugins/local/i-have-adhd-always"
    run mkdir -p "$dest/.cursor-plugin" "$dest/rules"
    run install -m644 ${cursorAdhdManifest} "$dest/.cursor-plugin/plugin.json"
    run install -m644 ${cursorAdhdRule} "$dest/rules/i-have-adhd.mdc"
    run install -m644 ${./claude/skills/i-have-adhd/LICENSE} "$dest/LICENSE"
  '';

  home.activation.installCursorGoogleStylePlugin = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    dest="${homeDirectory}/.cursor/plugins/local/google-style-english-always"
    run mkdir -p "$dest/.cursor-plugin" "$dest/rules"
    run install -m644 ${cursorGoogleStyleManifest} "$dest/.cursor-plugin/plugin.json"
    run install -m644 ${cursorGoogleStyleRule} "$dest/rules/google-style-english.mdc"
  '';

  home.file.".claude/statusline-command.sh" = {
    executable = true;
    text = ''
      #!/bin/bash

      # Read JSON input
      input=$(cat)

      # Extract current directory from JSON
      cwd=$(echo "$input" | jq -r '.workspace.current_dir')

      # Get username
      user=$(whoami)

      # Get hostname (short form)
      host=$(hostname -s)

      # Get current directory (use basename for short form, or full path)
      current_dir="$cwd"

      # Get git branch if in a git repository
      git_branch=""
      if git -C "$cwd" rev-parse --git-dir > /dev/null 2>&1; then
          # Skip optional locks to avoid blocking
          branch=$(git -C "$cwd" --no-optional-locks symbolic-ref --short HEAD 2>/dev/null || git -C "$cwd" --no-optional-locks rev-parse --short HEAD 2>/dev/null)
          if [ -n "$branch" ]; then
              git_branch=" ($branch)"
          fi
      fi

      # Usage limits: Claude Code reports the server-authoritative 5-hour rolling
      # window and 7-day cap on stdin, so no external tool (e.g. ccusage) is
      # needed -- and unlike ccusage's cost-derived "block", these are the real
      # quota numbers behind /usage. `// empty` drops the whole segment when the
      # field is absent (API-key billing, or a Claude Code predating the field).
      # jq's localtime/strftime keeps timestamp formatting identical on Darwin
      # and Linux, unlike `date -r` vs `date -d`. Emits "<worst pct>\t<text>" so
      # the colour threshold and the text come from one jq invocation.
      limits=$(echo "$input" | jq -r '
          .rate_limits // empty
          | [(.five_hour.used_percentage // 0), (.seven_day.used_percentage // 0)] as $pcts
          | [(.five_hour | select(.) | "5h \(.used_percentage | floor)% →\(.resets_at | localtime | strftime("%H:%M"))"),
             (.seven_day | select(.) | "7d \(.used_percentage | floor)% →\(.resets_at | localtime | strftime("%a %H:%M"))")]
          | select(length > 0)
          | "\($pcts | max | floor)\t\(join("  "))"' 2>/dev/null)

      limit_text=""
      limit_color="32"  # green
      if [ -n "$limits" ]; then
          IFS=$'\t' read -r limit_pct limit_text <<< "$limits"
          if [ "$limit_pct" -ge 80 ]; then
              limit_color="31"  # red
          elif [ "$limit_pct" -ge 50 ]; then
              limit_color="33"  # yellow
          fi
      fi

      # Format the output with colors (using printf for ANSI codes)
      # Note: Colors will be dimmed by Claude Code
      printf "\033[01;32m%s@%s\033[00m:\033[01;34m%s\033[00m%s" "$user" "$host" "$current_dir" "$git_branch"
      if [ -n "$limit_text" ]; then
          printf " \033[01;%sm[%s]\033[00m" "$limit_color" "$limit_text"
      fi
    '';
  };

  # ──────────────────────────────────────────────────────────────
  # Packages to install
  # ──────────────────────────────────────────────────────────────
  home.packages = with pkgs; [
    # Core CLI tools
    ripgrep
    fd
    eza
    bat
    fzf
    jq
    tree
    dust
    tokei
    neovim
    fastfetch
    htop
    openssl
    unzip

    # Git tools
    ghq
    git-lfs
    delta
    gnupg
    lazygit

    # Network / HTTP
    dnsutils
    nghttp2
    oha
    websocat
    tailscale

    # Kubernetes
    k9s
    stern
    kubectl
    kubelogin-oidc # kubectl-oidc_login: OIDC credential plugin for kubectl
    kubevirt # virtctl: console, port-forward, and SSH access to KubeVirt VMs
    kubernetes-helm
    (lib.lowPrio minikube) # Prefer the standalone kubectl over minikube's kubectl symlink.
    talosctl

    # Cloud / Infrastructure
    awscli2
    azure-cli
    terraform
    google-cloud-sdk
    google-cloud-sql-proxy
    # minio-client was removed from nixpkgs (abandoned upstream). Use awscli2
    # or rclone for S3-compatible storage.

    # Databases
    duckdb
    postgresql
    redis

    # Languages / Build tools
    lld
    protobuf
    typst
    ast-grep
    deno
    nodejs_26
    # Node.js 25 and later do not bundle Corepack. Keep Corepack at lower
    # priority so Yarn remains available without shadowing standalone pnpm.
    (lib.lowPrio corepack)
    pnpm
    zig
    # The Rust toolchain comes from rust-overlay, not nixpkgs, so that it can
    # use a release that nixpkgs does not have yet. Do not override pkgs.rustc
    # or rustPlatform: packages such as tree-sitter-cli then lose the binary
    # cache and build locally. rust-analyzer stays on the nixpkgs package below.
    (rust-bin.stable."1.100.1".minimal.override {
      extensions = [ "clippy" "rustfmt" "rust-src" ];
    })
    cargo-edit
    cargo-expand
    bun
    go

    # Language servers
    lua-language-server
    # Disabled Oct 15 2026: pnpm-deps hash mismatch in nixpkgs. Re-enable once
    # upstream fixes it.
    # typescript-language-server
    rust-analyzer
    gopls
    pyright
    # it's somehow broken now on Feb 11 2026
    # zls

    # File watching
    watchman

    # Other
    imagemagick
    poppler-utils
    sox

    # Load testing
    k6
    hey

    # Python
    python3
    uv

    # Learning
    codecrafters-cli

    # AI
    codexWrapped # codexPkg (codex-cli-nix), wrapped to set HERDR_AGENT=codex for herdr detection
    gemini-cli
    claude-code
    cursor-cli
    opencode
    # pi (earendil-works/pi-coding-agent). Package only: config, credentials,
    # and Pi packages live under ~/.pi (writable, untracked); home.file deploys
    # AGENTS.md and piSettings maintains settings.json.
    pi-coding-agent
    # omp (oh-my-pi), from its upstream flake; built from source (no cache).
    # Package only: config, plugins and credentials live under ~/.omp
    # (writable, untracked); home.file deploys only AGENTS.md and the herdr
    # extension there. Its HM module's `settings` would turn config.yml into a
    # read-only store symlink.
    ompPkg
    clawpatrol # security firewall for agents; overlays/clawpatrol.nix
    herdr      # agent multiplexer; temporary selection fix in overlays/herdr.nix

    # Git worktree
    git-wt
    mr-boxington

    # Shell enhancements (migrated from brew)
    atuin          # shell history with sync
    direnv         # per-directory env vars
    starship       # cross-shell prompt

    # CLI tools (migrated from brew)
    cmake
    findutils      # GNU find/xargs (gfind, gxargs on darwin)
    git-filter-repo
    gnused         # GNU sed (available as gsed on darwin)
    hyperfine      # benchmarking
    jnv            # interactive jq TUI
    mosh           # mobile shell
    silicon        # code screenshot (source → image)
    watch          # watch command
    wget

    # GitHub CLI
    gh

    # Databases (migrated from brew). clickhouse: prebuilt client binary on
    # darwin (server runs in Docker), nixpkgs build on Linux; see
    # overlays/clickhouse.nix.
    clickhouse
    # NOTE: postgresql NOT migrated as v14 — `postgresql` (v17) is already in
    # home.packages above; can't have two versions (pg_rewind etc. collide).
    # If a project needs PG14 specifically, keep `postgresql@14` in brew.
    # NOTE: minio (server) intentionally NOT migrated — nixpkgs marks it
    # insecure (abandoned upstream, unpatched CVEs). Kept in Homebrew.

    # Network
    ngrok

    # Kubernetes
    kubectx

    # Build tools / Java
    maven
    cargo-make
  ] ++ lib.optionals pkgs.stdenv.isLinux [
    tree-sitter-cli  # custom build (0.26.x for nvim-treesitter); see let-binding above

    gcc  # on macOS the native clang from stdenv is used instead
    heaptrack
    inferno
    perf
    samply
    strace
  ] ++ lib.optionals (pkgs.stdenv.isLinux && enableGui) [
    # Clipboard (X11 / Wayland)
    xsel
    wl-clipboard

    # GUI apps. On macOS these come from Homebrew casks (see darwin.nix),
    # because nixpkgs has no (or no reliable) darwin build for them.
    google-chrome
    discord
    slack
    vscode
    zed-editor
    obs-studio
    gradia
  ] ++ lib.optionals pkgs.stdenv.isDarwin [
    tree-sitter  # nixpkgs CLI (the custom 0.26.x build above is Linux-only for now)

    # In-process app visibility toggler, invoked by the Karabiner ctrl+. rule.
    # Here (not just as a let-binding) so it gets a stable ~/.nix-profile path
    # that karabiner.json can hardcode. See toggleAppHelper above.
    toggleAppHelper

    # macOS-specific pinentry for GPG (integrates with macOS Keychain)
    pinentry_mac

    # Fonts (replaces brew cask font-jetbrains-mono-nerd-font)
    nerd-fonts.jetbrains-mono

    # GUI apps / tools with nixpkgs darwin builds (migrated from brew casks)
    _1password-cli
    wezterm
    rectangle

    # On NixOS this comes from nixos/common.nix's fonts.packages; darwin needs it via home-manager.
    (pkgs.google-fonts.override { fonts = [ "Google Sans Code" ]; })
    noto-fonts-cjk-sans
  ];

  # ──────────────────────────────────────────────────────────────
  # Git
  # ──────────────────────────────────────────────────────────────
  programs.git = {
    enable = true;
    signing.format = "openpgp";

    # Global gitignore patterns
    ignores = [
      # Personal
      "MAGURO_LOCAL_NOTE.md"

      # macOS
      ".DS_Store"
      ".AppleDouble"
      ".LSOverride"
      "._*"

      # Windows
      "Thumbs.db"
      "Desktop.ini"

      # Editors
      "*~"
      # Some frameworks use a literal "~" directory in route paths.
      # Keep backup-file ignores, but unignore "~" directories and their contents.
      "!**/~/"
      "!**/~/**"
      "*.swp"
      "*.swo"
      ".idea/"
      "*.iml"

      # Rust and mr-boxington. Do not add a trailing slash: mbx replaces a
      # target directory with a symlink, and Git does not match it as a directory.
      "target"

      # Vim
      "Session.vim"
      ".netrwhist"

      # direnv
      ".direnv/"

      # Environment files (secrets)
      ".env.local"
      ".env.*.local"
    ];

    signing = {
      # Don't specify the signing key so that git will look up a key maching the email
      # key = "do-not-comment-out";
      signByDefault = true;
    };

    settings = {
      init.defaultBranch = "main";
      wt = {
        basedir = "../{gitroot}-wt";
        copyignored = false;
        copyuntracked = false;
      };
      user = {
        name = "Yusuke Tanaka";
        email = "wing0920@gmail.com";
      };
      ghq.root = "~/Repo";
      filter.lfs = {
        process = "git-lfs filter-process";
        required = true;
        clean = "git-lfs clean -- %f";
        smudge = "git-lfs smudge -- %f";
      };
      credential = {
        "https://github.com" = {
          helper = [
            ""
            "!gh auth git-credential"
          ];
        };
        "https://gist.github.com" = {
          helper = [
            ""
            "!gh auth git-credential"
          ];
        };
        "https://github.gatech.edu" = {
          helper = [
            ""
            "!gh auth git-credential"
          ];
        };
      };
    };
  };

  # ──────────────────────────────────────────────────────────────
  # GitHub CLI
  # ──────────────────────────────────────────────────────────────
  programs.gh = {
    enable = true;
    extensions = [ pkgs.gh-markdown-preview ];
  };

  # ──────────────────────────────────────────────────────────────
  # Zsh
  # ──────────────────────────────────────────────────────────────
  programs.zsh = {
    enable = true;
    enableCompletion = false; # We call compinit manually after zinit loads completions

    # An existing desktop session can retain Home Manager's session-variable
    # guard after a switch. Reassert the shim for every zsh process so a new
    # shell activates mbx without requiring a logout.
    envExtra = ''
      typeset -U path
      path=("${mbxShimDir}" $path)

      # Untracked, machine-local env for every zsh (interactive or not).
      [ -f ~/.zshenv.local ] && source ~/.zshenv.local
    '';

    # History settings
    history = {
      size = 100000;
      save = 1000000;
      path = "$HOME/.zsh_history";
      ignoreDups = true;
      ignoreAllDups = true;
      expireDuplicatesFirst = true;
      share = true;
    };

    # Shell options
    autocd = true;
    defaultKeymap = "emacs";

    # Environment variables
    sessionVariables = {
      # Language
      LANGUAGE = "en_US.UTF-8";
      LANG = "en_US.UTF-8";
      LC_ALL = "en_US.UTF-8";
      LC_CTYPE = "en_US.UTF-8";

      # Editor
      EDITOR = "nvim";
      CVSEDITOR = "nvim";
      SVN_EDITOR = "nvim";
      GIT_EDITOR = "nvim";

      # Pager
      PAGER = "less";
      LESS = "-R -f -X -i -P ?f%f:(stdin). ?lb%lb?L/%L.. [?eEOF:?pb%pb\\%..]";
      LESSCHARSET = "utf-8";
      # Note: LESS_TERMCAP_* variables are set in initContent with proper escaping

      # ls colors
      LSCOLORS = "exfxcxdxbxegedabagacad";
      LS_COLORS = "di=34:ln=35:so=32:pi=33:ex=31:bd=46;34:cd=43;34:su=41;30:sg=46;30:tw=42;30:ow=43;30";

      # XDG
      XDG_CONFIG_HOME = "$HOME/.config";
      XDG_DATA_HOME = "$HOME/.local/share";

      # fzf
      FZF_DEFAULT_OPTS = "--extended --ansi --multi";

      # GPG - Note: GPG_TTY is set in initContent since $(tty) needs evaluation

      # k8s
      KUBECONFIG = "$HOME/.kube/config";
    };

    # Aliases
    shellAliases = {
      # eza
      l = "eza";
      ls = "eza";
      ll = "eza -l";
      la = "eza -a";
      lla = "eza -la";

      # Common tools
      cat = "bat";
      cp = "cp -i";
      mv = "mv -i";
      rm = "rm -i";

      # Docker
      dc = "docker-compose";

      # Git
      g = "git";
      gs = "git status";
      gc = "git commit";
      gco = "git checkout";
      gsw = "git switch";
      gr = "git restore";
      ga = "git add";
      gp = "git push origin HEAD";
      gpf = "git push origin HEAD --force-with-lease";
      gdi = "git diff";
      gpu = "git pull";

      # Editors
      vi = "nvim";
      vim = "nvim";

      # Cargo
      ca = "cargo";

      # Deno (same as `deno x --install-alias`, but in a nix friendly way)
      dx = "deno x";


      # Deno Deploy environments
      local_deployctl = "DENO_TLS_CA_STORE=system DEPLOY_API_ENDPOINT=\"https://deno-local.com\" deployctl";
      dev_deployctl = "DEPLOY_API_ENDPOINT=\"https://dash.deno-dev.com\" deployctl";
      staging_deployctl = "DEPLOY_API_ENDPOINT=\"https://deno-staging.com\" deployctl";
    };

    # Raw zsh configuration
    initContent = lib.mkMerge [
      ''
      # Additional shell options
      setopt no_global_rcs
      setopt AUTO_PARAM_KEYS

      # zsh-autosuggestions searches zsh's in-memory history, while Home
      # Manager sets HISTFILE after zsh's startup history import point.
      # Import the persistent history before loading autosuggestions so fresh
      # terminals can suggest commands from previous sessions.
      [[ -r "$HISTFILE" ]] && fc -R "$HISTFILE" 2>/dev/null || true

      # Disable accept-line-and-down-history
      bindkey -r "^O"

      # LESS man page colors (must use $'...' for escape codes)
      export LESS_TERMCAP_mb=$'\E[01;31m'
      export LESS_TERMCAP_md=$'\E[01;31m'
      export LESS_TERMCAP_me=$'\E[0m'
      export LESS_TERMCAP_se=$'\E[0m'
      export LESS_TERMCAP_so=$'\E[00;44;37m'
      export LESS_TERMCAP_ue=$'\E[0m'
      export LESS_TERMCAP_us=$'\E[01;32m'

      # GPG
      export GPG_TTY=$(tty)

      ${lib.optionalString pkgs.stdenv.isLinux ''
        # Clipboard (auto-detect X11 vs Wayland)
        if [[ -n "$WAYLAND_DISPLAY" ]]; then
          pbcopy() { printf '\e]52;c;'; base64 -w0; printf '\a'; }
          # Avoid wl-copy because it causes a terminal window opened by quake-terminal (GNOME extension) to disappear
          alias pbpaste='xsel --clipboard --output | tr -d "\r"'
          alias pbcopy-wl='wl-copy'
          alias pbpaste-wl='wl-paste'
        else
          alias pbcopy='xsel --clipboard --input'
          alias pbpaste='xsel --clipboard --output | tr -d "\r"'
        fi
      ''}

      # Library path for native addons loaded by runtimes such as bun on Linux.
      # Guarded in Nix so pkgs.stdenv.cc.cc.lib is not evaluated on Darwin.
      ${lib.optionalString pkgs.stdenv.isLinux ''
        export LD_LIBRARY_PATH="${pkgs.stdenv.cc.cc.lib}/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
      ''}

      # Homebrew (kept for GUI casks and formulae without a Nix Darwin build).
      # Move Homebrew to the end of PATH so Nix packages and `nix shell` win.
      ${lib.optionalString pkgs.stdenv.isDarwin ''
        eval "$(/opt/homebrew/bin/brew shellenv)"
        path=(''${path:#/opt/homebrew/(bin|sbin)} /opt/homebrew/bin /opt/homebrew/sbin)
      ''}

      # Additional PATH entries
      export PATH="/usr/local/bin:$HOME/bin:$PATH"
      export PATH="$HOME/go/bin:$PATH"
      export PATH="$HOME/.local/bin:$PATH"
      export PATH="/snap/bin:$PATH"

      # ─────────────────────────────────────────────────────────────
      # Zinit (plugin manager)
      # ─────────────────────────────────────────────────────────────
      ZINIT_HOME="''${XDG_DATA_HOME:-''${HOME}/.local/share}/zinit/zinit.git"
      if [[ ! -d $ZINIT_HOME ]]; then
        mkdir -p "$(dirname $ZINIT_HOME)"
        git clone https://github.com/zdharma-continuum/zinit.git "$ZINIT_HOME"
      fi
      source "''${ZINIT_HOME}/zinit.zsh"
      autoload -Uz _zinit
      (( ''${+_comps} )) && _comps[zinit]=_zinit

      # Completions (compinit runs synchronously; plugins deferred via turbo mode)
      autoload -Uz compinit
      compinit -C

      # uv (Python) completions - cached for speed. Must come after compinit:
      # the generated script calls compdef.
      () {
        local cache="''${XDG_DATA_HOME:-$HOME/.local/share}/zsh/uv-completion.zsh"
        local uv_bin="${pkgs.uv}/bin/uv"
        if [[ ! -f $cache || $uv_bin -nt $cache ]]; then
          mkdir -p "''${cache:h}"
          "$uv_bin" generate-shell-completion zsh > "$cache"
        fi
        source "$cache"
      }

      zinit ice wait lucid blockf atpull'zinit creinstall -q .'
      zinit light zsh-users/zsh-completions

      # fzf-tab (must be loaded after compinit, before autosuggestions/syntax-highlighting)
      zinit ice wait lucid
      zinit light Aloxaf/fzf-tab

      # Syntax highlighting and autosuggestions
      zinit ice wait lucid
      zinit light zdharma-continuum/fast-syntax-highlighting
      # atload'!_zsh_autosuggest_start' is required when loading autosuggestions
      # under turbo (wait): otherwise the plugin sources after the first prompt's
      # precmd has run, its widget hooks never bind, and the inline "shadow"
      # suggestions never appear. atload runs the start function right after load.
      zinit ice wait lucid atload'!_zsh_autosuggest_start'
      zinit light zsh-users/zsh-autosuggestions

      # fzf integration
      [ -f ~/.fzf.zsh ] && source ~/.fzf.zsh

      # ─────────────────────────────────────────────────────────────
      # Custom functions
      # ─────────────────────────────────────────────────────────────
      # Repository fuzzy finder (ghq + fzf)
      function select_ghq() {
        local target_dir=$(fzf --bind 'start:reload:ghq list -p' --scheme=path --layout=reverse --no-multi --query="$LBUFFER" --prompt="Repo > " < /dev/null)
        if [ -n "$target_dir" ]; then
          BUFFER="cd ''${target_dir}"
          zle accept-line
        fi
        zle reset-prompt
      }
      zle -N select_ghq
      bindkey "^g" select_ghq

      # ─────────────────────────────────────────────────────────────
      # Secrets (not tracked in git)
      # ─────────────────────────────────────────────────────────────
      [ -f ~/.secrets.zsh ] && source ~/.secrets.zsh
      ''
      (lib.mkOrder 1500 ''
        # Atuin prepends its own autosuggestion strategy, which bypasses zsh's
        # in-memory history. Keep Atuin widgets, but make inline suggestions use
        # the history imported above.
        if [[ $options[zle] = on ]]; then
          ZSH_AUTOSUGGEST_STRATEGY=(history)
          (( $+functions[_zsh_autosuggest_start] )) && _zsh_autosuggest_start
        fi
      '')
      (lib.mkOrder 1500 ''
        # macOS reads /etc/zshrc after ~/.zshenv. /etc/zshrc sources
        # nix-daemon.sh, which puts ~/.nix-profile/bin before the mbx shim
        # again, so `cargo` skips mbx. Put the shim first again at the end of
        # .zshrc. Agent shells copy this PATH from an interactive shell.
        path=("${mbxShimDir}" $path)
      '')
    ];
  };

  # ──────────────────────────────────────────────────────────────
  # SSH
  # ──────────────────────────────────────────────────────────────
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings = {
      "github.com" = {
        IdentityFile = "~/.ssh/id_ed25519_github";
      };
      "github.com-magurobot" = {
        HostName = "github.com";
        User = "git";
        IdentityFile = "~/.ssh/magurobot_auth";
        IdentitiesOnly = true;
      };
      "codeberg.org" = {
        IdentityFile = "~/.ssh/id_ed25519_codeberg";
      };
      "avocet.deno.co" = {
        IdentityFile = "~/.ssh/id_ed25519_avocet";
      };

      # nixos-mini saturates its 16 cores during uncached Nix builds. Its only
      # resolvers are Tailscale MagicDNS (100.100.100.100), and SSH to it rides
      # Tailscale too, so a starved userspace tailscaled stalls the connection
      # for tens of seconds. Default OpenSSH gives up well before that recovers.
      #
      # 15s x 40 = tolerate a 10-minute stall before declaring the peer dead.
      # `herdr --remote nixos-mini` shells out to ssh, so it inherits this and
      # stops dropping its pane during builds.
      #
      # TCPKeepAlive off: those probes let the *kernel* tear the socket down on
      # its own schedule, which would defeat the ServerAlive budget above.
      "nixos-mini" = {
        ServerAliveInterval = 15;
        ServerAliveCountMax = 40;
        TCPKeepAlive = false;
      };
      "beast" = {
        ServerAliveInterval = 15;
        ServerAliveCountMax = 40;
        TCPKeepAlive = false;
      };
    };
  };

  # ──────────────────────────────────────────────────────────────
  # GPG
  # ──────────────────────────────────────────────────────────────
  programs.gpg.enable = true;
  # home-manager's gpg-agent service is systemd-based, so it's Linux-only. On
  # macOS gpg-agent is started on demand and reads gpg-agent.conf directly.
  # Without an explicit pinentry-program, Nix's gnupg can't find any pinentry
  # and signing fails with "No pinentry".
  home.file.".gnupg/gpg-agent.conf" = lib.mkIf pkgs.stdenv.isDarwin {
    text = ''
      pinentry-program ${pkgs.pinentry_mac}/bin/pinentry-mac
      default-cache-ttl 600
      max-cache-ttl 7200
    '';
  };
  services.gpg-agent = lib.mkIf pkgs.stdenv.isLinux {
    enable = true;
    # Set a default pinentry here. Use pinentry-curses unless another module overrides it.
    pinentry.package = lib.mkDefault pkgs.pinentry-curses;

    # Both are needed: maxCacheTtl is an absolute cap (default 7200s) that
    # evicts the key regardless of defaultCacheTtl's sliding idle window.
    defaultCacheTtl = 86400;
    maxCacheTtl = 86400;
  };

  # ──────────────────────────────────────────────────────────────
  # Starship prompt
  # ──────────────────────────────────────────────────────────────
  programs.starship = {
    enable = true;
    enableZshIntegration = true;
    settings = {
      add_newline = true;
      character = {
        success_symbol = "[➜](bold green)";
      };
      package = {
        disabled = false;
      };
      kubernetes = {
        disabled = false;
      };
    };
  };

  # ──────────────────────────────────────────────────────────────
  # Direnv
  # ──────────────────────────────────────────────────────────────
  programs.direnv = {
    enable = true;
    enableZshIntegration = true;
    nix-direnv.enable = true;
  };

  # ──────────────────────────────────────────────────────────────
  # Atuin (shell history)
  # ──────────────────────────────────────────────────────────────
  programs.atuin = {
    enable = true;
    enableZshIntegration = true;
    settings = {
      enter_accept = false;
      invert = true;
    };
  };

  # ──────────────────────────────────────────────────────────────
  # Ghostty
  # ──────────────────────────────────────────────────────────────
  programs.ghostty = {
    enable = enableGui;
    # ghostty-bin is upstream's signed macOS build (nixpkgs can't build it from
    # source on darwin).
    package = if pkgs.stdenv.isDarwin then pkgs.ghostty-bin else pkgs.ghostty;
    settings = {
      font-family = [
        "JetBrainsMono Nerd Font"
        "Noto Sans Mono CJK JP"
        "Adwaita Mono"
      ];
      theme = "Dracula";
      cursor-style = "block";
      background-opacity = 0.85;
      # Also apply it to cells TUIs paint with an explicit background (opencode, nvim).
      background-opacity-cells = true;
      window-padding-x = 8;
      gtk-tabs-location = "hidden";
      keybind = [
        "ctrl+enter=text:\\n"
        "shift+enter=text:\\n"
      ];
      # Allow interacting with clipboard through OSC 52
      clipboard-read = "allow";
      clipboard-write = "allow";
      app-notifications = "no-clipboard-copy";
      shell-integration-features = "no-cursor";
      # macOS-only: don't persist window state, so macOS won't auto-relaunch
      # Ghostty at login (its "Reopen windows" restoration). No-op on Linux.
      window-save-state = "never";
      # `?` prefix = optional: Ghostty won't error if the local override file
      # is absent. On macOS we seed this file below, but keep it mutable.
      config-file = [
        "?~/.config/ghostty/overrides"
      ];
    } // lib.optionalAttrs (!pkgs.stdenv.isDarwin) {
      font-size = 10;
    } // lib.optionalAttrs pkgs.stdenv.isDarwin {
      # Required on macOS for background-opacity to take effect at all.
      macos-titlebar-style = "transparent";
    };
  };

  # Faster than System Settings allows (its limits are 2 / 15). Units of 15ms.
  # Takes effect after logging out and back in.
  # Real copies (not symlinks) in ~/Applications/Home Manager Apps: Spotlight
  # indexes them and TCC grants (e.g. Accessibility) survive updates.
  targets.darwin.copyApps.enable = pkgs.stdenv.isDarwin;
  targets.darwin.linkApps.enable = false;

  targets.darwin.defaults.NSGlobalDomain = lib.mkIf pkgs.stdenv.isDarwin {
    KeyRepeat = 1;
    InitialKeyRepeat = 10;
    "com.apple.trackpad.scrolling" = 1.0;
  };

  # Needs `killall Dock` (or a re-login) the first time.
  targets.darwin.defaults."com.apple.dock" = lib.mkIf pkgs.stdenv.isDarwin {
    autohide = true;
  };

  # screencapture falls back to the Desktop if the folder is missing.
  targets.darwin.defaults."com.apple.screencapture" = lib.mkIf pkgs.stdenv.isDarwin {
    location = "${homeDirectory}/Pictures/Screenshots";
  };
  home.activation.createScreenshotsDir = lib.mkIf pkgs.stdenv.isDarwin (
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      run mkdir -p "${homeDirectory}/Pictures/Screenshots"
    ''
  );

  home.activation.seedGhosttyOverrides = lib.mkIf pkgs.stdenv.isDarwin (
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      overrides="${homeDirectory}/.config/ghostty/overrides"
      if [[ ! -s "$overrides" ]]; then
        mkdir -p "$(dirname "$overrides")"
        cat > "$overrides" <<'EOF'
font-size = 13
EOF
      fi
    ''
  );

  # ──────────────────────────────────────────────────────────────
  # Tmux
  # ──────────────────────────────────────────────────────────────
  programs.tmux = {
    enable = true;
    shell = "${pkgs.zsh}/bin/zsh";
    prefix = "C-t";
    escapeTime = 0;
    baseIndex = 1;
    mouse = true;
    keyMode = "vi";
    terminal = "tmux-256color";

    extraConfig = ''
      # enable true color
      set -g terminal-overrides "xterm-256color:Tc"
      # OSC52 clipboard. `%p2%s` is the base64-encoded selection payload.
      set -ga terminal-overrides ",*:Ms=\E]52;c;%p2%s\007"
      # Cursor shape passthrough (Ss=set style, Se=reset to terminal default)
      set -ga terminal-overrides ",*:Ss=\\E[%p1%d q:Se=\\E[ q"

      # pane base index
      set-option -g pane-base-index 1

      # keybindings
      bind h select-pane -L
      bind j select-pane -D
      bind k select-pane -U
      bind l select-pane -R
      bind -n C-s select-pane -t :.+
      bind | split-window -h -c '#{pane_current_path}'
      bind - split-window -v -c '#{pane_current_path}'
      bind c new-window -c '#{pane_current_path}'
      bind -r H resize-pane -L 5
      bind -r J resize-pane -D 5
      bind -r K resize-pane -U 5
      bind -r L resize-pane -R 5

      # reload config
      bind r source-file ~/.config/tmux/tmux.conf \; display "Reloaded!"

      # OSC52 clipboard
      set-option -s set-clipboard on
      ${lib.optionalString pkgs.stdenv.isDarwin ''
        set-option -s copy-command "/usr/bin/pbcopy"
      ''}

      # vi copy mode
      bind-key -T copy-mode-vi v send -X begin-selection
      bind-key -T copy-mode-vi y send-keys -X ${tmuxCopyAction}
      bind-key -T copy-mode-vi MouseDragEnd1Pane send-keys -X ${tmuxCopyAction}
      bind-key -T copy-mode-vi Enter send-keys -X ${tmuxCopyAction}

      ##################
      #   Appearance   #
      ##################

      # status bar
      set-option -g status-left-length 90
      set-option -g status-right-length 90
      set-option -g status-right '[%Y-%m-%d(%a) %H:%M]'
      set-option -g status-interval 1
      set-option -g status-position top
      set-option -g status-justify left
      set-option -g status-left ' '
      set-option -g status-left-length 10
      set-option -g status-bg "colour238"
      set-option -g status-fg "colour255"

      # base16-gruvbox-dark-pale
      set-option -g status-style "fg=#949494,bg=#3a3a3a"
      set-window-option -g window-status-style "fg=#949494,bg=default"
      set-window-option -g window-status-current-style "fg=#ffaf00,bg=default"
      set-option -g pane-border-style "fg=#4e4e4e,bg=default"
      set-option -g pane-active-border-style "fg=#ffaf00,bg=default,bold"
      set-option -g pane-border-status top
      set-option -g pane-border-format " #P: #{pane_current_command} "
      set-option -g pane-border-lines double
      set-option -g pane-border-indicators arrows
      set-option -g display-panes-active-colour "#afaf00"
      set-option -g display-panes-colour "#ffaf00"
      set-option -g message-style "fg=#dab997,bg=#3a3a3a"
      set-window-option -g clock-mode-colour "#afaf00"
      set-window-option -g mode-style "fg=#949494,bg=#4e4e4e"
      set-window-option -g window-status-bell-style "fg=#3a3a3a,bg=#d75f5f"
    '';
  };
}
]
