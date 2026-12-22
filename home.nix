{ config, lib, pkgs, inputs, ... }:

let
  roboticsPkgs = import inputs.robotics-nixpkgs {
    system = pkgs.stdenv.hostPlatform.system;
  };

  roboticsQtThemePlugins = [
    roboticsPkgs.qt6Packages.qt6ct
    roboticsPkgs.qt6Packages.qtstyleplugin-kvantum
  ];

  roboticsQtPluginPaths =
    map (package: "${package}/lib/qt-6/plugins") roboticsQtThemePlugins;

  qtPluginPaths = roboticsQtPluginPaths ++ [
    "${config.home.profileDirectory}/${pkgs.qt5.qtbase.qtPluginPrefix}"
    "${config.home.profileDirectory}/${pkgs.qt6.qtbase.qtPluginPrefix}"
  ];

  qtPluginPath = lib.concatStringsSep ":" qtPluginPaths;

  fixedCodex = pkgs.codex.overrideAttrs (old: {
    buildInputs = old.buildInputs ++ (with pkgs; [
      aws-lc
      oniguruma
      sqlite
      zstd
    ]);
  });

  t3codeWithFixedCodex = pkgs.t3code.override {
    codex = fixedCodex;
  };

  recordRegion = pkgs.writeShellApplication {
    name = "record-region";
    runtimeInputs = with pkgs; [
      coreutils
      gpu-screen-recorder
      libnotify
      slurp
    ];
    text = ''
      runtime_dir="''${XDG_RUNTIME_DIR:-/tmp}/region-recorder-$UID"
      pid_file="$runtime_dir/pid"
      output_file="$runtime_dir/output"
      log_file="$runtime_dir/recorder.log"
      mkdir -p "$runtime_dir"

      if [[ -f "$pid_file" ]]; then
        read -r recorder_pid < "$pid_file"
        if [[ "$recorder_pid" =~ ^[0-9]+$ ]] && kill -0 "$recorder_pid" 2>/dev/null; then
          kill -INT "$recorder_pid"
          notify-send -a "Screen Recorder" "Stopping recording..."
          exit 0
        fi
        rm -f "$pid_file" "$output_file"
      fi

      region=$(slurp -f '%wx%h+%x+%y') || exit 0
      videos_dir="$HOME/Videos"
      mkdir -p "$videos_dir"
      recording="$videos_dir/Recording_$(date '+%Y-%m-%d_%H-%M-%S').mp4"

      gpu-screen-recorder \
        -w region \
        -region "$region" \
        -f 60 \
        -a default_output \
        -ac aac \
        -k h264 \
        -q very_high \
        -c mp4 \
        -o "$recording" > "$log_file" 2>&1 &
      recorder_pid=$!
      printf '%s\n' "$recorder_pid" > "$pid_file"
      printf '%s\n' "$recording" > "$output_file"
      notify-send -a "Screen Recorder" "Recording selected region" "Press Shift+Print to stop"

      recorder_status=0
      wait "$recorder_pid" || recorder_status=$?
      rm -f "$pid_file" "$output_file"

      if [[ "$recorder_status" -eq 0 && -s "$recording" ]]; then
        notify-send -a "Screen Recorder" "Recording saved" "$recording"
      else
        notify-send -u critical -a "Screen Recorder" "Recording failed" "See $log_file"
      fi
    '';
  };

  rebuild = pkgs.writeShellApplication {
    name = "rebuild";
    runtimeInputs = with pkgs; [
      coreutils
      git
      nix
      nixos-rebuild
      openssh
    ];
    text = ''
      config_dir="$HOME/.nixos"

      branch="$(git -C "$config_dir" branch --show-current)"
      if [[ "$branch" != "main" ]]; then
        printf 'Refusing to rebuild from branch %q; switch %s to main first.\n' \
          "$branch" "$config_dir" >&2
        exit 1
      fi

      # Preserve local edits while updating to the latest merged main. The
      # EXIT trap restores them if fetching or fast-forwarding fails.
      stash_oid=""
      restore_stash() {
        if [[ -n "$stash_oid" ]]; then
          git -C "$config_dir" stash apply --index "$stash_oid"
          if [[ "$(git -C "$config_dir" rev-parse --verify refs/stash)" == "$stash_oid" ]]; then
            git -C "$config_dir" stash drop "stash@{0}"
          fi
          stash_oid=""
        fi
      }
      trap restore_stash EXIT

      if [[ -n "$(git -C "$config_dir" status --porcelain)" ]]; then
        git -C "$config_dir" stash push --include-untracked \
          --message "rebuild temporary stash $(date '+%Y-%m-%d %H:%M:%S')"
        stash_oid="$(git -C "$config_dir" rev-parse --verify refs/stash)"
      fi

      git -C "$config_dir" pull --ff-only origin main
      restore_stash

      nix flake check --no-build --no-write-lock-file "$config_dir"
      nix build --no-link \
        "$config_dir#nixosConfigurations.nixos.config.system.build.toplevel"

      sudo nixos-rebuild switch --flake "$config_dir#nixos"

      git -C "$config_dir" add -A
      if git -C "$config_dir" diff --cached --quiet; then
        printf 'No Git changes to commit.\n'
        exit 0
      fi

      git -C "$config_dir" commit -m "NixOS rebuild $(date '+%Y-%m-%d %H:%M')"
      git -C "$config_dir" push
    '';
  };
in
{
  imports = [
    ./modules/noctalia-stylix.nix
    inputs.zen-browser.homeModules.default
    ./modules/openrgb-stylix.nix
  ];

  home.username = "teo";
  home.homeDirectory = "/home/teo";

  home.stateVersion = "26.05";

  # RViz comes from nix-ros-overlay's separately pinned Qt. Host Qt theme
  # plugins can become ABI-incompatible after a nixpkgs update, so expose
  # matching qt6ct/Kvantum plugins before the host profile's plugin paths.
  home.sessionSearchVariables.QT_PLUGIN_PATH = lib.mkBefore (
    roboticsQtPluginPaths
  );

  # UWSM and Hyprland-launched applications do not inherit shell profile
  # variables. Keep the persistent environment.d value in sync and refresh
  # both long-lived launch environments whenever Home Manager activates.
  systemd.user.sessionVariables.QT_PLUGIN_PATH = lib.mkForce qtPluginPath;

  home.activation.refreshQtPluginPath =
    lib.hm.dag.entryAfter [ "reloadSystemd" ] ''
      ${pkgs.systemd}/bin/systemctl --user set-environment \
        QT_PLUGIN_PATH=${lib.escapeShellArg qtPluginPath} || true
      ${pkgs.hyprland}/bin/hyprctl eval \
        ${lib.escapeShellArg ''hl.env("QT_PLUGIN_PATH", ${builtins.toJSON qtPluginPath})''} || true
    '';

  programs.home-manager.enable = true;

  programs.vesktop = {
    enable = true;
  };

  home.packages = with pkgs; [
    prismlauncher
    obsidian
    (nemo-with-extensions.override {
      useDefaultExtensions = false;
      extensions = [ nemo-fileroller ];
    })
    file-roller
    t3codeWithFixedCodex
    fixedCodex
    gh
    opencode
    vscode
    recordRegion
    rebuild
  ];

  programs.kitty.enable = true;

  # Keep application-managed associations and only set the folder handler.
  home.activation.setDefaultFileManager =
    lib.hm.dag.entryAfter [ "installPackages" ] ''
      run ${pkgs.xdg-utils}/bin/xdg-mime default nemo.desktop inode/directory
    '';

  programs.zen-browser = {
    enable = true;
  };

  stylix.targets.zen-browser = {
    enable = true;
    profileNames = ["default"];
  };
}
