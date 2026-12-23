{
  description = "Lightweight macOS Gmail IMAP IDLE notifier built with Swift and Nix";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      git-hooks,
    }:
    let
      supportedSystems = [
        "aarch64-darwin"
        "x86_64-darwin"
      ];
      forAllSystems =
        f: nixpkgs.lib.genAttrs supportedSystems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (
        pkgs:
        let
          swiftArch = pkgs.stdenv.hostPlatform.swift.arch;
          sdkRoot = pkgs.apple-sdk_15.sdkroot;
        in
        {
          default = pkgs.stdenv.mkDerivation {
            pname = "gmail-notifier-mac";
            version = "0.1.0";

            src = ./.;

            nativeBuildInputs = [
              pkgs.swift
              pkgs.darwin.sigtool
            ];

            buildInputs = [
              pkgs.apple-sdk_15
            ];

            darwinDontCodeSign = "1";

            buildPhase = ''
              runHook preBuild

              SDK_PATH="''${SDKROOT:-${sdkRoot}}"
              swiftc -O -parse-as-library \
                -target "${swiftArch}-apple-macosx14.0" \
                -sdk "$SDK_PATH" \
                -framework AppKit \
                -framework Foundation \
                -framework Network \
                -framework Security \
                -framework UniformTypeIdentifiers \
                -framework UserNotifications \
                Sources/*.swift \
                -o GmailNotifier

              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall

              APP_DIR="$out/Applications/GmailNotifier.app/Contents"
              mkdir -p "$APP_DIR/MacOS" "$APP_DIR/Resources" "$out/bin"

              cp GmailNotifier "$APP_DIR/MacOS/GmailNotifier"
              cp Resources/Info.plist "$APP_DIR/Info.plist"
              cp Resources/AppIcon.icns "$APP_DIR/Resources/AppIcon.icns"
              cp Resources/Menu.png "$APP_DIR/Resources/Menu.png"

              cat > "$out/bin/gmail-notifier" <<EOF
              #!/bin/sh
              exec "$APP_DIR/MacOS/GmailNotifier" "\$@"
              EOF
              chmod +x "$out/bin/gmail-notifier"

              runHook postInstall
            '';

            postFixup = ''
              ${pkgs.darwin.sigtool}/bin/codesign -s - -f -i com.osbyrne.gmail-notifier "$out/Applications/GmailNotifier.app"
            '';

            meta = with pkgs.lib; {
              description = "macOS menu bar Gmail IMAP IDLE notifier";
              platforms = platforms.darwin;
              mainProgram = "gmail-notifier";
            };
          };
        }
      );

      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          program = "${self.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/gmail-notifier";
        };
      });

      checks = forAllSystems (
        pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
          swiftArch = pkgs.stdenv.hostPlatform.swift.arch;
          sdkRoot = pkgs.apple-sdk_15.sdkroot;
        in
        {
          pre-commit-check = git-hooks.lib.${system}.run {
            src = ./.;
            hooks = {
              nixfmt.enable = true;
              check-merge-conflicts.enable = true;
            };
          };

          package = self.packages.${system}.default;

          unit-tests = pkgs.stdenv.mkDerivation {
            name = "gmail-notifier-mac-unit-tests";
            src = ./.;

            nativeBuildInputs = [
              pkgs.swift
              pkgs.darwin.autoSignDarwinBinariesHook
            ];

            buildInputs = [
              pkgs.apple-sdk_15
            ];

            buildPhase = ''
              runHook preBuild

              SDK_PATH="''${SDKROOT:-${sdkRoot}}"
              swiftc -O -parse-as-library \
                -target "${swiftArch}-apple-macosx14.0" \
                -sdk "$SDK_PATH" \
                -framework Foundation \
                -framework Network \
                -framework Security \
                Sources/GmailMetadata.swift \
                Sources/Models.swift \
                Sources/MIMEParser.swift \
                Sources/IMAPParser.swift \
                Sources/CredentialStore.swift \
                Sources/OAuth.swift \
                Tests/RunTests.swift \
                -o RunTests

              ./RunTests

              runHook postBuild
            '';

            installPhase = ''
              mkdir -p "$out"
              touch "$out/passed"
            '';
          };
        }
      );

      devShells = forAllSystems (
        pkgs:
        let
          preCommit = self.checks.${pkgs.stdenv.hostPlatform.system}.pre-commit-check;
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.swift
              pkgs.apple-sdk_15
              pkgs.nixfmt
            ]
            ++ preCommit.enabledPackages;
            shellHook = preCommit.shellHook;
          };
        }
      );

      homeManagerModules.default = import ./nix/home-manager-module.nix self;
    };
}
