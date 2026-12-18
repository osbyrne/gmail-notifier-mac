self:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.gmail-notifier-mac;
  defaultPackage = self.packages.${pkgs.stdenv.hostPlatform.system}.default;

  accountModule = lib.types.submodule {
    options = {
      email = lib.mkOption {
        type = lib.types.str;
        description = "Gmail or Google Workspace email address.";
        example = "you@gmail.com";
      };
    };
  };

  configJson = builtins.toJSON {
    accounts = map (acc: {
      inherit (acc) email;
    }) cfg.accounts;
    browserBundleId = cfg.browserBundleId;
    soundEnabled = cfg.soundEnabled;
  };
in
{
  options.services.gmail-notifier-mac = {
    enable = lib.mkEnableOption "Gmail IMAP IDLE background notifier";

    package = lib.mkOption {
      type = lib.types.package;
      default = defaultPackage;
      description = "Package providing GmailNotifier.app.";
    };

    accounts = lib.mkOption {
      type = lib.types.listOf accountModule;
      default = [ ];
      description = "Accounts to monitor. Sign in with Google from the menu bar to store OAuth tokens in macOS Keychain.";
    };

    browserBundleId = lib.mkOption {
      type = lib.types.str;
      default = "com.google.Chrome";
      description = "macOS bundle identifier of the browser used when clicking notifications.";
    };

    launchAtLogin = lib.mkEnableOption "launching GmailNotifier at login via launchd";

    soundEnabled = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether macOS notifications play the default alert sound.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = pkgs.stdenv.hostPlatform.isDarwin;
        message = "services.gmail-notifier-mac is only supported on macOS (Darwin).";
      }
    ];

    home.packages = [ cfg.package ];

    home.file."Library/Application Support/com.osbyrne.gmail-notifier/config.json" =
      lib.mkIf (cfg.accounts != [ ])
        {
          text = configJson;
        };

    launchd.agents.gmail-notifier-mac = lib.mkIf cfg.launchAtLogin {
      enable = true;
      config = {
        Label = "com.osbyrne.gmail-notifier";
        ProgramArguments = [
          "${cfg.package}/Applications/GmailNotifier.app/Contents/MacOS/GmailNotifier"
          "--daemon"
        ];
        RunAtLoad = true;
        LimitLoadToSessionType = "Aqua";
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/gmail-notifier.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/gmail-notifier.err.log";
      };
    };
  };
}
