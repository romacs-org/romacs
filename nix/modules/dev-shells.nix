{ ... }:
{
  perSystem =
    { config, pkgs, ... }:
    {
      devShells.default = import ../dev-shell.nix {
        inherit pkgs;
        agentTools = config.packages.agent-tools;
      };
    };
}
