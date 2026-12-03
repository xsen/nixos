{
  description = "Не надо дядя";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-master.url = "github:nixos/nixpkgs/master";
    antigravity-cli.url = "github:xsen/antigravity-cli-nix";
    catppuccin = {
      url = "github:catppuccin/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    spicetify-nix = {
      url = "github:Gerg-L/spicetify-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    yandex-browser = {
      url = "github:miuirussia/yandex-browser.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-ld = {
      url = "github:Mic92/nix-ld";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    waydroid-nvidia-nix = {
      url = "github:yigexuanmu/waydroid-nvidia-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nix-ld,
      nixpkgs,
      antigravity-cli,
      nixpkgs-master,
      catppuccin,
      home-manager,
      spicetify-nix,
      yandex-browser,
      nix-index-database,
      waydroid-nvidia-nix,
    }@inputs:
    let
      system = "x86_64-linux";
      username = "evgeny";

      insecurePolicy = builtins.fromJSON (builtins.readFile ./insecure-cves.json);
      allowedByPackage = builtins.foldl' (
        acc: entry:
        let
          pkgName = entry.package;
          prev = acc.${pkgName} or [ ];
        in
        acc // { ${pkgName} = prev ++ [ entry.cve ]; }
      ) { } (insecurePolicy.allowed or [ ]);

      auditInsecure = builtins.getEnv "NH_CHECK_AUDIT" == "1";

      pkgs = import nixpkgs {
        inherit system;
        config = {
          allowUnfree = true;
          allowInsecurePredicate =
            pkg:
            let
              pname = pkg.pname or (builtins.parseDrvName pkg.name).name;
              version = pkg.version or (builtins.parseDrvName pkg.name).version;
              vulns = pkg.meta.knownVulnerabilities or [ ];
              allowedCves = allowedByPackage.${pname} or [ ];
              isAllowed = vulns != [ ] && builtins.all (v: builtins.elem v allowedCves) vulns;
            in
            if auditInsecure then
              builtins.trace (
                "NH_CHECK_INSECURE:"
                + builtins.toJSON {
                  package = pname;
                  inherit version vulns;
                  name = pkg.name;
                }
              ) true
            else
              isAllowed;
        };
        overlays = [
          (import ./overlays.nix { inherit inputs; })
        ];
      };
    in
    {
      nixosConfigurations."nix-desktop" = nixpkgs.lib.nixosSystem {
        specialArgs = {
          inherit
            inputs
            username
            ;
          host = "nix-desktop";
        };
        modules = [
          home-manager.nixosModules.home-manager
          catppuccin.nixosModules.catppuccin
          ./hosts/nix-desktop/configuration.nix
          {
            nixpkgs.pkgs = pkgs;
          }
        ];
      };

      nixosConfigurations."nix-laptop" = nixpkgs.lib.nixosSystem {
        specialArgs = {
          inherit
            inputs
            username
            ;
          host = "nix-laptop";
        };
        modules = [
          home-manager.nixosModules.home-manager
          catppuccin.nixosModules.catppuccin
          ./hosts/nix-laptop/configuration.nix
          {
            nixpkgs.pkgs = pkgs;
          }
        ];
      };

      homeConfigurations."${username}@nix-desktop" = home-manager.lib.homeManagerConfiguration {
        inherit pkgs;
        extraSpecialArgs = {
          inherit
            inputs
            username
            ;
          host = "nix-desktop";
        };
        modules = [
          catppuccin.homeModules.catppuccin
          spicetify-nix.homeManagerModules.spicetify
          nix-index-database.homeModules.nix-index
          ./hosts/nix-desktop/home-manager.nix
        ];
      };

      homeConfigurations."${username}@nix-laptop" = home-manager.lib.homeManagerConfiguration {
        inherit pkgs;
        extraSpecialArgs = {
          inherit
            inputs
            username
            ;
          host = "nix-laptop";
        };
        modules = [
          catppuccin.homeModules.catppuccin
          spicetify-nix.homeManagerModules.spicetify
          nix-index-database.homeModules.nix-index
          ./hosts/nix-laptop/home-manager.nix
        ];
      };
    };
}
